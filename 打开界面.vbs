' Open the CodexContinueGui.ps1 window without showing a console box.
Dim sh, fso, pwsh, scriptDir, i, cmd
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
pwsh = sh.ExpandEnvironmentStrings("%LOCALAPPDATA%") & "\Microsoft\WindowsApps\pwsh.exe"
If Not fso.FileExists(pwsh) Then pwsh = "pwsh.exe"
cmd = """" & pwsh & """ -NoProfile -ExecutionPolicy Bypass -File """ & scriptDir & "\CodexContinueGui.ps1"""
For i = 0 To WScript.Arguments.Count - 1
    cmd = cmd & " " & Q(WScript.Arguments(i))
Next
sh.Run cmd, 0, False

Function Q(s)
    If InStr(s, " ") > 0 Then
        Q = """" & s & """"
    Else
        Q = s
    End If
End Function
