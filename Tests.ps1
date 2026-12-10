# 单元测试：只测纯函数与带fixture的解析逻辑，不碰真实会话、不消耗额度、不登记任务。
# 运行：pwsh -NoProfile -File Tests.ps1 （CI 在 GitHub Actions 的 windows-latest 上跑同一份）
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'Invoke-CodexContinue.ps1') -LoadOnly

$script:failures = @()
function Assert([bool]$Cond, [string]$Name) {
    if ($Cond) { Write-Host ('  [通过] ' + $Name) }
    else { Write-Host ('  [失败] ' + $Name); $script:failures += $Name }
}
function Assert-Throws([scriptblock]$Block, [string]$Name) {
    $threw = $false
    try { & $Block } catch { $threw = $true }
    Assert $threw $Name
}

Write-Host '== 时间解析 =='
$future = (Get-Date).AddHours(2)
$r = Resolve-At $future.ToString('HH:mm')
$expF = (Get-Date).Date.AddHours($future.Hour).AddMinutes($future.Minute)
if ($expF -le (Get-Date)) { $expF = $expF.AddDays(1) }
Assert ($r -eq $expF) 'HH:mm 取最近的未来同刻（跨天也对）'
$past = (Get-Date).AddHours(-2)
$r = Resolve-At $past.ToString('HH:mm')
$expP = (Get-Date).Date.AddHours($past.Hour).AddMinutes($past.Minute)
if ($expP -le (Get-Date)) { $expP = $expP.AddDays(1) }
Assert ($r -eq $expP) 'HH:mm 已过则下一个同刻'
$r = Resolve-At '2030-01-02 03:04'
Assert ($r.Year -eq 2030 -and $r.Minute -eq 4) '完整格式'
Assert-Throws { Resolve-At 'not-a-time' } '非法格式报错'
Assert-Throws { Resolve-At '2000-01-01 00:00' } '过去的全时间报错'

Write-Host '== 失败原因分类 =='
Assert ((Get-RunFailureReason 'thread already has an active writer') -match '桌面端占用') '会话锁'
Assert ((Get-RunFailureReason '403 Forbidden') -match '代理节点被拦') '网络被拒'
Assert ((Get-RunFailureReason 'You have reached your weekly usage limit') -match '周限额') '周限额优先于5小时'
Assert ((Get-RunFailureReason 'usage limit reached') -match '5 小时') '5小时限额'
Assert ((Get-RunFailureReason 'HTTP 401 Unauthorized') -match '登录态失效') '认证失效'
Assert ((Get-RunFailureReason 'request timed out') -match '超时') '超时'
Assert ((Get-RunFailureReason 'something else') -match '详见日志') '兜底'

Write-Host '== 任务名与模式 =='
Assert ((Get-QuitTaskName 'CodexContinue_20300102_0304_abcd1234') -eq 'CodexContinueQuit_20300102_0304_abcd1234') '配套任务名映射'
Assert ((Get-QuitTaskName 'Other_1') -eq '') '非续跑任务名返回空'
$ctx = [pscustomobject]@{ Cwd = 'C:\'; ApprovalPolicy = 'never'; SandboxType = 'danger-full-access' }
Assert ((Resolve-Mode 'Inherit' $ctx).Mode -eq 'FullAccess') '沿用完全访问'
$ctx.SandboxType = 'workspace-write'
Assert ((Resolve-Mode 'Inherit' $ctx).Mode -eq 'WorkspaceWrite') '沿用可写工作区'
$m = Resolve-Mode 'ReadOnly' $ctx
Assert (($m.ExtraArgs -join ' ') -match 'sandbox_mode=read-only') '只读参数'
$sess = [pscustomobject]@{ Id = 'abcd1234-0000-4000-8000-000000000000'; Name = 'x'; Rollout = ''; LastActive = (Get-Date) }
$args2 = Build-CodexArgs $sess '继续任务' $m 'C:\last.txt'
Assert (($args2 -join ' ') -match '^exec resume' -and ($args2 -contains '--skip-git-repo-check') -and ($args2 -contains $sess.Id)) 'resume 命令形态'

Write-Host '== 收尾启发式 =='
Assert (Test-ClosingText '任务完成，产物已交付。') '中文收尾'
Assert (Test-ClosingText 'All done. Let me know if you need more.') '英文收尾'
Assert (-not (Test-ClosingText '正在继续处理下一步，请稍等。')) '进行中不算收尾'

Write-Host '== 限额快照解析（fixture） =='
$root = Join-Path ([IO.Path]::GetTempPath()) ('codex-continue-tests-' + [guid]::NewGuid().ToString('N'))
$sdir = Join-Path $root 'sessions\2026\12\10'
New-Item -ItemType Directory -Force -Path $sdir | Out-Null
$script:CodexHome = $root
$nowU = (Get-Date).ToUniversalTime()
$resetEpoch = [DateTimeOffset]::UtcNow.AddHours(3).ToUnixTimeSeconds()
$weekEpoch = [DateTimeOffset]::UtcNow.AddDays(6).ToUnixTimeSeconds()
function Write-Rollout([string]$Path, [string[]]$Lines) { ($Lines -join "`n") | Set-Content -LiteralPath $Path -Encoding UTF8 }
$validLine = '{"timestamp":"' + $nowU.ToString('yyyy-MM-ddTHH:mm:ssZ') + '","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":42.0,"window_minutes":300,"resets_at":' + $resetEpoch + '},"secondary":{"used_percent":46.0,"window_minutes":10080,"resets_at":' + $weekEpoch + '},"rate_limit_reached_type":null}}}'
$emptyLine = '{"timestamp":"' + $nowU.AddMinutes(5).ToString('yyyy-MM-ddTHH:mm:ssZ') + '","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}'
$oldLine = '{"timestamp":"' + $nowU.AddDays(-1).ToString('yyyy-MM-ddTHH:mm:ssZ') + '","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":10.0,"window_minutes":300,"resets_at":' + ($resetEpoch - 86400) + '},"secondary":{"used_percent":1.0,"window_minutes":10080,"resets_at":' + $weekEpoch + '},"rate_limit_reached_type":null}}}'
$fileA = Join-Path $sdir 'rollout-2026-12-10T00-00-00-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jsonl'
$fileB = Join-Path $sdir 'rollout-2026-12-09T00-00-00-bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.jsonl'
$fileC = Join-Path $sdir 'rollout-2026-12-10T00-00-00-cccccccc-cccc-4ccc-8ccc-cccccccccccc.jsonl'
Write-Rollout $fileA @('{"type":"session_meta"}', $validLine, $emptyLine)
Write-Rollout $fileB @($oldLine)
Write-Rollout $fileC @($emptyLine)
$q = Get-QuotaSnapshot
Assert ($null -ne $q) 'fixture 能取到快照'
Assert ($q.已用百分比 -eq 42) '跳过 premium 空壳取有效快照'
Assert ($q.来源 -like '*aaaaaaaa*') '跨文件取时间最新'
Assert ((Get-QuotaView).PrimaryReached -eq $false) '未达限额判定'
# 桌面端忙碌判定：刚写过的记录=忙；改旧时间=闲
Assert (Get-DesktopBusy) '新写入记录判定为忙'
foreach ($f in @($fileA, $fileB, $fileC)) { (Get-Item -LiteralPath $f).LastWriteTime = (Get-Date).AddMinutes(-10) }
Assert (-not (Get-DesktopBusy)) '旧记录判定为闲'

Write-Host '== 最后助手回复（fixture） =='
$assistant = '{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"全部完成，总结如下。"}]}}'
$user = '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"继续"}]}}'
Write-Rollout $fileA @($assistant, $user)
Assert ((Get-LastAssistantText $fileA) -eq '全部完成，总结如下。') '跳过用户消息取最后助手回复'

Write-Host '== 日志保留清理 =='
$ld = Join-Path $root 'logs'
New-Item -ItemType Directory -Force -Path $ld | Out-Null
$old = Join-Path $ld '20261001-000000_abcd1234.log'
Set-Content -LiteralPath $old -Value 'x' -Encoding UTF8
(Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddDays(-40)
$oldLast = $old -replace '\.log$', '.last-message.txt'
Set-Content -LiteralPath $oldLast -Value 'y' -Encoding UTF8
$new = Join-Path $ld '20261210-000000_abcd1234.log'
Set-Content -LiteralPath $new -Value 'z' -Encoding UTF8
$n = Remove-ExpiredLogs $ld 30
Assert ($n -eq 1) '只清理超期文件'
Assert (-not (Test-Path -LiteralPath $old)) '超期日志已删'
Assert (-not (Test-Path -LiteralPath $oldLast)) '对应回复一并删除'
Assert (Test-Path -LiteralPath $new) '新日志保留'

Write-Host '== StateJson 聚合 =='
$sj = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'Invoke-CodexContinue.ps1') -StateJson -LogDir $ld | ConvertFrom-Json
Assert ($null -ne $sj.PSObject.Properties['会话']) 'StateJson 含会话'
Assert ($null -ne $sj.PSObject.Properties['任务']) 'StateJson 含任务'
Assert (@($sj.记录).Count -ge 1) 'StateJson 含运行记录'
Assert ($null -ne $sj.PSObject.Properties['限额']) 'StateJson 含限额字段'

Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
if ($script:failures.Count -gt 0) {
    Write-Host ('失败 {0} 项：{1}' -f $script:failures.Count, ($script:failures -join '、'))
    exit 1
}
Write-Host '全部测试通过。'
exit 0