<#
.SYNOPSIS
    紧急修复入口：GitHub 打不开了就运行这个（= Update-GitHubHosts.ps1 -Quick -Apply）。

.DESCRIPTION
    与 Update-GitHubHosts.ps1 的区别只是“快”：
      * 先探测 hosts 里现用的 IP，仍然可用就跳过（不查 DoH、不探其它候选）
      * 已失效的域名才重新寻找：探测超时 2s/4s、只探 1 轮、种子池最多试 8 个
      * 自检只试 1 次
    通常几秒钟完成，足够覆盖“网页突然打不开”的场景。

    写 hosts 需要管理员权限，会自动请求 UAC 提权（点“是”即可）。

.PARAMETER DryRun
    只看结论，不写 hosts。

.PARAMETER Quiet
    只写日志，不刷屏。

.PARAMETER ConfigPath
    配置文件路径，默认 <脚本目录>\config.json

.EXAMPLE
    .\Fix-GitHubNow.ps1
    .\Fix-GitHubNow.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Quiet,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'

$updater = Join-Path $PSScriptRoot 'Update-GitHubHosts.ps1'
if (-not (Test-Path -LiteralPath $updater)) {
    Write-Host ('找不到 ' + $updater) -ForegroundColor Red
    exit 2
}

$callArgs = @{ Quick = $true }
if ($Quiet) { $callArgs['Quiet'] = $true }
if ($ConfigPath) { $callArgs['ConfigPath'] = $ConfigPath }
if ($DryRun) { $callArgs['DryRun'] = $true } else { $callArgs['Apply'] = $true }

if (-not $Quiet) {
    Write-Host '=== GitHub hosts 快速修复（Quick 模式）===' -ForegroundColor Cyan
}

& $updater @callArgs
exit $LASTEXITCODE
