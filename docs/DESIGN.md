# 设计文档与实测数据

本文记录 `github-hosts-updater` 的关键设计决策，以及做出这些决策时测到的真实数据（2026-12 实测，Windows 10 + PowerShell 5.1）。

## 1. 问题背景

在被污染的 DNS 环境下，`github.com` 的解析结果不稳定：同一台机器在几十分钟内会拿到
`20.247.166.64`、`20.6.7.17`、`57.155.223.240` 等不同 IP，且 `hosts`/DNS 缓存里还残留
`198.51.44.x`、`205.251.x`、Fastly IPv6 等历史记录，表现为“有时能开、有时打不开”。

已知被明确污染的例子（实测）：

| 域名 | 解析来源 | 结果 | 443 连通性 |
|---|---|---|---|
| `gist.github.com` | 本地 DNS | `37.61.54.158` | 超时 |
| `gist.github.com` | AliDNS DoH | `59.24.3.173` / `159.24.3.173` | 超时 |
| `gist.github.com` | 另一轮 | `78.16.49.15` / `8.7.198.45` | 超时 |
| `gist.github.com` | DoH | `57.155.223.240`（此 IP 属 GitHub 网段但无 gist 证书） | 证书不匹配 |

其中 `37.61.54.158`、`59.24.3.173`、`78.16.49.15`、`8.7.198.45` 都不在 GitHub 官方
`api.github.com/meta` 公布的任何网段内 → 可确认是污染结果。

同时验证到：`dns.google` / `cloudflare-dns.com` 的 DoH（含用 IP 直连）在该网络**全部超时**，
因此本工具不依赖境外 DoH。

## 2. 官方 IP 段：只做标注，不做硬性拦截

`api.github.com/meta` 的 `web` / `git` / `pages` 段（实测一次返回 141 条 CIDR）被用作
“这个 IP 是否像 GitHub 的”参考。但**不能**把它当作硬性过滤条件：

- `api.github.com` → `20.205.243.168`：TLS 证书有效、HTTPS 200，但 meta 只公布了
  `20.205.243.160/32`、`20.205.243.161/32`、`20.205.243.166/32`，**不含 `.168`**；
- `codeload.github.com` → `20.205.243.165`：同理不在公布段内。

若按 meta 硬过滤，这两个可用 IP 会被丢弃，等于人为制造故障。因此：

- **准入**：TLS 证书校验（决定性条件）；
- **排序/标注**：优先选择在官方网段内的 IP（`selection.preferMetaRange`），日志中标记 `meta` / `nonmeta`。

## 3. CIDR 计算的位宽陷阱

`/28`、`/22` 这类前缀的掩码计算必须以 `uint64` 进行再截断：

```powershell
# 错：[uint32](4294967295 -shl 4)        → 结果超出 uint32，转换失败，掩码变成 0
# 对：先 uint64 移位并掩回 32 位，再转 uint32
$mask64 = ((([uint64]4294967295) -shl (32 - $prefix)) -band ([uint64]4294967295))
$mask   = [uint32]$mask64
```

该 bug 在开发中真实出现过：`20.6.7.17`（属于 `20.6.7.16/28`）曾被误判为“不在 GitHub 网段”。

## 4. 探针必须带硬超时

- `.NET` 的 `SslStream.AuthenticateAsClient()` **没有超时参数**。实测某个 GitHub IP（`57.155.223.240`）
  TCP 已连接但 TLS 不回包，探针**挂死 5 分钟以上**不返回；若放在计划任务里会把任务永久卡住。
- 最终采用 `curl.exe` 作为默认探针：

```
curl.exe -s -I --connect-timeout 3 --max-time 6 \
  --resolve github.com:443:<ip> https://github.com \
  -w "ghprobe code=%{http_code} conn=%{time_connect} tls=%{time_appconnect} total=%{time_total}"
```

实测输出：

```
github.com @ 20.6.7.17          exit=0   code=200 conn=0.094s tls=0.298s tot=0.395s
github.com @ 57.155.223.240     exit=28  code=000 (6s 超时返回)
api.github.com @ 20.205.243.168 exit=0   code=200 conn=0.115s tls=0.321s tot=0.419s
```

退出码含义：`0` 成功（含证书链与主机名校验）、`28` 超时、`60/35/51/58` 证书类失败。
`curl.exe` 不可用时才回退 `SslStream`，并显式设置 `ReceiveTimeout/SendTimeout/ReadTimeout/WriteTimeout`。

### 不能要求 HTTP 200

对裸域名发 `HEAD` 时，一些 GitHub 域名正常返回 404/403：

| 域名 | HEAD 结果 |
|---|---|
| `objects.githubusercontent.com` | 404 |
| `github.githubassets.com` | 404 |
| `github-cloud.githubusercontent.com` | 403 |

因此判定条件改为“`curl` 退出码 0 且拿到了 HTTP 状态码”，状态码只记录下来（日志显示 `ok-http-404`）。

## 5. IP 存活抖动与切换策略

实测 20~30 分钟内同一个 IP 的状态变化：

| IP | 首次观测 | 之后 |
|---|---|---|
| `20.247.166.64` | ping 96ms、TLS 正常 | TLS 握手半途超时 |
| `57.155.223.240` | TLS 正常 / 140ms | TCP 直接不通（curl exit=28） |
| `185.199.108.133` | TLS 正常 / 83ms | 一次探测超时 |

对应策略：

1. 每个候选**探测 `rounds`（默认 3）轮取最快**，失败即停止重试（避免每个坏 IP 都等满超时）；
2. **只有新 IP 比现用 IP 快 `switchThresholdPercent`（默认 30%）以上才切换**，减少 `hosts` 抖动与安全软件告警；
3. **现用 IP 延迟不超过 `switchOnlyAboveMs`（默认 800ms）就不折腾**：`raw.githubusercontent.com`、
   `objects.githubusercontent.com`、`avatars.githubusercontent.com` 的候选是同一组 `185.199.108~111.133`，
   轮次间延迟噪声经常超过 30%，没有这条门槛时每次运行都会把 hosts 改成“当前最快”的那一个；
4. 所有候选都失败时**保留原条目**，不清空；
5. 通过验证的 IP 写入 `last-good.json`，下次即使 DoH 全挂也还有候选可用。

实测一例（同一台机器连续两次 DryRun，同一域名 pick 不同）：

```
23:01 raw.githubusercontent.com: 185.199.110.133 ok/307ms -> 选定
23:11 raw.githubusercontent.com: 185.199.111.133 timeout/3003ms, 185.199.109.133 ok/272ms -> 选定
```

这正是需要上面第 3 条“够快就不换”的原因。

## 5.1 种子 IP 池（常规候选全灭时的兜底）

实测到一种更差的情况：`github.com` 的 DoH 只返回 1~2 个 IP，而这 1~2 个全部被阻断，
此时“多源候选 + 严格校验”也救不回来——因为**没有候选可用**。

一次实测（同一条宽带上，17 个已知 GitHub 前端 IP 同时探测）：

```
20.205.243.166  timeout      20.6.7.16   timeout     140.82.112.3  timeout
20.205.243.160  cert-fail    20.6.7.17   timeout     140.82.112.4  timeout
20.247.166.64   timeout      57.155.223.241 timeout  140.82.113.3  ok / 1.29s  ← 唯一可用
20.247.166.65   timeout      20.27.177.113  timeout  140.82.114.3  timeout
20.200.245.247  timeout      20.201.28.151  timeout  20.233.83.145 timeout
```

结论：**可用 IP 集合随时间大幅变化**，必须准备一个比 DoH 答案大得多的候选池。

因此增加 `config.extraCandidateIps`（种子 IP 池）：

- 只有在某域名的常规候选**全部**探测失败时才启用，避免每次多探测十几秒；
- 命中第一个通过 TLS 校验的种子即停止；
- 支持按域名分组（推荐），避免把 `github.com` 的 IP 拿去探测其它域名而白白浪费超时；
- 种子同样要走 TLS 证书校验，伪造 IP 依然进不来。

## 5.2 快速修复模式（`-Quick` / `Fix-GitHubNow.ps1`）

完整 `-Apply` 要把 9 个域名、每个域名的多个候选都探一遍（默认 3 轮），实测 2.5~4 分钟。
对“现在打不开，赶紧修”来说太慢。`-Quick` 做了四件事把时间压到秒级：

1. **先验证现用 IP**：直接探测 hosts 托管块里现用的 IP，通了就跳过（不查 DoH、不探其它候选）；
2. hosts 里本来没有条目的域名直接跳过（例如 `gist.github.com`，否则每次白等 3~6 秒）；
3. 探测参数收紧：`rounds=1`、`connect-timeout=2s`、`max-time=4s`，自检只试 1 次，种子池最多试 8 个；
4. 不联网抓 `api.github.com/meta`（它只用于标注/排序），直接读本地缓存。

实测（同一台机器）：

| 场景 | 结果 | 耗时 |
|---|---|---|
| 全部正常 | 9 个域名全部 `quick-ok` 跳过，`no change, hosts not rewritten` | **8 s** |
| `github.com` 被改成失效 IP `198.51.44.8` | 识别失效 → 重选 `57.155.223.240`(515ms) → 写 hosts → flushdns → 自检通过 | **24 s**（含手动点 UAC） |

`Fix-GitHubNow.ps1` 就是 `-Quick -Apply` 的一层封装：GitHub 打不开时运行它即可。

## 6. hosts 文件处理细节

实测本机 `hosts`：1056 字节、**UTF-8 BOM（`EF BB BF`）**、27 行全部 CRLF。

- 读取：`[System.IO.File]::ReadAllLines($path, UTF8)`，并检测前 3 字节是否 BOM；
- 写回：`[System.IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($hasBom)))`
  → 保留原 BOM 与 CRLF（Windows 上 `WriteAllLines` 用 `Environment.NewLine`）；
- 托管区块用固定标记定位，写之前先整块删除，保证**幂等**：

```
# >>> github-hosts-managed BEGIN >>>
# auto-generated by Update-GitHubHosts.ps1 at 2026-12-26 23:10:00 -- do not edit inside this block
20.6.7.17        github.com
...
# <<< github-hosts-managed END <<<
```

- 被跳过的域名若原区块中已有条目，则原样保留（不写入伪造值）；
- 条目没有变化时**不重写文件**（可用 `-Force` 覆盖该行为），减少 `hosts` 修改告警。

## 7. 自检

`-Apply` 完成后逐域名检查两件事：

1. `[System.Net.Dns]::GetHostAddresses()` 的结果包含写入的 IP（证明 `hosts` 已生效）；
2. 不带 `--resolve` 的 `curl -sI https://<domain>` 成功（证明走系统解析也能通）。

判定规则：

- **解析结果匹配**是硬指标；解析不匹配 → `自检 FAIL` 并返回退出码 1；
- HTTPS 探测最多重试 3 次；仍失败但解析匹配 → 记 `自检 WARN`，**不判失败**。

原因：实测同一 IP 在几秒内可通可不通（例如 `avatars.githubusercontent.com -> 185.199.109.133` 在
探测阶段 300ms 通过，随后的自检两次都超时）。把网络抖动报成“hosts 写坏了”会误导使用者。

## 8. 已知限制

- `hosts` 不支持通配符：`*.github.io`、`*.githubusercontent.com` 之类无法覆盖，只能逐个列出需要的子域名；
- 只影响域名解析，无法解决基于 SNI / IP 的阻断；
- 写死单一 IP 会失去 GeoDNS 就近性；
- `IPv6`：若目标网卡启用了 IPv6 且 DNS 返回 AAAA，可能绕过 `hosts` 里的 IPv4 条目 → 建议在启用 IPv6 的环境中同时禁用 IPv6 或补充 AAAA 记录（当前实测的 WLAN 网卡 IPv6 未启用，故未处理）。
