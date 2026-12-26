<#
.SYNOPSIS
    回滚：从 hosts 中移除本工具写入的托管区块。

.DESCRIPTION
    只删除位于“# >>> github-hosts-managed BEGIN >>>”与
    “# <<< github-hosts-managed END <<<”之间的内容，其它行（含 Docker Desktop 等
    工具写入的条目）原样保留。写入前会先备份 hosts。

.PARAMETER Uninstall
    同时删除计划任务（默认名称 GitHubHostsUpdater）。

.PARAMETER Quiet
    只写日志，不在控制台刷屏。

.PARAMETER ConfigPath
    配置文件路径，默认 <脚本目录>\config.json

.EXAMPLE
    .\Reset-GitHubHosts.ps1
    .\Reset-GitHubHosts.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [switch]$Uninstall,
    [switch]$Quiet,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'

$script:Root    = $PSScriptRoot
$script:LogFile = $null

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

if (-not $ConfigPath) { $ConfigPath = Join-Path $script:Root 'config.json' }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

$logDir = Join-Path $script:Root $cfg.log.dir
if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$script:LogFile = Join-Path $logDir ('reset-' + (Get-Date).ToString('yyyyMMdd') + '.log')

$hostsPath = [Environment]::ExpandEnvironmentVariables($cfg.hosts.path)

if (-not (Test-Admin)) {
    $fwd = @()
    if ($Uninstall) { $fwd += '-Uninstall' }
    if ($Quiet) { $fwd += '-Quiet' }
    if ($PSBoundParameters.ContainsKey('ConfigPath')) { $fwd += @('-ConfigPath', $ConfigPath) }

    Write-Host '回滚 hosts 需要管理员权限，正在请求 UAC 提权...' -ForegroundColor Yellow
    try {
        $childExit = Invoke-SelfElevate -ScriptPath $PSCommandPath -ForwardArgs $fwd
    }
    catch {
        Write-Host ('提权失败或被取消: ' + $_.Exception.Message) -ForegroundColor Red
        exit 3
    }
    exit $childExit
}

if (-not (Test-Path -LiteralPath $hostsPath)) {
    Write-Log ('hosts 文件不存在: ' + $hostsPath) 'ERROR'
    exit 2
}

$bytes  = [System.IO.File]::ReadAllBytes($hostsPath)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$lines  = [System.IO.File]::ReadAllLines($hostsPath, (New-Object System.Text.UTF8Encoding($false)))

$out     = New-Object System.Collections.Generic.List[string]
$inside  = $false
$removed = 0

foreach ($line in $lines) {
    $t = $line.Trim()
    if ($t -eq $cfg.hosts.blockBegin) { $inside = $true; $removed++; continue }
    if ($inside -and $t -eq $cfg.hosts.blockEnd) { $inside = $false; continue }
    if ($inside) { continue }
    $out.Add($line)
}

if ($removed -eq 0) {
    Write-Log 'hosts 中没有托管区块，无需回滚' 'OK'
}
else {
    $backupDir = Join-Path $script:Root 'backups'
    if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
    $backupPath = Join-Path $backupDir ('hosts.before-reset-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    Copy-Item -LiteralPath $hostsPath -Destination $backupPath -Force
    Write-Log ('备份当前 hosts -> ' + $backupPath) 'OK'

    while ($out.Count -gt 0 -and $out[$out.Count - 1].Trim() -eq '') { $out.RemoveAt($out.Count - 1) }

    # 注意：不要再补空行。WriteAllLines 会给每一行都补 CRLF，
    # 原始 hosts 末尾是 "# End of section\r\n"，补空行会导致回滚后多出 2 字节。
    [System.IO.File]::WriteAllLines($hostsPath, $out.ToArray(), (New-Object System.Text.UTF8Encoding($hasBom)))
    Write-Log ('已移除托管区块，剩余行数=' + $out.Count) 'OK'

    & ipconfig /flushdns | Out-Null
    Write-Log 'ipconfig /flushdns 完成' 'OK'

    $resolved = @()
    try {
        $resolved = @([System.Net.Dns]::GetHostAddresses('github.com') |
            Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
            ForEach-Object { $_.IPAddressToString })
    }
    catch { }
    Write-Log ('回滚后 github.com 解析 -> ' + ($resolved -join ',')) 'INFO'
}

if ($Uninstall) {
    $taskName = 'GitHubHostsUpdater'
    try {
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Log ('已删除计划任务 ' + $taskName) 'OK'
    }
    catch {
        Write-Log ('未找到计划任务 ' + $taskName + '，跳过') 'INFO'
    }
}

Write-Log 'reset 完成' 'OK'
exit 0
