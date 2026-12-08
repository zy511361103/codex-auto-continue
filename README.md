# Codex 定时续跑

[English](README.en.md)

在设定的时间，用官方命令 `codex exec resume` 向指定的 Codex 会话自动发送「继续任务」。适用于 Codex 因 5 小时限额中断任务后，算好恢复时间让它自动续跑。

**仅适用于 Windows。**

## 环境要求

- Windows 10 / 11
- PowerShell 7 或更高版本
- 桌面版 Codex 已安装并登录

## 使用

双击 `打开界面.vbs`：

1. 在会话下拉框里选中要续跑的会话（搜索框可过滤）。
2. 设置执行时间。点「限额恢复时间」可自动填入当前 5 小时限额窗口的重置时间（+5 分钟缓冲），数据来自本机最近一次 Codex 活动留下的限额快照；也可用 +30 分钟 / +1 小时 / +5 小时快捷设置。
3. 点「登记定时任务」，然后关掉界面即可。

定时任务写入 Windows 任务计划程序，到点后在后台执行，不弹窗口。桌面端打开过的会话会被锁住，所以**执行前 5 分钟会自动关闭 Codex 桌面端**。任务列表实时显示进度（等待中 → 执行中 → 执行完成），执行完任务自动删除、结果保留在列表和「运行记录」里，完整日志在 `logs\`。执行结束会发一条 Windows 通知（完成 / 失败 / 未发送），界面没开着也能知道结果。单击运行记录或点「显示输出」，在输出窗口查看日志与实时过程；记录可删单条或清空。界面单实例运行，并记住上次选的会话、权限和提示词。

## 命令行

在 PowerShell 7 中执行：

| 操作 | 命令 |
|---|---|
| 查看会话 | `.\Invoke-CodexContinue.ps1 -List` |
| 定时续跑 | `.\Invoke-CodexContinue.ps1 -Session "会话名" -At "04:30"` |
| 立即执行 | `.\Invoke-CodexContinue.ps1 -Session "会话名" -Now` |
| 查看任务 | `.\Invoke-CodexContinue.ps1 -Tasks` |
| 取消任务 | `.\Invoke-CodexContinue.ps1 -Cancel -TaskName <任务名>` |
| 运行前自检（不耗额度） | `.\Invoke-CodexContinue.ps1 -PreCheck -Session "会话名"` |
| 查看运行记录 | `.\Invoke-CodexContinue.ps1 -Runs` |
| 查看限额快照与重置时间 | `.\Invoke-CodexContinue.ps1 -Quota` |

`-Session` 可以写会话 ID 或会话名称。其他参数见脚本开头的说明。

## 注意

- 自动关闭桌面端时，桌面端里还没发送的输入会丢失，正在运行的其他任务会被中断。
- 额度只能读到最近一次活动留下的快照，无法实时检测。限额没恢复时发送会失败，恢复后重新登记。
- 电脑需保持开机且当前用户保持登录；任务执行完会自动删除。

## 许可证

[MIT](LICENSE)
