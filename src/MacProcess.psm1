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

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Functions of their own so that the self-test can stand in for them
function Get-ListTool { '/bin/ps' }
function Get-ProcessLines {
    & (Get-ListTool) -axww -o 'pid=,ppid=,command='
    if ($LASTEXITCODE -ne 0) { throw [System.InvalidOperationException]::new("REFUSED: ps ended with exit code $LASTEXITCODE, so the list of processes cannot be read") }
}
function Get-OpenTool { '/usr/bin/open' }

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

# Info: how REAPER would be started directly (its .app, the arguments, the environment). Everything that can be refused is
# refused before open runs. After that nothing throws: { Process; Why }, and without a Process REAPER may run or not.
function Start-HarnessMacReaper([Diagnostics.ProcessStartInfo]$Info, [string]$Mark, [double]$WaitSec = 30, [double]$BeforeSec = 10) {
    if ($Mark -cmatch '[^ -\[\]-~]') { throw [System.InvalidOperationException]::new('REFUSED: the path of the configuration directory may only have plain ASCII characters and no backslash on macOS: the list of processes may spell others differently, and REAPER is found by this path') }
    if (-not (Wait-HarnessMacGone $Mark $BeforeSec)) { throw [System.InvalidOperationException]::new('REFUSED: a process with this configuration file is running already') }
    $given = @($Info.ArgumentList)
    $Info.ArgumentList.Clear()
    foreach ($element in @('-g', '-n', $Info.FileName, '--args') + $given) { $Info.ArgumentList.Add($element) } # -g: stays in the background, -n: a process of its own
    $Info.FileName = Get-OpenTool
    $opener = [Diagnostics.Process]::Start($Info)
    $why = 'open did not end'
    try {
        # It has the mark in its own command line, so nothing is looked for before it is gone
        if ($opener.WaitForExit([int]($WaitSec * 1000))) {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            do {
                Start-Sleep -Milliseconds 200
                try {
                    $ids = @(Get-MacReaperIds $Mark)
                    if ($ids.Count -eq 1) { return [pscustomobject]@{ Process = [Diagnostics.Process]::GetProcessById($ids[0]); Why = '' } }
                    $why = "$($ids.Count) processes with this configuration file, open ended with exit code $($opener.ExitCode)"
                } catch { $why = $_.Exception.GetBaseException().Message }
            } while ($clock.Elapsed.TotalSeconds -lt $WaitSec)
        }
    } catch { $why = $_.Exception.GetBaseException().Message }
    [pscustomobject]@{ Process = $null; Why = $why }
}

# The system may give the number of a process to another one once it is gone. So the one ended here still has to carry
# the mark, and to have started when the one from Start-HarnessMacReaper did.
function Stop-HarnessMacReaper([int]$Id, [Nullable[datetime]]$StartUtc, [string]$Mark) {
    if ($Id -notin @(Get-MacReaperIds $Mark)) { return }
    $found = [Diagnostics.Process]::GetProcessById($Id)
    if ($null -eq $StartUtc -or $found.get_StartTime().ToUniversalTime() -ne $StartUtc) { throw [System.InvalidOperationException]::new('REFUSED: this process was not started by this run') }
    $found.Kill()
}

Export-ModuleMember -Function Start-HarnessMacReaper, Stop-HarnessMacReaper, Wait-HarnessMacGone
