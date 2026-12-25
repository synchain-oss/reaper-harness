# SPDX-License-Identifier: MIT
#
# Sends a real Ctrl+C to a script of the harness, for the self-test on Windows. The process of the self-test must not get
# it, so this one is started with a console of its own, without a window, and starts the script there.
#   pwsh -NoProfile -File CtrlC.ps1 <file> <count> <screen> <script> [its arguments]
# It waits until <file> has <count> lines, sends Ctrl+C, writes what the script printed to <screen>, and ends with the exit
# code of the script: 98 when that did not end within a minute, 99 when it ended before the file had its lines.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$file, $count, $screen, $script = $args[0..3]
Add-Type -Namespace SelfTest -Name Console -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add); [DllImport("kernel32.dll")] public static extern bool GenerateConsoleCtrlEvent(uint kind, uint group);'
$null = [SelfTest.Console]::SetConsoleCtrlHandler([IntPtr]::Zero, $false) # whoever ignores Ctrl+C hands that down to what it starts
$psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
foreach ($a in @('-NoProfile', '-File', $script) + @($args | Select-Object -Skip 4)) { $psi.ArgumentList.Add($a) }
$psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true
$p = [Diagnostics.Process]::Start($psi)
$out = $p.StandardOutput.ReadToEndAsync()
$null = [SelfTest.Console]::SetConsoleCtrlHandler([IntPtr]::Zero, $true)
$limit = [DateTime]::UtcNow.AddSeconds(60); $seen = 0
while ($seen -lt $count -and -not $p.HasExited -and [DateTime]::UtcNow -lt $limit) {
    Start-Sleep -Milliseconds 100
    try { $s = [IO.FileStream]::new($file, 'Open', 'Read', 'ReadWrite'); $r = [IO.StreamReader]::new($s); $seen = @($r.ReadToEnd().Split("`n") | Where-Object { $_ }).Count; $r.Dispose() } catch { $seen = 0 }
}
if ($seen -ge $count) { $null = [SelfTest.Console]::GenerateConsoleCtrlEvent(0, 0) }
if (-not $p.WaitForExit(60000)) { $p.Kill(); $p.WaitForExit(); exit 98 }
[IO.File]::WriteAllText($screen, $out.Result)
exit (($seen -ge $count) ? $p.ExitCode : 99)
