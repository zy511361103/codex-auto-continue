' Run a command line with no console window, wait for it, and return its exit code.
' Usage: wscript.exe //B run-hidden.vbs <program> [args...]
Option Explicit
Dim sh, i, cmd, rc
If WScript.Arguments.Count = 0 Then WScript.Quit 2
Set sh = CreateObject("WScript.Shell")
cmd = Q(WScript.Arguments(0))
For i = 1 To WScript.Arguments.Count - 1
    cmd = cmd & " " & Q(WScript.Arguments(i))
Next
rc = sh.Run(cmd, 0, True)
WScript.Quit rc

Function Q(s)
    If InStr(s, " ") > 0 Then
        Q = """" & s & """"
    Else
        Q = s
    End If
End Function
