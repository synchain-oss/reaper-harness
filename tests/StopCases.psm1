# SPDX-License-Identifier: MIT
#
# Self-test cases of how run.ps1, doctor.ps1 and report.ps1 end: with the code of what they ran, and with 2 when they were
# stopped before that. They run in a copy of the harness whose modules only do what a file says; no REAPER, no GUI lock.
# And what a run that is stopped does with the REAPER it started: a pwsh that sleeps stands in for it.
#   Get-StopCases -Tmp <scratch> -RepoRoot <repository>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-StopCases([Parameter(Mandatory)][string]$Tmp, [Parameter(Mandatory)][string]$RepoRoot) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $addWindows = { param($Label, $Bad, [scriptblock]$Check) & $add ($IsWindows ? $Label : "$Label (about Windows; not run for real on this platform)") $Bad ($IsWindows ? (& $Check) : $true) }
    $dir = Join-Path $Tmp 'stop-cases'; $copy = Join-Path $dir 'copy'
    foreach ($sub in 'src', 'tests') { $null = [IO.Directory]::CreateDirectory((Join-Path $copy $sub)) }
    foreach ($f in 'run.ps1', 'doctor.ps1', 'report.ps1') { [IO.File]::Copy((Join-Path $RepoRoot $f), (Join-Path $copy $f)) }
    foreach ($f in Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -File) { [IO.File]::Copy($f.FullName, (Join-Path $copy "src/$($f.Name)")) }

    # The stand-ins. Each says that it was reached, then hangs until it is stopped, throws, or answers with a code
    $standIn = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Invoke-Plan([string]$Step) {
    $what = [IO.File]::ReadAllLines((Join-Path $env:HARNESS_STOP_CASE 'do.txt')) | Where-Object { $_.StartsWith("${Step}=") }
    if (-not $what) { return }
    $what = $what.Substring($Step.Length + 1)
    if ($what -ceq 'hang') { [IO.File]::WriteAllText((Join-Path $env:HARNESS_STOP_CASE 'reached.txt'), "$Step`n"); while ($true) { Start-Sleep -Milliseconds 50 } }
    if ($what -notmatch '\A\d\z') { throw $what }
    [int]$what
}

'@
    $modules = [ordered]@{
        'src/Suite.psm1'      = @'
function Get-HarnessReaperExe { 'reaper-of-nobody' }
function Test-HarnessListRequest { }
function Invoke-HarnessSuite { Invoke-Plan 'run' }
function Complete-HarnessRun($Outcome, $ResultDir) { Write-Host "the verdict has code $Outcome"; $Outcome }
function Save-HarnessRerunState { Invoke-Plan 'record' }
'@
        'src/Extensions.psm1' = "function Read-HarnessConfigExtensions { Invoke-Plan 'run' }`nfunction Import-HarnessExtensions { }`n"
        'src/Summary.psm1'    = "function Invoke-HarnessSummary { Invoke-Plan 'run' }`n"
        'tests/SelfTest.psm1' = "function Invoke-HarnessSelfTest { Invoke-Plan 'run' }`n"
    }
    foreach ($name in $modules.get_Keys()) { [IO.File]::WriteAllText((Join-Path $copy $name), $standIn + $modules[$name]) }
    $entries = [ordered]@{
        'run.ps1'           = 'run.ps1', '-Config', 'c.json', '-PluginDir', 'plugins', '-ResultDir', 'results'
        'run.ps1 -SelfTest' = 'run.ps1', '-SelfTest'
        'doctor.ps1'        = 'doctor.ps1', '-Config', 'c.json'
        'report.ps1'        = 'report.ps1', '-Result', 'r.json'
    }

    # Every start of pwsh is written down first, then four of them run at a time, each with a folder of its own. With Stop a
    # real Ctrl+C follows as soon as a stand-in hangs, see tests/CtrlC.ps1
    $starts = [ordered]@{}
    $plan = { param([string]$Id, [string[]]$Do, [string[]]$Line, [switch]$Stop) $starts[$Id] = [pscustomobject]@{ Id = $Id; Do = $Do; Line = $Line; Stop = [bool]$Stop } }
    foreach ($name in $entries.get_Keys()) {
        if ($name -cne 'doctor.ps1') {
            foreach ($code in 0, 1, 2) { & $plan "$name $code" @("run=$code") $entries[$name] }
            & $plan "$name nothing" @() $entries[$name]
        }
        & $plan "$name refused" @('run=REFUSED: no') $entries[$name]
        & $plan "$name error" @('run=an error nobody expected') $entries[$name]
        if ($IsWindows) { & $plan "$name stopped" @('run=hang') $entries[$name] -Stop }
    }
    & $plan 'usage' @('run=USAGE: no') $entries['run.ps1 -SelfTest'] # run.ps1 has a branch of its own for it
    & $plan 'late error' @('run=1', 'record=REFUSED: not this') $entries['run.ps1']
    if ($IsWindows) {
        foreach ($code in 0, 1) { & $plan "late stop $code" @("run=$code", 'record=hang') $entries['run.ps1'] -Stop }
        [IO.File]::WriteAllText((Join-Path $copy 'caller.ps1'), "& (Join-Path `$PSScriptRoot 'run.ps1') @args`n")
        & $plan 'called' @('run=hang') @('caller.ps1', '-SelfTest') -Stop
    }
    $helper = Join-Path $PSScriptRoot 'CtrlC.ps1'
    $ended = @{}
    foreach ($one in $starts.get_Values() | ForEach-Object -ThrottleLimit 4 -Parallel {
            $own = Join-Path $using:dir ([guid]::NewGuid().ToString('N')); $null = [IO.Directory]::CreateDirectory($own)
            [IO.File]::WriteAllLines((Join-Path $own 'do.txt'), [string[]]$_.Do)
            $screen = Join-Path $own 'screen.txt'; $script = Join-Path $using:copy $_.Line[0]
            $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
            $first = $_.Stop ? @($using:helper, (Join-Path $own 'reached.txt'), '1', $screen, $script) : @($script)
            foreach ($a in @('-NoProfile', '-File') + $first + @($_.Line | Select-Object -Skip 1)) { $psi.ArgumentList.Add($a) }
            $psi.Environment['HARNESS_STOP_CASE'] = $own
            $psi.WorkingDirectory = $own; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $p = [Diagnostics.Process]::Start($psi)
            $errors = $p.StandardError.ReadToEndAsync(); $said = $p.StandardOutput.ReadToEnd(); $p.WaitForExit(); $null = $errors.Result
            if (Test-Path -LiteralPath $screen) { $said = [IO.File]::ReadAllText($screen) }
            [pscustomobject]@{ Id = $_.Id; Code = $p.ExitCode; Last = [string]($said.Split("`n").TrimEnd("`r") | Where-Object { $_ } | Select-Object -Last 1) }
        }) { $ended[$one.Id] = $one }

    # What was not stopped
    $stopped = 'INCOMPLETE: stopped before it was finished'
    foreach ($name in 'run.ps1', 'run.ps1 -SelfTest', 'report.ps1') {
        $codes = @(foreach ($code in 0, 1, 2) { $ended["$name $code"].Code })
        & $add "${name}: the exit code is that of what it ran ($($codes -join ' '))" $true (($codes -join ' ') -ceq '0 1 2')
    }
    $none = @('run.ps1', 'run.ps1 -SelfTest', 'report.ps1' | ForEach-Object { $ended["$_ nothing"] })
    & $add "run.ps1, run.ps1 -SelfTest and report.ps1: what gives no exit code ends with 2 and says so, not with 0 ($($none.Code -join ' '))" $true (
        ($none.Code -join ' ') -ceq '2 2 2' -and @($none.Last | Where-Object { $_ -cne 'INCOMPLETE: what was run gave no exit code' }).Count -eq 0)
    foreach ($name in $entries.get_Keys()) {
        $refused = $ended["$name refused"]; $odd = $ended["$name error"]
        $wanted = ($name -ceq 'run.ps1 -SelfTest') ? 1 : 2 # an error of the self-test itself is a red self-test
        & $add "${name}: what is refused ends with 64 and its reason, an error nobody expected with $wanted, and neither says that it was stopped ($($refused.Code) $($odd.Code))" $true ($refused.Code -eq 64 -and $refused.Last -ceq 'REFUSED: no' -and $odd.Code -eq $wanted -and $odd.Last -cne $stopped)
    }
    & $add 'run.ps1 -SelfTest: a usage error of the self-test ends with 64 and its reason' $true ($ended['usage'].Code -eq 64 -and $ended['usage'].Last -ceq 'USAGE: no')
    & $add 'run.ps1: an error after the verdict ends as that error, not with the code of the verdict' $true ($ended['late error'].Code -eq 64 -and $ended['late error'].Last -ceq 'REFUSED: not this')

    # What was stopped. PowerShell ends with 0 then, which would read as PASS
    foreach ($name in $entries.get_Keys()) {
        & $addWindows "${name}: Ctrl+C ends it with 2, and the last line says that it was stopped" $true { $r = $ended["$name stopped"]; $r.Code -eq 2 -and $r.Last -ceq $stopped }
    }
    foreach ($code in 0, 1) {
        & $addWindows "run.ps1: Ctrl+C after the verdict and its result file leaves the exit code of the verdict ($code)" $true { $r = $ended["late stop $code"]; $r.Code -eq $code -and $r.Last -ceq "the verdict has code $code" }
    }
    & $addWindows 'run.ps1: called by another script or at a prompt, Ctrl+C is told and the exit code of that process is left alone' $true { $ended['called'].Code -eq 0 -and $ended['called'].Last -ceq $stopped }

    # Stopped while it watches REAPER. The lock and the configuration are let through here, which no run is
    $watch = { param([string]$Kind, [string]$Does)
        $noteFile = Join-Path $dir "$Kind.note"; $rows = [Collections.Generic.List[object]]::new()
        $shell = [powershell]::Create()
        $null = $shell.AddScript({ param($HostFile, $Program, $Note, $Started, $Kind, $Does)
                Import-Module $HostFile
                & (Get-Module Host) { param($Note, $Started, $Kind)
                    Set-Item function:script:Test-HarnessLockHeld { $true }
                    Set-Item function:script:Get-HarnessCfgArgument { 'no.ini' }
                    Set-Item function:script:Write-LeftRunning ([scriptblock]::Create("param(`$note) [IO.File]::AppendAllText('$Note', `$note)"))
                    # The first thing asked after the start: the stop comes while it is being answered
                    if ($Kind -ceq 'early') { $script:known = $Started; Set-Item function:script:Get-HarnessProcessStartUtc { param($Process) $script:known.Add([pscustomobject]@{ Pid = $Process.Id }); [Threading.Thread]::Sleep(2000) } }
                } $Note $Started $Kind
                $more = ($Kind -cin 'watched', 'early') ? @{} : @{ Stopper = [scriptblock]::Create("[IO.File]::AppendAllText('$Note', 'asked to end it. ')") }
                $whole = [Diagnostics.Stopwatch]::StartNew()
                $result = Invoke-HarnessHost -ReaperExe $Program -TimeoutSec 60 -StartedList $Started -Launcher {
                    $info = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath); $info.UseShellExecute = $false; $info.CreateNoWindow = $true
                    foreach ($element in '-NoProfile', '-Command', $Does) { $info.ArgumentList.Add($element) }
                    if ($Kind -ceq 'short') { [Threading.Thread]::Sleep(1500) } # a start that takes its time
                    [Diagnostics.Process]::Start($info) }.GetNewClosure() @more
                $whole.Elapsed.TotalSeconds - $result.Seconds })
        foreach ($given in (Join-Path $RepoRoot 'src/Host.psm1'), [Environment]::ProcessPath, $noteFile, $rows, $Kind, $Does) { $null = $shell.AddArgument($given) }
        $job = $shell.BeginInvoke()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $rows.Count -and $clock.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 50 }
        $child = $rows.Count ? (Get-Process -Id $rows[0].Pid -ErrorAction Ignore) : $null
        $null = $job.AsyncWaitHandle.WaitOne(($Kind -ceq 'short') ? 30000 : 700) # well into the watch, or to its end
        $ran = $child -and -not $child.HasExited
        $before = $job.IsCompleted ? [double](@($shell.EndInvoke($job))[-1]) : 0
        $shell.Stop(); $shell.Dispose()
        $gone = $child -and $child.WaitForExit(500)
        if ($child -and -not $gone) { $child.Kill() }
        [pscustomobject]@{ Ran = [bool]$ran; Gone = [bool]$gone; Pid = $rows.Count ? $rows[0].Pid : 0; Before = $before; Note = (Test-Path -LiteralPath $noteFile) ? [IO.File]::ReadAllText($noteFile) : '' } }
    $cut = & $watch 'watched' 'Start-Sleep 60'
    & $add "a run stopped while REAPER runs ends the REAPER it started ($($cut.Ran) $($cut.Gone) $($cut.Note))" $true ($cut.Ran -and $cut.Gone -and $cut.Note -ceq '')
    $early = & $watch 'early' 'Start-Sleep 60'
    & $add "also when it is stopped right after the start, before the watch ($($early.Ran) $($early.Gone) $($early.Note))" $true ($early.Ran -and $early.Gone -and $early.Note -ceq '')
    $held = & $watch 'held' 'Start-Sleep 60'
    & $add 'and says so when that REAPER could not be ended' $true ($held.Ran -and -not $held.Gone -and $held.Note -ceq "asked to end it. stopped, but the REAPER this run started (process $($held.Pid)) or a process it had started may still be running")
    $short = & $watch 'short' 'Start-Sleep 1'
    & $add "a REAPER that ended by itself is not ended once more: its number may be another process by now ($($short.Pid) $($short.Note))" $true ($short.Pid -and -not $short.Ran -and $short.Note -ceq '')
    & $add "the time a run took, which its limits go by, counts from the end of the start ($($short.Before))" $true ($short.Before -ge 1.4)
    $cases
}

Export-ModuleMember -Function Get-StopCases
