' Open the CodexContinueGui window without a console box, via the module
' launcher exe (a unique process name used to detect the running state).
Dim sh, fso, scriptDir, exe, i, cmd
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
exe = scriptDir & "\CodexContinueGui.exe"
cmd = """" & exe & """"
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