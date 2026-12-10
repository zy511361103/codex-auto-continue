# Codex Auto Continue

[中文说明](README.md)

Sends a "continue" prompt to a Codex thread at a scheduled time, using the official `codex exec resume` command. Meant for the case where Codex stops after hitting its 5-hour usage limit: pick the time when the limit resets, and the thread resumes on its own.

**Windows only.**

## Requirements

- Windows 10 / 11
- PowerShell 7 or later
- The Codex desktop app, installed and signed in

## Usage

Browser version (primary): open the "Codex 定时续跑" card on the host home page, or visit `http://127.0.0.1:7868` (the service is `server.py`, localhost-only, launched and managed by the host).

1. Select the thread to continue from the drop-down (the search box filters it).
2. Set the time. 「限额恢复时间」 (Limit reset time) fills in the reset time of the current 5-hour limit window (+5 minute buffer), read from the rate-limit snapshot left by the most recent local Codex activity; the +30 min / +1 h / +5 h shortcuts are also available.
3. Click 「登记定时任务」 (Schedule task).

Desktop fallback: double-click `打开界面.vbs` (a WinForms window with the same features).

The task is registered in Windows Task Scheduler and runs in the background with no window. Threads opened in the desktop app stay locked by it, so the **Codex desktop app is closed automatically 5 minutes before the run** (if it is still active at that moment, the tool waits for it to go idle, up to 1 minute before the run). The task list shows live progress (Waiting → Running → Finished); after a run the task is removed automatically while its result stays in the list and under 「运行记录」 (Run history). Full logs are written to `logs\`. A Windows notification is sent when a run ends (finished / failed / not sent); if focus assist swallows it, an unread-result banner at the top of the window offers one-click rescheduling. When a run fails because the desktop app holds the thread lock, you are asked whether to quit the desktop app now. Failure reasons distinguish the 5-hour limit, the weekly limit, expired login, blocked network egress and timeouts. An optional checkbox wakes the PC from sleep for the run. Click a run-history row or 「显示输出」 (Show output) to view the run log and the saved last reply on two tabs of the output window; rows can be deleted individually or cleared. Logs older than the retention period (default 30 days, adjustable under run history) are cleaned automatically at startup. The interface is single-instance and remembers the last thread, permission mode and prompt.

The default prompt is 「继续任务」, which means "continue the task".

## Command line

Run in PowerShell 7:

| Action | Command |
|---|---|
| List threads | `.\Invoke-CodexContinue.ps1 -List` |
| Schedule a run | `.\Invoke-CodexContinue.ps1 -Session "thread name" -At "04:30"` |
| Run now | `.\Invoke-CodexContinue.ps1 -Session "thread name" -Now` |
| List scheduled tasks | `.\Invoke-CodexContinue.ps1 -Tasks` |
| Cancel a task | `.\Invoke-CodexContinue.ps1 -Cancel -TaskName <task name>` |
| Pre-flight check (no quota used) | `.\Invoke-CodexContinue.ps1 -PreCheck -Session "thread name"` |
| Show run history | `.\Invoke-CodexContinue.ps1 -Runs` |
| Show limit snapshot and reset time | `.\Invoke-CodexContinue.ps1 -Quota` |
| Unit tests | `pwsh -NoProfile -File Tests.ps1` |
| Web service (host-managed) | `python server.py` (default port 7868) |

`-Session` accepts a thread ID or a thread name. Messages and labels inside the app are in Chinese.

## Notes

- When the desktop app is closed automatically, unsent input in it is lost and any other task running in it is interrupted.
- Quota usage is only readable from the snapshot left by the most recent activity, not in real time. If the limit has not reset, the run fails and you need to schedule it again.
- The PC must stay on and signed in. Each scheduled task deletes itself after it runs.

## License

[MIT](LICENSE)
