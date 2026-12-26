<#
.SYNOPSIS
    注册 / 卸载“定时刷新 GitHub hosts”的 Windows 计划任务。

.DESCRIPTION
    默认（不带参数）为 DryRun：只打印将要注册的任务定义，不做任何修改。
    加 -Apply 才真正注册（需要管理员，会自动请求 UAC 提权）。
    任务以 SYSTEM 运行、开机触发 + 每 N 分钟重复，因此不会弹 UAC 窗口。

.PARAMETER Apply
    真正注册计划任务。

.PARAMETER Uninstall
    删除计划任务。

.PARAMETER RepeatMinutes
    重复间隔（分钟），默认 30。

.PARAMETER TaskName
    任务名，默认 GitHubHostsUpdater。

.EXAMPLE
    .\Install-GitHubHostsTask.ps1
    .\Install-GitHubHostsTask.ps1 -Apply
    .\Install-GitHubHostsTask.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Uninstall,
    [int]$RepeatMinutes = 30,
    [string]$TaskName = 'GitHubHostsUpdater'
)

$ErrorActionPreference = 'Stop'

$updater = Join-Path $PSScriptRoot 'Update-GitHubHosts.ps1'
$actionArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $updater + '" -Apply -Quiet'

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

if (-not (Test-Admin)) {
    if ($Apply -or $Uninstall) {
        $fwd = @()
        if ($Apply) { $fwd += '-Apply' }
        if ($Uninstall) { $fwd += '-Uninstall' }
        $fwd += @('-RepeatMinutes', [string]$RepeatMinutes)
        if ($PSBoundParameters.ContainsKey('TaskName')) { $fwd += @('-TaskName', $TaskName) }

        Write-Host '注册/删除计划任务需要管理员权限，正在请求 UAC 提权...' -ForegroundColor Yellow
        try {
            $childExit = Invoke-SelfElevate -ScriptPath $PSCommandPath -ForwardArgs $fwd
        }
        catch {
            Write-Host ('提权失败或被取消: ' + $_.Exception.Message) -ForegroundColor Red
            exit 3
        }
        exit $childExit
    }
}

if ($Uninstall) {
    try {
        Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Out-Null
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host ('已删除计划任务: ' + $TaskName) -ForegroundColor Green
        exit 0
    }
    catch {
        Write-Host ('未找到计划任务: ' + $TaskName) -ForegroundColor Yellow
        exit 0
    }
}

Write-Host '=== 计划任务定义 ===' -ForegroundColor Cyan
Write-Host ('  任务名   : ' + $TaskName)
Write-Host ('  执行程序 : powershell.exe')
Write-Host ('  参数     : ' + $actionArgs)
Write-Host ('  触发器   : 开机启动 + 每 ' + $RepeatMinutes + ' 分钟重复')
Write-Host ('  运行身份 : SYSTEM（最高权限，无 UAC 弹窗）')

if (-not $Apply) {
    Write-Host ''
    Write-Host '[DryRun] 尚未注册计划任务。加 -Apply 真正注册（会弹 UAC）。' -ForegroundColor Yellow
    exit 0
}

try {
    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $actionArgs
    $atStartup = New-ScheduledTaskTrigger -AtStartup
    $repeat    = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) -RepetitionInterval (New-TimeSpan -Minutes $RepeatMinutes)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)

    Register-ScheduledTask -TaskName $TaskName `
        -Action $action `
        -Trigger @($atStartup, $repeat) `
        -Principal $principal `
        -Settings $settings `
        -Description 'Auto refresh GitHub IP addresses in hosts (managed block) via Update-GitHubHosts.ps1' `
        -Force | Out-Null

    Write-Host ('计划任务已注册: ' + $TaskName) -ForegroundColor Green
    Get-ScheduledTask -TaskName $TaskName | Select-Object TaskName, State | Format-Table -AutoSize | Out-String | Write-Host
    exit 0
}
catch {
    Write-Host ('注册计划任务失败: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
