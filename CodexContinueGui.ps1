<#
.SYNOPSIS
    Codex 定时续跑的简易界面：选会话、点时间、选权限，一键登记定时任务。
.DESCRIPTION
    所有实际操作都交给同目录的 Invoke-CodexContinue.ps1 完成，本脚本只负责交互。
    需要 PowerShell 7（双击同目录的「打开界面.vbs」即可）。
#>
[CmdletBinding()]
param(
    # 冒烟测试：不显示窗口，加载数据后把界面截图存到指定路径并退出
    [string]$SmokeTest = ''
)

$ErrorActionPreference = 'Stop'

# 兜底：界面任何位置出现未处理的错误时，记下出错位置并明确告知，而不是静默退出
trap {
    $msg = '步骤={0} | 错误类型={1} | 目标={2}' -f $script:smokeStep, $_.Exception.GetType().FullName, $_.CategoryInfo.TargetName
    $msg += "`n" + $_.Exception.Message + "`n" + $_.InvocationInfo.PositionMessage + "`n" + $_.ScriptStackTrace
    if ($SmokeTest) {
        try { Set-Content -LiteralPath ($SmokeTest + '.trap.txt') -Value $msg -Encoding UTF8 } catch { }
        exit 1
    }
    try {
        [void][System.Windows.Forms.MessageBox]::Show('界面遇到错误，已经退出。请把下面的信息发给维护者：' + "`n`n" + $msg, 'Codex 定时续跑', 'OK', 'Error')
    } catch { }
    exit 1
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
# 声明 DPI 感知：否则在高缩放屏幕（如 125%）上窗口会被系统虚拟拉伸，导致内容溢出、被任务栏遮挡且发虚
Add-Type -Namespace DpiAware -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value); [DllImport("user32.dll")] public static extern int GetDpiForSystem();'
[void][DpiAware.Native]::SetProcessDpiAwarenessContext([IntPtr](-4))   # PER_MONITOR_AWARE_V2
[System.Windows.Forms.Application]::EnableVisualStyles()

# 单实例：已经开着一个界面时，把已有窗口置前，本次退出
if (-not $SmokeTest) {
    $mutexCreated = $false
    $script:SingleMutex = New-Object System.Threading.Mutex($true, 'Local\CodexContinueGui_SingleInstance', [ref]$mutexCreated)
    if (-not $mutexCreated) {
        $exist = Get-Process -Name pwsh -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -eq 'Codex 定时续跑' } | Select-Object -First 1
        if ($exist) {
            Add-Type -Namespace Fg -Name Win -MemberDefinition '[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n); [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);'
            [void][Fg.Win]::ShowWindow($exist.MainWindowHandle, 5)
            [void][Fg.Win]::SetForegroundWindow($exist.MainWindowHandle)
        }
        exit 0
    }
}

$script:ToolPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'Invoke-CodexContinue.ps1'
$script:PwshExe = (Get-Process -Id $PID).Path
$script:LogDir = Join-Path (Split-Path -Parent $script:ToolPath) 'logs'
$script:AllRows = @()
$script:OutBuffer = New-Object System.Text.StringBuilder
$script:SettingsPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'gui-settings.json'
$script:ModeMap = [ordered]@{
    '沿用会话上次权限（推荐）' = 'Inherit'
    '完全访问'                 = 'FullAccess'
    '可写工作区'               = 'WorkspaceWrite'
    '只读'                     = 'ReadOnly'
}

# ---------------------------------------------------------------- 后台调用
function Invoke-Tool([string[]]$Arguments) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:PwshExe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($a in (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:ToolPath) + $Arguments)) { [void]$psi.ArgumentList.Add($a) }
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()   # 不给子进程留输入通道，避免它在等待输入时卡住界面
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $deadline = (Get-Date).AddSeconds(45)
    if ($script:ToolBusy) {
        # 嵌套调用（消息泵期间计时器触发）：同步等待，不再套一层泵
        if (-not $p.WaitForExit(45000)) {
            try { $p.Kill($true) } catch { }
            Trace ('后台调用超时：' + ($Arguments -join ' '))
            return [pscustomobject]@{ Out = ''; Err = '后台调用超过 45 秒没有返回，已终止。'; Code = -1 }
        }
    } else {
        # 消息泵等待：子进程在后台跑，界面保持重绘与响应；期间禁用输入防止重入
        $script:ToolBusy = $true
        if ($script:form) { $script:form.Enabled = $false }
        try {
            while (-not $p.HasExited -and (Get-Date) -lt $deadline) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 30
            }
            if (-not $p.HasExited) {
                try { $p.Kill($true) } catch { }
                Trace ('后台调用超时：' + ($Arguments -join ' '))
                return [pscustomobject]@{ Out = ''; Err = '后台调用超过 45 秒没有返回，已终止。'; Code = -1 }
            }
        } finally {
            if ($script:form) { $script:form.Enabled = $true }
            $script:ToolBusy = $false
        }
    }
    $out = $outTask.Result
    $sw.Stop()
    Trace ('后台调用 {0} 退出码={1} 耗时={2}ms' -f ($Arguments -join ' '), $p.ExitCode, $sw.ElapsedMilliseconds)
    return [pscustomobject]@{ Out = $out; Err = $errTask.Result; Code = $p.ExitCode }
}

function Add-Output([string]$Text, $Color) {
    # 输出先进内存缓冲；输出窗口开着时同步显示
    if ($script:OutBuffer.Length -gt 300000) { [void]$script:OutBuffer.Remove(0, $script:OutBuffer.Length - 200000) }
    [void]$script:OutBuffer.Append($Text)
    if ($script:outBox -and $script:outBox.IsHandleCreated) {
        $script:outBox.SelectionStart = $script:outBox.TextLength
        $script:outBox.SelectionColor = $Color
        $script:outBox.AppendText($Text)
        $script:outBox.SelectionColor = $script:outBox.ForeColor
        $script:outBox.ScrollToCaret()
    }
}

function Note([string]$Text, [bool]$IsError = $false) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Text
    $color = if ($IsError) { [Drawing.Color]::Firebrick } else { [Drawing.Color]::FromArgb(40, 40, 40) }
    Add-Output ($line + "`r`n") $color
}

function Note-Visible([string]$Text, [string]$Title = '限额恢复时间') {
    # 失败反馈必须看得见：写输出 + 系统消息框（冒烟模式不弹窗，避免阻塞）
    Note $Text $true
    if (-not $SmokeTest) {
        [void][System.Windows.Forms.MessageBox]::Show($script:form, $Text, $Title, 'OK', 'Warning')
    }
}

function Offer-QuitDesktop([string]$Context) {
    # 会话被桌面端占用导致报错时，询问是否现在退出桌面端；选是才退出
    if ($SmokeTest) { return $false }
    $ask = $Context + "`n`n会话被 Codex 桌面端占用。是否现在退出桌面端？`n退出会丢失桌面端里未发送的输入，并中断其中正在运行的其他任务。"
    $ans = [System.Windows.Forms.MessageBox]::Show($ask, '退出桌面端？', 'YesNo', 'Warning', 'Button2')
    if ($ans -ne 'Yes') { return $false }
    $r = Invoke-Tool @('-QuitDesktop')
    foreach ($l in (($r.Out + $r.Err) -split "`n")) { if ($l.Trim()) { Note $l.Trim() } }
    if ($r.Code -ne 0) { Note-Visible ('退出桌面端失败：' + ($r.Out + $r.Err).Trim()) '退出桌面端'; return $false }
    Note '桌面端已退出，会话占用已释放。'
    return $true
}

function Save-Settings {
    try {
        [pscustomobject]@{
            Session = (Get-SelectedSessionId)
            Mode    = $script:ModeMap[[string]$script:cboMode.SelectedItem]
            Message = $script:txtMessage.Text
            Wake    = [bool]$script:chkWake.Checked
            LastSeenRun = [string]$script:LastSeenRun
            RetainDays = [int]$script:numRetain.Value
        } | ConvertTo-Json | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
    } catch { }
}

function Restore-Settings {
    try {
        if (-not (Test-Path -LiteralPath $script:SettingsPath)) { return }
        $s = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($s.Message) { $script:txtMessage.Text = [string]$s.Message }
        if ($null -ne $s.Wake) { $script:chkWake.Checked = [bool]$s.Wake }
        if ($s.LastSeenRun) { $script:LastSeenRun = [string]$s.LastSeenRun }
        if ($s.RetainDays) { $script:numRetain.Value = [Math]::Min(365, [Math]::Max(1, [int]$s.RetainDays)) }
        if ($s.Mode) {
            foreach ($k in $script:ModeMap.Keys) { if ($script:ModeMap[$k] -eq $s.Mode) { $script:cboMode.SelectedItem = $k; break } }
        }
        if ($s.Session) {
            for ($i = 0; $i -lt $script:cboSessions.Items.Count; $i++) {
                if ($script:cboSessions.Items[$i].Id -eq $s.Session) { $script:cboSessions.SelectedIndex = $i; break }
            }
        }
    } catch { }
}

# 仅冒烟测试时使用的执行轨迹记录
function Trace([string]$Text) {
    if ($SmokeTest) {
        try { Add-Content -LiteralPath ($SmokeTest + '.trace.txt') -Value ('{0} {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $Text) -Encoding UTF8 } catch { }
    }
}

# 下拉框里的会话项：显示「名称（最近活动）」，选中后按 Id 取用
class CodexSessionItem {
    [string]$Id
    [string]$Name
    [string]$Activity
    [string] ToString() { return ('{0}（{1}）' -f $this.Name, $this.Activity) }
}

function Get-SelectedSessionId {
    if (-not $script:cboSessions -or $script:cboSessions.SelectedIndex -lt 0) { return $null }
    return [string]$script:cboSessions.SelectedItem.Id
}

function Update-SessionList {
    if (-not $script:cboSessions) { return }
    $q = $script:txtSearch.Text.Trim()
    $keep = Get-SelectedSessionId
    $script:cboSessions.BeginUpdate()
    try {
        $script:cboSessions.Items.Clear()
        foreach ($r in $script:AllRows) {
            if ($q -and $r.名称.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -lt 0 -and $r.ID.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
            [void]$script:cboSessions.Items.Add([CodexSessionItem]@{ Id = [string]$r.ID; Name = [string]$r.名称; Activity = [string]$r.最近活动 })
        }
    } finally { $script:cboSessions.EndUpdate() }
    # 刷新或过滤后尽量保持原来选中的会话；找不到就选第一个
    $idx = -1
    if ($keep) {
        for ($i = 0; $i -lt $script:cboSessions.Items.Count; $i++) {
            if ($script:cboSessions.Items[$i].Id -eq $keep) { $idx = $i; break }
        }
    }
    if ($idx -lt 0 -and $script:cboSessions.Items.Count -gt 0) { $idx = 0 }
    $script:cboSessions.SelectedIndex = $idx
    $script:lblCount.Text = '共 {0} 个会话' -f $script:cboSessions.Items.Count
}

function Refresh-Sessions {
    $script:form.UseWaitCursor = $true
    try {
        $r = Invoke-Tool @('-ListJson', '-Top', '0')
        if ($r.Code -ne 0 -or -not $r.Out.Trim()) {
            $script:AllRows = @()
            Note ('读取会话列表失败：' + ($r.Out + $r.Err).Trim()) $true
        } else {
            $script:AllRows = @($r.Out | ConvertFrom-Json)
        }
        Update-SessionList
        Note ('已读取 {0} 个会话。' -f $script:AllRows.Count)
    } catch {
        Note ('读取会话列表出错：' + $_.Exception.Message) $true
    } finally { $script:form.UseWaitCursor = $false }
}

function Get-RunStartTime([string]$LogPath) {
    # 日志文件名以 yyyyMMdd-HHmmss 开头，据此取执行的开始时间
    $n = [IO.Path]::GetFileNameWithoutExtension($LogPath)
    $d = [datetime]::MinValue
    if ($n.Length -ge 15) {
        [void][datetime]::TryParseExact($n.Substring(0, 15), 'yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)
    }
    return $d
}

function Get-ProgressText([string]$RunState) {
    # 把运行记录的状态换成任务进度用语
    switch ($RunState) {
        '已完成'     { return '执行完成' }
        '运行中'     { return '执行中' }
        '未通过自检' { return '未发送' }
        '失败'       { return '执行失败' }
        '已中断'     { return '已中断' }
        default      { return $RunState }
    }
}

function Get-ProgressColor([string]$Progress) {
    switch ($Progress) {
        '执行中'   { return [Drawing.Color]::RoyalBlue }
        '执行完成' { return [Drawing.Color]::ForestGreen }
        '等待中'   { return [Drawing.Color]::FromArgb(40, 40, 40) }
        '已触发'   { return [Drawing.Color]::DimGray }
        default    { return [Drawing.Color]::Firebrick }
    }
}

function Update-TaskList {
    if (-not $script:lvTasks) { return }
    # 任务 + 运行记录合并成进度显示：等待中 → 执行中 → 执行完成
    $tasks = @()
    $r = Invoke-Tool @('-TasksJson')
    if ($r.Code -eq 0 -and $r.Out.Trim()) { $tasks = @($r.Out | ConvertFrom-Json) }
    $runs = @()
    $r2 = Invoke-Tool @('-RunsJson')
    if ($r2.Code -eq 0 -and $r2.Out.Trim()) { $runs = @($r2.Out | ConvertFrom-Json) }
    $now = Get-Date
    $script:lvTasks.BeginUpdate()
    try {
        $keep = @($script:lvTasks.SelectedItems | ForEach-Object { [string]$_.Tag })
        $script:lvTasks.Items.Clear()
        $usedLogs = @()
        foreach ($t in $tasks) {
            $name = [string]$t.任务名
            $progress = '等待中'
            $note = [string]$t.说明
            $trigger = [datetime]::MinValue
            [void][datetime]::TryParseExact([string]$t.触发时间, 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$trigger)
            if ($name -match '_([0-9a-f]{8})$') {
                $id8 = $Matches[1]
                # 找这次任务对应的运行记录：同一会话，且开始时间不早于触发时间
                $run = @($runs | Where-Object {
                    ([IO.Path]::GetFileName([string]$_.日志) -match ('_' + $id8 + '\.log$')) -and
                    ($trigger -eq [datetime]::MinValue -or (Get-RunStartTime ([string]$_.日志)) -ge $trigger.AddMinutes(-1))
                }) | Select-Object -First 1
                if ($run) {
                    $usedLogs += [string]$run.日志
                    $progress = Get-ProgressText ([string]$run.状态)
                    $note = [string]$run.原因
                } elseif ($trigger -ne [datetime]::MinValue -and $now -ge $trigger) {
                    $progress = '执行中'
                    $note = '已到触发时间，正在启动（日志尚未生成）'
                }
            } elseif ($name -match '_SelfTest_' -and $trigger -ne [datetime]::MinValue -and $now -ge $trigger) {
                $progress = '已触发'
            }
            $item = New-Object System.Windows.Forms.ListViewItem($name)
            [void]$item.SubItems.Add($progress)
            [void]$item.SubItems.Add([string]$t.触发时间)
            [void]$item.SubItems.Add($note)
            $item.ForeColor = Get-ProgressColor $progress
            $item.Tag = $name
            if ($keep -contains $name) { $item.Selected = $true }
            [void]$script:lvTasks.Items.Add($item)
        }
        # 执行完的任务会被自动删除：把今天的执行结果留在列表里，方便看到「执行完成」
        $today = $now.Date
        $extra = 0
        foreach ($x in $runs) {
            if ($extra -ge 3) { break }
            $log = [string]$x.日志
            if ($usedLogs -contains $log) { continue }
            $start = Get-RunStartTime $log
            if ($start -lt $today) { continue }
            $progress = Get-ProgressText ([string]$x.状态)
            $item = New-Object System.Windows.Forms.ListViewItem(([string]$x.会话 + '（执行记录）'))
            [void]$item.SubItems.Add($progress)
            [void]$item.SubItems.Add([string]$x.开始时间)
            [void]$item.SubItems.Add([string]$x.原因)
            $item.ForeColor = Get-ProgressColor $progress
            $item.Tag = ''   # 任务已删除，这一行不可取消
            [void]$script:lvTasks.Items.Add($item)
            $extra++
        }
    } finally { $script:lvTasks.EndUpdate() }
    Sync-RunTimer
}

function Set-QuickTime([int]$Minutes) {
    $t = (Get-Date).AddMinutes($Minutes)
    $script:dtpTime.Value = $t.AddSeconds(-$t.Second)
}

function Update-SpanLabel {
    if (-not $script:lblSpan) { return }
    $s = $script:dtpTime.Value - (Get-Date)
    if ($s.TotalMinutes -lt 0) {
        $script:lblSpan.Text = '这个时间已经过去'
        $script:lblSpan.ForeColor = [Drawing.Color]::Firebrick
    } else {
        $h = [int][math]::Floor($s.TotalHours); $m = [int][math]::Floor($s.TotalMinutes) % 60
        $text = '距今 '
        if ($h -gt 0) { $text += "$h 小时 " }
        $text += "$m 分钟"
        $script:lblSpan.Text = $text
        $script:lblSpan.ForeColor = [Drawing.Color]::DimGray
    }
}

function Get-FormInputs([bool]$RequireTime) {
    $id = Get-SelectedSessionId
    if (-not $id) { Note '请先在会话列表里选中一个会话。' $true; return $null }
    $msg = $script:txtMessage.Text.Trim()
    if (-not $msg) { Note '提示词不能为空。' $true; return $null }
    if ($msg.Contains('"')) { Note '提示词里不能包含英文双引号。' $true; return $null }
    $mode = $script:ModeMap[[string]$script:cboMode.SelectedItem]
    $at = $null
    if ($RequireTime) {
        $at = $script:dtpTime.Value.ToString('yyyy-MM-dd HH:mm')
        if ($script:dtpTime.Value -le (Get-Date)) { Note '执行时间已经过去，请重新选择。' $true; return $null }
    }
    return [pscustomobject]@{ Id = $id; Message = $msg; Mode = $mode; At = $at }
}

function Get-SelectedSessionName {
    if (-not $script:cboSessions -or $script:cboSessions.SelectedIndex -lt 0) { return '' }
    return [string]$script:cboSessions.SelectedItem.Name
}

# ---------------------------------------------------------------- 运行前自检与运行记录
function Get-PreCheck([string]$Id, [switch]$ForScheduled) {
    # ForScheduled：登记定时任务后使用，按「到点时桌面端已自动关闭」来估算
    $args = @('-PreCheck', '-Session', $Id, '-Json')
    if ($ForScheduled) { $args += '-AssumeDesktopClosed' }
    $r = Invoke-Tool $args
    if ($r.Code -notin 0, 2 -or -not $r.Out.Trim()) {
        Note ('运行前自检没有完成：' + ($r.Out + $r.Err).Trim()) $true
        return $null
    }
    return ($r.Out | ConvertFrom-Json)
}

function Show-PreCheck([switch]$ForScheduled) {
    # 检查能否发送：不调用 Codex，不消耗额度
    $id = Get-SelectedSessionId
    if (-not $id) { Note '请先在会话列表里选中一个会话。' $true; return $null }
    $script:form.UseWaitCursor = $true
    try {
        $res = Get-PreCheck $id -ForScheduled:$ForScheduled
        if ($null -eq $res) { return $null }
        if ($ForScheduled) {
            Note ('登记后自检（会话「{0}」，按到点时的状态估算，不消耗额度）：' -f (Get-SelectedSessionName))
            Note '  「会话占用」和「桌面端」两项按执行前 5 分钟自动关闭桌面端来估算。'
        } else {
            Note ('运行前自检（会话「{0}」，按当前状态检查，不消耗额度）：' -f (Get-SelectedSessionName))
        }
        foreach ($it in @($res.检查项)) {
            Note ('  [{0}] {1}：{2}' -f $it.结果, $it.名称, $it.说明) ([string]$it.结果 -eq '不通过')
        }
        if ($res.通过) { Note ('  结论：可以发送。' + $res.建议) }
        else { Note ('  结论：到点后不会发送。' + $res.建议) $true }
        return $res
    } catch { Note ('运行前自检出错：' + $_.Exception.Message) $true }
    finally { $script:form.UseWaitCursor = $false }
}

function Update-RunStatus {
    # 读取最近的执行记录：运行中、已完成、未通过自检、失败、已中断；有任务在跑时持续刷新
    if (-not $script:lvRuns) { return @() }
    $rows = @()
    try {
        $r = Invoke-Tool @('-RunsJson')
        if ($r.Code -eq 0 -and $r.Out.Trim()) { $rows = @($r.Out | ConvertFrom-Json) }
        elseif ($r.Code -ne 0) { Note ('读取运行记录失败：' + ($r.Out + $r.Err).Trim()) $true }
    } catch { Note ('读取运行记录出错：' + $_.Exception.Message) $true }
    $running = $false
    $script:suppressRunSel = $true   # 刷新列表时不触发「查看日志」
    $script:lvRuns.BeginUpdate()
    try {
        $keep = @($script:lvRuns.SelectedItems | ForEach-Object { [string]$_.Tag })
        $script:lvRuns.Items.Clear()
        foreach ($x in $rows) {
            if ([string]$x.状态 -eq '运行中') { $running = $true }
            $item = New-Object System.Windows.Forms.ListViewItem([string]$x.开始时间)
            [void]$item.SubItems.Add([string]$x.会话)
            [void]$item.SubItems.Add([string]$x.状态)
            [void]$item.SubItems.Add([string]$x.原因)
            $item.Tag = [string]$x.日志
            $color = [Drawing.Color]::Firebrick
            if ([string]$x.状态 -eq '运行中') { $color = [Drawing.Color]::RoyalBlue }
            elseif ([string]$x.状态 -eq '已完成') { $color = [Drawing.Color]::ForestGreen }
            $item.ForeColor = $color
            if ($keep -contains $item.Tag) { $item.Selected = $true }
            [void]$script:lvRuns.Items.Add($item)
        }
    } finally { $script:lvRuns.EndUpdate(); $script:suppressRunSel = $false }
    $script:anyRunning = $running
    # 上一轮还在跑、这一轮不在跑了：提示运行完成及结果
    $nowKeys = @($rows | Where-Object { [string]$_.状态 -eq '运行中' } | ForEach-Object { [string]$_.日志 })
    if ($script:runningSeen) {
        foreach ($k in $script:runningKeys) {
            if ($nowKeys -notcontains $k) {
                $done = @($rows | Where-Object { [string]$_.日志 -eq $k }) | Select-Object -First 1
                if ($done) { Note ('运行完成：{0} 会话「{1}」{2}。{3}。' -f $done.开始时间, $done.会话, $done.状态, $done.原因) ([string]$done.状态 -ne '已完成') }
            }
        }
    }
    $script:runningKeys = $nowKeys
    $script:runningSeen = $true
    $script:LastRows = $rows
    Update-UnreadBanner
    Sync-RunTimer
    return $rows
}

function Update-UnreadBanner {
    # 顶部横幅：比「上次已读」更新的已结束执行 = 未读结果（通知被吞时的兜底）
    if (-not $script:lblUnread) { return }
    $seenTime = [datetime]::MinValue
    if ($script:LastSeenRun) { $seenTime = Get-RunStartTime $script:LastSeenRun }
    $unread = $null
    foreach ($x in $script:LastRows) {
        if ([string]$x.状态 -eq '运行中') { continue }
        if ((Get-RunStartTime ([string]$x.日志)) -gt $seenTime) { $unread = $x; break }
    }
    $script:UnreadRow = $unread
    if ($unread) {
        $script:lblUnread.Text = '未读结果：{0} 「{1}」 {2} — {3}' -f $unread.开始时间, $unread.会话, $unread.状态, $unread.原因
        $script:lblUnread.ForeColor = if ([string]$unread.状态 -eq '已完成') { [Drawing.Color]::ForestGreen } else { [Drawing.Color]::Firebrick }
        $btnUnreadView.Enabled = $true; $btnUnreadRetry.Enabled = $true; $btnUnreadIgnore.Enabled = $true
    } else {
        $script:lblUnread.Text = '暂无未读执行结果'
        $script:lblUnread.ForeColor = $script:clrSub
        $btnUnreadView.Enabled = $false; $btnUnreadRetry.Enabled = $false; $btnUnreadIgnore.Enabled = $false
    }
}

function Mark-RunSeen([string]$Log) {
    $script:LastSeenRun = $Log
    Save-Settings
    Update-UnreadBanner
}

function Sync-RunTimer {
    # 有任务在跑时 8 秒刷新一次；只有待执行任务时 30 秒慢速刷新（盯等待中→执行中→执行完成的变化）；都没有就停
    if ($SmokeTest) { return }
    $busy = $script:anyRunning -or ($script:nowProc -and -not $script:nowProc.HasExited)
    $pending = $false
    if ($script:lvTasks) {
        $pending = @($script:lvTasks.Items | Where-Object { $_.Tag -and $_.SubItems[1].Text -in '等待中', '执行中' }).Count -gt 0
    }
    if ($busy) { $script:timerRuns.Interval = 8000; $script:timerRuns.Start() }
    elseif ($pending) { $script:timerRuns.Interval = 30000; $script:timerRuns.Start() }
    else { $script:timerRuns.Stop() }
}

# ---------------------------------------------------------------- 界面
$script:font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form = New-Object System.Windows.Forms.Form
$script:form = $form
$form.Text = 'Codex 定时续跑'
$script:moduleIco = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'app.ico'
if (Test-Path -LiteralPath $script:moduleIco) { $form.Icon = New-Object System.Drawing.Icon($script:moduleIco) }
$form.ClientSize = New-Object System.Drawing.Size(880, 720)
$form.FormBorderStyle = 'Sizable'
$form.MaximizeBox = $true
$form.MinimumSize = New-Object System.Drawing.Size(820, 640)
$form.StartPosition = 'CenterScreen'
$form.AutoScaleMode = 'None'
$form.Font = $script:font
# 配色：浅灰底 + 白色卡片 + 蓝色主按钮
$script:clrBg     = [Drawing.Color]::FromArgb(243, 244, 246)
$script:clrBorder = [Drawing.Color]::FromArgb(226, 229, 233)
$script:clrText   = [Drawing.Color]::FromArgb(31, 41, 55)
$script:clrSub    = [Drawing.Color]::FromArgb(107, 114, 128)
$script:clrAccent = [Drawing.Color]::FromArgb(37, 99, 235)
$script:penBorder = New-Object System.Drawing.Pen($script:clrBorder)
$form.BackColor = $script:clrBg

function New-Control([type]$Type, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text = '', $Parent = $null) {
    $c = New-Object $Type
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    $c.Size = New-Object System.Drawing.Size($W, $H)
    $c.Text = $Text
    if ($Parent) { $Parent.Controls.Add($c) } else { $form.Controls.Add($c) }
    return $c
}

function New-Card([int]$Y, [int]$H) {
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point(16, $Y)
    $p.Size = New-Object System.Drawing.Size(848, $H)
    $p.BackColor = [Drawing.Color]::White
    $p.Add_Paint({ param($s, $e) $e.Graphics.DrawRectangle($script:penBorder, 0, 0, $s.Width - 1, $s.Height - 1) })
    $form.Controls.Add($p)
    return $p
}

function New-Header($Parent, [int]$X, [int]$Y, [string]$Text) {
    $l = New-Control ([System.Windows.Forms.Label]) $X $Y 110 20 $Text $Parent
    $l.AutoSize = $true   # 宽度随文字，避免盖住右侧的说明文字
    $l.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [Drawing.FontStyle]::Bold)
    $l.ForeColor = $script:clrText
    return $l
}

function New-Hint($Parent, [int]$X, [int]$Y, [int]$W, [string]$Text) {
    $l = New-Control ([System.Windows.Forms.Label]) $X $Y $W 18 $Text $Parent
    $l.ForeColor = $script:clrSub
    return $l
}

function Style-Button($b, [switch]$Primary) {
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Primary) {
        $b.BackColor = $script:clrAccent
        $b.ForeColor = [Drawing.Color]::White
        $b.FlatAppearance.BorderColor = $script:clrAccent
        $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(30, 80, 216)
        $b.FlatAppearance.MouseDownBackColor = [Drawing.Color]::FromArgb(26, 69, 192)
        $b.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [Drawing.FontStyle]::Bold)
    } else {
        $b.BackColor = [Drawing.Color]::White
        $b.ForeColor = [Drawing.Color]::FromArgb(55, 65, 81)
        $b.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(209, 213, 219)
        $b.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(243, 244, 246)
        $b.FlatAppearance.MouseDownBackColor = [Drawing.Color]::FromArgb(233, 235, 239)
    }
}

function New-List($Parent, [int]$X, [int]$Y, [int]$W, [int]$H, $Columns) {
    $lv = New-Object System.Windows.Forms.ListView
    $lv.Location = New-Object System.Drawing.Point($X, $Y)
    $lv.Size = New-Object System.Drawing.Size($W, $H)
    $lv.View = 'Details'
    $lv.FullRowSelect = $true
    $lv.HideSelection = $false
    $lv.MultiSelect = $false
    $lv.BorderStyle = 'FixedSingle'
    $lv.HeaderStyle = 'Nonclickable'
    $lv.BackColor = [Drawing.Color]::White
    foreach ($c in $Columns) { [void]$lv.Columns.Add([string]$c[0], [int]$c[1]) }
    $Parent.Controls.Add($lv)
    return $lv
}

# ---- 卡片 0：未读执行结果（通知被专注助手吞掉时的兜底） ----
$card0 = New-Card 12 40
$script:lblUnread = New-Control ([System.Windows.Forms.Label]) 12 11 540 20 '暂无未读执行结果' $card0
$script:lblUnread.ForeColor = $script:clrSub
$btnUnreadView = New-Control ([System.Windows.Forms.Button]) 566 6 80 28 '查看' $card0
$btnUnreadRetry = New-Control ([System.Windows.Forms.Button]) 652 6 90 28 '一键重排' $card0
$btnUnreadIgnore = New-Control ([System.Windows.Forms.Button]) 748 6 88 28 '忽略' $card0
Style-Button $btnUnreadView; Style-Button $btnUnreadRetry; Style-Button $btnUnreadIgnore
$btnUnreadView.Enabled = $false; $btnUnreadRetry.Enabled = $false; $btnUnreadIgnore.Enabled = $false
$script:LastSeenRun = ''
$script:UnreadRow = $null
$script:LastRows = @()
$script:ToolBusy = $false

# ---- 卡片 1：会话（搜索 + 下拉选择） ----
$card1 = New-Card 60 84
[void](New-Header $card1 12 12 '会话')
$script:txtSearch = New-Control ([System.Windows.Forms.TextBox]) 66 8 560 26 '' $card1
$script:txtSearch.PlaceholderText = '搜索会话名称或 ID'
$btnRefresh = New-Control ([System.Windows.Forms.Button]) 636 7 200 28 '刷新会话列表' $card1
Style-Button $btnRefresh
$script:cboSessions = New-Control ([System.Windows.Forms.ComboBox]) 66 44 560 28 '' $card1
$script:cboSessions.DropDownStyle = 'DropDownList'
$script:cboSessions.FlatStyle = 'Flat'
$script:lblCount = New-Control ([System.Windows.Forms.Label]) 636 48 200 18 '' $card1
$script:lblCount.ForeColor = $script:clrSub

# ---- 卡片 2：执行设置 ----
$card2 = New-Card 156 150
[void](New-Header $card2 12 10 '执行设置')
[void](New-Control ([System.Windows.Forms.Label]) 12 42 40 20 '时间' $card2)
$script:dtpTime = New-Control ([System.Windows.Forms.DateTimePicker]) 56 38 180 26 '' $card2
$script:dtpTime.Format = 'Custom'
$script:dtpTime.CustomFormat = 'yyyy-MM-dd HH:mm'
$script:dtpTime.ShowUpDown = $true
$btn30 = New-Control ([System.Windows.Forms.Button]) 244 37 86 28 '+30 分钟' $card2
$btn1h = New-Control ([System.Windows.Forms.Button]) 336 37 86 28 '+1 小时' $card2
$btn5h = New-Control ([System.Windows.Forms.Button]) 428 37 86 28 '+5 小时' $card2
$btnQuota = New-Control ([System.Windows.Forms.Button]) 520 37 110 28 '限额恢复时间' $card2
Style-Button $btn30; Style-Button $btn1h; Style-Button $btn5h; Style-Button $btnQuota
$script:lblSpan = New-Control ([System.Windows.Forms.Label]) 636 42 200 20 '' $card2

[void](New-Control ([System.Windows.Forms.Label]) 12 78 40 20 '权限' $card2)
$script:cboMode = New-Control ([System.Windows.Forms.ComboBox]) 56 74 220 26 '' $card2
$script:cboMode.DropDownStyle = 'DropDownList'
$script:cboMode.FlatStyle = 'Flat'
foreach ($k in $script:ModeMap.Keys) { [void]$script:cboMode.Items.Add($k) }
$script:cboMode.SelectedIndex = 0
[void](New-Control ([System.Windows.Forms.Label]) 288 78 50 20 '提示词' $card2)
$script:txtMessage = New-Control ([System.Windows.Forms.TextBox]) 340 74 496 26 '继续任务' $card2

$btnSchedule = New-Control ([System.Windows.Forms.Button]) 56 108 180 34 '登记定时任务' $card2
Style-Button $btnSchedule -Primary
$btnNow = New-Control ([System.Windows.Forms.Button]) 244 108 110 34 '立即执行' $card2
$btnSelfTest = New-Control ([System.Windows.Forms.Button]) 362 108 150 34 '定时触发测试' $card2
Style-Button $btnNow; Style-Button $btnSelfTest
$script:chkWake = New-Control ([System.Windows.Forms.CheckBox]) 524 126 312 20 '睡眠时唤醒电脑执行（通常需接电源）' $card2
$script:chkWake.Checked = $true
[void](New-Hint $card2 524 106 312 '到点自动执行，电脑需保持开机并登录')

# ---- 卡片 3：任务与进度 ----
$card3 = New-Card 318 162
[void](New-Header $card3 12 10 '任务与进度')
[void](New-Hint $card3 116 12 720 '等待中 → 执行中 → 执行完成；执行前 5 分钟自动关闭桌面端，执行完任务自动删除')
$script:lvTasks = New-List $card3 12 36 824 84 @(
    @('任务名', 300), @('状态', 90), @('触发时间', 140), @('说明', 290))
$btnCancel = New-Control ([System.Windows.Forms.Button]) 12 126 130 28 '取消所选任务' $card3
$btnTasks = New-Control ([System.Windows.Forms.Button]) 150 126 90 28 '刷新任务' $card3
$btnLogs = New-Control ([System.Windows.Forms.Button]) 248 126 130 28 '打开日志目录' $card3
Style-Button $btnCancel; Style-Button $btnTasks; Style-Button $btnLogs

# ---- 卡片 4：运行记录（上：结果列表；下：所选记录的日志） ----
$card4 = New-Card 492 216
[void](New-Header $card4 12 10 '运行记录')
[void](New-Hint $card4 96 12 420 '蓝=执行中  绿=已完成  红=未成功；双击用记事本打开')
$btnPreCheck = New-Control ([System.Windows.Forms.Button]) 524 7 190 28 '运行前自检（不耗额度）' $card4
$btnRuns = New-Control ([System.Windows.Forms.Button]) 722 7 114 28 '刷新运行状态' $card4
Style-Button $btnPreCheck; Style-Button $btnRuns
$script:lvRuns = New-List $card4 12 42 824 128 @(
    @('开始时间', 110), @('会话', 200), @('状态', 90), @('原因', 420))
$btnDelRun = New-Control ([System.Windows.Forms.Button]) 12 178 110 28 '删除所选记录' $card4
$btnClearRuns = New-Control ([System.Windows.Forms.Button]) 130 178 110 28 '清空记录' $card4
$btnShowOut = New-Control ([System.Windows.Forms.Button]) 248 178 110 28 '显示输出' $card4
Style-Button $btnDelRun; Style-Button $btnClearRuns; Style-Button $btnShowOut
[void](New-Control ([System.Windows.Forms.Label]) 366 182 60 18 '保留天数' $card4)
$script:numRetain = New-Control ([System.Windows.Forms.NumericUpDown]) 430 178 60 26 '' $card4
$script:numRetain.Minimum = 1
$script:numRetain.Maximum = 365
$script:numRetain.Value = 30
$script:lblRowHint = New-Hint $card4 500 182 336 '输出窗口：执行日志 / 最后回复'

# 锚定：窗口缩放时输入框/列表横向 stretch，运行记录区纵向 stretch，按钮靠边
$card0.Anchor = 'Top,Left,Right'
$card1.Anchor = 'Top,Left,Right'
$card2.Anchor = 'Top,Left,Right'
$card3.Anchor = 'Top,Left,Right'
$card4.Anchor = 'Top,Left,Right,Bottom'
$script:lblUnread.Anchor = 'Top,Left,Right'
$btnUnreadView.Anchor = 'Top,Right'
$btnUnreadRetry.Anchor = 'Top,Right'
$btnUnreadIgnore.Anchor = 'Top,Right'
$script:txtSearch.Anchor = 'Top,Left,Right'
$script:cboSessions.Anchor = 'Top,Left,Right'
$btnRefresh.Anchor = 'Top,Right'
$script:lblCount.Anchor = 'Top,Right'
$script:txtMessage.Anchor = 'Top,Left,Right'
$script:lblSpan.Anchor = 'Top,Right'
$script:chkWake.Anchor = 'Top,Right'
$script:lvTasks.Anchor = 'Top,Left,Right'
$script:lvRuns.Anchor = 'Top,Left,Right,Bottom'
$btnPreCheck.Anchor = 'Top,Right'
$btnRuns.Anchor = 'Top,Right'
$btnDelRun.Anchor = 'Bottom,Left'
$btnClearRuns.Anchor = 'Bottom,Left'
$btnShowOut.Anchor = 'Bottom,Left'
$script:numRetain.Anchor = 'Bottom,Left'
$script:lblRowHint.Anchor = 'Bottom,Left'

# 按系统 DPI 等比放大整个布局（布局按 96 DPI 设计）：高缩放屏幕上清晰且大小合适
$sysDpi = [DpiAware.Native]::GetDpiForSystem()
if ($sysDpi -gt 96) {
    $k = $sysDpi / 96.0
    $form.Scale((New-Object System.Drawing.SizeF($k, $k)))
}

# 输出窗口：平时隐藏；点「显示输出」或单击一条运行记录时打开
$formOut = New-Object System.Windows.Forms.Form
$formOut.Text = '执行输出'
if ($script:moduleIco -and (Test-Path -LiteralPath $script:moduleIco)) { $formOut.Icon = New-Object System.Drawing.Icon($script:moduleIco) }
$formOut.ClientSize = New-Object System.Drawing.Size(860, 560)
$formOut.StartPosition = 'CenterParent'
$formOut.Font = $script:font
$formOut.BackColor = [Drawing.Color]::White
$formOut.Owner = $form
$script:outTabs = New-Object System.Windows.Forms.TabControl
$script:outTabs.Dock = 'Fill'
$tabLog = New-Object System.Windows.Forms.TabPage
$tabLog.Text = '执行日志'
$tabReply = New-Object System.Windows.Forms.TabPage
$tabReply.Text = '最后回复'
$script:outBox = New-Object System.Windows.Forms.RichTextBox
$script:outBox.Dock = 'Fill'
$script:outBox.ReadOnly = $true
$script:outBox.BorderStyle = 'None'
$script:outBox.BackColor = [Drawing.Color]::FromArgb(250, 251, 252)
$script:outBox.ForeColor = $script:clrText
$tabLog.Controls.Add($script:outBox)
$script:replyBox = New-Object System.Windows.Forms.RichTextBox
$script:replyBox.Dock = 'Fill'
$script:replyBox.ReadOnly = $true
$script:replyBox.BorderStyle = 'None'
$script:replyBox.BackColor = [Drawing.Color]::FromArgb(250, 251, 252)
$script:replyBox.ForeColor = $script:clrText
$script:replyBox.Text = '（选中一条运行记录后，这里显示该次执行保存的最后回复）'
$tabReply.Controls.Add($script:replyBox)
$script:outTabs.TabPages.Add($tabLog)
$script:outTabs.TabPages.Add($tabReply)
$formOut.Controls.Add($script:outTabs)
# 用户点弹窗的 × 时只是隐藏（保留内容与句柄）；主窗口关闭引发的连带关闭必须放行，否则主进程退不出
$formOut.Add_FormClosing({
    if ($_.CloseReason -eq 'UserClosing') { $_.Cancel = $true; $formOut.Hide() }
})
if ($sysDpi -gt 96) { $formOut.Scale((New-Object System.Drawing.SizeF($k, $k))) }

function Show-OutputWindow {
    if (-not $script:outBox.IsHandleCreated) { $script:outBox.Text = $script:OutBuffer.ToString() }
    $formOut.Show()
    $formOut.Activate()
    $script:outBox.SelectionStart = $script:outBox.TextLength
    $script:outBox.ScrollToCaret()
}

function Set-ReplyContent([string]$Log) {
    # 输出窗口「最后回复」页：读取该次执行保存的 last-message 文件
    if (-not $script:replyBox) { return }
    $last = $Log -replace '\.log$', '.last-message.txt'
    if ($Log -and (Test-Path -LiteralPath $last)) {
        $t = ''
        try { $t = Get-Content -LiteralPath $last -Raw -Encoding UTF8 } catch { }
        if ($t -and $t.Trim()) { $script:replyBox.Text = $t.Trim(); return }
    }
    $script:replyBox.Text = '（这条记录没有回复文件：执行未结束，或失败时未保存回复）'
}

# ---------------------------------------------------------------- 事件
function Fit-WorkingArea {
    # 窗口超出屏幕可用区域时收缩运行记录列表，并始终把窗口放进可用区域内（不被任务栏遮挡）
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $over = $form.Height - ($wa.Height - 8)
    if ($over -gt 0) {
        $cut = [Math]::Min($over, ($script:lvRuns.Height - 60))
        if ($cut -gt 0) {
            $script:lvRuns.Height -= $cut
            $btnDelRun.Top -= $cut
            $btnClearRuns.Top -= $cut
            $btnShowOut.Top -= $cut
            $script:lblRowHint.Top -= $cut
            $card4.Height -= $cut
            $form.ClientSize = New-Object System.Drawing.Size($form.ClientSize.Width, ($form.ClientSize.Height - $cut))
        }
    }
    $x = $wa.X + [Math]::Max(0, [int](($wa.Width - $form.Width) / 2))
    $y = $wa.Y + [Math]::Max(0, [int](($wa.Height - $form.Height) / 2))
    $form.Location = New-Object System.Drawing.Point($x, $y)
}

$script:txtSearch.Add_TextChanged({ Update-SessionList })
$script:dtpTime.Add_ValueChanged({ Update-SpanLabel })
$btnRefresh.Add_Click({ Refresh-Sessions })
$btn30.Add_Click({ Set-QuickTime 30 })
$btn1h.Add_Click({ Set-QuickTime 60 })
$btn5h.Add_Click({ Set-QuickTime 300 })
$btnQuota.Add_Click({
    # 读最近一次 Codex 活动留下的限额快照，把 5 小时窗口的重置时间填进时间框
    $script:form.UseWaitCursor = $true
    try {
        $r = Invoke-Tool @('-QuotaJson')
        if ($r.Code -ne 0 -or -not $r.Out.Trim()) { Note-Visible ('读不到限额快照：' + ($r.Out + $r.Err).Trim()); return }
        $q = $r.Out | ConvertFrom-Json
        $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.重置epoch).LocalDateTime
        if ($reset -le (Get-Date)) {
            Note-Visible ('快照里的重置时间（{0}）已经过去，快照较旧（{1}）。先在桌面端活动一下刷新快照，再点本按钮。' -f $reset.ToString('MM-dd HH:mm'), $q.快照时间)
            return
        }
        $script:dtpTime.Value = $reset.AddMinutes(5)
        Note ('已填入限额恢复时间：{0}（窗口重置 {1} + 5 分钟缓冲）。' -f $script:dtpTime.Value.ToString('yyyy-MM-dd HH:mm'), $reset.ToString('MM-dd HH:mm:ss'))
        Note ('快照时间 {0}：5 小时窗口已用 {1}%，周窗口已用 {2}%。' -f $q.快照时间, $q.已用百分比, $q.周已用百分比)
        if (-not $q.达到限额) { Note '当前尚未达到限额；若在本窗口内用到限额，恢复时间就是上面这个重置时刻。' }
    } catch { Note-Visible ('读取限额快照出错：' + $_.Exception.Message) }
    finally { $script:form.UseWaitCursor = $false }
})

$script:hSchedule = {
    $vals = Get-FormInputs $true
    if (-not $vals) { return }
    $script:LastScheduleOk = $false
    # 同会话已有待执行任务时先询问：同时跑两个续跑会撞锁
    $id8 = $vals.Id.Substring(0, 8)
    $rt = Invoke-Tool @('-TasksJson')
    if ($rt.Code -eq 0 -and $rt.Out.Trim()) {
        $dup = @(($rt.Out | ConvertFrom-Json) | Where-Object { [string]$_.任务名 -match ('_' + $id8 + '$') })
        if ($dup.Count -gt 0 -and -not $SmokeTest) {
            $names = ($dup | ForEach-Object { [string]$_.任务名 }) -join '、'
            $ans = [System.Windows.Forms.MessageBox]::Show(('该会话已有待执行任务：{0}。' -f $names) + "`n" + '同一会话同时跑两个续跑会撞锁，后到者会失败。仍要登记？', '已有同会话任务', 'YesNo', 'Warning', 'Button2')
            if ($ans -ne 'Yes') { return }
        }
    }
    $script:form.UseWaitCursor = $true
    try {
        $sargs = @('-Session', $vals.Id, '-At', $vals.At, '-Mode', $vals.Mode, '-Message', $vals.Message)
        if ($script:chkWake.Checked) { $sargs += '-WakeToRun' }
        $r = Invoke-Tool $sargs
        if ($r.Code -ne 0) {
            Note ('登记失败：' + ($r.Out + $r.Err).Trim()) $true
        } else {
            $script:LastScheduleOk = $true
            Note ('已登记：{0} 向会话「{1}」发送「{2}」，时间 {3}。' -f $script:cboMode.Text, (Get-SelectedSessionName), $vals.Message, $vals.At)
            Note '执行前 5 分钟会自动关闭 Codex 桌面端（未发送的输入会丢失，正在运行的其他任务会被中断）。'
            Note '到点后自动执行，电脑需保持开机并登录；执行完任务自动删除，结果看下方运行记录。'
            Save-Settings
            Update-TaskList
            # 登记完估算到点时能否发送，提前发现「到点却发不出去」的问题
            if (-not $SmokeTest) { $null = Show-PreCheck -ForScheduled }
        }
    } catch { Note ('登记出错：' + $_.Exception.Message) $true }
    finally { $script:form.UseWaitCursor = $false }
}
$btnSchedule.Add_Click($script:hSchedule)

$script:hNow = {
    $vals = Get-FormInputs $false
    if (-not $vals) { return }
    $name = Get-SelectedSessionName
    $ask = '马上在后台向会话「{0}」发送「{1}」并等它跑完。这会立即消耗 Codex 额度。确定吗？' -f $name, $vals.Message
    $ans = [System.Windows.Forms.MessageBox]::Show($ask, '确认立即执行', 'YesNo', 'Question', 'Button2')
    if ($ans -ne 'Yes') { return }
    if ($script:nowProc -and -not $script:nowProc.HasExited) { Note '已有一个立即执行任务在跑，等它结束再试。' $true; return }
    try {
        if (-not (Test-Path -LiteralPath $script:LogDir)) { New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:PwshExe
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = Split-Path -Parent $script:ToolPath
        foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:ToolPath, '-Now', '-Session', $vals.Id, '-Mode', $vals.Mode,
                '-Message', $vals.Message, '-LogDir', $script:LogDir)) { [void]$psi.ArgumentList.Add($a) }
        $script:nowStart = Get-Date
        $script:nowLog = $null
        $script:nowReader = $null
        $script:nowProc = [Diagnostics.Process]::Start($psi)
        $script:nowVals = $vals
        Note ('已在后台开始：向会话「{0}」发送「{1}」。不弹窗口，过程显示在下方；关闭本界面不会中断它。' -f $name, $vals.Message)
        Note '开始前会自动做运行前自检，不通过就不发送。'
        $script:timerNow.Start()
        Sync-RunTimer
    } catch { Note ('启动失败：' + $_.Exception.Message) $true }
}
# 后台「立即执行」的日志跟踪：子进程不弹窗口，这里实时读取它写的日志文件
function Update-NowTail {
    if (-not $script:nowProc) { return }
    try {
        if (-not $script:nowLog) {
            $earliest = $script:nowStart.AddSeconds(-2)
            $cand = @(Get-ChildItem -LiteralPath $script:LogDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $earliest -and $_.Name -notlike '*_SelfTest*' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
            if ($cand.Count -gt 0) {
                $script:nowLog = $cand[0].FullName
                $fs = New-Object System.IO.FileStream($script:nowLog, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                $script:nowReader = New-Object System.IO.StreamReader($fs, [Text.Encoding]::UTF8)
            } elseif (((Get-Date) - $script:nowStart).TotalSeconds -gt 60) {
                $script:timerNow.Stop()
                Note '60 秒内没有看到日志文件产生，请检查日志目录。' $true
                return
            }
        }
        $fresh = ''
        if ($script:nowReader) { $fresh = $script:nowReader.ReadToEnd() }
        if ($fresh.Length -gt 0) { Add-Output $fresh ([Drawing.Color]::DimGray) }
        if ($script:nowProc.HasExited) {
            $script:timerNow.Stop()
            if ($script:nowReader) { $script:nowReader.Dispose(); $script:nowReader = $null }
            $code = $script:nowProc.ExitCode
            if ($code -eq 3) { Note '运行前自检未通过，没有发送。原因见上方日志。' $true }
            elseif ($code -ne 0) { Note ('后台任务已结束，但没有成功（退出码 {0}）。原因见上方日志。' -f $code) $true }
            else { Note ('后台任务已运行完成（退出码 0）。' -f $code) }
            # 因桌面端占用而没发送时：询问是否现在退出桌面端
            if ($code -ne 0 -and $script:nowLog -and (Test-Path -LiteralPath $script:nowLog)) {
                $lt = ''
                try { $lt = Get-Content -LiteralPath $script:nowLog -Raw -Encoding UTF8 } catch { }
                if ($lt -match 'active writer|thread-store conflict|被其他程序占用') { [void](Offer-QuitDesktop '立即执行没有发送') }
            }
            $last = $script:nowLog -replace '\.log$', '.last-message.txt'
            Set-ReplyContent $script:nowLog
            if (Test-Path -LiteralPath $last) {
                $text = (Get-Content -LiteralPath $last -Raw -Encoding UTF8)
                if ($text -and $text.Trim()) {
                    Note ('Codex 最后一条回复（完整内容在 {0}）：' -f $last)
                    $body = $text.Trim()
                    if ($body.Length -gt 1500) { $body = $body.Substring(0, 1500) + '…' }
                    Note $body
                }
            }
            $script:nowProc = $null
            $null = Update-RunStatus
        }
    } catch { $script:timerNow.Stop(); Note ('读取后台日志出错：' + $_.Exception.Message) $true }
}
$script:timerNow = New-Object System.Windows.Forms.Timer
$script:timerNow.Interval = 1000
$script:timerNow.Add_Tick({ Update-NowTail })
$script:nowProc = $null
$script:nowLog = $null
$script:nowReader = $null
$script:nowStart = [datetime]::MinValue
$script:nowVals = $null
$btnNow.Add_Click($script:hNow)
Trace '按钮「立即执行」已绑定'

$btnSelfTest.Add_Click({
    Trace '自检按钮处理逻辑被触发'
    $script:form.UseWaitCursor = $true
    try {
        $r = Invoke-Tool @('-SelfTest')
        if ($r.Code -ne 0) { Note ('自检登记失败：' + ($r.Out + $r.Err).Trim()) $true }
        else { Note ('定时触发测试任务已登记，1 分钟后触发，不调用 Codex、不耗额度。' + $r.Out.Trim()) }
        Update-TaskList
    } catch { Note ('自检出错：' + $_.Exception.Message) $true }
    finally { $script:form.UseWaitCursor = $false }
})
Trace '按钮「自检」已绑定'
$btnTasks.Add_Click({
    $script:form.UseWaitCursor = $true
    try { Update-TaskList; Note ('当前待执行任务 {0} 个。' -f $script:lvTasks.Items.Count) }
    finally { $script:form.UseWaitCursor = $false }
})

$btnCancel.Add_Click({
    if ($script:lvTasks.SelectedItems.Count -eq 0) { Note '请先在任务列表里选中一个任务。' $true; return }
    $name = [string]$script:lvTasks.SelectedItems[0].Tag
    if (-not $name) { Note '这一行是执行记录，任务已自动删除，没有可取消的任务。'; return }
    try {
        $r = Invoke-Tool @('-Cancel', '-TaskName', $name)
        if ($r.Code -ne 0) { Note ('取消失败：' + ($r.Out + $r.Err).Trim()) $true }
        else {
            Note ('已取消任务：{0}' -f $name)
            if (([string]$r.Out) -match 'CodexContinueQuit_') { Note '配套的「执行前关闭桌面端」任务已一起取消。' }
        }
    } catch { Note ('取消出错：' + $_.Exception.Message) $true }
    Update-TaskList
})

$btnLogs.Add_Click({
    if (-not (Test-Path -LiteralPath $script:LogDir)) { New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null }
    Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:LogDir)
})

# 运行记录：有任务在跑时每隔几秒刷新一次，结束后提示结果
$script:anyRunning = $false
$script:runningKeys = @()
$script:runningSeen = $false
$script:timerRuns = New-Object System.Windows.Forms.Timer
$script:timerRuns.Interval = 8000
$script:timerRuns.Add_Tick({
    $script:timerRuns.Stop()
    if ($SmokeTest) { $script:smokeTickSeen = $true }
    if ($script:ToolBusy) { return }   # 消息泵期间不嵌套刷新
    try {
        if ($script:anyRunning) { $null = Update-RunStatus }
        Update-TaskList
    } catch { }
})
$btnRuns.Add_Click({
    $script:form.UseWaitCursor = $true
    try {
        $rows = @(Update-RunStatus)
        if ($rows.Count -eq 0) { Note '还没有执行记录。' } else { Note ('已刷新运行记录，共 {0} 条。' -f $rows.Count) }
    } finally { $script:form.UseWaitCursor = $false }
})
$btnPreCheck.Add_Click({
    $res = Show-PreCheck
    if ($res -and -not $res.通过) {
        $lock = @($res.检查项 | Where-Object { $_.名称 -eq '会话占用' -and $_.结果 -eq '不通过' })
        if ($lock.Count -gt 0 -and (Offer-QuitDesktop '运行前自检未通过')) { $null = Show-PreCheck }
    }
})
$btnUnreadView.Add_Click({
    if (-not $script:UnreadRow) { return }
    $log = [string]$script:UnreadRow.日志
    for ($i = 0; $i -lt $script:lvRuns.Items.Count; $i++) {
        if ([string]$script:lvRuns.Items[$i].Tag -eq $log) { $script:lvRuns.Items[$i].Selected = $true; break }
    }
    Show-OutputWindow
    Mark-RunSeen $log
})
$btnUnreadIgnore.Add_Click({
    if ($script:UnreadRow) { Mark-RunSeen ([string]$script:UnreadRow.日志) }
})
$btnUnreadRetry.Add_Click({
    # 一键重排：选中未读结果的会话，时间取限额恢复时间（快照有效时）否则 +30 分钟，再走登记逻辑
    if (-not $script:UnreadRow) { return }
    $log = [string]$script:UnreadRow.日志
    $id8 = ''
    if ([IO.Path]::GetFileName($log) -match '_([0-9a-f]{8})\.log$') { $id8 = $Matches[1] }
    $hit = @($script:AllRows | Where-Object { $_.ID.StartsWith($id8, [StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
    if (-not $hit) { Note-Visible '找不到未读结果对应的会话，无法重排。' '一键重排'; return }
    for ($i = 0; $i -lt $script:cboSessions.Items.Count; $i++) {
        if ($script:cboSessions.Items[$i].Id -eq $hit.ID) { $script:cboSessions.SelectedIndex = $i; break }
    }
    $when = (Get-Date).AddMinutes(30)
    $rq = Invoke-Tool @('-QuotaJson')
    if ($rq.Code -eq 0 -and $rq.Out.Trim()) {
        $q = $rq.Out | ConvertFrom-Json
        $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.重置epoch).LocalDateTime
        if ($reset -gt (Get-Date)) { $when = $reset.AddMinutes(5) }
    }
    $script:dtpTime.Value = $when.AddSeconds(-$when.Second)
    Note ('一键重排：会话「{0}」，时间 {1}。' -f $hit.名称, $script:dtpTime.Value.ToString('yyyy-MM-dd HH:mm'))
    & $script:hSchedule
    if ($script:LastScheduleOk) { Mark-RunSeen $log }
})
$btnShowOut.Add_Click({ Show-OutputWindow })
$btnDelRun.Add_Click({
    if ($script:lvRuns.SelectedItems.Count -eq 0) { Note '请先在运行记录里选中一条。' $true; return }
    $log = [string]$script:lvRuns.SelectedItems[0].Tag
    $ans = [System.Windows.Forms.MessageBox]::Show(('删除这条运行记录及其日志文件？' + "`n" + $log), '删除记录', 'YesNo', 'Question', 'Button2')
    if ($ans -ne 'Yes') { return }
    foreach ($p in @($log, ($log -replace '\.log$', '.last-message.txt'))) {
        if ($p -and (Test-Path -LiteralPath $p)) { Remove-Item -LiteralPath $p -Force }
    }
    Note ('已删除记录：' + [IO.Path]::GetFileName($log))
    $null = Update-RunStatus
    Update-TaskList
})
$btnClearRuns.Add_Click({
    $files = @(Get-ChildItem -LiteralPath $script:LogDir -File -Filter '*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{8}-\d{6}_[0-9a-f]{8}\.log$' })
    if ($files.Count -eq 0) { Note '没有可清空的运行记录。'; return }
    $ans = [System.Windows.Forms.MessageBox]::Show(('清空全部 {0} 条运行记录及其日志、回复文件？此操作不可恢复。' -f $files.Count), '清空记录', 'YesNo', 'Warning', 'Button2')
    if ($ans -ne 'Yes') { return }
    foreach ($f in $files) {
        Remove-Item -LiteralPath $f.FullName -Force
        $last = $f.FullName -replace '\.log$', '.last-message.txt'
        if (Test-Path -LiteralPath $last) { Remove-Item -LiteralPath $last -Force }
    }
    Note ('已清空 {0} 条运行记录。' -f $files.Count)
    $null = Update-RunStatus
    Update-TaskList
})
$script:lvRuns.Add_DoubleClick({
    if ($script:lvRuns.SelectedItems.Count -eq 0) { return }
    $log = [string]$script:lvRuns.SelectedItems[0].Tag
    if ($log -and (Test-Path -LiteralPath $log)) { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"{0}"' -f $log) }
})
# 单击一条运行记录：在输出窗口中显示它的日志内容
$script:suppressRunSel = $false
$script:lvRuns.Add_SelectedIndexChanged({
    if ($script:suppressRunSel) { return }
    if ($script:lvRuns.SelectedItems.Count -eq 0) { return }
    $log = [string]$script:lvRuns.SelectedItems[0].Tag
    if (-not $log -or -not (Test-Path -LiteralPath $log)) { return }
    try {
        $fs = New-Object System.IO.FileStream($log, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        if ($fs.Length -gt 200KB) { [void]$fs.Seek(-200KB, [IO.SeekOrigin]::End) }
        $sr = New-Object System.IO.StreamReader($fs, [Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd(); $sr.Dispose(); $fs.Dispose()
        [void]$script:OutBuffer.Clear()
        if ($script:outBox.IsHandleCreated) { $script:outBox.Clear() }
        Add-Output ('查看日志：' + $log + "`r`n") ([Drawing.Color]::FromArgb(40, 40, 40))
        Add-Output ($text.TrimEnd() + "`r`n") $script:clrSub
        Set-ReplyContent $log
        Show-OutputWindow
    } catch { Note ('读取日志出错：' + $_.Exception.Message) $true }
})
Trace '按钮「运行前自检」「刷新运行状态」已绑定'

# ---------------------------------------------------------------- 启动
Set-QuickTime 30
$form.Add_Shown({
    Trace '窗口已显示事件开始'
    $script:smokeStep = '窗口已显示'
    Set-QuickTime 30
    Note '已就绪：选中会话，设置时间和权限，然后点「登记定时任务」。'
    $script:smokeStep = '读取会话列表'
    Refresh-Sessions
    Restore-Settings
    $script:smokeStep = '读取任务列表'
    Update-TaskList
    $script:smokeStep = '读取运行记录'
    $null = Update-RunStatus
    $script:smokeStep = '启动流程完成'
    if (-not $SmokeTest) {
        # 启动时按保留天数自动清理超期日志
        $rc = Invoke-Tool @('-CleanLogs', '-RetainDays', ([string]$script:numRetain.Value))
        if ($rc.Code -eq 0 -and $rc.Out -match '已清理 (\d+)') {
            if ([int]$Matches[1] -gt 0) { Note ('已自动清理 {0} 个超过保留天数的日志文件。' -f $Matches[1]) }
        }
    }
})

if ($SmokeTest) {
    # 冒烟测试：窗口透明并移到屏幕外，加载数据、完成首次绘制后截图，不打扰桌面
    $form.Opacity = 0
    $form.ShowInTaskbar = $false
    $form.StartPosition = 'Manual'
    $form.Location = New-Object System.Drawing.Point(-5000, -5000)
    $script:smokeShot = $SmokeTest
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 1200
    $timer.Add_Tick({
        $timer.Stop()
        try {
            if ($script:cboSessions.Items.Count -gt 0) { $script:cboSessions.SelectedIndex = 0 }
            Note '这是界面冒烟测试的输出，用来确认中文显示正常。'
            # 实测「登记定时任务」按钮逻辑：登记一个 30 分钟后的任务，确认后立即取消，不会真的执行
            # 只取消本次测试新登记的任务。测试前先记下已有任务，那些是用户自己的，绝不能动
            $script:smokeTasks = @()
            $script:smokeKept = -1
            try {
                $script:smokeStep = '记录测试前已有任务'
                $before = @()
                $r0 = Invoke-Tool @('-TasksJson')
                if ($r0.Code -eq 0) {
                    if ($r0.Out.Trim()) { $before = @(($r0.Out | ConvertFrom-Json) | ForEach-Object { $_.任务名 }) }
                } else { throw ('读不到已有任务列表，为避免误删，跳过登记测试：' + ($r0.Out + $r0.Err).Trim()) }
                $script:smokeStep = '调用登记逻辑'
                & $script:hSchedule
                $script:smokeStep = '读取任务列表'
                $r = Invoke-Tool @('-TasksJson')
                if ($r.Code -eq 0 -and $r.Out.Trim()) { $script:smokeTasks = @(($r.Out | ConvertFrom-Json) | ForEach-Object { $_.任务名 } | Where-Object { $before -notcontains $_ }) }
                $script:smokeKept = $before.Count
                $script:smokeRegistered = $script:smokeTasks.Count
                $script:smokeStep = '取消任务'
                foreach ($n in $script:smokeTasks) { $null = Invoke-Tool @('-Cancel', '-TaskName', $n) }
                $script:smokeStep = '刷新任务列表'
                Update-TaskList
                $tagged = @($script:lvTasks.Items | Where-Object { $_.Tag }).Count
                Note ('冒烟测试：登记了 {0} 个任务，已全部取消，剩余 {1} 个（测试前已有的 {2} 个任务未动）。' -f $script:smokeRegistered, $tagged, $script:smokeKept)
            } catch { Note ('冒烟测试登记环节出错：' + $_.Exception.Message) $true; $script:smokeRegistered = -1 }
            # 实测「运行前自检」按钮逻辑：不调用 Codex、不消耗额度，只记录结果数量
            $script:smokeStep = '运行前自检'
            $script:smokePreCount = -1
            $script:smokePrePassed = '未执行'
            try {
                if ($script:cboSessions.Items.Count -gt 0) { $script:cboSessions.SelectedIndex = 0 }
                $pre = Show-PreCheck
                if ($pre) { $script:smokePreCount = @($pre.检查项).Count; $script:smokePrePassed = [string]$pre.通过 }
            } catch { Note ('冒烟测试自检环节出错：' + $_.Exception.Message) $true }
            $script:smokeStep = '刷新运行记录'
            try { $null = Update-RunStatus; $script:smokeRunRows = $script:lvRuns.Items.Count } catch { Note ('冒烟测试运行记录环节出错：' + $_.Exception.Message) $true; $script:smokeRunRows = -1 }
            # 实测「立即执行」的后台日志跟踪：用假进程分几次写日志来模拟 Codex，不消耗额度
            $script:smokeStep = '后台日志跟踪'
            try {
                $script:LogDir = Join-Path (Split-Path -Parent $script:smokeShot) 'gui-smoke-logs'
                New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
                $fakeLog = Join-Path $script:LogDir ('{0}_fake.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
                $fakeLast = $fakeLog -replace '\.log$', '.last-message.txt'
                $fakeCmd = "Start-Sleep -Milliseconds 1500; Set-Content -LiteralPath '{0}' -Value 'header line'; Start-Sleep -Milliseconds 1500; Add-Content -LiteralPath '{0}' -Value 'body line 中文输出'; Set-Content -LiteralPath '{1}' -Value '这是最后一条回复'; Start-Sleep -Milliseconds 1500" -f $fakeLog.Replace("'", "''"), $fakeLast.Replace("'", "''")
                $fpsi = New-Object System.Diagnostics.ProcessStartInfo
                $fpsi.FileName = $script:PwshExe
                $fpsi.UseShellExecute = $false
                $fpsi.CreateNoWindow = $true
                foreach ($a in @('-NoProfile', '-Command', $fakeCmd)) { [void]$fpsi.ArgumentList.Add($a) }
                $script:nowStart = Get-Date
                $script:nowLog = $null
                $script:nowReader = $null
                $script:nowProc = [Diagnostics.Process]::Start($fpsi)
                $script:timerNow.Start()
                $deadline = (Get-Date).AddSeconds(20)
                while ($script:nowProc -and (Get-Date) -lt $deadline) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 150 }
                [System.Windows.Forms.Application]::DoEvents()
                $script:timerNow.Stop()
                $script:smokeTailDone = ($null -eq $script:nowProc)
                $script:smokeTailText = $script:OutBuffer.ToString().Contains('body line 中文输出') -and $script:OutBuffer.ToString().Contains('这是最后一条回复')
            } catch { Note ('冒烟测试后台跟踪出错：' + $_.Exception.Message) $true; $script:smokeTailDone = $false; $script:smokeTailText = $false }
            # 实测「日志保留清理」：在冒烟日志目录里放一旧一新两个文件，只应删旧的
            $script:smokeStep = '日志保留清理'
            $script:smokeRetain = $false
            try {
                $oldLog = Join-Path $script:LogDir ('{0}_oldfake.log' -f (Get-Date).AddDays(-40).ToString('yyyyMMdd-HHmmss'))
                Set-Content -LiteralPath $oldLog -Value 'old' -Encoding UTF8
                (Get-Item -LiteralPath $oldLog).LastWriteTime = (Get-Date).AddDays(-40)
                $newLog = Join-Path $script:LogDir ('{0}_newfake.log' -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
                Set-Content -LiteralPath $newLog -Value 'new' -Encoding UTF8
                $rc2 = Invoke-Tool @('-CleanLogs', '-RetainDays', '30', '-LogDir', $script:LogDir)
                $script:smokeRetain = ($rc2.Code -eq 0) -and (-not (Test-Path -LiteralPath $oldLog)) -and (Test-Path -LiteralPath $newLog)
            } catch { }
            # 实测「最后回复」页：后台跟踪结束后回复页应显示假回复内容
            $script:smokeReply = $script:replyBox.Text.Contains('这是最后一条回复')
            # 实测「自动刷新」计时器：模拟一次在跑状态，等它触发一次；新逻辑下有待执行任务时计时器会慢速常开
            $script:smokeStep = '运行记录自动刷新'
            $script:smokeTickSeen = $false
            try {
                $script:anyRunning = $true
                $script:timerRuns.Start()
                $deadline = (Get-Date).AddSeconds(10)
                while (-not $script:smokeTickSeen -and (Get-Date) -lt $deadline) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 150 }
                [System.Windows.Forms.Application]::DoEvents()
                $script:anyRunning = $false
                $script:timerRuns.Stop()
            } catch { Note ('冒烟测试自动刷新出错：' + $_.Exception.Message) $true }
            # 实测「单击运行记录查看日志」：选中第一条记录，下方输出应显示日志内容
            $script:smokeStep = '查看日志联动'
            $script:smokeLogView = $false
            try {
                if ($script:lvRuns.Items.Count -gt 0) {
                    $script:lvRuns.Items[0].Selected = $true
                    $script:smokeLogView = $script:OutBuffer.ToString().Contains('查看日志：')
                }
            } catch { Note ('冒烟测试查看日志环节出错：' + $_.Exception.Message) $true }
            # 实测「限额恢复时间」按钮的数据源：只读快照，不消耗额度
            $script:smokeStep = '限额快照'
            $script:smokeQuota = '无'
            try {
                $rq = Invoke-Tool @('-QuotaJson')
                if ($rq.Code -eq 0 -and $rq.Out.Trim()) { $script:smokeQuota = '有' }
            } catch { }
            # 真实点击「限额恢复时间」，验证时间框被填值（随后恢复原值）
            $script:smokeQuotaFill = '未填'
            $oldTime = $script:dtpTime.Value
            try {
                $btnQuota.PerformClick()
                if ($script:dtpTime.Value -ne $oldTime) { $script:smokeQuotaFill = $script:dtpTime.Value.ToString('MM-dd HH:mm') }
            } catch { }
            $script:dtpTime.Value = $oldTime
            $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
            $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
            $bmp.Save($script:smokeShot, [Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        } catch { Write-Output ('截图失败：' + $_.Exception.Message) }
        $script:smokeDone = $true
        $taggedNow = @($script:lvTasks.Items | Where-Object { $_.Tag }).Count
        $diag = '会话数={0} | 任务数={1} | 时间控件 Value={2} | Text={3} | 登记={4} | 剩余任务={5} | 后台跟踪结束识别={6} | 输出与回复已显示={7} | 测试前已有任务={8} | 列表剩余={9} | 自检项数={10} | 自检通过={11} | 运行记录行数={12}' -f $script:cboSessions.Items.Count, $taggedNow,
            $script:dtpTime.Value.ToString('HH:mm:ss'), $script:dtpTime.Text, $script:smokeRegistered, $taggedNow, $script:smokeTailDone, $script:smokeTailText, $script:smokeKept, $taggedNow,
            $script:smokePreCount, $script:smokePrePassed, $script:smokeRunRows
        $progTexts = @($script:lvTasks.Items | ForEach-Object { $_.SubItems[1].Text }) -join '/'
        $diag += ' | 自动刷新已触发={0} | 触发后计时器已停={1} | 进度列={2} | 单击看日志={3} | 限额快照={4} | 按钮填值={5} | 未读横幅={6} | 唤醒勾选={7} | 回复页={8} | 保留清理={9}' -f $script:smokeTickSeen, (-not $script:timerRuns.Enabled), $progTexts, $script:smokeLogView, $script:smokeQuota, $script:smokeQuotaFill, $script:lblUnread.Text, $script:chkWake.Checked, $script:smokeReply, $script:smokeRetain
        Set-Content -LiteralPath ($script:smokeShot + '.txt') -Value $diag -Encoding UTF8
        $form.Close()
    })
    $form.Add_Shown({ $timer.Start() })
    $script:smokeStep = '启动'
    Trace '即将进入消息循环'
    try {
        [System.Windows.Forms.Application]::Run($form)
    } catch {
        $info = '步骤={0} | 消息={1} | 目标={0} | 类别={2}' -f $script:smokeStep, $_.Exception.Message, $_.CategoryInfo.Category
        $info += "`n目标名=" + $_.CategoryInfo.TargetName + " | 位置=" + $_.InvocationInfo.PositionMessage
        $info += "`n堆栈=" + $_.ScriptStackTrace
        try { Set-Content -LiteralPath ($script:smokeShot + '.err.txt') -Value $info -Encoding UTF8 } catch { }
    }
    exit 0
}

# 用隐藏启动器启动时，窗口第一次显示会沿用「隐藏」的起始状态，所以窗口出现后再显示一次并置于前台
Add-Type -Namespace CodexContinue -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
'@
$form.Add_FormClosing({ if (-not $SmokeTest) { Save-Settings } })
$form.Add_Shown({
    if (-not $SmokeTest) { Fit-WorkingArea }
    [void][CodexContinue.Win]::ShowWindow($form.Handle, 5)
    $form.Activate()
    [void][CodexContinue.Win]::SetForegroundWindow($form.Handle)
})

[System.Windows.Forms.Application]::Run($form)
