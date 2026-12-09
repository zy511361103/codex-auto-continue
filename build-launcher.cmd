@echo off
rem Build the GUI launcher exe (unique-process-name anchor). Uses .NET Framework csc, no extra install.
C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:winexe /optimize+ /out:"%~dp0CodexContinueGui.exe" "%~dp0launcher\CodexContinueGuiLauncher.cs"