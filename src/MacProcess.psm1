# SPDX-License-Identifier: MIT
#
# Starting, finding and ending REAPER on macOS, for Invoke-HarnessHost (Host.psm1). REAPER is started through
# /usr/bin/open there, which does not say which process came of it. So the process is looked for in the list of all
# processes, by the one thing that is only ever ours: the argument for the configuration file with the full path of the
# private one. Host.psm1, the only place that builds it, hands it over as Mark, the way it stands in a command line. No
# process is ever looked for by its name. A process REAPER starts to scan plugins carries the mark as well; REAPER itself
# is the one whose parent does not.
#   Start-HarnessMacReaper   starts it and says which process it is, or why that cannot be told: then it may run all the
#                            same, and nothing more may be started
#   Stop-HarnessMacReaper    ends that one process, after asking again whether it still is the one that was started
#   Wait-HarnessMacGone      whether every process with the mark is gone within some seconds
#   Get-HarnessMacLoadedFiles   the program files and libraries a process has loaded, $null when that cannot be told
#   Test-HarnessMacCrash     whether macOS wrote a crash report about REAPER since this was asked the last time, $null when
#                            that cannot be told
#   Wait-HarnessMacCrash     the same for the last launch of a round, which no other comes after: it waits some seconds

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'MacFiles.psm1') -ErrorAction Stop

# Functions of their own so that the self-test can stand in for them
function Get-ListTool { '/bin/ps' }
function Get-ProcessLines {
    & (Get-ListTool) -axww -o 'pid=' -o 'ppid=' -o 'command=' # POSIX: all that follows the first = of an -o is a title, so one for each column
    if ($LASTEXITCODE -ne 0) { throw [System.InvalidOperationException]::new("REFUSED: ps ended with exit code $LASTEXITCODE, so the list of processes cannot be read") }
}
function Get-OpenTool { '/usr/bin/open' }
function Get-FilesTool { '/usr/sbin/lsof' }
function Get-LoadedLines([int]$Id) { & (Get-FilesTool) -w -a -p $Id -d txt -Fn 2>$null } # txt: loaded, not only open
function Write-LeftBehind([string]$Text) { [Console]::Error.WriteLine($Text) }

# The names of the crash reports about REAPER: they start with the name of the program. No report is opened. macOS makes the
# directory when it needs it, so there may be none, but not the one it is in.
function Get-CrashReportNames {
    $logs = [IO.Path]::Join((Get-HarnessAccountHome), 'Library/Logs')
    foreach ($folder in [IO.Directory]::GetDirectories($logs, 'DiagnosticReports')) { [IO.Directory]::GetFiles($folder, 'REAPER*') | ForEach-Object { [IO.Path]::GetFileName($_) } }
}

# The first start takes the list. A report that is written late counts for the launch after it, not for none.
$script:KnownReports = $null
function Test-HarnessMacCrash {
    try { $names = [string[]]@(Get-CrashReportNames) } catch { return $null }
    $earlier = $script:KnownReports
    $script:KnownReports = $names
    if ($null -eq $earlier) { return $null }
    [bool]@($names | Where-Object { $_ -cnotin $earlier }).Count
}
function Wait-HarnessMacCrash([double]$Sec) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $found = Test-HarnessMacCrash
        if ($found -or $clock.Elapsed.TotalSeconds -ge $Sec) { return $found } # $null when the last look could not tell: the list before it is still what the next one is held against
        Start-Sleep -Milliseconds 500
    }
}

$script:OrphanSec = 5

# The IDs of the processes that carry the mark and whose parent does not. A list without this process is none.
function Get-MacReaperIds([string]$Mark) {
    $rows = @(Get-ProcessLines | ForEach-Object {
            if ($_ -cmatch '\A\s*(\d+)\s+(\d+)(?:\s+(.*))?\z') { [pscustomobject]@{ Id = [int]$Matches[1]; Parent = [int]$Matches[2]; Command = "$($Matches[3]) " } }
        })
    if (-not @($rows | Where-Object { $_.Id -eq $PID }).Count) { throw [System.InvalidOperationException]::new('REFUSED: the list of processes cannot be read') }
    $ours = @($rows | Where-Object { $_.Command.Contains(" $Mark ") })
    $ours | Where-Object { $_.Parent -notin @($ours | ForEach-Object { $_.Id }) } | ForEach-Object { $_.Id }
}

function Wait-HarnessMacGone([string]$Mark, [double]$WaitSec = 5) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (@(Get-MacReaperIds $Mark).Count) {
        if ($clock.Elapsed.TotalSeconds -ge $WaitSec) { return $false }
        Start-Sleep -Milliseconds 200
    }
    $true
}

# For a start that was stopped half way (Ctrl+C): what came of it, or is about to, is known to nobody else. Before the
# start no process had the mark, so the one that has it now is ours. Nothing throws, and what cannot be ended is said, in
# words of its own: this goes straight to the console, and the text of an exception can have a path in it.
function Stop-MacOrphan([Diagnostics.Process]$opener, [string]$Mark, [datetime]$sinceUtc) {
    $why = 'none was found'
    try {
        if (-not $opener.WaitForExit([int]($script:OrphanSec * 1000))) { $opener.Kill(); $null = $opener.WaitForExit(2000) } # it is a process of this one
        $clock = [Diagnostics.Stopwatch]::StartNew()
        do {
            try {
                $ids = @(Get-MacReaperIds $Mark | Where-Object { $_ -ne $opener.Id }) # open has the mark too, while it is there
                $found = ($ids.Count -eq 1) ? [Diagnostics.Process]::GetProcessById($ids[0]) : $null
                if ($found -and $found.get_StartTime().ToUniversalTime() -ge $sinceUtc.AddSeconds(-1)) {
                    $found.Kill()
                    if (Wait-HarnessMacGone $Mark) { return }
                }
                $why = "$($ids.Count) were found"
            } catch { $why = 'the processes could not be listed or ended' }
            Start-Sleep -Milliseconds 200
        } while ($clock.Elapsed.TotalSeconds -lt $script:OrphanSec)
    } catch { $why = 'open could not be ended' }
    Write-LeftBehind "stopped while REAPER was being started, and a REAPER with the private configuration may be running: $why"
}

# Info: how REAPER would be started directly (its .app, the arguments, the environment, which open passes on to what it
# opens: open(1), and docs/validation/2026-12-25-reaper-on-macos.md). Refused before anything is asked or started: a path
# the list of processes may spell in another way. Apart from that nothing throws: { Process; Why }, and without a Process a
# REAPER with this configuration may run, this one or, when nothing was started, an earlier one.
function Start-HarnessMacReaper([Diagnostics.ProcessStartInfo]$Info, [string]$Mark, [double]$WaitSec = 30, [double]$BeforeSec = 10) {
    if ($Mark -cmatch '[^ -\[\]-~]') { throw [System.InvalidOperationException]::new('REFUSED: the path of the configuration directory may only have plain ASCII characters and no backslash on macOS: the list of processes may spell others differently, and REAPER is found by this path') }
    $untold = { param([string]$Because) [pscustomobject]@{ Process = $null; Why = $Because } }
    try { if (-not (Wait-HarnessMacGone $Mark $BeforeSec)) { return & $untold 'a process with this configuration file is running already, so none was started' } }
    catch { return & $untold "$($_.Exception.GetBaseException().Message), so none was started" }
    if ($null -eq $script:KnownReports) { $null = Test-HarnessMacCrash }
    $given = @($Info.ArgumentList)
    $Info.ArgumentList.Clear()
    foreach ($element in @('-g', '-n', $Info.FileName, '--args') + $given) { $Info.ArgumentList.Add($element) } # -g: stays in the background, -n: a process of its own
    $Info.FileName = Get-OpenTool
    $sinceUtc = [DateTime]::UtcNow
    $opener = $null
    $why = ''
    $told = $false # a stopped pipeline runs no catch and leaves no result, only the finally below
    try {
        $opener = [Diagnostics.Process]::Start($Info) # in here: nothing may come between the start and the finally
        # It has the mark in its own command line, so nothing is looked for before it is gone. Waited for in short steps:
        # a stop does not reach into one long WaitForExit, and would be noticed only when this start counts as told
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $opener.HasExited -and $clock.Elapsed.TotalSeconds -lt $WaitSec) { Start-Sleep -Milliseconds 50 }
        # Left alone it could have REAPER started later, with nobody to know of it. What it started before is looked for below
        $hung = -not $opener.HasExited
        if ($hung) { $opener.Kill(); $null = $opener.WaitForExit(2000) }
        $ending = $hung ? 'open did not end by itself' : "open ended with exit code $($opener.ExitCode)"
        $clock.Restart()
        do {
            Start-Sleep -Milliseconds 200
            try {
                $ids = @(Get-MacReaperIds $Mark | Where-Object { $_ -ne $opener.Id }) # open has the mark too, should it still be there
                if ($ids.Count -eq 1) {
                    $found = [Diagnostics.Process]::GetProcessById($ids[0])
                    $told = $true
                    return [pscustomobject]@{ Process = $found; Why = '' }
                }
                $why = "$($ids.Count) processes with this configuration file, $ending"
            } catch { $why = $_.Exception.GetBaseException().Message }
        } while ($clock.Elapsed.TotalSeconds -lt $WaitSec)
        $told = $true
    } catch {
        $why = $_.Exception.GetBaseException().Message
        $told = $true
    } finally { if (-not $told -and $opener) { Stop-MacOrphan $opener $Mark $sinceUtc } }
    & $untold $why
}

# The system may give the number of a process to another one once it is gone. So the one ended here still has to carry
# the mark, and to have started when the one from Start-HarnessMacReaper did.
function Stop-HarnessMacReaper([int]$Id, [Nullable[datetime]]$StartUtc, [string]$Mark) {
    if ($Id -notin @(Get-MacReaperIds $Mark)) { return }
    $found = [Diagnostics.Process]::GetProcessById($Id)
    if ($null -eq $StartUtc -or $found.get_StartTime().ToUniversalTime() -ne $StartUtc) { throw [System.InvalidOperationException]::new('REFUSED: this process was not started by this run') }
    $found.Kill()
}

# One line per fact, by its first letter: p, the process, and n, the path of a file. The exit code of lsof is 1 for a mere
# warning too, so it is the answer that counts: files, under the number of the process that was asked for.
function Get-HarnessMacLoadedFiles([int]$Id) {
    try { $lines = @(Get-LoadedLines $Id) } catch { return $null }
    $asked = $false
    $files = @(foreach ($line in $lines) {
            if ($line -clike 'p*') { $asked = $line -ceq "p$Id" } elseif ($asked -and $line -clike 'n/*') { $line.Substring(1) }
        })
    if (-not $files.Count) { return $null }
    , $files
}

Export-ModuleMember -Function Test-HarnessMacCrash, Wait-HarnessMacCrash, Get-HarnessMacLoadedFiles, Start-HarnessMacReaper, Stop-HarnessMacReaper, Wait-HarnessMacGone
