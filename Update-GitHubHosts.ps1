<#
.SYNOPSIS
    GitHub 域名 hosts 自动维护工具（DryRun / Apply / Status）。

.DESCRIPTION
    收集 GitHub 相关域名的候选 IP（DoH + 系统 DNS + 上次可用记录），
    用 TLS 证书校验（curl 不加 -k，等价于校验“证书链 + 主机名”）判定可用性，
    选优后以“托管区块”的形式写入系统 hosts，并刷新 DNS 缓存。

    设计约束：
      * 不硬编码本机路径（全部基于 $PSScriptRoot），可直接作为公开工具使用
      * 拿不到合法 IP 时保留旧条目，绝不清空 hosts
      * 默认 -DryRun：只打印计划，不修改任何系统文件

.PARAMETER DryRun
    默认行为：打印候选 IP、探测结果与将写入的 hosts 区块，不修改系统文件。

.PARAMETER Apply
    真正写入 hosts（需要管理员权限；未提权时会请求 UAC 自提权后继续）。

.PARAMETER Status
    显示当前托管区块与实时探测结果。

.PARAMETER Force
    选定 IP 与现有区块完全一致时也强制重写 hosts。

.PARAMETER Quick
    快速修复模式：先探测 hosts 里现用的 IP，仍可用就直接跳过（不查 DoH、不探其它候选），
    已失效才重新寻找；探测超时缩短为 2s/4s、只探 1 轮、自检只试 1 次。
    适合“现在打不开 GitHub 了，赶紧修一下”的场景（通常几秒到十几秒完成）。

.PARAMETER Quiet
    只写日志，不在控制台刷屏。

.PARAMETER ConfigPath
    配置文件路径，默认 <脚本目录>\config.json

.EXAMPLE
    .\Update-GitHubHosts.ps1
    .\Update-GitHubHosts.ps1 -Apply
    .\Update-GitHubHosts.ps1 -Status
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Apply,
    [switch]$Status,
    [switch]$Force,
    [switch]$Quick,
    [switch]$Quiet,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'

$script:Root    = $PSScriptRoot
$script:LogFile = $null
$script:HasCurl = [bool](Get-Command curl.exe -ErrorAction SilentlyContinue)

#region ---------- 日志 ----------

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )

    $line = '{0} [{1,-5}] {2}' -f (Get-Date).ToString('HH:mm:ss'), $Level, $Message

    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
    }

    if (-not $Quiet) {
        $color = 'Gray'
        switch ($Level) {
            'OK'    { $color = 'Green' }
            'WARN'  { $color = 'Yellow' }
            'ERROR' { $color = 'Red' }
        }
        Write-Host $line -ForegroundColor $color
    }
}

function Test-Admin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-SelfElevate {
    param(
        [string]$ScriptPath,
        [string[]]$ForwardArgs
    )

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"')) + $ForwardArgs
    $proc = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait -PassThru
    return $proc.ExitCode
}

#endregion
#region ---------- GitHub 官方 IP 段（仅用于标注/排序，不硬性拦截） ----------

function Get-GitHubCidrs {
    param(
        $Config,
        [switch]$CacheOnly
    )

    $cachePath = Join-Path $script:Root $Config.metaApi.cacheFile
    $tmpFile   = Join-Path $env:TEMP ('gh-hosts-meta-' + [guid]::NewGuid().ToString('N') + '.json')

    try {
        # -Quick 模式不联网抓 meta（只用来标注/排序，不值得多花 5 秒）
        if ($CacheOnly) { throw 'cache-only' }

        $curlArgs = @(
            '-s',
            '--connect-timeout', '5',
            '--max-time', '15',
            '--resolve', ('api.github.com:443:' + $Config.metaApi.bootstrapIp),
            '-H', 'User-Agent: github-hosts-updater',
            '-o', $tmpFile,
            $Config.metaApi.url
        )
        & curl.exe @curlArgs 2>$null | Out-Null
        $exit = $LASTEXITCODE

        if ($exit -eq 0 -and (Test-Path -LiteralPath $tmpFile)) {
            $raw = Get-Content -LiteralPath $tmpFile -Raw -Encoding UTF8
            if ($raw) {
                $json = $raw | ConvertFrom-Json
                $all  = New-Object System.Collections.Generic.List[string]
                foreach ($prop in @('web', 'git', 'pages')) {
                    if ($json.PSObject.Properties.Name -contains $prop) {
                        foreach ($value in @($json.$prop)) {
                            if ($value -match '^\d+\.\d+\.\d+\.\d+/\d+$') { $all.Add($value) }
                        }
                    }
                }
                $uniq = @($all | Select-Object -Unique)
                if ($uniq.Count -gt 0) {
                    $cache = [pscustomobject]@{
                        fetchedAt = (Get-Date).ToString('o')
                        web       = @($json.web)
                        git       = @($json.git)
                        pages     = @($json.pages)
                    }
                    try { ($cache | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $cachePath -Encoding UTF8 } catch { }
                    return [pscustomobject]@{ Cidrs = $uniq; Source = 'api'; FetchedAt = (Get-Date) }
                }
            }
        }
    }
    catch { }
    finally {
        try { if (Test-Path -LiteralPath $tmpFile) { Remove-Item -LiteralPath $tmpFile -Force } } catch { }
    }

    # 回退 1：本地缓存
    try {
        if (Test-Path -LiteralPath $cachePath) {
            $cache = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $age   = (Get-Date) - [datetime]$cache.fetchedAt
            if ($age.TotalDays -le [double]$Config.metaApi.cacheDays) {
                $all = New-Object System.Collections.Generic.List[string]
                foreach ($prop in @('web', 'git', 'pages')) {
                    if ($cache.PSObject.Properties.Name -contains $prop) {
                        foreach ($value in @($cache.$prop)) {
                            if ($value -match '^\d+\.\d+\.\d+\.\d+/\d+$') { $all.Add($value) }
                        }
                    }
                }
                $uniq = @($all | Select-Object -Unique)
                if ($uniq.Count -gt 0) {
                    return [pscustomobject]@{ Cidrs = $uniq; Source = 'cache'; FetchedAt = [datetime]$cache.fetchedAt }
                }
            }
        }
    }
    catch { }

    # 回退 2：配置里的兜底段
    return [pscustomobject]@{ Cidrs = @($Config.metaApi.fallbackCidrs); Source = 'builtin'; FetchedAt = $null }
}

function ConvertTo-IPv4Ranges {
    param([string[]]$Cidrs)

    $ranges = New-Object System.Collections.Generic.List[object]

    foreach ($cidr in @($Cidrs)) {
        if (-not $cidr) { continue }
        $parts = $cidr.Split('/')
        if ($parts.Count -ne 2) { continue }

        $addr = $null
        if (-not [System.Net.IPAddress]::TryParse($parts[0], [ref]$addr)) { continue }
        if ($addr.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }

        $prefix = 0
        if (-not [int]::TryParse($parts[1], [ref]$prefix)) { continue }
        if ($prefix -lt 0 -or $prefix -gt 32) { continue }

        $bytes = $addr.GetAddressBytes()
        [array]::Reverse($bytes)
        $u = [BitConverter]::ToUInt32($bytes, 0)

        # 掩码必须先在 uint64 里算好再截断到 uint32，
        # 否则 [uint32](4294967295 -shl 4) 会溢出，/28 这类前缀会算错。
        $mask64 = ((([uint64]4294967295) -shl (32 - $prefix)) -band ([uint64]4294967295))
        $mask   = [uint32]$mask64
        $start  = [uint32]($u -band $mask)
        $size   = [uint64]4294967295 -shr $prefix

        $ranges.Add([pscustomobject]@{ Start = $start; End = [uint32]($start + $size) })
    }

    return $ranges
}

function Test-IPv4InRanges {
    param(
        [string]$Ip,
        $Ranges
    )

    if (-not $Ranges) { return $false }

    $addr = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip, [ref]$addr)) { return $false }
    if ($addr.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $false }

    $bytes = $addr.GetAddressBytes()
    [array]::Reverse($bytes)
    $u = [BitConverter]::ToUInt32($bytes, 0)

    foreach ($r in $Ranges) {
        if ($u -ge $r.Start -and $u -le $r.End) { return $true }
    }
    return $false
}

#endregion
#region ---------- 候选 IP 采集 ----------

function Get-DohAddresses {
    param(
        [string]$Domain,
        [string]$Endpoint,
        [int]$TimeoutSeconds = 8
    )

    $url = $Endpoint + '?name=' + $Domain + '&type=A'
    try {
        $raw = & curl.exe -s --connect-timeout 4 --max-time $TimeoutSeconds `
            -H 'accept: application/dns-json' $url 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $raw) { return @() }

        $json = ($raw -join '') | ConvertFrom-Json
        $ips  = New-Object System.Collections.Generic.List[string]
        foreach ($answer in @($json.Answer)) {
            if ($null -ne $answer -and $answer.type -eq 1 -and $answer.data -match '^\d+\.\d+\.\d+\.\d+$') {
                $ips.Add($answer.data)
            }
        }
        return $ips.ToArray()
    }
    catch { return @() }
}

function Get-SystemDnsAddresses {
    param([string]$Domain)

    try {
        return @([System.Net.Dns]::GetHostAddresses($Domain) |
            Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
            ForEach-Object { $_.IPAddressToString })
    }
    catch { return @() }
}

function Get-CandidateIps {
    param(
        [string]$Domain,
        $Config,
        [string]$ExistingIp,
        [hashtable]$LastGood
    )

    $list = New-Object System.Collections.Generic.List[string]

    if ($ExistingIp) { $list.Add($ExistingIp) }

    if ($LastGood -and $LastGood.ContainsKey($Domain)) {
        foreach ($ip in @($LastGood[$Domain])) { if ($ip) { $list.Add([string]$ip) } }
    }

    foreach ($endpoint in @($Config.dohEndpoints)) {
        foreach ($ip in @(Get-DohAddresses -Domain $Domain -Endpoint $endpoint)) { if ($ip) { $list.Add([string]$ip) } }
    }

    foreach ($ip in @(Get-SystemDnsAddresses -Domain $Domain)) { if ($ip) { $list.Add([string]$ip) } }

    return @($list | Select-Object -Unique)
}

# 种子 IP 池：仅当某个域名的常规候选全部失效时才使用
# config.extraCandidateIps 支持两种写法：数组（对所有域名生效）或按域名分组的对象
function Get-SeedIps {
    param(
        [string]$Domain,
        $Config
    )

    if (-not ($Config.PSObject.Properties.Name -contains 'extraCandidateIps')) { return @() }

    $node = $Config.extraCandidateIps
    if ($null -eq $node) { return @() }
    if ($node -is [string]) { return @($node) }
    if ($node -is [System.Array]) { return @($node) }
    if ($node.PSObject.Properties.Name -contains $Domain) { return @($node.$Domain) }

    return @()
}

#endregion

#region ---------- 探测（TLS 证书校验 + 计时） ----------

function Invoke-CurlProbe {
    param(
        [string]$Domain,
        [string]$Ip,
        $Probe
    )

    $marker = 'ghprobe'
    $fmt    = $marker + ' code=%{http_code} conn=%{time_connect} tls=%{time_appconnect} total=%{time_total}'

    $curlArgs = @(
        '-s', '-I',
        '--connect-timeout', [string]$Probe.connectTimeoutSeconds,
        '--max-time', [string]$Probe.maxTimeSeconds,
        '--resolve', ($Domain + ':443:' + $Ip),
        ('https://' + $Domain),
        '-w', $fmt
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $out = @()
    try { $out = @(& curl.exe @curlArgs 2>$null) } catch { $out = @() }
    $exitCode = $LASTEXITCODE
    $stopwatch.Stop()

    $line     = @($out | Where-Object { $_ -is [string] -and $_ -like ('*' + $marker + '*') }) | Select-Object -Last 1
    $httpCode = 0
    $connMs   = 0
    $tlsMs    = 0
    $totalMs  = 0
    if ($line) {
        if ($line -match 'code=(\d{3})')    { $httpCode = [int]$Matches[1] }
        if ($line -match 'conn=([\d\.]+)')  { $connMs   = [int]([double]$Matches[1] * 1000) }
        if ($line -match 'tls=([\d\.]+)')   { $tlsMs    = [int]([double]$Matches[1] * 1000) }
        if ($line -match 'total=([\d\.]+)') { $totalMs  = [int]([double]$Matches[1] * 1000) }
    }

    # 判定标准：curl 退出码 0，代表“TCP + TLS + 证书链/主机名校验 + HTTP 往返”全部成功。
    # 不能要求 HTTP 200：对裸域名做 HEAD 时 404/403 属于正常（如 objects.githubusercontent.com）。
    $ok     = ($exitCode -eq 0) -and ($httpCode -ge 100) -and ($httpCode -lt 600)
    $reason = 'ok'
    if ($exitCode -eq 28) { $reason = 'timeout' }
    elseif ($exitCode -eq 60 -or $exitCode -eq 35 -or $exitCode -eq 51 -or $exitCode -eq 58) { $reason = 'cert-fail' }
    elseif ($exitCode -ne 0) { $reason = 'curl-exit-' + $exitCode }
    elseif (-not $ok) { $reason = 'no-http-response' }
    elseif ($httpCode -ge 400) { $reason = 'ok-http-' + $httpCode }

    return [pscustomobject]@{
        Ok        = $ok
        Reason    = $reason
        ExitCode  = $exitCode
        HttpCode  = $httpCode
        ConnectMs = $connMs
        TlsMs     = $tlsMs
        TotalMs   = $totalMs
        ElapsedMs = [int]$stopwatch.ElapsedMilliseconds
    }
}

function Invoke-SslProbe {
    param(
        [string]$Domain,
        [string]$Ip,
        $Probe
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $tcp = New-Object System.Net.Sockets.TcpClient
    $timeoutMs = [int]($Probe.maxTimeSeconds * 1000)
    try {
        $async = $tcp.BeginConnect($Ip, 443, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne([int]($Probe.connectTimeoutSeconds * 1000))) {
            $stopwatch.Stop()
            return [pscustomobject]@{
                Ok = $false; Reason = 'timeout'; ExitCode = -1; HttpCode = 0
                ConnectMs = 0; TlsMs = 0; TotalMs = [int]$stopwatch.ElapsedMilliseconds
                ElapsedMs = [int]$stopwatch.ElapsedMilliseconds
            }
        }
        $tcp.EndConnect($async)
        $tcp.ReceiveTimeout = $timeoutMs
        $tcp.SendTimeout    = $timeoutMs
        $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false)
        $ssl.ReadTimeout  = $timeoutMs
        $ssl.WriteTimeout = $timeoutMs
        $ssl.AuthenticateAsClient($Domain)   # 默认校验：证书链 + 主机名
        $stopwatch.Stop()
        try { $ssl.Dispose() } catch { }
        try { $tcp.Close() } catch { }
        return [pscustomobject]@{
            Ok = $true; Reason = 'ok'; ExitCode = 0; HttpCode = 200
            ConnectMs = 0; TlsMs = [int]$stopwatch.ElapsedMilliseconds
            TotalMs = [int]$stopwatch.ElapsedMilliseconds
            ElapsedMs = [int]$stopwatch.ElapsedMilliseconds
        }
    }
    catch {
        $stopwatch.Stop()
        try { $tcp.Close() } catch { }
        return [pscustomobject]@{
            Ok = $false; Reason = 'tls-fail'; ExitCode = -1; HttpCode = 0
            ConnectMs = 0; TlsMs = 0; TotalMs = [int]$stopwatch.ElapsedMilliseconds
            ElapsedMs = [int]$stopwatch.ElapsedMilliseconds
        }
    }
}

function Measure-Endpoint {
    param(
        [string]$Domain,
        [string]$Ip,
        $Probe
    )

    $rounds = [int]$Probe.rounds
    if ($rounds -lt 1) { $rounds = 1 }

    $best = $null
    for ($i = 1; $i -le $rounds; $i++) {
        if ($script:HasCurl) {
            $r = Invoke-CurlProbe -Domain $Domain -Ip $Ip -Probe $Probe
        }
        else {
            $r = Invoke-SslProbe -Domain $Domain -Ip $Ip -Probe $Probe
        }

        if ($null -eq $best) { $best = $r }
        elseif ($r.Ok -and -not $best.Ok) { $best = $r }
        elseif ($r.Ok -and $best.Ok -and $r.TotalMs -lt $best.TotalMs) { $best = $r }

        # 失败就不再重试，避免每个坏 IP 都等满 maxTime
        if (-not $r.Ok) { break }
    }
    return $best
}

# 自检用：不指定 --resolve，走系统解析（hosts 生效后应该能通）
function Invoke-SiteProbe {
    param(
        [string]$Domain,
        $Probe
    )

    $marker = 'ghsite'
    $fmt    = $marker + ' code=%{http_code} total=%{time_total}'
    $curlArgs = @(
        '-s', '-I',
        '--connect-timeout', [string]$Probe.connectTimeoutSeconds,
        '--max-time', [string]$Probe.maxTimeSeconds,
        ('https://' + $Domain),
        '-w', $fmt
    )

    $out = @()
    try { $out = @(& curl.exe @curlArgs 2>$null) } catch { $out = @() }
    $exitCode = $LASTEXITCODE

    $line = @($out | Where-Object { $_ -is [string] -and $_ -like ('*' + $marker + '*') }) | Select-Object -Last 1
    $httpCode = 0
    $totalMs  = 0
    if ($line) {
        if ($line -match 'code=(\d{3})')    { $httpCode = [int]$Matches[1] }
        if ($line -match 'total=([\d\.]+)') { $totalMs  = [int]([double]$Matches[1] * 1000) }
    }

    return [pscustomobject]@{
        Ok       = (($exitCode -eq 0) -and ($httpCode -ge 100) -and ($httpCode -lt 600))
        ExitCode = $exitCode
        HttpCode = $httpCode
        TotalMs  = $totalMs
    }
}

#endregion

#region ---------- hosts 文件读写 ----------

function Get-HostsFile {
    param([string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)

    $lines = [System.IO.File]::ReadAllLines($Path, (New-Object System.Text.UTF8Encoding($false)))

    return [pscustomobject]@{
        Lines    = $lines
        Encoding = (New-Object System.Text.UTF8Encoding($hasBom))
        HasBom   = $hasBom
        Bytes    = $bytes.Length
    }
}

function Get-ManagedBlock {
    param(
        [string[]]$Lines,
        [string]$Begin,
        [string]$End
    )

    $inside  = $false
    $found   = $false
    $entries = @{}

    foreach ($line in $Lines) {
        $t = $line.Trim()
        if ($t -eq $Begin) { $inside = $true; $found = $true; continue }
        if ($inside -and $t -eq $End) { $inside = $false; continue }
        if (-not $inside) { continue }
        if ($t -eq '' -or $t.StartsWith('#')) { continue }

        $parts = $t -split '\s+'
        if ($parts.Count -ge 2 -and $parts[0] -match '^\d+\.\d+\.\d+\.\d+$') {
            foreach ($hostName in $parts[1..($parts.Count - 1)]) {
                if (-not $entries.ContainsKey($hostName)) { $entries[$hostName] = $parts[0] }
            }
        }
    }

    return [pscustomobject]@{ Found = $found; Entries = $entries }
}

function Remove-ManagedBlock {
    param(
        [string[]]$Lines,
        [string]$Begin,
        [string]$End
    )

    $out    = New-Object System.Collections.Generic.List[string]
    $inside = $false

    foreach ($line in $Lines) {
        $t = $line.Trim()
        if ($t -eq $Begin) { $inside = $true; continue }
        if ($inside -and $t -eq $End) { $inside = $false; continue }
        if (-not $inside) { $out.Add($line) }
    }

    while ($out.Count -gt 0 -and $out[$out.Count - 1].Trim() -eq '') { $out.RemoveAt($out.Count - 1) }

    return $out
}

function New-ManagedBlockLines {
    param(
        $Ordered,
        $Config
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($Config.hosts.blockBegin)
    $lines.Add('# auto-generated by Update-GitHubHosts.ps1 at ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + ' -- do not edit inside this block')
    foreach ($item in $Ordered) {
        $lines.Add(('{0,-16} {1}' -f $item.Ip, $item.Domain))
    }
    $lines.Add($Config.hosts.blockEnd)
    return $lines
}

#endregion
#region ---------- 主流程 ----------

if (-not $ConfigPath) { $ConfigPath = Join-Path $script:Root 'config.json' }
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Host ('找不到配置文件: ' + $ConfigPath) -ForegroundColor Red
    exit 2
}
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

# -Quick（快速修复）：现用 IP 只要还活着就直接跳过；探测超时缩短、只探 1 轮
if ($Quick) {
    $cfg.probe.rounds                = 1
    $cfg.probe.connectTimeoutSeconds = 2
    $cfg.probe.maxTimeSeconds        = 4
}

$logDir = Join-Path $script:Root $cfg.log.dir
if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$script:LogFile = Join-Path $logDir ('update-' + (Get-Date).ToString('yyyyMMdd') + '.log')

try {
    Get-ChildItem -LiteralPath $logDir -Filter 'update-*.log' |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1 * [int]$cfg.log.keepDays) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
catch { }

$mode = 'DryRun'
if ($Status) { $mode = 'Status' }
elseif ($Apply) { $mode = 'Apply' }

Write-Log ('mode=' + $mode + ' root=' + $script:Root + ' curl=' + $script:HasCurl)

# Apply 需要管理员：未提权时自提权后退出
if ($mode -eq 'Apply' -and -not (Test-Admin)) {
    $fwd = @('-Apply')
    if ($Force) { $fwd += '-Force' }
    if ($Quick) { $fwd += '-Quick' }
    if ($Quiet) { $fwd += '-Quiet' }
    if ($PSBoundParameters.ContainsKey('ConfigPath')) { $fwd += @('-ConfigPath', $ConfigPath) }

    Write-Host '写 hosts 需要管理员权限，正在请求 UAC 提权（会弹出确认框）...' -ForegroundColor Yellow
    try {
        $childExit = Invoke-SelfElevate -ScriptPath $PSCommandPath -ForwardArgs $fwd
    }
    catch {
        Write-Host ('提权失败或被取消: ' + $_.Exception.Message) -ForegroundColor Red
        exit 3
    }

    Write-Host ('提权子进程结束，退出码: ' + $childExit) -ForegroundColor Yellow
    try {
        if (Test-Path -LiteralPath $script:LogFile) {
            Write-Host '--- 提权进程日志 ---' -ForegroundColor Cyan
            Get-Content -LiteralPath $script:LogFile -Tail 40 -Encoding UTF8 | ForEach-Object { Write-Host $_ }
        }
    }
    catch { }
    exit $childExit
}

$hostsPath = [Environment]::ExpandEnvironmentVariables($cfg.hosts.path)
if (-not (Test-Path -LiteralPath $hostsPath)) {
    Write-Log ('hosts 文件不存在: ' + $hostsPath) 'ERROR'
    exit 2
}

# 1) 官方 IP 段（用于标注与排序）
$cidrInfo = Get-GitHubCidrs -Config $cfg -CacheOnly:$Quick
$ranges   = ConvertTo-IPv4Ranges -Cidrs $cidrInfo.Cidrs
Write-Log ('meta cidr source=' + $cidrInfo.Source + ' cidrCount=' + @($cidrInfo.Cidrs).Count + ' rangeCount=' + @($ranges).Count)

# 2) 现有 hosts 托管区块
$hosts = Get-HostsFile -Path $hostsPath
$block = Get-ManagedBlock -Lines $hosts.Lines -Begin $cfg.hosts.blockBegin -End $cfg.hosts.blockEnd
Write-Log ('existing block found=' + $block.Found + ' entries=' + $block.Entries.Count + ' hostsBom=' + $hosts.HasBom)

# 3) last-good 候选池
$lastGoodPath = Join-Path $script:Root $cfg.lastGoodFile
$lastGood = @{}
if (Test-Path -LiteralPath $lastGoodPath) {
    try {
        $lg = Get-Content -LiteralPath $lastGoodPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $lg.PSObject.Properties) { $lastGood[$p.Name] = @($p.Value) }
    }
    catch { Write-Log 'last-good.json 解析失败，忽略' 'WARN' }
}

# 4) 逐域名采集候选 + 探测 + 选优
$results = New-Object System.Collections.Generic.List[object]

foreach ($domain in @($cfg.domains)) {
    $existingIp = $null
    if ($block.Entries.ContainsKey($domain)) { $existingIp = $block.Entries[$domain] }

    # -Quick：hosts 里本来就没有条目的域名（例如始终解析不到的 gist.github.com）不折腾
    if ($Quick -and -not $existingIp) {
        Write-Log ($domain + ' hosts 中无条目，Quick 模式跳过') 'INFO'
        $results.Add([pscustomobject]@{ Domain = $domain; Pick = $null; Reason = 'quick-no-entry' })
        continue
    }

    # -Quick：先看现用 IP 是否还活着，活着就直接保留（不查 DoH、不探其他候选）
    if ($Quick -and $existingIp) {
        $quickProbe = Measure-Endpoint -Domain $domain -Ip $existingIp -Probe $cfg.probe
        if ($quickProbe.Ok) {
            Write-Log ($domain + ' 现用 ' + $existingIp + ' 仍可用 (' + $quickProbe.TotalMs + 'ms) -> 跳过') 'OK'
            $results.Add([pscustomobject]@{ Domain = $domain; Pick = $existingIp; Reason = 'quick-ok' })
            continue
        }
        Write-Log ($domain + ' 现用 ' + $existingIp + ' 已失效 (' + $quickProbe.Reason + ') -> 重新寻找') 'WARN'
    }

    $candidates = @(Get-CandidateIps -Domain $domain -Config $cfg -ExistingIp $existingIp -LastGood $lastGood)

    if ($candidates.Count -eq 0) {
        Write-Log ($domain + ' 没有任何候选 IP -> 跳过') 'WARN'
        $results.Add([pscustomobject]@{ Domain = $domain; Pick = $null; Reason = 'no-candidates' })
        continue
    }

    $okList = New-Object System.Collections.Generic.List[object]
    $detail = New-Object System.Collections.Generic.List[string]

    foreach ($ip in $candidates) {
        $m      = Measure-Endpoint -Domain $domain -Ip $ip -Probe $cfg.probe
        $inMeta = Test-IPv4InRanges -Ip $ip -Ranges $ranges

        if ($m.Ok) {
            $tag = 'meta'
            if (-not $inMeta) { $tag = 'nonmeta' }
            $detail.Add(('{0} ok/{1}ms/{2}' -f $ip, $m.TotalMs, $tag))
            $okList.Add([pscustomobject]@{
                    Ip         = $ip
                    TotalMs    = $m.TotalMs
                    InMeta     = $inMeta
                    IsExisting = ($ip -eq $existingIp)
                })
        }
        else {
            $detail.Add(('{0} {1}/{2}ms/{3}' -f $ip, $m.Reason, $m.TotalMs, $(if ($inMeta) { 'meta' } else { 'nonmeta' })))
        }
    }

    # 主候选（DoH/系统DNS/last-good/现有条目）全灭时，回退到 config 里的“种子 IP 池”：
    # 实测会出现 DoH 只返回 1~2 个 IP 且全部被墙的情况，而其他已知 GitHub 前端 IP 仍然可用。
    if ($okList.Count -eq 0) {
        $seeds = @()
        foreach ($seed in @(Get-SeedIps -Domain $domain -Config $cfg)) {
            if ($seed -and ($candidates -notcontains $seed)) { $seeds += $seed }
        }
        if ($seeds.Count -gt 0) {
            if ($Quick) { $seeds = @($seeds | Select-Object -First 8) }
            Write-Log ($domain + ' 主候选全部不可用，改用种子 IP 池（共 ' + $seeds.Count + ' 个）') 'WARN'
            foreach ($ip in $seeds) {
                $m      = Measure-Endpoint -Domain $domain -Ip $ip -Probe $cfg.probe
                $inMeta = Test-IPv4InRanges -Ip $ip -Ranges $ranges
                if ($m.Ok) {
                    $detail.Add(('{0} ok/{1}ms/seed' -f $ip, $m.TotalMs))
                    $okList.Add([pscustomobject]@{
                            Ip         = $ip
                            TotalMs    = $m.TotalMs
                            InMeta     = $inMeta
                            IsExisting = ($ip -eq $existingIp)
                        })
                    break
                }
                $detail.Add(('{0} {1}/{2}ms/seed' -f $ip, $m.Reason, $m.TotalMs))
            }
        }
    }

    Write-Log ($domain + ' 候选: ' + ($detail -join ' | ')) 'INFO'

    if ($okList.Count -eq 0) {
        Write-Log ($domain + ' 无通过证书校验的候选 -> 跳过（保留原条目）') 'WARN'
        $results.Add([pscustomobject]@{ Domain = $domain; Pick = $null; Reason = 'no-valid-ip' })
        continue
    }

    $sorted = @($okList | Sort-Object TotalMs)
    if ($cfg.selection.preferMetaRange) {
        $metaOnly    = @($sorted | Where-Object { $_.InMeta })
        $maxSlowdown = [double]$cfg.selection.preferMetaRangeMaxSlowdownFactor
        if ($maxSlowdown -le 0) { $maxSlowdown = 1.0 }
        # 官方网段优先，但慢得太多就不优先（例如实测 api.github.com 曾有 1610ms vs 397ms）
        if ($metaOnly.Count -gt 0 -and $metaOnly[0].TotalMs -le ($sorted[0].TotalMs * $maxSlowdown)) {
            $sorted = $metaOnly
        }
    }
    $best = $sorted[0]
    $pick = $best
    $reason = 'selected'

    $current = @($okList | Where-Object { $_.IsExisting })
    if ($current.Count -gt 0) {
        $keepFactor = 1 - ([double]$cfg.selection.switchThresholdPercent / 100.0)
        $fastEnough = $false
        if ($cfg.selection.PSObject.Properties.Name -contains 'switchOnlyAboveMs') {
            $fastEnough = ([double]$current[0].TotalMs -le [double]$cfg.selection.switchOnlyAboveMs)
        }
        # 现用 IP 只要“够快”（默认 <=800ms）就不折腾；否则要么它明显变慢、要么更快者领先超过阈值才换
        if ($fastEnough -or $best.TotalMs -ge ($current[0].TotalMs * $keepFactor)) {
            $pick   = $current[0]
            $reason = 'keep-existing'
        }
    }

    Write-Log ($domain + ' 选定 ' + $pick.Ip + ' (' + $pick.TotalMs + 'ms, ' + $reason + ')') 'OK'
    $results.Add([pscustomobject]@{ Domain = $domain; Pick = $pick.Ip; Reason = $reason })
}

# 5) 汇总映射：选中的 + 本次没选到但原 hosts 里有的一律保留
$mapping = @{}
foreach ($r in $results) {
    if ($r.Pick) { $mapping[$r.Domain] = $r.Pick }
}
foreach ($r in $results) {
    if (-not $r.Pick -and $block.Entries.ContainsKey($r.Domain)) {
        $mapping[$r.Domain] = $block.Entries[$r.Domain]
        Write-Log ($r.Domain + ' 本次未选到有效 IP，保留原条目 ' + $block.Entries[$r.Domain]) 'WARN'
    }
}

$ordered = New-Object System.Collections.Generic.List[object]
foreach ($domain in @($cfg.domains)) {
    if ($mapping.ContainsKey($domain)) {
        $ordered.Add([pscustomobject]@{ Domain = $domain; Ip = $mapping[$domain] })
    }
}

if ($mode -eq 'Status') {
    Write-Host ''
    Write-Host '=== 当前 hosts 托管区块 ===' -ForegroundColor Cyan
    if ($block.Found) {
        foreach ($k in @($block.Entries.Keys | Sort-Object)) {
            Write-Host ('  {0,-16} {1}' -f $block.Entries[$k], $k)
        }
    }
    else {
        Write-Host '  （未发现托管区块：hosts 还没有被本工具修改过）'
    }
    Write-Host ''
    Write-Host '=== 实时探测结论 ===' -ForegroundColor Cyan
    foreach ($r in $results) {
        if ($r.Pick) { Write-Host ('  OK    {0,-34} -> {1} ({2})' -f $r.Domain, $r.Pick, $r.Reason) }
        else { Write-Host ('  SKIP  {0,-34} -> {1}' -f $r.Domain, $r.Reason) -ForegroundColor Yellow }
    }
    Write-Host ''
    Write-Host '=== 建议写入的区块 ===' -ForegroundColor Cyan
    Write-Host ('  ' + $cfg.hosts.blockBegin)
    foreach ($o in $ordered) { Write-Host ('  {0,-16} {1}' -f $o.Ip, $o.Domain) }
    Write-Host ('  ' + $cfg.hosts.blockEnd)
    exit 0
}

Write-Host ''
Write-Host '=== 将要写入 hosts 的托管区块 ===' -ForegroundColor Cyan
Write-Host ('    ' + $cfg.hosts.blockBegin)
foreach ($o in $ordered) { Write-Host ('    {0,-16} {1}' -f $o.Ip, $o.Domain) }
Write-Host ('    ' + $cfg.hosts.blockEnd)

# 6) 与现有区块比较，判断是否需要改写
$changed = $true
if ($block.Found -and $block.Entries.Count -eq $mapping.Count) {
    $same = $true
    foreach ($k in $mapping.Keys) {
        if (-not $block.Entries.ContainsKey($k) -or $block.Entries[$k] -ne $mapping[$k]) { $same = $false; break }
    }
    $changed = -not $same
}

if (-not $changed -and -not $Force) {
    Write-Host ''
    Write-Host '主机条目无变化：不重写 hosts（需要强制重写请加 -Force）' -ForegroundColor Green
    Write-Log 'no change, hosts not rewritten' 'OK'
    exit 0
}

if ($mode -ne 'Apply') {
    Write-Host ''
    Write-Host '[DryRun] 以上内容尚未写入。执行 .\Update-GitHubHosts.ps1 -Apply 生效。' -ForegroundColor Yellow
    Write-Log '[DryRun] plan printed, hosts untouched' 'OK'
    exit 0
}

# ---------- 7) Apply：备份 -> 写入 -> 刷新缓存 -> 自检 ----------
try {
    $backupDir = Join-Path $script:Root 'backups'
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }

    $backupPath = Join-Path $backupDir ('hosts.bak-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    Copy-Item -LiteralPath $hostsPath -Destination $backupPath -Force
    Write-Log ('备份 hosts -> ' + $backupPath) 'OK'

    $keepCount = [int]$cfg.hosts.keepBackups
    Get-ChildItem -LiteralPath $backupDir -Filter 'hosts.bak-*' |
        Sort-Object LastWriteTime -Descending |
        Select-Object -Skip $keepCount |
        Remove-Item -Force -ErrorAction SilentlyContinue

    $baseLines = Remove-ManagedBlock -Lines $hosts.Lines -Begin $cfg.hosts.blockBegin -End $cfg.hosts.blockEnd
    $blockLines = New-ManagedBlockLines -Ordered $ordered -Config $cfg

    $allLines = New-Object System.Collections.Generic.List[string]
    foreach ($l in $baseLines) { $allLines.Add($l) }
    if ($allLines.Count -gt 0) { $allLines.Add('') }
    foreach ($l in $blockLines) { $allLines.Add($l) }
    $allLines.Add('')

    [System.IO.File]::WriteAllLines($hostsPath, $allLines.ToArray(), $hosts.Encoding)
    Write-Log ('hosts 已写入，总行数=' + $allLines.Count + ' bom=' + $hosts.HasBom) 'OK'

    & ipconfig /flushdns | Out-Null
    Write-Log 'ipconfig /flushdns 完成' 'OK'

    $failed = 0
    foreach ($o in $ordered) {
        $resolved = @()
        try {
            $resolved = @([System.Net.Dns]::GetHostAddresses($o.Domain) |
                Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
                ForEach-Object { $_.IPAddressToString })
        }
        catch { }

        $resolvedHit = ($resolved -contains $o.Ip)
        $siteOk = $true
        if ($script:HasCurl) {
            $siteOk = $false
            # 网络抖动很常见（同一 IP 几秒内可通可不通），所以多试几次再下结论；-Quick 时只试 1 次
            $attempts = 3
            if ($Quick) { $attempts = 1 }
            for ($attempt = 1; $attempt -le $attempts; $attempt++) {
                $site = Invoke-SiteProbe -Domain $o.Domain -Probe $cfg.probe
                if ($site.Ok) { $siteOk = $true; break }
                if ($attempt -lt $attempts) { Start-Sleep -Milliseconds 800 }
            }
        }

        if ($resolvedHit -and $siteOk) {
            Write-Log ('自检 OK   ' + $o.Domain + ' -> ' + $o.Ip + ' 解析=' + ($resolved -join ',') + ' https=ok') 'OK'
        }
        elseif ($resolvedHit) {
            # hosts 写入是正确的，只是此刻 HTTPS 探测抖动 -> 记 WARN，不判失败
            Write-Log ('自检 WARN ' + $o.Domain + ' -> ' + $o.Ip + ' 解析已生效，但 HTTPS 探测 ' + $attempts + ' 次均未通过（网络波动，非 hosts 问题）') 'WARN'
        }
        else {
            $failed++
            Write-Log ('自检 FAIL ' + $o.Domain + ' -> ' + $o.Ip + ' 解析=' + ($resolved -join ',') + ' resolvedHit=False httpsOk=' + $siteOk) 'ERROR'
        }
    }

    # 保存 last-good 候选池（含本次未涉及的历史记录）
    $lastGoodOut = @{}
    foreach ($o in $ordered) { $lastGoodOut[$o.Domain] = @($o.Ip) }
    foreach ($k in $lastGood.Keys) {
        if (-not $lastGoodOut.ContainsKey($k)) { $lastGoodOut[$k] = @($lastGood[$k]) }
    }
    try {
        ($lastGoodOut | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $lastGoodPath -Encoding UTF8
        Write-Log ('last-good 已更新 -> ' + $lastGoodPath) 'OK'
    }
    catch { Write-Log ('last-good 写入失败: ' + $_.Exception.Message) 'WARN' }

    if ($failed -gt 0) {
        Write-Log ('自检失败条目数=' + $failed + '（可用 Reset-GitHubHosts.ps1 回滚）') 'ERROR'
        exit 1
    }

    Write-Log '全部自检通过' 'OK'
    exit 0
}
catch {
    Write-Log ('Apply 失败: ' + $_.Exception.Message) 'ERROR'
    exit 1
}

#endregion
