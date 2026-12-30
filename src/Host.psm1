# SPDX-License-Identifier: MIT
#
# Starts REAPER and watches it: the only place in the repository that builds the -cfgfile argument.
#   Invoke-HarnessHost       starts one REAPER and waits for it to exit on its own; on timeout, at the kill point or
#                            when a dialog blocks it, ends it by the PID it was started with. Refuses to start unless
#                            the caller holds the default GUI lock
#   Get-HarnessModalVerdict  how to treat one window (pure function, used directly by the self-test)
#   Resolve-HarnessExitedUtc the moment the process exited: when the value the process reports cannot be trusted
#                            (real machines occasionally report the year 1601) the moment the exit was noticed is
#                            used instead (pure function, used directly by the self-test)
#   Get-HarnessModuleVerdict whether every watched plugin binary was loaded from the expected private copy (pure)
# Rules: only windows that belong to the started PID are looked at or clicked (if the user's own REAPER is open, its
# dialogs are never touched); the only thing clicked automatically is "REAPER Query" (save prompt, answered "No");
# render, plugin scan and peak building progress windows are let through, unless the title reports trouble; any other
# visible dialog that stays for 0.5 s or more counts as stuck: it is closed, the process is ended and the status is
# Modal, which the caller turns into INCOMPLETE. Processes are only ever ended by the PID this function started.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Guard.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Locks.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'MacFiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'MacProcess.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'MacWindows.psm1') -ErrorAction Stop

if (-not ('HarnessWin' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class HarnessWin
{
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32")] static extern bool EnumChildWindows(IntPtr h, EnumProc p, IntPtr l);
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32")] static extern int GetDlgCtrlID(IntPtr h);
    [DllImport("user32")] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);

    // Top-level windows owned by pid, one row each: handle TAB visible(0/1) TAB class TAB title
    public static string[] Windows(uint pid)
    {
        var rows = new List<string>();
        EnumWindows((h, l) =>
        {
            uint owner;
            GetWindowThreadProcessId(h, out owner);
            if (owner != pid) return true;
            var c = new StringBuilder(256);
            var t = new StringBuilder(512);
            GetClassName(h, c, 256);
            GetWindowText(h, t, 512);
            rows.Add(h.ToInt64() + "\t" + (IsWindowVisible(h) ? 1 : 0) + "\t" + c + "\t" + t);
            return true;
        }, IntPtr.Zero);
        return rows.ToArray();
    }

    public static bool Press(long dialog, int ctrlId)
    {
        IntPtr hit = IntPtr.Zero;
        EnumChildWindows(new IntPtr(dialog), (h, l) => { if (GetDlgCtrlID(h) == ctrlId) hit = h; return true; }, IntPtr.Zero);
        if (hit == IntPtr.Zero) return false;
        PostMessage(hit, 0xF5, IntPtr.Zero, IntPtr.Zero); // BM_CLICK
        return true;
    }

    public static void Close(long window) { PostMessage(new IntPtr(window), 0x10, IntPtr.Zero, IntPtr.Zero); } // WM_CLOSE
}
'@
}

$script:IdNo = 7

# Dialogs known to block: title -> name. The name goes into the result json; unknown ones are recorded as
# unknown-dialog with the title (paths masked).
$script:KnownModals = [ordered]@{
    'Project Load Warning'            = 'project-load-warning'
    'REAPER Error'                    = 'reaper-error'
    'Select files to save or delete'  = 'record-save-prompt'
    'REAPER'                          = 'no-audio-device'
}

# How to treat a window: Ignore (not a dialog / not visible), PressNo (save prompt), Benign (render, plugin scan and
# peak building progress windows, which go away on their own, the finished render window, which stays until REAPER
# quits, and the floating window of a plugin or of an FX chain, which is no dialog at all), Fatal (stuck; Name says
# which). A title that starts like a progress window but reports trouble ("Render failed") does not go away on its own:
# left alone it would only end at the timeout, and the outcome would not name it. A floating FX window has the dialog
# class too; REAPER titles it with the plugin type and its name ("VST3: Name (Vendor) - Track 1 [1/2]"), or "FX: " for
# a chain, anchored at the start and in that case. A dialog a plugin opens itself has a title of its own, so it is
# still unknown, and stuck. The capture service (Capture.psm1) takes shots of a plugin's window only, never of a chain's.
$script:PluginFormats = 'VST3i?|VSTi?|CLAPi?|JS'
$script:PluginWindow = "^(?:$($script:PluginFormats)|FX): "     # the watchdog: a plugin's or a chain's window
$script:PluginOnlyWindow = "^(?:$($script:PluginFormats)): "    # a shot: a plugin's window only
function Get-HarnessModalVerdict {
    param([string]$Class, [bool]$Visible, [string]$Title)
    if (-not $Visible -or $Class -cne '#32770') { return [pscustomobject]@{ Action = 'Ignore'; Name = '' } }
    if ($Title -ceq 'REAPER Query') { return [pscustomobject]@{ Action = 'PressNo'; Name = 'save-prompt' } }
    if ($Title -cmatch $script:PluginWindow) { return [pscustomobject]@{ Action = 'Benign'; Name = 'plugin-window' } }
    if ($Title -inotmatch 'fail|error') {
        if ($Title -imatch '^Render') { return [pscustomobject]@{ Action = 'Benign'; Name = 'render-progress' } }
        if ($Title -imatch '^Scanning') { return [pscustomobject]@{ Action = 'Benign'; Name = 'plugin-scan-progress' } }
        if ($Title -imatch '^Building peaks') { return [pscustomobject]@{ Action = 'Benign'; Name = 'peaks-progress' } }
        # What the render window of a render started from a script turns into when it is done ("Finished in 0:06 (1.0x
        # realtime)" on REAPER 7.82): it stays until REAPER quits and does not keep it from quitting. Case-sensitive and
        # anchored, with the blank: another box that merely mentions it stays unknown
        if ($Title -cmatch '^Finished in ') { return [pscustomobject]@{ Action = 'Benign'; Name = 'render-finished' } }
    }
    # The evaluation licence reminder (title "About REAPER ..."): never dismissed automatically; treated as stuck and
    # named, so the user can buy a licence
    if ($Title -imatch '^About REAPER') { return [pscustomobject]@{ Action = 'Fatal'; Name = 'license-nag' } }
    $name = $script:KnownModals.Contains($Title) ? $script:KnownModals[$Title] : 'unknown-dialog'
    [pscustomobject]@{ Action = 'Fatal'; Name = $name }
}

# The same for a dialog on macOS (MacWindows.psm1), by the same titles. Nothing is clicked there, so the save prompt is a
# dialog like any other, and stuck. Whether macOS tells titles is Told: without them a dialog may as well be a window that
# shows progress, so REAPER is left to its time limit, and the reason says that there was one.
function Get-HarnessMacPanelVerdict([string]$Told, [string]$Title) {
    if ($Told -cne 'told') { return [pscustomobject]@{ Action = 'Benign'; Name = 'dialog-without-title' } }
    $verdict = Get-HarnessModalVerdict -Class '#32770' -Visible $true -Title $Title
    if ($verdict.Action -ceq 'PressNo') { $verdict.Action = 'Fatal' }
    $verdict
}

# A title may contain a project path, and a path may contain spaces (a user name, for one), so nothing short of the
# next double quote or the end of the title can be taken for its end: from its start (Get-HarnessPathPattern in
# Guard.psm1) up to there it becomes <path>. Then the title is cut to 40 characters.
$script:TitlePath = Get-HarnessPathPattern -WindowsBody '[^"]' -PosixEnds '"'
function ConvertTo-HarnessSafeTitle([string]$Title) {
    $t = $Title -replace $script:TitlePath, '<path>'
    $t.Length -gt 40 ? $t.Substring(0, 40) : $t
}

# Handle count and memory of the process. Only one case of a process that has just exited is recognised, returning
# Exited = $true (the caller reports "the process exited before the sample"): the counters are read through get_
# methods, because when the process has exited .NET throws InvalidOperationException (PowerShell wraps it in a
# MethodInvocationException), caught here. Properties are not used: a throwing property getter is swallowed by
# PowerShell into an empty value (handles $null, memory 0), which would look like "no growth".
# Only when the exception (or its inner one) is an InvalidOperationException and the process really has exited is it
# this case; any other exception is rethrown.
function Get-HarnessProcessSample([System.Diagnostics.Process]$Process) {
    try {
        $Process.Refresh()
        $h = $Process.get_HandleCount(); $pm = $Process.get_PrivateMemorySize64(); $ws = $Process.get_WorkingSet64()
    } catch {
        $ex = $_.Exception
        $exitedNow = ($ex -is [InvalidOperationException] -or $ex.InnerException -is [InvalidOperationException]) -and ($Process.HasExited -eq $true)
        if (-not $exitedNow) { throw }
        return [pscustomobject]@{ Exited = $true; Handles = $null; PrivateMB = $null; WorkingMB = $null }
    }
    [pscustomobject]@{ Exited = $false; Handles = $h; PrivateMB = [math]::Round($pm / 1MB, 1); WorkingMB = [math]::Round($ws / 1MB, 1) }
}

# Full paths of the modules (DLLs) loaded in the process right now, or $null when they cannot be read at this moment
# (the process is starting or exiting, or has exited). Never throws for those cases.
function Get-HarnessProcessModulePaths($Process) {
    try {
        $Process.Refresh()
        if ($Process.HasExited) { return $null }
        if (Test-HarnessMac) { return Get-HarnessMacLoadedFiles $Process.Id } # .NET lists hardly any there
        $names = @($Process.Modules | ForEach-Object { $_.FileName } | Where-Object { $_ })
    } catch { return $null }
    , $names
}

# Pure function: several marks' process counters complete or not. Complete returns $null; marks missed because the
# process exited before the sample are named as such; any other gap is reported separately.
function Get-HarnessMarkProblem {
    param($Samples, [string[]]$LostAt = @(), [Parameter(Mandatory)][string[]]$Need)
    $missing = @($Need | Where-Object { -not ($Samples -and $Samples.Contains($_)) })
    if (-not $missing.Count) { return $null }
    $lostHere = @($missing | Where-Object { $_ -in $LostAt })
    if ($lostHere.Count) { return "the process exited before the sample (no handle and memory counts at $($lostHere -join ', '))" }
    "no process counters at $($missing -join ', ')"
}

# The moment the process exited. Process.ExitTime occasionally reads FILETIME 0 on real machines (1601-01-01 in
# UTC): earlier than this launch, so it cannot be true. Used as an upper bound such a value would reject everything
# the launch wrote. So the reported value (Reported) is only trusted inside [NotBeforeUtc (just before the start),
# NoticedUtc (when the exit was noticed) + 1 s] (the 1 s covers the different resolution of the two clocks);
# otherwise NoticedUtc is used: it is a few hundred milliseconds after the exit and only widens the bound a little.
# All arguments are UTC.
function Resolve-HarnessExitedUtc {
    param([Nullable[datetime]]$Reported, [Parameter(Mandatory)][datetime]$NotBeforeUtc, [Parameter(Mandatory)][datetime]$NoticedUtc)
    if ($null -ne $Reported -and $Reported -ge $NotBeforeUtc -and $Reported -le $NoticedUtc.AddSeconds(1)) { return [datetime]$Reported }
    $NoticedUtc
}

# Whether two paths name one file: the same full path, or the same volume serial and file ID (a hard link, a subst
# drive or a junction leading to the same file). An identity that cannot be read is never "the same".
function Test-HarnessSameFile([string]$A, [string]$B) {
    if (-not $A -or -not $B) { return $false }
    if ([string]::Equals([IO.Path]::GetFullPath($A), [IO.Path]::GetFullPath($B), [StringComparison]::OrdinalIgnoreCase)) { return $true }
    $ia = Get-HarnessFileIdentity $A; $ib = Get-HarnessFileIdentity $B
    [bool]($ia -and $ib -and -not $ia.StartsWith('ERROR:') -and $ia -ceq $ib)
}

# Pure function: did every watched plugin binary load from its expected private file, and nothing of the same file
# name from anywhere else? Expected: binary leaf name -> expected full path. Seen: leaf name -> full paths seen
# loaded in the process (any spelling). SameFile: scriptblock (a, b) -> whether two paths are the same file
# (string comparison first, file identity second; injectable for the self-test).
# On macOS a name stands for a bundle: another file of the private one changes nothing, any file of another one is Foreign.
# Per binary: Private (the expected file seen and none of that name from elsewhere), Foreign (some other file of that name
# seen, whether or not the private one was too), Unseen (neither). Verdict: Proven when all are Private; Foreign when any is Foreign;
# otherwise Unseen. Nothing expected is Unseen as well: with no binary checked nothing has been proven.
function Get-HarnessModuleVerdict {
    param([Parameter(Mandatory)][hashtable]$Expected, [hashtable]$Seen = @{}, [scriptblock]$SameFile = $null)
    if ($Expected.get_Count() -eq 0) { return [pscustomobject]@{ Verdict = 'Unseen'; Binaries = [ordered]@{} } }
    $same = $SameFile ?? ${function:Test-HarnessSameFile}
    $rows = [ordered]@{}
    foreach ($leaf in @($Expected.get_Keys() | Sort-Object)) {
        $paths = @($Seen.ContainsKey($leaf) ? $Seen[$leaf] : @())
        $foreign = @($paths | Where-Object { -not (& $same (Get-HarnessIdentPath $_) (Get-HarnessIdentPath $Expected[$leaf])) })
        $private = @($paths | Where-Object { & $same $_ $Expected[$leaf] })
        $rows[$leaf] = $foreign.Count ? 'Foreign' : ($private.Count ? 'Private' : 'Unseen')
    }
    $states = @($rows.get_Values())
    $verdict = ('Foreign' -in $states) ? 'Foreign' : (('Unseen' -in $states) ? 'Unseen' : 'Proven')
    [pscustomobject]@{ Verdict = $verdict; Binaries = $rows }
}

function Stop-HostRefuse([string]$Why) { throw [System.InvalidOperationException]::new("REFUSED: $Why") }

# For a run that was stopped: it has no result any more to say it in
function Write-LeftRunning([string]$note) { [Console]::Error.WriteLine($note) }

# Starts REAPER and waits for it to exit. Status: Exited / Timeout (TimeoutSec reached) / Killed (KillAfterSec
# reached, for the negative cases) / Modal (a stuck dialog) / Error (watching it failed, Error says how: its counters
# could not be read, for one). Once the process is started nothing in here throws: only this function knows the process,
# so whatever goes wrong it is ended by its PID like at a timeout, and the caller gets the same StillRunning as there.
# Refused before anything starts, with no way around it for a Launcher either: Lock is not an object from
# Enter-HarnessLocks holding the default GUI lock; an element of ReaperArgs contains a double quote (the arguments go
# to the process one by one, a quote of its own would arrive escaped); ReaperArgs names the configuration file switch
# again (REAPER would take the later value, so the guarded one has to be the only one).
# Pid, StartedUtc (just before the start) and ExitedUtc (when the process exited; with StillRunning, when the harness
# gave up) describe the launch; SampleLost lists the marks whose counters could not be taken because the process had
# already exited.
# StillRunning is always there: $true when the watchdog ended the process and it is still around after waiting for it.
# The caller then records INCOMPLETE, keeps its locks and starts nothing more: the next start would run next to it.
# WatchFiles: label -> path; when a file appears the process handle and memory counters are sampled once (the Lua
# driver uses this to mark the start and end of a loop).
# WatchModules: names of binaries as Get-HarnessModuleName gives them; on every poll the full paths of loaded modules
# with these names are collected
# (Modules: leaf -> paths seen, ModuleScans: how many polls read the module list: one that got no list, or an empty one,
# does not count, since the list of a running process always has its executable). PluginModules: every
# loaded .vst3 / .clap binary seen during those polls, watched or not (shows whether any other plugin was loaded).
# Launcher is for the self-test only: it receives the prepared ProcessStartInfo and returns the started Process.
# Sampler and ModuleSampler are for the self-test only too: they replace Get-HarnessProcessSample and
# Get-HarnessProcessModulePaths. So is Stopper: it replaces the call that ends the process, so a process that cannot
# be ended can be tested.
# StartedList: a list of the caller; it gets one row (Pid, StartUtc) right after the start, so that the caller knows of
# the process even when something later in here throws. Get-HarnessOwnProcessesLeft reads those rows.
# Unset: environment variables removed from what the process inherits (Environment then sets its own).
# Captures: the shots of a step's held windows (Capture.psm1, built by the caller first). The capture service runs on a
# thread of its own from right after the start until the process has exited or was ended, and looks only at this PID's
# windows. CaptureStopped: whether it stopped in time ($null without captures).
# Off Windows, where Assert-HarnessPlatform lets nobody get to yet, REAPER is started, found and ended by MacProcess.psm1.
# It is not a child of this process, so there is no exit code (CrashReport: whether macOS wrote a report about it, $null
# when that is not known), and only its dialogs are looked at (MacWindows.psm1): none is clicked or closed, and when they
# cannot be looked at nothing is started. One that cannot be found after the start may run all the same: that is
# StillRunning with the Pid 0. So is one that left a process of its own.
function Invoke-HarnessHost {
    param(
        [Parameter(Mandatory)][string]$ReaperExe,
        [string[]]$ReaperArgs = @(),
        [hashtable]$Environment = @{},
        [string]$WorkDir = '',
        [double]$TimeoutSec = 90,
        [double]$KillAfterSec = 0,
        [hashtable]$WatchFiles = @{},
        [string[]]$WatchModules = @(),
        $Lock = $null,
        [scriptblock]$Launcher = $null,
        [scriptblock]$Sampler = $null,
        [scriptblock]$ModuleSampler = $null,
        [scriptblock]$Stopper = $null,
        $StartedList = $null,
        [string[]]$Unset = @(),
        [object[]]$Captures = @()
    )
    if (-not (Test-HarnessLockHeld -Lock $Lock -Name (Get-HarnessDefaultGuiLock))) { Stop-HostRefuse 'REAPER is only started while holding the default GUI lock: pass the object from Enter-HarnessLocks as -Lock' }
    if (-not $IsWindows -and $Captures.Count) { Stop-HostRefuse 'shots of a window are taken on Windows only' }
    if (-not $IsWindows -and -not $Launcher) { $null = Get-HarnessMacPanels $PID }
    $cfgArgs = @('-nosplash', '-newinst', '-cfgfile', (Get-HarnessCfgArgument)) + @($IsWindows ? @() : '-noactivate')
    foreach ($element in $ReaperArgs) {
        $text = [string]$element
        if ($text.Contains('"')) { Stop-HostRefuse '-ReaperArgs contains a double quote: the arguments are passed one by one and need no quoting of their own' }
        if ($text.Trim() -ieq $cfgArgs[2]) { Stop-HostRefuse '-ReaperArgs names the configuration file switch again: only the guarded value may reach REAPER' }
    }
    $psi = [Diagnostics.ProcessStartInfo]::new($ReaperExe)
    foreach ($element in ($cfgArgs + $ReaperArgs)) { $psi.ArgumentList.Add($element) }
    $psi.UseShellExecute = $false
    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
    # Unset: names taken out of the inherited environment; what this launch sets comes after, so it wins
    foreach ($k in $Unset) { $null = $psi.Environment.Remove($k) }
    foreach ($k in $Environment.get_Keys()) { $psi.Environment[[string]$k] = [string]$Environment[$k] }
    $status = $null
    $modal = $null
    $dismissed = [Collections.Generic.List[string]]::new()
    $titles = [Collections.Generic.SortedSet[string]]::new()
    $marks = [ordered]@{}
    $lost = [Collections.Generic.List[string]]::new()
    $firstSeen = @{}
    $modSeen = @{}
    foreach ($leaf in $WatchModules) { $modSeen[$leaf] = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
    $plugSeen = [Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $modScans = 0
    $hostError = $null
    $service = $null
    $captureStopped = $null
    $stillRunning = $false
    $watched = $false # a stopped pipeline (Ctrl+C) runs no catch, only the finally below
    $startedUtc = [DateTime]::UtcNow # taken before the start: files written by this launch are never older
    $mark = $cfgArgs[2..3] -join ' ' # how REAPER is told from every other process where it is started through open
    $mac = $null; $proc = $null; $ownPid = 0; $ownStart = $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        # The start is in here too: nothing may come between it and the finally
        $mac = ($IsWindows -or $Launcher) ? $null : (Start-HarnessMacReaper $psi $mark)
        if ($mac -and -not $mac.Process) {
            $watched = $true
            return [pscustomobject]@{
                Status = 'Error'; ExitCode = $null; Seconds = [math]::Round(([DateTime]::UtcNow - $startedUtc).TotalSeconds, 1); Pid = 0; StartedUtc = $startedUtc; ExitedUtc = [DateTime]::UtcNow
                Modal = $null; Dismissed = @(); Windows = @(); Marks = [ordered]@{}; SampleLost = @(); Modules = @{}; ModuleScans = 0
                PluginModules = @(); StillRunning = $true; Error = ($mac.Why -replace '\s+', ' '); CaptureStopped = $null; CrashReport = $null
            }
        }
        $proc = $Launcher ? (& $Launcher $psi) : ($mac ? $mac.Process : [Diagnostics.Process]::Start($psi))
        $ownPid = $proc.Id
        $ownStart = Get-HarnessProcessStartUtc $proc
        if ($null -ne $StartedList) { $StartedList.Add([pscustomobject]@{ Pid = $ownPid; StartUtc = $ownStart }) }
        $sw.Restart() # the limits count from here, not from before the start
        # The PID cannot name another process while the service runs: $proc holds the handle of the process started here
        # until after the stop below, and Windows does not hand out the number of a process while a handle to it is open.
        # The service checks the start time as well, and leaves by itself once the process is gone or at its deadline
        if ($Captures.Count) {
            $startUtc = Get-HarnessProcessStartUtc $proc
            $service = [HarnessCapture]::new([uint32]$ownPid, [long]($startUtc ? $startUtc.ToFileTimeUtc() : 0), $script:PluginOnlyWindow, [string[]]@($Captures.Req), [string[]]@($Captures.Png),
                [string[]]@($Captures.Done), [string[]]@($Captures.Err), [int](($TimeoutSec + 30) * 1000))
            $service.Start()
        }
        while (-not $proc.HasExited) {
            Start-Sleep -Milliseconds 250
            $now = $sw.Elapsed.TotalSeconds
            if ($KillAfterSec -gt 0 -and $now -ge $KillAfterSec) { $status = 'Killed'; break }
            if ($now -ge $TimeoutSec) { $status = 'Timeout'; break }
            if ($WatchModules.Count) {
                $paths = @(($ModuleSampler ? (& $ModuleSampler $proc) : (Get-HarnessProcessModulePaths $proc)) | Where-Object { $_ })
                if ($paths.Count) {
                    $modScans++
                    foreach ($modPath in $paths) {
                        $leaf = Get-HarnessModuleName $modPath
                        # Up to the first / it is the name of the bundle (macOS), where the program can be called something else
                        foreach ($w in $WatchModules) { if ([string]::Equals($leaf.Split('/')[0], $w.Split('/')[0], [StringComparison]::OrdinalIgnoreCase)) { $null = $modSeen[$w].Add($modPath) } }
                        if ($leaf -match '\.(vst3|clap)(/Contents/MacOS/[^/]+)?$') { $null = $plugSeen.Add($modPath) }
                    }
                }
            }
            foreach ($row in ($IsWindows ? [HarnessWin]::Windows([uint32]$ownPid) : ($mac ? (Get-HarnessMacPanels $ownPid) : @()))) {
                $f = $row -split "`t", 4
                $verdict = $IsWindows ? (Get-HarnessModalVerdict -Class $f[2] -Visible ($f[1] -eq '1') -Title $f[3]) : (Get-HarnessMacPanelVerdict $f[2] $f[3])
                if ($verdict.Action -eq 'Ignore') { continue }
                $null = $titles.Add($verdict.Name + ($verdict.Name -eq 'unknown-dialog' ? ':' + (ConvertTo-HarnessSafeTitle $f[3]) : ''))
                $h = [long]$f[0]
                if ($verdict.Action -eq 'PressNo') {
                    if ([HarnessWin]::Press($h, $script:IdNo)) { $dismissed.Add($verdict.Name) }
                } elseif ($verdict.Action -eq 'Fatal') {
                    if (-not $firstSeen.ContainsKey($h)) { $firstSeen[$h] = $now }
                    elseif ($now - $firstSeen[$h] -ge 0.5) { $modal = $verdict.Name; if ($IsWindows) { [HarnessWin]::Close($h) }; $status = 'Modal'; break }
                }
            }
            if ($status) { break }
            foreach ($label in @($WatchFiles.get_Keys())) {
                if ($marks.Contains($label) -or $label -in $lost -or -not (Test-Path -LiteralPath $WatchFiles[$label])) { continue }
                $sample = $Sampler ? (& $Sampler $proc) : (Get-HarnessProcessSample $proc)
                if ($sample.Exited) { $lost.Add($label) } else { $marks[$label] = $sample }
            }
        }
        if (-not $status) {
            # The process exited faster than the next poll: the mark file is there but there was no time to sample.
            # That is "exited before the sample" too, not "missing".
            foreach ($label in @($WatchFiles.get_Keys())) {
                if (-not $marks.Contains($label) -and $label -notin $lost -and (Test-Path -LiteralPath $WatchFiles[$label])) { $lost.Add($label) }
            }
        }
        $watched = $true
    } catch {
        if (-not $proc) { throw } # nothing was started
        # The process runs on and nobody else knows it: treated like a timeout below, and the status says what happened
        $status = 'Error'
        $hostError = $_.Exception.Message -replace '\s+', ' '
        $watched = $true
    } finally {
        try {
            if ($mac -and -not $proc) { $proc = $mac.Process }
            if ($proc -and ($status -or -not $watched)) {
                $ownPid = $proc.Id # stopped right after the start, neither is known yet
                if ($mac -and $null -eq $ownStart) { $ownStart = Get-HarnessProcessStartUtc $proc }
                # Only the PID started here is ever ended. A stop that fails is not judged here: what counts is whether the
                # process is still there afterwards, so a failed stop of a live process shows up below and one that had
                # already exited is no failure
                try { if ($Stopper) { & $Stopper $ownPid } elseif ($mac) { Stop-HarnessMacReaper $ownPid $ownStart $mark } else { Stop-Process -Id $ownPid -Force -ErrorAction Stop } } catch { $null = $_ }
                $stillRunning = -not $proc.WaitForExit(5000)
            }
            # One that ended by itself can leave a process of its own behind as well
            if ($mac -and $proc -and -not $stillRunning -and $proc.HasExited) { $stillRunning = try { -not (Wait-HarnessMacGone $mark) } catch { $true } }
            if ($stillRunning -and -not $watched) { Write-LeftRunning "stopped, but the REAPER this run started (process $ownPid) or a process it had started may still be running" }
        } finally {
            # After the process has exited or was ended, whatever ended the watch (a stopped pipeline too): a PrintWindow
            # that waits on a hung REAPER returns once that process is gone. Stop never throws
            if ($service) { $captureStopped = $service.Stop(5000) }
        }
    }
    $exit = (-not $mac -and $proc.HasExited -and -not $status) ? $proc.ExitCode : $null # .NET has none for a process open started
    # When the process exited. If the reported ExitTime cannot be read (the process has not exited, a stand-in has
    # no such property) or cannot be trusted (the year 1601 on some machines), Resolve-HarnessExitedUtc uses the
    # moment the exit was noticed: that only widens the bound
    $seenGoneUtc = [DateTime]::UtcNow
    $reportedUtc = try { $proc.ExitTime.ToUniversalTime() } catch { $null }
    $exitedUtc = Resolve-HarnessExitedUtc -Reported $reportedUtc -NotBeforeUtc $startedUtc -NoticedUtc $seenGoneUtc
    $crashed = ($mac -and -not $stillRunning) ? (Test-HarnessMacCrash) : $null
    $modules = @{}
    foreach ($leaf in $modSeen.get_Keys()) { $modules[$leaf] = @($modSeen[$leaf]) }
    [pscustomobject]@{
        Status = $status ?? 'Exited'; ExitCode = $exit; Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1); Pid = $ownPid; StartedUtc = $startedUtc; ExitedUtc = $exitedUtc
        Modal = $modal; Dismissed = $dismissed.ToArray(); Windows = @($titles); Marks = $marks; SampleLost = $lost.ToArray(); Modules = $modules; ModuleScans = $modScans
        PluginModules = @($plugSeen); StillRunning = $stillRunning; Error = $hostError; CaptureStopped = $captureStopped; CrashReport = $crashed
    }
}

# IDs of the reaper.exe processes on this machine right now, whoever started them: if there are any before a run, the
# suite does not run. Only for that check: a process found by name may be anybody's. What a run itself left behind is
# Get-HarnessOwnProcessesLeft. ProgramName: another one, for the self-test.
function Get-HarnessReaperProcessIds([string]$ProgramName = 'reaper') { Get-Process -Name $ProgramName -ErrorAction SilentlyContinue | ForEach-Object { $_.Id } }

# When a process started, in UTC, or $null when that cannot be read. Through the get_ method: a property that throws
# is swallowed by PowerShell into an empty value.
function Get-HarnessProcessStartUtc($Process) {
    try { $Process.get_StartTime().ToUniversalTime() } catch { $null }
}

# The rows of Started (Pid, StartUtc; see StartedList of Invoke-HarnessHost) whose process is still alive. A PID alone
# proves nothing, since Windows hands out the number again once a process is gone, so the start time has to match as well.
# A row whose start time was never read cannot be told apart from a new process of that number and counts when its PID
# is alive: better a round that is red for nothing than a process of ours nobody noticed. StartOf: PID -> start time
# in UTC, or $null when no such process can be read (injectable for the self-test); a process that cannot be read now
# is not ours, since this tool could read what it started itself.
function Get-HarnessOwnProcessesLeft {
    param([object[]]$Started = @(), [scriptblock]$StartOf = $null)
    $lookup = $StartOf ?? { param($id) $found = Get-Process -Id $id -ErrorAction SilentlyContinue; $found ? (Get-HarnessProcessStartUtc $found) : $null }
    $Started | Where-Object {
        $now = & $lookup $_.Pid
        $null -ne $now -and ($null -eq $_.StartUtc -or $now -eq $_.StartUtc)
    }
}

Export-ModuleMember -Function Get-HarnessModalVerdict, Get-HarnessMacPanelVerdict, ConvertTo-HarnessSafeTitle, Resolve-HarnessExitedUtc, Invoke-HarnessHost, Get-HarnessReaperProcessIds, Get-HarnessProcessSample,
    Get-HarnessMarkProblem, Get-HarnessModuleVerdict, Get-HarnessProcessModulePaths, Test-HarnessSameFile, Get-HarnessProcessStartUtc, Get-HarnessOwnProcessesLeft
