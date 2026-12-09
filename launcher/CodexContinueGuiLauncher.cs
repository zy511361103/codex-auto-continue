using System;
using System.Diagnostics;
using System.IO;

namespace CodexContinueLauncher
{
    // Process anchor for the host launcher: stays alive under a unique
    // process name while the hidden GUI runs, and forwards its exit code.
    internal static class Program
    {
        [STAThread]
        private static int Main(string[] args)
        {
            string dir = AppDomain.CurrentDomain.BaseDirectory;
            string pwsh = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Microsoft", "WindowsApps", "pwsh.exe");
            if (!File.Exists(pwsh)) pwsh = "pwsh.exe";
            string script = Path.Combine(dir, "CodexContinueGui.ps1");

            var psi = new ProcessStartInfo
            {
                FileName = pwsh,
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = dir
            };
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"";
            foreach (string a in args) psi.Arguments += " \"" + a + "\"";
            try
            {
                using (Process p = Process.Start(psi))
                {
                    p.WaitForExit();
                    return p.ExitCode;
                }
            }
            catch (Exception)
            {
                return 1;
            }
        }
    }
}