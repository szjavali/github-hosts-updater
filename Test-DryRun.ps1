<#
.SYNOPSIS
    DryRun 冒烟测试：验证 Update-GitHubHosts.ps1 -DryRun 的行为且“零副作用”。

.DESCRIPTION
    断言：
      1) -DryRun 退出码为 0
      2) 输出里包含托管区块的 BEGIN/END 标记
      3) 输出里至少列出了 N 条 github 域名映射
      4) 运行前后 hosts 文件哈希完全一致（证明 DryRun 确实没写盘）

    退出码 0 = 全部通过，1 = 有断言失败。

.EXAMPLE
    .\Test-DryRun.ps1
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [int]$MinDomainLines = 3
)

$ErrorActionPreference = 'Stop'

$root    = $PSScriptRoot
$updater = Join-Path $root 'Update-GitHubHosts.ps1'

if (-not $ConfigPath) { $ConfigPath = Join-Path $root 'config.json' }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$hostsPath = [Environment]::ExpandEnvironmentVariables($cfg.hosts.path)

$results = New-Object System.Collections.Generic.List[object]

function Add-Assert {
    param(
        [string]$Name,
        [bool]$Passed,
        [string]$Detail = ''
    )
    $results.Add([pscustomobject]@{ Name = $Name; Passed = $Passed; Detail = $Detail })
    if ($Passed) { Write-Host ('  [PASS] ' + $Name + ' ' + $Detail) -ForegroundColor Green }
    else { Write-Host ('  [FAIL] ' + $Name + ' ' + $Detail) -ForegroundColor Red }
}

if (-not (Test-Path -LiteralPath $hostsPath)) {
    Write-Host ('找不到 hosts 文件: ' + $hostsPath) -ForegroundColor Red
    exit 1
}

$hashBefore = (Get-FileHash -LiteralPath $hostsPath -Algorithm SHA256).Hash
$mtimeBefore = (Get-Item -LiteralPath $hostsPath).LastWriteTimeUtc

Write-Host '运行 Update-GitHubHosts.ps1 -DryRun ...' -ForegroundColor Cyan
$rawOutput = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $updater -DryRun 2>&1 | Out-String
$exitCode  = $LASTEXITCODE

$hashAfter  = (Get-FileHash -LiteralPath $hostsPath -Algorithm SHA256).Hash
$mtimeAfter = (Get-Item -LiteralPath $hostsPath).LastWriteTimeUtc

Write-Host ''
Write-Host '=== 断言 ===' -ForegroundColor Cyan

Add-Assert -Name 'DryRun 退出码为 0' -Passed ($exitCode -eq 0) -Detail ('exitCode=' + $exitCode)
Add-Assert -Name '输出包含托管区块 BEGIN 标记' -Passed ($rawOutput -like ('*' + $cfg.hosts.blockBegin + '*')) -Detail ''
Add-Assert -Name '输出包含托管区块 END 标记' -Passed ($rawOutput -like ('*' + $cfg.hosts.blockEnd + '*')) -Detail ''

$domainLines = @($rawOutput -split "`r?`n" | Where-Object { $_ -match '^\s+\d{1,3}(\.\d{1,3}){3}\s+\S*github' })
Add-Assert -Name ('映射行数 >= ' + $MinDomainLines) -Passed ($domainLines.Count -ge $MinDomainLines) -Detail ('实际=' + $domainLines.Count)

Add-Assert -Name 'hosts 文件未改动（SHA256 一致）' -Passed ($hashBefore -eq $hashAfter) -Detail ('sha256=' + $hashBefore.Substring(0, 12) + '...')
Add-Assert -Name 'hosts 修改时间未变' -Passed ($mtimeBefore -eq $mtimeAfter) -Detail ('' + $mtimeAfter.ToString('HH:mm:ss'))

Write-Host ''
$failed = @($results | Where-Object { -not $_.Passed })

if ($failed.Count -gt 0) {
    Write-Host ('测试失败：' + $failed.Count + '/' + $results.Count + ' 条断言未通过') -ForegroundColor Red
    Write-Host '--- DryRun 原始输出 ---' -ForegroundColor Yellow
    Write-Host $rawOutput
    exit 1
}

Write-Host ('测试通过：' + $results.Count + '/' + $results.Count + ' 条断言全部通过') -ForegroundColor Green
exit 0
