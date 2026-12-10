<#
.SYNOPSIS
    定时向指定 Codex 会话发送提示词（默认“继续任务”），底层调用官方命令 codex exec resume。

.DESCRIPTION
    适用场景：Codex 因 5 小时限额中断任务，你算好限额恢复时间后，
    让本工具在该时间自动对该会话发送“继续任务”。
    前提：电脑保持开机、当前用户保持登录。不需要管理员权限。
    续跑权限默认沿用该会话上一次的权限（例如完全访问）。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -List
    列出最近的会话（名称、ID、最近活动时间）。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Session "解析 CloudDrive" -At "04:30"
    在最近的 04:30（已过则为明天）向名称匹配的会话发送“继续任务”。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Session "<会话ID>" -At "2026-12-02 04:30" -Message "继续任务，从上次中断的地方接着做" -Mode WorkspaceWrite
    指定完整时间、自定义提示词、指定权限模式。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Session "解析 CloudDrive" -Now
    立即执行（前台可见输出，适合第一次实测）。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Tasks
    查看待执行的续跑任务。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Cancel -TaskName CodexContinue_20261202_0430_01a22c1c
    取消某个任务。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -SelfTest
    定时触发测试：1 分钟后触发一次空的计划任务（不调用 Codex），验证本机能否按时触发。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Session "解析 CloudDrive" -PreCheck
    运行前自检（不调用 Codex、不耗额度）：检查会话是否被占用、是否已有续跑在跑、桌面端是否在运行、网络出口是否被拦截。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -Runs
    查看最近的执行记录及结果：运行中、已完成、未通过自检、失败、已中断，并给出原因。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -QuitDesktop
    立即关闭 Codex 桌面端（先请求正常退出，退不出再强制结束），释放它对会话的占用。登记定时任务时会自动安排在执行前 5 分钟做这件事。

.EXAMPLE
    .\Invoke-CodexContinue.ps1 -AddQuit -TaskName CodexContinue_20261208_1725_01a240f2
    给一个已登记的定时任务补上「执行前 5 分钟关闭桌面端」的配套任务。

.NOTES
    每次执行（定时或立即）前都会自动做运行前自检，不通过时不发送，原因写进日志。
    登记定时任务时会同时登记一个配套任务：执行前 5 分钟关闭 Codex 桌面端。取消任务时两者一起取消。
    退出码约定：0 正常结束；3 运行前自检未通过；其他为 Codex 异常退出。
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [string]$Session,
    [string]$At,
    [Parameter(ParameterSetName = 'Schedule')]
    [switch]$Schedule,
    [Parameter(ParameterSetName = 'Now')]
    [switch]$Now,
    [Parameter(ParameterSetName = 'List')]
    [switch]$List,
    [int]$Top = 15,
    [Parameter(ParameterSetName = 'Tasks')]
    [switch]$Tasks,
    [Parameter(ParameterSetName = 'List')]
    [switch]$ListJson,
    [Parameter(ParameterSetName = 'Tasks')]
    [switch]$TasksJson,
    [Parameter(ParameterSetName = 'Cancel')]
    [Parameter(Mandatory = $true, ParameterSetName = 'Run')]
    [Parameter(Mandatory = $true, ParameterSetName = 'Ping')]
    [Parameter(ParameterSetName = 'Quit')]
    [Parameter(Mandatory = $true, ParameterSetName = 'AddQuit')]
    [string]$TaskName,
    [Parameter(ParameterSetName = 'Cancel')]
    [Parameter(ParameterSetName = 'AddQuit')]
    [switch]$Cancel,
    [Parameter(Mandatory = $true, ParameterSetName = 'Quit')]
    [switch]$QuitDesktop,
    [Parameter(Mandatory = $true, ParameterSetName = 'AddQuit')]
    [switch]$AddQuit,
    [Parameter(ParameterSetName = 'SelfTest')]
    [switch]$SelfTest,
    [Parameter(Mandatory = $true, ParameterSetName = 'PreCheck')]
    [switch]$PreCheck,
    [Parameter(ParameterSetName = 'PreCheck')]
    [switch]$Json,
    [Parameter(ParameterSetName = 'PreCheck')]
    [switch]$AssumeDesktopClosed,
    [Parameter(ParameterSetName = 'Runs')]
    [switch]$Runs,
    [Parameter(ParameterSetName = 'Runs')]
    [switch]$RunsJson,
    [switch]$Quota,
    [switch]$QuotaJson,
    [switch]$StateJson,
    [switch]$WakeToRun,
    [switch]$LoadOnly,
    [switch]$CleanLogs,
    [int]$RetainDays = 30,
    [ValidateSet('Inherit', 'FullAccess', 'WorkspaceWrite', 'ReadOnly')]
    [string]$Mode = 'Inherit',
    [string]$Message = '继续任务',
    [Parameter(Mandatory = $true, ParameterSetName = 'Run')]
    [switch]$Run,
    [Parameter(Mandatory = $true, ParameterSetName = 'Ping')]
    [switch]$Ping,
    [string]$LogDir,
    [string]$CodexExe
)

# ---------------------------------------------------------------- 基础设置
$script:TaskPrefix = 'CodexContinue_'
# 配套任务：执行前若干分钟关闭 Codex 桌面端，释放它对会话的占用
$script:QuitTaskPrefix = 'CodexContinueQuit_'
$script:QuitLeadMinutes = 5
$script:SelfPath = $MyInvocation.MyCommand.Path
if (-not $LogDir) { $LogDir = Join-Path (Split-Path -Parent $script:SelfPath) 'logs' }
$script:CodexHome = $env:CODEX_HOME
if (-not $script:CodexHome) { $script:CodexHome = Join-Path $env:USERPROFILE '.codex' }
$script:IdRx = [regex]'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
$script:RolloutRx = [regex]'rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-(?<id>[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})'
$script:ModeLabel = @{
    FullAccess     = '完全访问（跳过审批和沙箱）'
    WorkspaceWrite = '可写工作区（无需审批）'
    ReadOnly       = '只读'
}

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Fail([string]$Text) { throw $Text }
# 被其他程序以子进程方式调用并捕获输出时，保证中文不乱码
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------- Codex 相关
function Resolve-CodexExe {
    if ($CodexExe) { return $CodexExe }
    # 优先：正在运行的桌面端内置 codex.exe（与会话写入版本一致）
    $running = Get-Process -Name 'codex' -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty Path -ErrorAction SilentlyContinue |
        Where-Object { $_ -and ($_ -like '*OpenAI.Codex*') } | Select-Object -First 1
    if ($running) { return $running }
    # 其次：桌面端安装包内置的 codex.exe
    try {
        $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction Stop | Sort-Object Version -Descending | Select-Object -First 1
        if ($pkg) {
            $p = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
            if (Test-Path -LiteralPath $p) { return $p }
        }
    } catch { }
    # 最后：PATH 里的 npm 版 codex
    $cmd = Get-Command 'codex.exe', 'codex.cmd' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    Fail '找不到 codex 程序。请先安装 Codex 桌面版或命令行版（npm install -g @openai/codex）。'
}

function Get-SessionIndex {
    $file = Join-Path $script:CodexHome 'session_index.jsonl'
    if (-not (Test-Path -LiteralPath $file)) { return }
    Get-Content -LiteralPath $file -Encoding UTF8 | Where-Object { $_.Trim().Length -gt 0 } | ForEach-Object {
        try { $_ | ConvertFrom-Json } catch { }
    }
}

function Get-LatestIndex {
    $map = @{}
    foreach ($e in @(Get-SessionIndex)) { $map[$e.id] = $e }   # 同一 ID 多行时取最后一行（最新名称）
    return $map
}

function Get-AllRollouts {
    $root = Join-Path $script:CodexHome 'sessions'
    if (-not (Test-Path -LiteralPath $root)) { return }
    Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue
}

function Resolve-Session([string]$Query) {
    $latest = Get-LatestIndex
    if ($Query -match $script:IdRx) {
        $id = $Query.ToLower()
    } else {
        $hits = @($latest.Values | Where-Object { $_.thread_name -eq $Query })
        if ($hits.Count -ne 1) {
            $hits = @($latest.Values | Where-Object { $_.thread_name -and $_.thread_name.IndexOf($Query, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        }
        if ($hits.Count -eq 0) { Fail ('没有找到名称包含「{0}」的会话。用 -List 查看全部会话。' -f $Query) }
        if ($hits.Count -gt 1) {
            $list = ($hits | ForEach-Object { '  - ' + $_.thread_name }) -join "`n"
            Fail (('「{0}」匹配到多个会话，请写得更具体一些：' -f $Query) + "`n" + $list)
        }
        $id = $hits[0].id
    }
    $rollout = @(Get-AllRollouts | Where-Object { $_.Name.IndexOf($id, [StringComparison]::OrdinalIgnoreCase) -ge 0 } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1)
    if ($rollout.Count -eq 0) { Fail "会话 $id 没有找到记录文件（可能已被归档）。" }
    $name = '(未命名)'
    if ($latest.ContainsKey($id)) { $name = $latest[$id].thread_name }
    return [pscustomobject]@{ Id = $id; Name = $name; Rollout = $rollout[0].FullName; LastActive = $rollout[0].LastWriteTime }
}

function Get-ThreadContext([string]$Rollout) {
    $ctx = [pscustomobject]@{ Cwd = $null; ApprovalPolicy = $null; SandboxType = $null }
    try {
        $meta = Get-Content -LiteralPath $Rollout -TotalCount 1 -Encoding UTF8 | ConvertFrom-Json
        if ($meta.payload.cwd) { $ctx.Cwd = [string]$meta.payload.cwd }
    } catch { }
    try {
        $tcLine = Select-String -LiteralPath $Rollout -Pattern '"type":"turn_context"' -Encoding UTF8 | Select-Object -Last 1
        if ($tcLine) {
            $tc = ($tcLine.Line | ConvertFrom-Json).payload
            if ($tc.cwd) { $ctx.Cwd = [string]$tc.cwd }
            if ($tc.PSObject.Properties['approval_policy']) { $ctx.ApprovalPolicy = [string]$tc.approval_policy }
            if ($tc.sandbox_policy -and $tc.sandbox_policy.type) { $ctx.SandboxType = [string]$tc.sandbox_policy.type }
        }
    } catch { }
    if (-not $ctx.Cwd) { $ctx.Cwd = (Get-Location).Path }
    return $ctx
}

function Resolve-Mode([string]$Requested, $ctx) {
    $effective = $Requested
    $note = ''
    if ($effective -eq 'Inherit') {
        $effective = 'WorkspaceWrite'
        if ($ctx.SandboxType -eq 'danger-full-access') { $effective = 'FullAccess' }
        elseif ($ctx.SandboxType -eq 'workspace-write') { $effective = 'WorkspaceWrite' }
        elseif ($ctx.SandboxType -eq 'read-only') { $effective = 'ReadOnly' }
        $note = '（沿用会话上次：approval={0}, sandbox={1}）' -f $ctx.ApprovalPolicy, $ctx.SandboxType
    }
    $extra = switch ($effective) {
        'FullAccess'     { @('--dangerously-bypass-approvals-and-sandbox') }
        'WorkspaceWrite' { @('-c', 'approval_policy=never', '-c', 'sandbox_mode=workspace-write') }
        'ReadOnly'       { @('-c', 'approval_policy=never', '-c', 'sandbox_mode=read-only') }
    }
    return [pscustomobject]@{ Mode = $effective; Note = $note; ExtraArgs = @($extra) }
}

function Build-CodexArgs($sess, [string]$Msg, $modeInfo, [string]$LastFile) {
    return @('exec', 'resume') + $modeInfo.ExtraArgs + @('--skip-git-repo-check', '-o', $LastFile, $sess.Id, $Msg)
}

function Format-CommandLine([string]$Exe, [string[]]$Arguments) {
    $parts = @($Exe) + $Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
    return ($parts -join ' ')
}

function Import-CodexDotEnv {
    # 代理等变量只写在 .codex\.env 里，计划任务的全新进程里没有，这里补上
    $f = Join-Path $script:CodexHome '.env'
    if (-not (Test-Path -LiteralPath $f)) { return }
    foreach ($l in @(Get-Content -LiteralPath $f)) {
        $t = $l.Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $t.Substring(0, $i).Trim()
        $v = $t.Substring($i + 1).Trim().Trim('"').Trim("'")
        if (-not [Environment]::GetEnvironmentVariable($k, 'Process')) { Set-Item -Path ('Env:' + $k) -Value $v }
    }
}

# ---------------------------------------------------------------- 运行前自检
function Test-FileHeld([string]$Path) {
    # 文件不存在视为未被占用；存在但无法独占打开，说明有进程正持有它
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $h = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $h.Dispose()
        return $false
    } catch { return $true }
}

function Get-ResumeProcesses([string]$Id) {
    # 正在执行的续跑：命令行为 codex.exe exec resume ...；给了会话 ID 时只找该会话的
    # 用 Get-Process 读取命令行，不走系统管理接口（WMI），后者偶尔会无响应拖住执行
    $all = @(Get-Process -Name 'codex' -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match '\bexec\s+resume\b' })
    if ($Id) { return @($all | Where-Object { ([string]$_.CommandLine).IndexOf($Id, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
    return $all
}

function Get-ResumeCommandLine($Proc) { return [string]$Proc.CommandLine }

function Get-DesktopProcesses {
    # 桌面端：界面进程名为 ChatGPT.exe，它带的内核进程命令行里含 app-server
    $ui = @(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue)
    $srv = @(Get-Process -Name 'codex' -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'app-server' })
    return @($ui) + @($srv)
}

function Test-NetworkExit {
    # 用不带账号信息的请求探测 Codex 使用的接口，不消耗额度：
    #   收到 401（未授权）= 链路正常；收到网页拦截页或 403 = 当前网络出口被拒；超时 = 连不上
    Import-CodexDotEnv
    $proxy = $null
    foreach ($k in 'HTTPS_PROXY', 'https_proxy', 'ALL_PROXY', 'all_proxy') {
        $v = [Environment]::GetEnvironmentVariable($k, 'Process')
        if ($v) { $proxy = $v; break }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    $lastErr = ''
    for ($i = 0; ($i -lt 2) -and (-not $resp); $i++) {
        try {
            $p = @{ Uri = 'https://chatgpt.com/backend-api/codex/models'; Method = 'Get'; TimeoutSec = 10; UseBasicParsing = $true; MaximumRedirection = 0; ErrorAction = 'Stop' }
            if ($proxy) { $p.Proxy = $proxy }
            if ($PSVersionTable.PSVersion.Major -ge 7) {
                $p.SkipHttpErrorCheck = $true
                $resp = Invoke-WebRequest @p
            } else {
                try { $resp = Invoke-WebRequest @p } catch { if ($_.Exception.Response) { $resp = $_.Exception.Response } else { throw } }
            }
        } catch { $lastErr = $_.Exception.Message }
    }
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    if (-not $resp) {
        $brief = ($lastErr -split "`n")[0]
        if ($brief.Length -gt 120) { $brief = $brief.Substring(0, 120) + '…' }
        return [pscustomobject]@{ 结果 = '不通过'; 说明 = ('连不上 OpenAI（等待 {0} 秒：{1}）。请确认代理已开启、节点可用。' -f $secs, $brief) }
    }
    if ($resp -is [System.Net.HttpWebResponse]) {
        $code = [int]$resp.StatusCode
        try { $sr = New-Object IO.StreamReader($resp.GetResponseStream()); $body = $sr.ReadToEnd(); $sr.Dispose() } catch { $body = '' }
    } else {
        $code = [int]$resp.StatusCode
        $body = [string]$resp.Content
    }
    if ($body -match '(?s)<html') {
        $ip = [regex]::Match($body, 'IP:([\d.]+)').Groups[1].Value
        $tail = ''
        if ($ip) { $tail = '，出口 IP ' + $ip }
        return [pscustomobject]@{ 结果 = '不通过'; 说明 = ('当前网络出口被 OpenAI 拒绝（返回拦截网页{0}）。请切换代理节点后重试。' -f $tail) }
    }
    if ($code -eq 401 -or ($code -ge 200 -and $code -lt 300) -or $code -eq 404) {
        return [pscustomobject]@{ 结果 = '通过'; 说明 = ('链路正常（HTTP {0}，未带账号信息时的预期响应），耗时 {1} 秒。' -f $code, $secs) }
    }
    if ($code -eq 403) {
        return [pscustomobject]@{ 结果 = '不通过'; 说明 = ('当前网络出口被 OpenAI 拒绝（HTTP {0}）。请切换代理节点后重试。' -f $code) }
    }
    return [pscustomobject]@{ 结果 = '警告'; 说明 = ('接口返回了意料之外的状态（HTTP {0}），到点后可能无法发送。' -f $code) }
}

function Invoke-PreCheck($sess, [switch]$AssumeDesktopClosed) {
    $items = New-Object System.Collections.ArrayList
    $fail = 0
    $warn = 0
    $blocking = New-Object System.Collections.ArrayList
    $add = {
        param($name, $result, $text)
        [void]$items.Add([pscustomobject]@{ 名称 = $name; 结果 = $result; 说明 = $text })
    }
    $desk = @(Get-DesktopProcesses)

    $running = @(Get-ResumeProcesses $sess.Id)
    if ($running.Count -gt 0) {
        $fail++; [void]$blocking.Add('这个会话已有一次续跑在运行')
        & $add '续跑进程' '不通过' '这个会话已有一次续跑在运行，等它结束再发送。'
    } else { & $add '续跑进程' '通过' '没有正在运行的续跑。' }

    if ($running.Count -eq 0) {
        $lockFile = Join-Path $script:CodexHome ('thread-writer-locks\' + $sess.Id + '.lock')
        $held = (Test-FileHeld $lockFile) -or (Test-FileHeld $sess.Rollout)
        if (-not $held) {
            & $add '会话占用' '通过' '会话没有被占用。'
        } elseif ($AssumeDesktopClosed -and $desk.Count -gt 0) {
            # 登记后估算到点时的状态：桌面端会在执行前自动关闭，占用随之释放
            & $add '会话占用' '说明' ('会话现在被桌面端占用。已登记的配套任务会在执行前 {0} 分钟关闭桌面端，届时占用释放。' -f $script:QuitLeadMinutes)
        } else {
            $fail++; [void]$blocking.Add('会话被其他程序占用')
            & $add '会话占用' '不通过' '这个会话正被其他程序占用（通常是桌面端打开过它）。请完全退出桌面端后重试，只切到别的会话不行。'
        }
    }

    if ($desk.Count -eq 0) {
        & $add '桌面端' '通过' '桌面端没有运行。'
    } elseif ($AssumeDesktopClosed) {
        & $add '桌面端' '说明' ('桌面端正在运行，执行前 {0} 分钟会自动关闭。' -f $script:QuitLeadMinutes)
    } else {
        $warn++
        & $add '桌面端' '警告' '桌面端正在运行。它打开过的会话会被锁；定时任务会在执行前自动关闭桌面端，立即执行前请先手动退出桌面端。'
    }

    $net = Test-NetworkExit
    if ($net.结果 -eq '不通过') { $fail++; [void]$blocking.Add('网络出口不通或被拦截') } elseif ($net.结果 -eq '警告') { $warn++ }
    & $add '网络出口' $net.结果 $net.说明

    try {
        $exe = Resolve-CodexExe
        & $add 'Codex 程序' '通过' ('已找到：{0}' -f $exe)
    } catch {
        $fail++; [void]$blocking.Add('找不到 Codex 程序')
        & $add 'Codex 程序' '不通过' $_.Exception.Message
    }

    $v = Get-QuotaView
    if ($null -eq $v) {
        & $add '额度' '说明' '没有限额快照（最近没有 Codex 活动），无法预估；结果会显示在运行记录里。'
    } else {
        $base = '快照 {0}：5 小时窗口已用 {1}%（重置 {2}）；周窗口已用 {3}%（重置 {4}）。' -f `
            $v.Q.快照时间.ToString('MM-dd HH:mm'), $v.Q.已用百分比, $v.Reset.ToString('MM-dd HH:mm'), $v.Q.周已用百分比, $v.WeekReset.ToString('MM-dd HH:mm')
        if ($v.WeeklyReached) {
            $fail++; [void]$blocking.Add('周限额已达上限')
            & $add '额度' '不通过' ($base + ' 周限额已达上限，发送会被挡住，等周窗口重置。')
        } elseif ($v.PrimaryReached) {
            $warn++
            & $add '额度' '警告' ($base + ' 当前处于 5 小时限额中，恢复时间 {0}；执行早于它则发送会被挡住。' -f $v.Reset.ToString('MM-dd HH:mm'))
        } elseif ($v.Q.周已用百分比 -ge 90) {
            $warn++
            & $add '额度' '警告' ($base + ' 周窗口余量不足 10%。')
        } else {
            & $add '额度' '说明' $base
        }
    }

    $last = Get-LastAssistantText $sess.Rollout
    if ($last -and (Test-ClosingText $last)) {
        $warn++
        $brief = $last.Substring(0, [Math]::Min(60, $last.Length))
        & $add '会话状态' '警告' ('最后回复疑似收尾（「{0}…」）。任务可能已完成，继续发送会消耗额度。' -f $brief)
    } else {
        & $add '会话状态' '说明' '最后回复没有明显收尾迹象。'
    }

    $advice = ''
    if ($fail -gt 0) {
        $advice = '未通过：' + ($blocking -join '；') + '。'
    } elseif ($warn -gt 0) {
        $advice = '有 {0} 项警告，可以发送，但建议先处理。' -f $warn
    } else {
        $advice = '全部通过。'
    }
    return [pscustomobject]@{ Passed = ($fail -eq 0); FailCount = $fail; WarnCount = $warn; Items = @($items); Advice = $advice }
}

# ---------------------------------------------------------------- 执行续跑
function Send-Notification([string]$Title, [string]$Body) {
    # 通过隐藏子进程发 Windows 通知；失败不影响续跑结果
    try {
        $vbs = Join-Path $PSScriptRoot 'run-hidden.vbs'
        $notify = Join-Path $PSScriptRoot 'Show-Notification.ps1'
        if (-not ((Test-Path -LiteralPath $vbs) -and (Test-Path -LiteralPath $notify))) { return }
        $safeTitle = $Title.Replace('"', "'")
        $safeBody = $Body.Replace('"', "'")
        $args = @('//B', $vbs, (Resolve-Pwsh), '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $notify, '-Title', $safeTitle, '-Body', $safeBody)
        Start-Process -FilePath 'wscript.exe' -ArgumentList $args | Out-Null
    } catch { }
}

function Invoke-Resume($sess, $ctx, [string]$Msg, [string]$RequestedMode, [string]$LogBase, [bool]$Visible) {
    $exe = Resolve-CodexExe
    $modeInfo = Resolve-Mode $RequestedMode $ctx
    $lastFile = $LogBase + '.last-message.txt'
    $codexArgs = Build-CodexArgs $sess $Msg $modeInfo $lastFile
    $log = $LogBase + '.log'
    $start = Get-Date

    $writer = New-Object System.IO.StreamWriter($log, $true, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $header = @(
            '========== Codex 定时续跑 ==========',
            ('启动时间 : {0}' -f $start.ToString('yyyy-MM-dd HH:mm:ss')),
            ('会话     : {0}' -f $sess.Name),
            ('会话 ID  : {0}' -f $sess.Id),
            ('工作目录 : {0}' -f $ctx.Cwd),
            ('权限模式 : {0} {1}' -f $modeInfo.Mode, $modeInfo.Note),
            ('Codex 程序: {0}' -f $exe),
            ('执行命令 : {0}' -f (Format-CommandLine $exe $codexArgs)),
            ('------------------------------------')
        )
        foreach ($h in $header) { $writer.WriteLine($h); if ($Visible) { Say $h 'DarkCyan' } }

        # 运行前自检：不通过就不发送，原因写进日志
        $pre = Invoke-PreCheck $sess
        $writer.WriteLine('---------- 运行前自检 ----------')
        foreach ($it in $pre.Items) {
            $line = '[{0}] {1}：{2}' -f $it.结果, $it.名称, $it.说明
            $writer.WriteLine($line)
            if ($Visible) {
                $color = 'Gray'
                if ($it.结果 -eq '不通过') { $color = 'Red' } elseif ($it.结果 -eq '警告') { $color = 'Yellow' }
                Say $line $color
            }
        }
        $code = 0
        if (-not $pre.Passed) {
            # 自检未通过：退出码 3，不调用 Codex
            $code = 3
            $line = '结论：运行前自检未通过，没有发送上面的命令。' + $pre.Advice
            $writer.WriteLine($line)
            if ($Visible) { Say $line 'Red' }
        } else {
            Push-Location -LiteralPath $ctx.Cwd
            try {
                & $exe @codexArgs 2>&1 | ForEach-Object {
                    $line = [string]$_
                    $writer.WriteLine($line)
                    if ($Visible) { Write-Host $line }
                }
                $code = $LASTEXITCODE
            } finally {
                Pop-Location
            }
        }

        $elapsed = (Get-Date) - $start
        $footer = ('----- 结束：退出码 {0}，耗时 {1:hh\:mm\:ss} -----' -f $code, $elapsed)
        $writer.WriteLine($footer)
        if ($Visible) { Say $footer 'DarkCyan' }
        if (Select-String -LiteralPath $log -Pattern 'usage_limit_reached|usage limit|rate limit|usage limit reached' -Quiet) {
            $hint = '提示：日志里出现了限额相关的信息。限额还没恢复时发送“继续”会被挡住，等恢复后再执行一次即可。'
            $writer.WriteLine($hint)
            if ($Visible) { Say $hint 'Yellow' }
        }
    } finally {
        $writer.Dispose()
    }
    if ((Test-Path -LiteralPath $lastFile) -and (Get-Item -LiteralPath $lastFile).Length -gt 0) {
        Say ('最后一条回复已保存到：{0}' -f $lastFile) 'Green'
    }
    Say ('完整日志：{0}' -f $log) 'Green'
    # 结束通知：界面没开着也能知道结果
    $span = '{0:hh\:mm\:ss}' -f $elapsed
    if ($code -eq 0) {
        Send-Notification 'Codex 续跑完成' ('会话「{0}」正常结束，耗时 {1}。回复与日志已保存。' -f $sess.Name, $span)
    } elseif ($code -eq 3) {
        Send-Notification 'Codex 续跑未发送' ('会话「{0}」运行前自检未通过，没有发送。原因见日志。' -f $sess.Name)
    } else {
        $why = Get-RunFailureReason ([IO.File]::ReadAllText($log))
        Send-Notification 'Codex 续跑失败' ('会话「{0}」：{1}（耗时 {2}）' -f $sess.Name, $why, $span)
    }
    return $code
}

# ---------------------------------------------------------------- 计划任务
function Import-TaskModule {
    # 显式加载计划任务模块。让 PowerShell 自动查找加载时，首次调用要等 5 秒左右
    try { Import-Module ScheduledTasks -ErrorAction Stop } catch { }
}

function Resolve-Pwsh {
    $alias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'
    if (Test-Path -LiteralPath $alias) { return $alias }
    foreach ($p in @((Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'), (Join-Path ${env:ProgramFiles(x86)} 'PowerShell\7\pwsh.exe'))) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $cur = (Get-Process -Id $PID).Path
    if ($cur -and ($cur -notlike '*\sandbox_runtime\*') -and (Test-Path -LiteralPath $cur)) { return $cur }
    return Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
}

function Register-ContinueTask([string]$Name, [datetime]$When, [string]$ArgLine, [string]$WorkDir, [string]$Description, [switch]$WakeToRun) {
    Import-TaskModule
    $pwsh = Resolve-Pwsh
    $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $vbs = Join-Path (Split-Path -Parent $script:SelfPath) 'run-hidden.vbs'
    if ((Test-Path -LiteralPath $wscript) -and (Test-Path -LiteralPath $vbs)) {
        # 无黑框：由 wscript 隐藏启动 pwsh，等待它结束并把退出码返回给计划任务
        $action = New-ScheduledTaskAction -Execute $wscript -Argument ('//B "{0}" "{1}" {2}' -f $vbs, $pwsh, $ArgLine) -WorkingDirectory $WorkDir
    } else {
        # 退路：缺少 wscript 时用 -WindowStyle Hidden（启动瞬间仍可能闪一下窗口）
        $action = New-ScheduledTaskAction -Execute $pwsh -Argument ('-WindowStyle Hidden ' + $ArgLine) -WorkingDirectory $WorkDir
    }
    $trigger = New-ScheduledTaskTrigger -Once -At $When
    $setArgs = @{
        StartWhenAvailable        = $true
        AllowStartIfOnBatteries   = $true
        DontStopIfGoingOnBatteries = $true
        ExecutionTimeLimit        = (New-TimeSpan -Hours 12)
        MultipleInstances         = 'IgnoreNew'
    }
    if ($WakeToRun) { $setArgs.WakeToRun = $true }   # 睡眠时唤醒电脑执行（通常需接电源）
    $settings = New-ScheduledTaskSettingsSet @setArgs
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
        -Description $Description -Force -ErrorAction Stop | Out-Null
}

function Remove-OwnTask([string]$Name) {
    if (-not $Name) { return }
    Import-TaskModule
    try {
        Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction Stop
        return $true
    } catch { return $false }
}

# ---------------------------------------------------------------- 执行前关闭桌面端
function Get-QuitTaskName([string]$RunName) {
    # 续跑任务与配套任务的对应关系：只差前缀
    if ($RunName.StartsWith($script:TaskPrefix, [StringComparison]::Ordinal)) {
        return $script:QuitTaskPrefix + $RunName.Substring($script:TaskPrefix.Length)
    }
    return ''
}

function Get-QuitTime([datetime]$When) {
    # 默认在执行前 N 分钟关闭；剩余时间不足时，最早在半分钟后关闭（给登记操作留出收尾时间）
    $q = $When.AddMinutes(-$script:QuitLeadMinutes)
    $earliest = (Get-Date).AddSeconds(30)
    if ($q -lt $earliest) { $q = $earliest }
    return $q
}

function Get-DesktopCodexProcesses {
    # 桌面端自带的内核进程（app-server、exec-server），只认安装包目录下的 codex.exe。
    # 正在执行的续跑进程（codex.exe exec resume）不在此列，不会被关闭。
    return @(Get-Process -Name 'codex' -ErrorAction SilentlyContinue | Where-Object {
        ($_.Path -like '*\OpenAI.Codex_*') -and ($_.CommandLine -match '\b(app-server|exec-server)\b')
    })
}

function Get-DesktopLeftovers {
    # 桌面端还剩哪些进程：界面进程 + 它带的内核进程（不含正在执行的续跑）
    return @(@(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue) + @(Get-DesktopCodexProcesses))
}

function Wait-DesktopGone([int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if (@(Get-DesktopLeftovers).Count -eq 0) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return (@(Get-DesktopLeftovers).Count -eq 0)
}

function Get-DesktopBusy {
    # 最近 90 秒内有会话记录写入 = 桌面端可能正在干活
    $root = Join-Path $script:CodexHome 'sessions'
    if (-not (Test-Path -LiteralPath $root)) { return $false }
    $cut = (Get-Date).AddSeconds(-90)
    $recent = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 5)
    return (@($recent | Where-Object { $_.LastWriteTime -ge $cut }).Count -gt 0)
}

function Stop-DesktopApp {
    # 关闭 Codex 桌面端以释放它对会话的占用。先请求正常退出，退不出再强制结束。
    # 返回说明文字（每个元素一行）。
    $lines = New-Object System.Collections.ArrayList
    $ui = @(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue)
    if ($ui.Count -eq 0) {
        [void]$lines.Add('桌面端没有在运行，无需关闭。')
        return @($lines)
    }
    $srv = @(Get-DesktopCodexProcesses)
    [void]$lines.Add(('发现桌面端：界面进程 {0} 个，内核进程 {1} 个。' -f $ui.Count, $srv.Count))

    # 第一步：请求正常退出（相当于用户自己关闭），给它把数据写完的机会
    $asked = 0
    foreach ($p in @($ui | Where-Object { $_.MainWindowHandle -ne 0 })) {
        try { if ($p.CloseMainWindow()) { $asked++ } } catch { }
    }
    if ($asked -gt 0) {
        [void]$lines.Add('已请求桌面端正常退出，最多等待 10 秒。')
        if (Wait-DesktopGone 10) {
            [void]$lines.Add('桌面端已正常退出。')
            return @($lines)
        }
        [void]$lines.Add('桌面端没有在 10 秒内退出（可能只是收进了托盘），改为强制结束。')
    } else {
        [void]$lines.Add('桌面端没有可响应关闭请求的窗口，直接结束进程。')
    }

    # 第二步：强制结束。先界面进程，再它带的内核进程
    foreach ($p in @(Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
    }
    foreach ($p in @(Get-DesktopCodexProcesses)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
    }
    if (Wait-DesktopGone 10) {
        [void]$lines.Add('桌面端进程已全部结束。')
    } else {
        [void]$lines.Add('仍有 {0} 个桌面端进程没能结束，执行时请留意运行记录。' -f @(Get-DesktopLeftovers).Count)
    }
    return @($lines)
}

function Register-QuitTask([string]$Name, [datetime]$When, [string]$SessionId, [string]$SessionName, [switch]$WakeToRun) {
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -QuitDesktop -TaskName {1} -Session {2} -LogDir "{3}"' -f `
        $script:SelfPath, $Name, $SessionId, $LogDir
    Register-ContinueTask -Name $Name -When $When -ArgLine $argLine -WorkDir (Split-Path -Parent $script:SelfPath) `
        -Description ('执行前 {0} 分钟自动关闭 Codex 桌面端 | 会话：{1}' -f $script:QuitLeadMinutes, $SessionName) -WakeToRun:$WakeToRun
}

function Add-QuitTaskFor([string]$RunName, [datetime]$When, [string]$SessionId, [string]$SessionName, [switch]$WakeToRun) {
    # 登记配套任务；失败只提醒，不影响已经登记好的续跑任务。返回是否在半分钟内就会关闭桌面端
    $quitName = Get-QuitTaskName $RunName
    $quitAt = Get-QuitTime $When
    Register-QuitTask -Name $quitName -When $quitAt -SessionId $SessionId -SessionName $SessionName -WakeToRun:$WakeToRun
    Say ('  桌面端   : 执行前 {0} 分钟（{1}）自动关闭 Codex 桌面端，释放会话占用。' -f $script:QuitLeadMinutes, $quitAt.ToString('HH:mm')) 'Green'
    # 距执行不足 N 分钟时，关闭时间被提前到「半分钟后」，需要明确告知
    $soon = ($When.AddMinutes(-$script:QuitLeadMinutes) -lt (Get-Date).AddSeconds(30))
    if ($soon) { Say '  注意：距执行不足 5 分钟，桌面端会在约 30 秒后关闭。' 'Yellow' }
}

function Resolve-At([string]$Text) {
    $now = Get-Date
    $t = $Text.Trim()
    $fmts = @('yyyy-MM-dd HH:mm', 'yyyy-MM-dd HH:mm:ss', 'yyyy/M/d HH:mm', 'yyyy-MM-ddTHH:mm', 'yyyy-MM-ddTHH:mm:ss', 'HH:mm', 'HH:mm:ss', 'H:mm')
    $parsed = [datetime]::MinValue
    $timeOnly = $false
    $ok = $false
    foreach ($f in $fmts) {
        if ([datetime]::TryParseExact($t, $f, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            if ($f -like 'H:mm*' -or $f -like 'HH:mm*') { $timeOnly = $true }
            $ok = $true
            break
        }
    }
    if (-not $ok) {
        Fail ('无法识别时间「{0}」。可用格式：HH:mm（已过则视为明天）、yyyy-MM-dd HH:mm。' -f $Text)
    }
    if ($timeOnly) {
        $parsed = $now.Date.Add($parsed.TimeOfDay)
        if ($parsed -le $now) { $parsed = $parsed.AddDays(1) }
    }
    if ($parsed -le $now) { Fail ('时间「{0}」已经过去。' -f $Text) }
    return $parsed
}

function Format-Span([datetime]$When) {
    $s = [int]((New-TimeSpan -Start (Get-Date) -End $When).TotalSeconds)
    $d = [math]::Floor($s / 86400); $s %= 86400
    $h = [math]::Floor($s / 3600); $s %= 3600
    $m = [math]::Floor($s / 60)
    $parts = @()
    if ($d -gt 0) { $parts += "$d 天" }
    if ($h -gt 0) { $parts += "$h 小时" }
    if ($m -gt 0 -or $parts.Count -eq 0) { $parts += "$m 分钟" }
    return ($parts -join ' ')
}

function Remove-ExpiredLogs([string]$Dir, [int]$Days) {
    # 清理超过保留天数的日志文件（连同对应的回复文件）；返回删除个数
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return 0 }
    if ($Days -lt 1) { $Days = 1 }
    $cut = (Get-Date).AddDays(-$Days)
    $n = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $Dir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -eq '.log' -and $_.LastWriteTime -lt $cut })) {
        try {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
            $n++
            $last = $f.FullName -replace '\.log$', '.last-message.txt'
            if (Test-Path -LiteralPath $last) { Remove-Item -LiteralPath $last -Force }
        } catch { }
    }
    return $n
}

function Get-RunFailureReason([string]$Text) {
    if ($Text -match 'already has an active writer|thread-store conflict') { return '会话被桌面端占用（当时桌面端没有完全退出）' }
    if ($Text -match 'Unable to load site|403 Forbidden') { return '网络出口被 OpenAI 拒绝（代理节点被拦）' }
    if ($Text -match '(?i)weekly usage limit|weekly limit|week usage limit|usage limit for the week|per-week limit') { return 'Codex 周限额已达上限，等周窗口重置后才会恢复' }
    if ($Text -match 'usage.?limit|使用上限|limit reached|\b429\b') { return 'Codex 5 小时额度已达上限，发送被挡住' }
    if ($Text -match '(?i)token expired|invalid token|unauthorized|please log in|login required|\b401\b') { return '登录态失效（认证被拒），请在桌面端重新登录' }
    if ($Text -match '(?i)timed out|timeout|deadline exceeded') { return '请求超时（网络不稳或代理节点慢）' }
    if ($Text -match 'workspace routing discovery failed|Reconnecting') { return '连不上 OpenAI 服务（代理没开或节点不通）' }
    if ($Text -match 'thread.*not found|No thread found|No session found') { return '找不到这个会话' }
    return 'Codex 异常退出，详见日志'
}

function Get-LastAssistantText([string]$Rollout) {
    # 取会话最后一条助手回复文本，用于判断任务是否已经收尾
    try {
        $fs = New-Object IO.FileStream($Rollout, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        if ($fs.Length -gt 256KB) { [void]$fs.Seek(-256KB, [IO.SeekOrigin]::End) }
        $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
        $text = $sr.ReadToEnd(); $sr.Dispose(); $fs.Dispose()
        $lines = $text -split "`n"
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $l = $lines[$i].Trim()
            if ($l -notmatch '"role"\s*:\s*"assistant"') { continue }
            $o = $null
            try { $o = $l | ConvertFrom-Json } catch { continue }
            $t = ''
            foreach ($c in @($o.payload.content)) { if ($c.text) { $t += [string]$c.text } }
            if ($t.Trim()) { return $t.Trim() }
        }
    } catch { }
    return ''
}

function Test-ClosingText([string]$Text) {
    return ($Text -match '已完成|全部完成|任务完成|已交付|综上|总结如下|随时告诉我|如果还有|希望这能帮|(?i)\b(done|completed|all set|let me know)\b')
}

function Get-QuotaView {
    # 限额快照 + 换算好的本地重置时间 + 是否正处于限额中（重置时间已过视为已恢复）
    $q = Get-QuotaSnapshot
    if ($null -eq $q) { return $null }
    $now = Get-Date
    $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.重置epoch).LocalDateTime
    $weekReset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.周重置epoch).LocalDateTime
    return [pscustomobject]@{
        Q             = $q
        Reset         = $reset
        WeekReset     = $weekReset
        PrimaryReached = ([bool]$q.达到限额 -and $reset -gt $now)
        WeeklyReached  = ($q.周已用百分比 -ge 100 -and $weekReset -gt $now)
    }
}

function Get-RunRows([int]$Count = 8) {
    # 从日志文件推断每次执行的状态：有结束行=已结束；没有结束行但进程还在=运行中；都没有=已中断
    if (-not (Test-Path -LiteralPath $LogDir)) { return @() }
    $files = @(Get-ChildItem -LiteralPath $LogDir -File -Filter '*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{8}-\d{6}_[0-9a-f]{8}\.log$' } | Sort-Object Name -Descending | Select-Object -First $Count)
    if ($files.Count -eq 0) { return @() }
    $latest = Get-LatestIndex
    $resume = @(Get-ResumeProcesses '')
    $rows = foreach ($f in $files) {
        $text = ''
        try {
            # 以共享方式读取，运行中的日志也能读；过大的只读末尾 2 MB
            $fs = New-Object IO.FileStream($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            if ($fs.Length -gt 2MB) { [void]$fs.Seek(-2MB, [IO.SeekOrigin]::End) }
            $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
            $text = $sr.ReadToEnd()
            $sr.Dispose()
            $fs.Dispose()
        } catch { $text = '' }
        $id8 = $f.Name.Substring(16, 8)
        $start = [datetime]::ParseExact($f.Name.Substring(0, 15), 'yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture)
        $name = '(未知会话)'
        foreach ($k in $latest.Keys) {
            if ($k.StartsWith($id8, [StringComparison]::OrdinalIgnoreCase)) { $name = [string]$latest[$k].thread_name; break }
        }
        $isRunning = @($resume | Where-Object { (Get-ResumeCommandLine $_).IndexOf($id8, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0
        $lastFile = $f.FullName -replace '\.log$', '.last-message.txt'
        $hasReply = (Test-Path -LiteralPath $lastFile) -and ((Get-Item -LiteralPath $lastFile).Length -gt 0)
        $m = [regex]::Match($text, '----- 结束：退出码 (\d+)，耗时 ([\d:]+) -----')
        $state = ''
        $why = ''
        if ($m.Success) {
            $code = [int]$m.Groups[1].Value
            $span = $m.Groups[2].Value
            if ($code -eq 0) {
                $state = '已完成'
                $why = 'Codex 正常结束，耗时 ' + $span
                if ($hasReply) { $why += '，回复已保存' }
            } elseif ($code -eq 3) {
                $state = '未通过自检'
                $reasons = @([regex]::Matches($text, '(?m)^\[不通过\] [^：\r\n]+：(.*?)(\r?\n|$)') | ForEach-Object { $_.Groups[1].Value.Trim() } | Select-Object -Unique)
                $why = ($reasons -join ' ')
                if (-not $why) { $why = '详见日志' }
            } else {
                $state = '失败'
                $why = (Get-RunFailureReason $text) + '，耗时 ' + $span
            }
        } elseif ($isRunning) {
            $state = '运行中'
            $why = '已运行 ' + (Format-Span $start)
        } else {
            $state = '已中断'
            $why = '没有正常结束（电脑关机或进程被终止）'
        }
        [pscustomobject]@{ 开始时间 = $start.ToString('MM-dd HH:mm:ss'); 会话 = $name; 状态 = $state; 原因 = $why; 日志 = $f.FullName }
    }
    return @($rows)
}

function Show-Runs {
    $rows = @(Get-RunRows)
    if ($rows.Count -eq 0) { Say '还没有执行记录。'; return }
    Say ('{0,-15}  {1,-12}  {2,-24}  {3}' -f '开始时间', '会话', '状态', '原因') 'Cyan'
    foreach ($r in $rows) {
        $name = $r.会话
        if ($name.Length -gt 12) { $name = $name.Substring(0, 11) + '…' }
        $color = 'Gray'
        if ($r.状态 -eq '已完成') { $color = 'Green' } elseif ($r.状态 -eq '运行中') { $color = 'Cyan' } elseif ($r.状态 -ne '未通过自检') { $color = 'Yellow' }
        Say ('{0,-15}  {1,-12}  {2,-12}  {3}' -f $r.开始时间, $name, $r.状态, $r.原因) $color
    }
    Say '双击界面里的运行记录可以打开对应日志。'
}

function Show-PreCheck($sess, $pre) {
    Say ('运行前自检（会话：{0}）' -f $sess.Name) 'Cyan'
    foreach ($it in $pre.Items) {
        $color = 'Gray'
        if ($it.结果 -eq '不通过') { $color = 'Red' } elseif ($it.结果 -eq '警告') { $color = 'Yellow' } elseif ($it.结果 -eq '通过') { $color = 'Green' }
        Say ('  [{0}] {1}：{2}' -f $it.结果, $it.名称, $it.说明) $color
    }
    if ($pre.Passed) { Say ('  结论：通过。' + $pre.Advice) 'Green' } else { Say ('  结论：未通过，不会发送。' + $pre.Advice) 'Red' }
}

# ---------------------------------------------------------------- 各模式
function Get-SessionRows([int]$Count) {
    $latest = Get-LatestIndex
    $byId = @{}
    foreach ($r in @(Get-AllRollouts)) {
        if ($r.Name -match $script:RolloutRx) {
            $id = $Matches['id']
            if (-not $byId.ContainsKey($id) -or $byId[$id].LastWriteTime -lt $r.LastWriteTime) { $byId[$id] = $r }
        }
    }
    $rows = @()
    foreach ($id in $latest.Keys) {
        if (-not $byId.ContainsKey($id)) { continue }
        $rows += [pscustomobject]@{
            名称     = [string]$latest[$id].thread_name
            ID       = $id
            最近活动 = $byId[$id].LastWriteTime.ToString('yyyy-MM-dd HH:mm')
        }
    }
    $rows = @($rows | Sort-Object -Property 最近活动 -Descending)
    if ($Count -gt 0 -and $rows.Count -gt $Count) { $rows = @($rows | Select-Object -First $Count) }
    return $rows
}

function Show-List([int]$Count) {
    $rows = @(Get-SessionRows $Count)
    if ($rows.Count -eq 0) { Say '没有找到任何会话。' 'Yellow'; return }
    Say ('{0,-34}  {1}  {2}' -f '名称', 'ID', '最近活动') 'Cyan'
    foreach ($r in $rows) {
        $name = $r.名称
        if ($name.Length -gt 34) { $name = $name.Substring(0, 33) + '…' }
        Say ('{0,-34}  {1}  {2}' -f $name, $r.ID, $r.最近活动)
    }
    Say '用法：-Session "<名称或ID>" -At "HH:mm" 定时执行；-Session "<名称或ID>" -Now 立即执行。'
}

function Get-TaskRows {
    Import-TaskModule
    $tasks = @(Get-ScheduledTask -TaskName ($script:TaskPrefix + '*') -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like ($script:TaskPrefix + '*') })
    $rows = @()
    foreach ($t in ($tasks | Sort-Object TaskName)) {
        $next = ''
        try { $next = (Get-ScheduledTaskInfo -TaskName $t.TaskName -TaskPath $t.TaskPath).NextRunTime.ToString('yyyy-MM-dd HH:mm') } catch { }
        $rows += [pscustomobject]@{ 任务名 = $t.TaskName; 状态 = [string]$t.State; 触发时间 = $next; 说明 = [string]$t.Description }
    }
    return $rows
}

function Show-Tasks {
    $rows = @(Get-TaskRows)
    if ($rows.Count -eq 0) { Say '没有待执行的续跑任务。'; return }
    Say ('{0,-36}  {1,-9}  {2}  {3}' -f '任务名', '状态', '触发时间', '说明') 'Cyan'
    foreach ($r in $rows) { Say ('{0,-36}  {1,-9}  {2}  {3}' -f $r.任务名, $r.状态, $r.触发时间, $r.说明) }
    Say '取消：-Cancel -TaskName <任务名>（任务执行完成后会自动删除）。'
}

function Invoke-Schedule {
    if (-not $Session) { Fail '请用 -Session 指定会话（名称或 ID），-List 可查看。' }
    if (-not $At) { Fail '请用 -At 指定时间，例如 -At "04:30" 或 -At "2026-12-02 04:30"。' }
    if ($Message -match '"') { Fail '提示词里不能包含英文双引号。' }
    $when = Resolve-At $At
    $sess = Resolve-Session $Session
    $ctx = Get-ThreadContext $sess.Rollout
    $modeInfo = Resolve-Mode $Mode $ctx
    $exe = Resolve-CodexExe
    $name = $script:TaskPrefix + $when.ToString('yyyyMMdd_HHmm') + '_' + $sess.Id.Substring(0, 8)
    # 同一会话已有待执行任务时提醒：同时跑两个续跑会撞会话锁，后到者会失败
    $dup = @(Get-TaskRows | Where-Object { $_.任务名 -match ('_' + $sess.Id.Substring(0, 8) + '$') })
    if ($dup.Count -gt 0) {
        Say ('  [警告] 该会话已有待执行任务：{0}。同一会话同时跑两个续跑会撞锁，后到者会失败。' -f (($dup | ForEach-Object { $_.任务名 }) -join '、')) 'Yellow'
    }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Run -TaskName {1} -Session {2} -Message "{3}" -Mode {4} -LogDir "{5}"' -f `
        $script:SelfPath, $name, $sess.Id, $Message, $Mode, $LogDir
    if ($WakeToRun) { $argLine += ' -WakeToRun' }
    Register-ContinueTask -Name $name -When $when -ArgLine $argLine -WorkDir $ctx.Cwd `
        -Description ('{0} | 会话：{1}' -f $Message, $sess.Name) -WakeToRun:$WakeToRun

    Say '已登记一次性定时任务（执行完成后自动删除）：' 'Green'
    Say ('  会话     : {0}' -f $sess.Name)
    Say ('  会话 ID  : {0}' -f $sess.Id)
    Say ('  执行时间 : {0}（{1} 后）' -f $when.ToString('yyyy-MM-dd HH:mm'), (Format-Span $when))
    Say ('  权限模式 : {0} {1}' -f $modeInfo.Mode, $modeInfo.Note)
    Say ('  工作目录 : {0}' -f $ctx.Cwd)
    Say ('  计划任务 : {0}' -f $name)
    try {
        Add-QuitTaskFor -RunName $name -When $when -SessionId $sess.Id -SessionName $sess.Name -WakeToRun:$WakeToRun
    } catch {
        Say ('  [警告] 未能登记「自动关闭桌面端」的配套任务：{0}' -f $_.Exception.Message) 'Yellow'
    }
    $v = Get-QuotaView
    if ($v) {
        Say ('  额度快照 : 5 小时已用 {0}%（重置 {1}）；周已用 {2}%（重置 {3}）' -f `
            $v.Q.已用百分比, $v.Reset.ToString('MM-dd HH:mm'), $v.Q.周已用百分比, $v.WeekReset.ToString('MM-dd HH:mm')) 'Cyan'
        if ($v.WeeklyReached) { Say '  [警告] 周限额已达上限，到点发送会被挡住，等周窗口重置后再登记。' 'Yellow' }
        elseif ($v.PrimaryReached) { Say ('  [警告] 当前处于 5 小时限额中，恢复时间 {0}；执行时间早于它则发送会被挡住。' -f $v.Reset.ToString('MM-dd HH:mm')) 'Yellow' }
    }
    Say ('  日志目录 : {0}' -f $LogDir)
    Say '  到点后将执行官方命令：' 'Cyan'
    Say ('    ' + (Format-CommandLine $exe (Build-CodexArgs $sess $Message $modeInfo '<日志目录>\…last-message.txt'))) 'Cyan'
    Say '注意：电脑需保持开机且当前用户保持登录；若当时处于睡眠，唤醒后会补跑。' 'Yellow'
    Say '注意：自动关闭桌面端时，桌面端里还没发送的输入会丢失，正在运行的其他任务会被中断。' 'Yellow'
}

function Invoke-Quit {
    # 关闭桌面端并记录结果。作为计划任务运行时，结束后删除自己的任务
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $log = Join-Path $LogDir ('quit_{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add(('{0} 自动关闭 Codex 桌面端（计划任务：{1}）' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $TaskName))
    $code = 0
    $forcedBusy = $false
    try {
        # 计划任务路径：桌面端若正在活动，先等它空闲（最多等到执行前 1 分钟），减少打断用户工作的概率
        if ($TaskName -and (Get-DesktopBusy)) {
            [void]$lines.Add('检测到桌面端最近 90 秒内仍在活动，先等它空闲（最多等到执行前 1 分钟）。')
            $deadline = (Get-Date).AddMinutes(4)
            $waited = 0
            while ((Get-DesktopBusy) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 5; $waited += 5 }
            if (Get-DesktopBusy) {
                $forcedBusy = $true
                [void]$lines.Add('等待超时，桌面端仍在活动，按计划强制关闭（其中未发送的输入会丢失）。')
            } else {
                [void]$lines.Add(('桌面端已空闲（等待 {0} 秒），现在关闭。' -f $waited))
            }
        }
        foreach ($l in (Stop-DesktopApp)) { [void]$lines.Add($l) }
        # 关闭后核对目标会话是否已不被占用
        if ($Session) {
            $sess = Resolve-Session $Session
            $lockFile = Join-Path $script:CodexHome ('thread-writer-locks\' + $sess.Id + '.lock')
            if ((Test-FileHeld $lockFile) -or (Test-FileHeld $sess.Rollout)) {
                [void]$lines.Add('目标会话「{0}」仍被占用，到点后运行前自检会拦住，不会发送。' -f $sess.Name)
                $code = 1
            } else {
                [void]$lines.Add('目标会话「{0}」已不被占用。' -f $sess.Name)
            }
        }
    } catch {
        [void]$lines.Add('[错误] ' + $_.Exception.Message)
        $code = 1
    } finally {
        ($lines -join "`n") | Out-File -FilePath $log -Encoding utf8
        Remove-OwnTask $TaskName | Out-Null
    }
    foreach ($l in $lines) { Say $l 'Gray' }
    Say ('日志：{0}' -f $log)
    if ($forcedBusy) { Send-Notification 'Codex 桌面端被强制关闭' '关闭时桌面端仍在活动，未发送的输入已丢失，其中正在运行的其他任务被中断。' }
    if ($code -ne 0) { exit 1 }
    exit 0
}

function Invoke-AddQuit {
    # 给已登记的续跑任务补上配套的关闭任务
    Import-TaskModule
    $runName = $TaskName
    $quitName = Get-QuitTaskName $runName
    if (-not $quitName) { Fail ('「{0}」不是续跑任务名（应以 {1} 开头）。' -f $runName, $script:TaskPrefix) }
    $t = Get-ScheduledTask -TaskName $runName -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -eq $runName }
    if (-not $t) { Fail ('找不到任务：{0}' -f $runName) }
    $next = (Get-ScheduledTaskInfo -TaskName $runName -TaskPath $t.TaskPath).NextRunTime
    if ($next -le (Get-Date)) { Fail ('任务 {0} 的执行时间已过，不能再补配套任务。' -f $runName) }
    $sid = $Session
    if (-not $sid) {
        # 任务名末尾是会话 ID 的前 8 位，用它找到完整 ID
        $short = ($runName -split '_')[-1]
        $hit = @(Get-SessionRows 0 | Where-Object { $_.ID.StartsWith($short, [StringComparison]::OrdinalIgnoreCase) })
        if ($hit.Count -eq 1) { $sid = $hit[0].ID } else { Fail '无法从任务名判断会话，请加 -Session 指定会话 ID。' }
    }
    $sess = Resolve-Session $sid
    $quitAt = Get-QuitTime $next
    $wake = $false
    try { $wake = [bool]$t.Settings.WakeToRun } catch { }
    Register-QuitTask -Name $quitName -When $quitAt -SessionId $sess.Id -SessionName $sess.Name -WakeToRun:$wake
    Say ('已补上配套任务：{0}' -f $quitName) 'Green'
    Say ('  将在 {0} 关闭 Codex 桌面端（续跑任务 {1} 执行）。' -f $quitAt.ToString('yyyy-MM-dd HH:mm'), $next.ToString('HH:mm'))
    Say '取消续跑任务时，这个配套任务会一起取消。'
}

function Invoke-Now {
    if (-not $Session) { Fail '请用 -Session 指定会话（名称或 ID），-List 可查看。' }
    if ($Message -match '"') { Fail '提示词里不能包含英文双引号。' }
    Import-CodexDotEnv
    $sess = Resolve-Session $Session
    $ctx = Get-ThreadContext $sess.Rollout
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $base = Join-Path $LogDir ('{0}_{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $sess.Id.Substring(0, 8))
    Say ('会话：{0}（{1}）' -f $sess.Name, $sess.Id) 'Cyan'
    $code = Invoke-Resume -sess $sess -ctx $ctx -Msg $Message -RequestedMode $Mode -LogBase $base -Visible $true
    if ($code -eq 3) {
        # 退出码原样传给调用方（界面靠它判断「自检未通过、没有发送」）
        Say '[错误] 运行前自检未通过，没有发送。原因见上面的输出。' 'Red'
        exit 3
    }
    if ($code -ne 0) { Fail "Codex 退出码为 $code，请查看日志。" }
}

function Invoke-Runner {
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    Import-CodexDotEnv
    $sess = Resolve-Session $Session
    $ctx = Get-ThreadContext $sess.Rollout
    $base = Join-Path $LogDir ('{0}_{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $sess.Id.Substring(0, 8))
    $code = 1
    try {
        $code = Invoke-Resume -sess $sess -ctx $ctx -Msg $Message -RequestedMode $Mode -LogBase $base -Visible $false
    } catch {
        ($_ | Out-String) | Out-File -FilePath ($base + '.error.log') -Encoding utf8
    } finally {
        Remove-OwnTask $TaskName | Out-Null   # 一次性任务，执行完即删
    }
    if ($code -ne 0) { exit 1 }
    exit 0
}

# ---------------------------------------------------------------- 限额快照
function Get-QuotaSnapshot {
    # 服务端每轮都会把 rate_limits 快照写进会话记录（token_count 事件）。
    # 取最近活动的 10 个记录文件里各自最后一条快照中时间戳最新的那条。
    $dir = Join-Path $script:CodexHome 'sessions'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $dir -Recurse -Filter 'rollout-*.jsonl' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 10)
    $best = $null
    foreach ($f in $files) {
        try {
            $fs = New-Object IO.FileStream($f.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            if ($fs.Length -gt 512KB) { [void]$fs.Seek(-512KB, [IO.SeekOrigin]::End) }
            $sr = New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)
            $text = $sr.ReadToEnd(); $sr.Dispose(); $fs.Dispose()
            # 从尾部往前找第一条有效快照：跳过 premium 空壳（primary 为 null）等非 codex 记录
            $idx = $text.LastIndexOf('"rate_limits"')
            $rl = $null; $ts = $null
            while ($idx -ge 0) {
                $start = $text.LastIndexOf("`n", $idx)
                if ($start -lt 0) { $start = 0 } else { $start += 1 }
                $end = $text.IndexOf("`n", $idx)
                if ($end -lt 0) { $end = $text.Length }
                $obj = $null
                try { $obj = $text.Substring($start, $end - $start).Trim() | ConvertFrom-Json } catch { }
                $cand = $obj.payload.rate_limits
                if ($cand -and $cand.primary -and ([long]$cand.primary.resets_at) -gt 0 -and $cand.limit_id -eq 'codex') {
                    $rl = $cand
                    $ts = [datetime]$obj.timestamp
                    # rollout 的 timestamp 是 UTC（带 Z），统一转本地时间
                    if ($ts.Kind -eq [DateTimeKind]::Utc) { $ts = $ts.ToLocalTime() }
                    elseif ($ts.Kind -eq [DateTimeKind]::Unspecified) { $ts = [DateTime]::SpecifyKind($ts, [DateTimeKind]::Utc).ToLocalTime() }
                    break
                }
                if ($idx -eq 0) { break }
                $idx = $text.LastIndexOf('"rate_limits"', $idx - 1)
            }
            if ($null -eq $rl) { continue }
            if ($null -eq $best -or $ts -gt $best.快照时间) {
                $best = [pscustomobject]@{
                    快照时间     = $ts
                    来源         = $f.Name
                    已用百分比   = $rl.primary.used_percent
                    窗口分钟     = $rl.primary.window_minutes
                    重置epoch    = $rl.primary.resets_at
                    周已用百分比 = $rl.secondary.used_percent
                    周重置epoch  = $rl.secondary.resets_at
                    达到限额     = (($null -ne $rl.rate_limit_reached_type) -or ($rl.primary.used_percent -ge 100))
                }
            }
        } catch { continue }
    }
    return $best
}

function Invoke-Ping {
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
    $log = Join-Path $LogDir ('selftest_{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    try {
        Add-Type -Namespace CodexWin32 -Name Console -ErrorAction Stop -MemberDefinition '[DllImport("kernel32.dll")] public static extern System.IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr hWnd);'
        $visible = [bool][CodexWin32.Console]::IsWindowVisible([CodexWin32.Console]::GetConsoleWindow())
    } catch { $visible = '未知' }
    $lines = @(
        ('触发时间 : {0}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')),
        ('计划任务 : {0}' -f $TaskName),
        ('执行用户 : {0}' -f [Security.Principal.WindowsIdentity]::GetCurrent().Name),
        ('PowerShell: {0} ({1})' -f (Get-Process -Id $PID).Path, $PSVersionTable.PSVersion.ToString()),
        ('控制台窗口可见: {0}' -f $visible),
        '结果     : 自检通过（计划任务按时触发，未调用 Codex）。'
    )
    ($lines -join "`n") | Out-File -FilePath $log -Encoding utf8
    Remove-OwnTask $TaskName | Out-Null
    exit 0
}

function Invoke-SelfTest {
    $when = (Get-Date).AddMinutes(1)
    $name = $script:TaskPrefix + 'SelfTest_' + (Get-Date -Format 'yyyyMMdd_HHmmss')
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Ping -TaskName {1} -LogDir "{2}"' -f $script:SelfPath, $name, $LogDir
    Register-ContinueTask -Name $name -When $when -ArgLine $argLine -WorkDir (Get-Location).Path -Description '自检：不调用 Codex'
    Say ('自检任务 {0} 已登记，将在 {1} 触发（不调用 Codex）。' -f $name, $when.ToString('HH:mm:ss')) 'Green'
    Say ('约 2 分钟后查看：{0}' -f $LogDir)
    Say '自检通过后任务会自动删除；用 -Tasks 可查看状态。'
}

# ---------------------------------------------------------------- 入口
if ($LoadOnly) { return }   # 供测试 dot-source 加载函数，不执行任何模式
try {
    if ($Ping) { Invoke-Ping }
    elseif ($Run) { Invoke-Runner }
    elseif ($QuitDesktop) { Invoke-Quit }
    elseif ($AddQuit) { Invoke-AddQuit }
    elseif ($SelfTest) { Invoke-SelfTest }
    elseif ($PreCheck) {
        if (-not $Session) { Fail '请用 -Session 指定要检查的会话（名称或 ID）。' }
        Import-CodexDotEnv
        $sess = Resolve-Session $Session
        $pre = Invoke-PreCheck $sess -AssumeDesktopClosed:$AssumeDesktopClosed
        if ($Json) {
            ConvertTo-Json -InputObject ([pscustomobject]@{
                通过 = [bool]$pre.Passed; 不通过数 = $pre.FailCount; 警告数 = $pre.WarnCount; 建议 = $pre.Advice; 检查项 = @($pre.Items)
            }) -Compress -Depth 4
        } else { Show-PreCheck $sess $pre }
        if (-not $pre.Passed) { exit 2 }
    }
    elseif ($Quota -or $QuotaJson) {
        $q = Get-QuotaSnapshot
        if ($null -eq $q) { Say '本机会话记录里没有限额快照（最近没有 Codex 活动）。' 'Yellow'; exit 2 }
        $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.重置epoch).LocalDateTime
        $weekReset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.周重置epoch).LocalDateTime
        if ($QuotaJson) {
            ConvertTo-Json -InputObject ([pscustomobject]@{
                快照时间     = $q.快照时间.ToString('yyyy-MM-dd HH:mm:ss')
                来源         = $q.来源
                已用百分比   = $q.已用百分比
                窗口分钟     = $q.窗口分钟
                重置时间     = $reset.ToString('yyyy-MM-dd HH:mm:ss')
                重置epoch    = [long]$q.重置epoch
                周已用百分比 = $q.周已用百分比
                周重置时间   = $weekReset.ToString('yyyy-MM-dd HH:mm:ss')
                达到限额     = [bool]$q.达到限额
            }) -Compress -Depth 3
        } else {
            Say ('限额快照（{0}，来源 {1}）' -f $q.快照时间.ToString('yyyy-MM-dd HH:mm:ss'), $q.来源) 'Cyan'
            Say ('  5 小时窗口：已用 {0}%，重置时间 {1}' -f $q.已用百分比, $reset.ToString('yyyy-MM-dd HH:mm:ss'))
            Say ('  周窗口    ：已用 {0}%，重置时间 {1}' -f $q.周已用百分比, $weekReset.ToString('yyyy-MM-dd HH:mm:ss'))
            Say ('  达到限额  ：{0}' -f $(if ($q.达到限额) { '是' } else { '否' }))
            Say '说明：快照来自最近一次 Codex 活动；在本窗口内用到限额时，恢复时间就是上面的重置时间。'
        }
    }
    elseif ($CleanLogs) {
        $n = Remove-ExpiredLogs $LogDir $RetainDays
        Say ('已清理 {0} 个超期日志文件（保留 {1} 天）。' -f $n, $RetainDays)
        exit 0
    }
    elseif ($StateJson) {
        # 供 Web 界面一次取齐：会话、任务、运行记录、限额快照
        $q = Get-QuotaSnapshot
        $qo = $null
        if ($null -ne $q) {
            $reset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.重置epoch).LocalDateTime
            $weekReset = [DateTimeOffset]::FromUnixTimeSeconds([long]$q.周重置epoch).LocalDateTime
            $qo = [pscustomobject]@{
                快照时间     = $q.快照时间.ToString('yyyy-MM-dd HH:mm:ss')
                已用百分比   = $q.已用百分比
                重置时间     = $reset.ToString('yyyy-MM-dd HH:mm:ss')
                重置epoch    = [long]$q.重置epoch
                周已用百分比 = $q.周已用百分比
                周重置时间   = $weekReset.ToString('yyyy-MM-dd HH:mm:ss')
                达到限额     = [bool]$q.达到限额
            }
        }
        ConvertTo-Json -InputObject ([pscustomobject]@{
            会话 = @(Get-SessionRows $Top); 任务 = @(Get-TaskRows); 记录 = @(Get-RunRows); 限额 = $qo
        }) -Compress -Depth 5
    }
    elseif ($Runs -or $RunsJson) {
        if ($RunsJson) { ConvertTo-Json -InputObject @(Get-RunRows) -Compress -Depth 3 } else { Show-Runs }
    }
    elseif ($Cancel) {
        Import-TaskModule
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        Say ('已取消任务：{0}' -f $TaskName) 'Green'
        # 取消续跑任务时，配套的「关闭桌面端」任务一起取消
        $quitName = Get-QuitTaskName $TaskName
        if ($quitName -and (Remove-OwnTask $quitName)) { Say ('已同时取消配套任务：{0}' -f $quitName) }
    }
    elseif ($Tasks) { Show-Tasks }
    elseif ($ListJson) { ConvertTo-Json -InputObject @(Get-SessionRows $Top) -Compress -Depth 3 }
    elseif ($TasksJson) { ConvertTo-Json -InputObject @(Get-TaskRows) -Compress -Depth 3 }
    elseif ($Schedule -or ($Session -and $At)) { Invoke-Schedule }
    elseif ($Now) { Invoke-Now }
    elseif ($Session) { Fail '已指定会话但没说明何时执行：加 -At "HH:mm" 定时执行，或加 -Now 立即执行。' }
    else { Show-List $Top }
} catch {
    Say ('[错误] ' + $_.Exception.Message) 'Red'
    exit 1
}
