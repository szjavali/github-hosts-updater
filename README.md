# github-hosts-updater

> 自动获取 GitHub 域名的真实 IP、校验后写入 Windows `hosts` 的小工具。
> 用于对抗 DNS 污染导致的“GitHub 时好时坏 / 打不开”。

![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1%2B-blue)
![Platform Windows](https://img.shields.io/badge/platform-Windows-lightgrey)
![License MIT](https://img.shields.io/badge/license-MIT-green)

Windows PowerShell 5.1 可用，无任何第三方依赖（只用系统自带 `powershell.exe` 与 `curl.exe`）。

## 它解决什么问题

在 DNS 被污染的网络里，`github.com`、`gist.github.com` 等域名会被解析到伪造 IP（典型特征：指向与 GitHub 无关的网段，且 443 端口超时或证书错误）。

本工具的做法：

1. 从多个解析源（阿里 DoH、腾讯 DoH、系统 DNS、上次成功的记录）收集候选 IP；
2. **用 TLS 证书校验做准入**（`curl` 不加 `-k`，等价于校验“证书链 + 主机名”），证书不对的 IP 直接丢弃；
3. 选出延迟最低的 IP，写入 `hosts` 中一个**可识别、可回滚的托管区块**；
4. `ipconfig /flushdns` 后自检，并记录日志。

因为 GitHub 的 A 记录 TTL 很短（实测 15~25 秒）、IP 会轮换，所以本工具设计成**可重复执行**，可配合计划任务定时刷新。

## 快速开始

```powershell
# 1. 预览（默认行为，不修改任何文件）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Update-GitHubHosts.ps1 -DryRun

# 2. 写入 hosts（需要管理员，会弹 UAC 确认）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Update-GitHubHosts.ps1 -Apply

# 3. 查看当前状态（托管区块 + 实时探测结论）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Update-GitHubHosts.ps1 -Status

# 4. 回滚（只删除本工具写的区块，其它行原样保留）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Reset-GitHubHosts.ps1

# 5. 冒烟测试（验证 DryRun 行为且不写盘）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Test-DryRun.ps1
```

DryRun 输出示例：

```
23:00:01 [INFO ] github.com 候选: 20.6.7.17 ok/433ms/meta | 57.155.223.240 timeout/3013ms/meta
23:00:01 [OK   ] github.com 选定 20.6.7.17 (433ms, selected)

=== 将要写入 hosts 的托管区块 ===
    # >>> github-hosts-managed BEGIN >>>
    20.6.7.17        github.com
    20.205.243.168   api.github.com
    20.6.7.16        codeload.github.com
    185.199.110.133  raw.githubusercontent.com
    # <<< github-hosts-managed END <<<

[DryRun] 以上内容尚未写入。执行 .\Update-GitHubHosts.ps1 -Apply 生效。
```

## 突然打不开 GitHub？一键快速修复

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Fix-GitHubNow.ps1
```

它会走 `Update-GitHubHosts.ps1 -Quick -Apply` 的快速路径：

- 先探测 hosts 里**现用**的 IP，仍可用就跳过（不查 DoH、不探其它候选）；
- 已失效的域名才重新寻找：探测超时缩短为 2s/4s、只探 1 轮、种子池最多试 8 个；
- 自检只试 1 次；需要管理员权限时会弹一次 UAC；
- 写入前自动备份 hosts，可随时 `.\Reset-GitHubHosts.ps1` 回滚。

实测对照（同一台机器）：完整模式 `-Apply` 约 2.5~4 分钟；Quick 模式在“全都正常”时 8 秒，
在“`github.com` 已失效、需要重选 IP”时 24 秒（含手动点 UAC）。

## 命令参数

`Update-GitHubHosts.ps1`

| 参数 | 说明 |
|---|---|
| `-DryRun` | 默认行为，只打印计划，不写任何系统文件 |
| `-Apply` | 真正写 hosts：备份 → 写托管区块 → `ipconfig /flushdns` → 自检 |
| `-Status` | 显示当前托管区块与实时探测结论 |
| `-Quick` | 快速修复模式：现用 IP 可用即跳过、超时缩短为 2s/4s、只探 1 轮（配合 `-Apply` 用） |
| `-Force` | 条目没有变化时也强制重写 hosts |
| `-Quiet` | 只写日志，不刷屏（计划任务用） |
| `-ConfigPath` | 指定配置文件，默认 `<脚本目录>\config.json` |

`Fix-GitHubNow.ps1`：`= -Quick -Apply` 的一键封装（支持 `-DryRun` / `-Quiet`）。
`Reset-GitHubHosts.ps1`：`-Uninstall` 同时删除计划任务。
`Install-GitHubHostsTask.ps1`：默认 DryRun 打印任务定义；`-Apply` 注册；`-Uninstall` 删除；`-RepeatMinutes` 默认 30。

## 定时自动刷新（可选）

```powershell
# 先看任务定义（不注册）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-GitHubHostsTask.ps1

# 注册：开机触发 + 每 30 分钟，以 SYSTEM 运行（不会弹 UAC）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-GitHubHostsTask.ps1 -Apply

# 删除任务
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-GitHubHostsTask.ps1 -Uninstall
```

## config.json 说明

| 键 | 说明 |
|---|---|
| `domains` | 要维护的域名列表（`hosts` 不支持通配符，子域名必须逐个列出） |
| `dohEndpoints` | DoH JSON 接口列表，按顺序尝试 |
| `extraCandidateIps` | **种子 IP 池**：当某域名的常规候选（DoH/系统 DNS/上次记录/现有条目）全部失效时才启用。可写成数组（对所有域名生效）或按域名分组的对象（推荐） |
| `metaApi.url` / `bootstrapIp` | GitHub 官方 IP 段接口及其引导 IP（避免依赖被污染的 DNS） |
| `metaApi.cacheDays` | 官方 IP 段缓存有效期 |
| `probe.connectTimeoutSeconds` / `maxTimeSeconds` / `rounds` | 探测的连接超时、总超时、探测轮次（取最快一轮） |
| `selection.switchThresholdPercent` | 只有新 IP 比现用 IP 快 30% 以上才切换（避免频繁抖动） |
| `selection.switchOnlyAboveMs` | 现用 IP 延迟不超过该值（默认 800ms）就保持不动，抑制噪声导致的反复改写 |
| `selection.preferMetaRange` | 优先选择属于 GitHub 官方公布网段的 IP |
| `selection.preferMetaRangeMaxSlowdownFactor` | 官方网段 IP 允许比最快者慢的倍数上限（默认 2.0），超过则不优先 |
| `hosts.keepBackups` | 备份保留份数（备份放在 `backups\`） |
| `log.keepDays` | 日志保留天数 |

## 工作原理

```
候选 IP 采集                    准入判定                     写入
┌──────────────────────┐   ┌───────────────────────┐   ┌───────────────────────┐
│ hosts 现有条目        │   │ curl --resolve 直连该 IP │   │ 备份 hosts            │
│ last-good.json       │ → │ 校验证书链 + 主机名      │ → │ 写托管区块（幂等）     │
│ AliDNS / DNSPod DoH  │   │ 统计 RTT，2 轮取最快     │   │ ipconfig /flushdns    │
│ 系统 DNS             │   │ 证书不过 → 直接丢弃      │   │ 自检：解析 + HTTPS     │
└──────────────────────┘   └───────────────────────┘   └───────────────────────┘
```

关键设计（都是踩坑后定下来的，详见 [docs/DESIGN.md](docs/DESIGN.md)）：

- **不做“硬性白名单过滤”**：`api.github.com` 曾解析到 `20.205.243.168`，它可用、证书有效，但不在 `api.github.com/meta` 公布的网段里。硬性过滤会误杀，所以官方网段只用于**标注与排序**，真正的准入门槛是 TLS 证书校验。
- **探针不要求 HTTP 200**：`objects.githubusercontent.com` / `github.githubassets.com` 对裸域名 `HEAD` 返回 404/403，这是正常的；判定依据是 `curl` 退出码 0（TLS + 证书链 + 主机名 + HTTP 往返全部成功）。
- **必须用带硬超时的探针**：`.NET` 的 `SslStream.AuthenticateAsClient` 没有超时参数，遇到“TCP 通但 TLS 不回包”的坏 IP 会永久挂起，所以默认用 `curl.exe --max-time`（缺失时才回退 `SslStream` 并设置 `ReadTimeout`）。
- **失败要保留旧条目**：全站解析失败时绝不清空 `hosts`，否则会把“时好时坏”变成“彻底打不开”。
- **保留原文件编码与换行**：Windows 的 `hosts` 常见是 UTF-8 **带 BOM** + CRLF，写回时原样保持。

## 风险与边界

| 风险 / 边界 | 说明 | 本工具的处理 |
|---|---|---|
| IP 轮换 | GitHub A 记录 TTL 实测 15~25 秒，IP 会变 | 可定时刷新；无变化时不重写文件 |
| 写死单一节点 | 失去 GeoDNS 就近性，可能比 DNS 稍慢 | 选延迟最低的；现用 IP 未明显变慢就不换 |
| 安全软件告警 | 部分安全软件对 `hosts` 变更敏感 | 幂等写入 + 自动备份 + 一键回滚 |
| 子域名遗漏 | `hosts` 无通配符 | 域名清单可配置，按需增删 |
| 拿不到合法 IP 的域名 | 例如 `gist.github.com` 在污染环境下所有候选都不通 | 跳过并告警，**不写脏 IP** |
| 只解决解析 | 不解决 SNI/TCP 阻断类封锁 | 明确边界；那类问题需要代理方案 |
| 需要管理员 | 写 `hosts` 必然需要 | `-Apply` 自提权；计划任务用 SYSTEM |

## 已知的“无解”样例

在测试网络中，`gist.github.com` 的候选 IP 全部失败（多个污染值 443 均超时，境外 DoH 也被阻断），因此本工具会跳过该域名而不是写入伪造 IP。这类域名需要 DoH 解析器或代理才能覆盖。

## 目录结构

```
github-hosts-updater/
├─ Update-GitHubHosts.ps1       主脚本：DryRun / Apply / Status
├─ Fix-GitHubNow.ps1            一键快速修复（= -Quick -Apply）
├─ Reset-GitHubHosts.ps1        回滚
├─ Install-GitHubHostsTask.ps1  计划任务
├─ Test-DryRun.ps1              DryRun 冒烟测试
├─ config.json                  域名、DoH、探测参数
├─ docs/DESIGN.md               设计文档与实测数据
├─ backups/                     运行时生成，不入库
└─ logs/                        运行时生成，不入库
```

## License

[MIT](LICENSE)
