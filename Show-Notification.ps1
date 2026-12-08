<#
.SYNOPSIS
    弹一条 Windows 通知（气球提示，Win10/11 显示为卡片通知），几秒后自动退出。
.DESCRIPTION
    由 Invoke-CodexContinue.ps1 在执行结束时通过 run-hidden.vbs 隐藏调用，不弹控制台窗口。
    通知失败时静默退出，不影响续跑本身。
#>
[CmdletBinding()]
param(
    [string]$Title = 'Codex 定时续跑',
    [string]$Body = '',
    [int]$Seconds = 9
)
$ErrorActionPreference = 'Stop'
try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $ni = New-Object System.Windows.Forms.NotifyIcon
    $ni.Icon = [System.Drawing.SystemIcons]::Application
    $ni.BalloonTipTitle = $Title
    $ni.BalloonTipText = $Body
    $ni.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::Info
    $ni.Visible = $true
    $ni.ShowBalloonTip(6000)
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = [Math]::Max(3, $Seconds) * 1000
    $timer.Add_Tick({
        $timer.Stop()
        $ni.Visible = $false
        $ni.Dispose()
        [System.Windows.Forms.Application]::ExitThread()
    })
    $timer.Start()
    [System.Windows.Forms.Application]::Run()
} catch {
    exit 0
}
exit 0