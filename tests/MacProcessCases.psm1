# SPDX-License-Identifier: MIT
#
# Self-test cases of src/MacProcess.psm1 and src/MacWindows.psm1 and of the branch of Invoke-HarnessHost that uses them: REAPER started through open
# on macOS, found by its configuration file and ended. Off Windows they run with real processes and the real ps, but with
# scripts in the place of open and REAPER, which end by themselves after some seconds; Windows runs those that need none.
#   Get-MacProcessCases -Tmp <scratch>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'MacProcess', 'MacWindows', 'Locks', 'Host', 'Scenarios') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }
Import-Module (Join-Path $PSScriptRoot 'MacFileCases.psm1') -ErrorAction Stop

$script:FakeOpen = @'
#!/bin/sh
here=${0%/*}
echo "$1 $2 $4" >> "$here/opened"
app=$3; shift 4
case "$FAKE_OPEN" in
none | unlisted) exit 1 ;;
deaf) echo $$ > "$(dirname "$2").pid"; exec sleep 20 ;;
slow) sleep 20; exit 0 ;;
stays) "$app/Contents/MacOS/REAPER" "$@" > /dev/null 2>&1 < /dev/null & sleep 20; exit 0 ;;
late) sleep 1 ;;
stuck) exec sleep 20 ;;
two) "$app/Contents/MacOS/REAPER" "$@" > /dev/null 2>&1 < /dev/null & ;;
esac
"$app/Contents/MacOS/REAPER" "$@" > /dev/null 2>&1 < /dev/null &
'@
$script:FakeReaper = @'
#!/bin/sh
here=${0%/Fake.app/*}
printf '%s\n' "$@" "$FAKE_WORD" > "$here/seen"
case "$FAKE_REAPER" in
quick) sleep 1; exit 0 ;;
scan) "$here/scanner" "$@" __vst_scan__ & ;;
leave) "$here/scanner" "$@" __vst_scan__ & sleep 1; exit 0 ;;
esac
i=0; while [ ! -e "$here/stop" ] && [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done
'@
$script:FakeScanner = @'
#!/bin/sh
i=0; while [ ! -e "${0%/*}/stop" ] && [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done
'@

function Get-MacProcessCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "mac process: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $macStart = Get-Command Start-HarnessMacReaper; $hostRun = Get-Command Invoke-HarnessHost; $module = $macStart.Module
    $switch = '-cfg' + 'file' # in two parts: the literal belongs to Host.psm1 alone
    $idsOf = { param([string]$ForIni) (@(& $module { param($m) Get-MacReaperIds $m } "$switch $ForIni") | Sort-Object) -join ' ' }

    # ---- a list as ps gives it: which of the processes is REAPER with this configuration
    $ini = '/Users/runner/my cfg/reaper.ini'
    $lines = @("  1     0 /sbin/launchd", "$PID 1 pwsh run.ps1 -CfgDir /Users/runner/my cfg", "70 1 /Applications/REAPER.app/Contents/MacOS/REAPER -nosplash -newinst $switch $ini -noactivate /w/driver.lua")
    $listed = { param([string[]]$More) $all = $lines + $More; Invoke-WithOther $macStart @{ 'Get-ProcessLines' = { $all }.GetNewClosure() } { & $idsOf $ini } }
    & $add 'REAPER is the one with our configuration file, and not a process it started with it' $false (
        (& $listed @()) -ceq '70' -and (& $listed @("71 70 /x/scan $switch $ini __vst_scan__", "72 71 /x/scan $switch $ini")) -ceq '70')
    $others = @("80 1 REAPER", "81 1 REAPER $switch /Users/runner/other/reaper.ini", "82 1 REAPER $switch ${ini}2", "83 1 REAPER $switch /Volumes$ini", "84 1 REAPER $switch $($ini.ToUpperInvariant())", "85 1 vi $ini", '86 1', '87 1 ')
    & $add 'another REAPER, another file and another way to name this one are not ours' $true ((& $listed $others) -ceq '70')
    & $add 'a second one counts, and so does a process whose REAPER is gone' $true ((& $listed @("90 1 REAPER $switch $ini")) -ceq '70 90' -and (& $listed @("91 60 /x/scan $switch $ini __vst_scan__")) -ceq '70 91')
    $unread = @({ }, { '' }, { 'ps: illegal option' }, { "70 1 REAPER $switch $ini" }.GetNewClosure() | ForEach-Object { $asList = $_; Get-Refusal { Invoke-WithOther $macStart @{ 'Get-ProcessLines' = $asList } { & $idsOf $ini } } })
    & $add 'a list that is empty, is none or does not have this process in it says nothing, and that is refused' $true ($unread.Count -eq 4 -and -not @($unread -cne 'REFUSED: the list of processes cannot be read').Count)
    $spelled = @("/Users/runner/$([char]0x4e2d)/reaper.ini", '/Users/runner/a\b/reaper.ini', "/Users/runner/a`tb/reaper.ini" | ForEach-Object { $asIni = $_; Get-Refusal { Invoke-WithOther $macStart @{ 'Get-OpenTool' = { throw 'open was asked for' } } { Start-HarnessMacReaper ([Diagnostics.ProcessStartInfo]::new('/x.app')) "$switch $asIni" } } })
    & $add 'a path the list may spell in another way is refused before anything is started' $true ($spelled.Count -eq 3 -and -not @($spelled -cnotlike 'REFUSED: the path of the configuration directory may only have plain ASCII characters*').Count)
    $unknown = [pscustomobject]@{ Status = 'Error'; ExitCode = $null; Seconds = 30; Pid = 0; StillRunning = $true; Error = '0 processes'; Modal = $null; Windows = @() }
    $noCode = [pscustomobject]@{ Status = 'Exited'; ExitCode = $null; Seconds = 3; Pid = 5; StillRunning = $false; Error = $null; Modal = $null; Windows = @() }
    & $add 'a launch whose process was not found, and one without an exit code, are no good launches' $true ((Get-HarnessHostFailure $unknown) -clike 'which process REAPER is could not be told (0 processes): the GUI locks stay held*' -and (Get-HarnessHostFailure $noCode) -clike 'no exit code:*')
    $endOf = { param([bool]$Reported) $noCode | Select-Object *, @{ Name = 'CrashReport'; Expression = { $Reported } } }
    & $add 'without an exit code, no new crash report is what a good launch has, and a new one ends it' $true ($null -eq (Get-HarnessHostFailure (& $endOf $false)) -and (Get-HarnessHostFailure (& $endOf $true)) -clike 'macOS wrote a crash report about REAPER*')
    $crash = Get-Command Test-HarnessMacCrash; $forget = { & $crash.Module { $script:KnownReports = $null } }
    & $forget
    $said = foreach ($listed in @(@(), $null, @(), @('REAPER-1.ips'), $null, @('REAPER-1.ips'), @('REAPER-2.ips', 'REAPER-1.ips'), @('REAPER-2.ips'))) {
        $answer = Invoke-WithOther $crash @{ 'Get-CrashReportNames' = { if ($null -eq $listed) { throw 'no list' }; $listed }.GetNewClosure() } { Test-HarnessMacCrash }
        ($null -eq $answer) ? 'untold' : [string]$answer
    }
    & $forget
    & $add "a crash report is new once: not the ones there at first, and one that comes late counts for the launch after it ($($said -join ' '))" $true (($said -join ' ') -ceq 'untold untold False True untold False True False')
    # The last look of a round: what it is told one after the other, the last of it again and again
    $waited = foreach ($answers in @(@($false, $false), @($null, $null), @($null, $false), @($false, $null), @($null, $true), @($false, $true))) {
        $turn = [Collections.Generic.Queue[object]]::new([object[]]$answers)
        $answer = Invoke-WithOther $crash @{ 'Test-HarnessMacCrash' = { ($turn.Count -gt 1) ? $turn.Dequeue() : $turn.Peek() }.GetNewClosure() } { Wait-HarnessMacCrash 0.6 }
        ($null -eq $answer) ? 'untold' : [string]$answer
    }
    & $add "a list that could not be read to the end is not one without a new report ($($waited -join ' '))" $true (($waited -join ' ') -ceq 'False untold False untold True True')
    $someone = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'crash-home'); $reports = [IO.Path]::Join($someone, 'Library/Logs/DiagnosticReports')
    $itsHome = @{ 'Get-HarnessAccountHome' = { $someone }.GetNewClosure() }
    $namesOf = { Invoke-WithOther $crash $itsHome { & $crash.Module { @(Get-CrashReportNames) -join ' ' } } }
    $without = Get-Refusal $namesOf
    $null = [IO.Directory]::CreateDirectory([IO.Path]::Join($someone, 'Library/Logs')); $none = & $namesOf
    $null = [IO.Directory]::CreateDirectory($reports)
    foreach ($leaf in 'REAPER-2026-12-25-090000.ips', 'Finder-2026-12-25-090000.ips', 'xREAPER-1.ips') { [IO.File]::WriteAllText([IO.Path]::Join($reports, $leaf), 'x') }
    & $add "only reports about REAPER are looked at; no directory of reports is an empty list, no directory of logs is none" $true ($without -clike '*Library*Logs*' -and $none -ceq '' -and (& $namesOf) -ceq 'REAPER-2026-12-25-090000.ips')
    # A render that stopped in the middle, once for each way of rendering: the launch says nothing against it
    $wave = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-render.wav'); [HarnessWav]::Write($wave, 48000, 2, 'float32', $false, [double[]]::new(200))
    $cutWave = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-cut.wav'); [IO.File]::WriteAllBytes($cutWave, [IO.File]::ReadAllBytes($wave)[0..299])
    $calmRun = & $endOf $false; $failure = Get-Command Get-HarnessHostFailure
    $ctx = [pscustomobject]@{ Limits = @{ renderTimeoutSec = 1; luaTimeoutSec = 1 }; Work = $Tmp; Config = [pscustomobject]@{ Plugins = [ordered]@{} } }
    $noLaunch = @{
        'Invoke-HarnessLaunch' = { $calmRun }.GetNewClosure(); 'Get-HarnessProjectPlugins' = { }; 'Read-HarnessReportReadings' = { 'start', 'end' }; 'Get-HarnessReportPlan' = { }; 'ConvertTo-HarnessReportJob' = { }
        'Get-HarnessReportEnvironment' = { @{} }; 'Get-HarnessReportCopies' = { }; 'Invoke-HarnessLuaStep' = { [pscustomobject]@{ Run = $calmRun; Result = @{}; Why = '' } }.GetNewClosure(); 'Test-HarnessReportCriteria' = { throw 'the file is taken' }
    }
    $rendered = { param([string]$File)
        $one = Invoke-WithOther $failure $noLaunch { & $failure.Module { param($c, $f) (Invoke-HarnessRender $c 'p.rpp' $f).Why } $ctx $File }
        $other = try { Invoke-WithOther $failure $noLaunch { & $failure.Module { param($c, $f) (Invoke-HarnessReportRender $c ([pscustomobject]@{ id = 's'; report = $null }) ([pscustomobject]@{ Project = 'p.rpp'; Wav = $f; Stems = @{}; Frames = 0 }) ([pscustomobject]@{ Plugins = @() })).Why } $ctx $File } } catch { $_.Exception.Message }
        "$one|$other" }
    $cutSaid = & $rendered $cutWave; $wholeSaid = & $rendered $wave
    & $add "without an exit code a render has to be finished, whichever way it was made ($wholeSaid)" $true ($wholeSaid -ceq '|the file is taken' -and @($cutSaid.Split('|') -clike 'the render mac-cut.wav cannot be read: WAV: *').Count -eq 2)

    # ---- dialogs: what is made of each, and what macOS has to say about them
    $panelsOf = Get-Command Get-HarnessMacPanels
    $saidOf = { param([string]$Known, [string]$Shown) $v = Get-HarnessMacPanelVerdict $Known $Shown; "$($v.Action) $($v.Name)" }
    $byTitle = @(foreach ($title in 'About REAPER v7.99', 'REAPER Query', 'REAPER Error', '', 'Something new') { & $saidOf 'told' $title }) -join ', '
    & $add "a dialog is stuck by its title as on Windows, one without any too, and nobody answers the save prompt ($byTitle)" $true (
        $byTitle -ceq 'Fatal license-nag, Fatal save-prompt, Fatal reaper-error, Fatal unknown-dialog, Fatal unknown-dialog')
    $going = @(foreach ($title in 'Rendering to file...', 'Scanning VST plugins...', 'Finished in 0:06 (1.0x realtime)') { & $saidOf 'told' $title }) -join ', '
    & $add "the windows that show progress are left alone ($going)" $false ($going -ceq 'Benign render-progress, Benign plugin-scan-progress, Benign render-finished')
    & $add 'one whose title macOS keeps back can be either, so it is left to the time limit' $true ((& $saidOf 'untold' '') -ceq 'Benign dialog-without-title' -and (& $saidOf 'untold' 'REAPER Error') -ceq 'Benign dialog-without-title')
    $tooLong = { param([string[]]$Boxes) Get-HarnessHostFailure ([pscustomobject]@{ Status = 'Timeout'; Seconds = 9; StillRunning = $false; Pid = 7; Windows = $Boxes }) }
    & $add 'and a launch that took too long says that there was one' $true ((& $tooLong @('render-progress')) -ceq 'timed out after 9 s and was ended' -and (& $tooLong @('dialog-without-title')) -clike 'timed out after 9 s and was ended; it had a dialog or *record the screen')
    $listless = Get-Refusal { Get-HarnessMacPanels $PID }
    $compiled = 'HarnessMacWin' -as [type]
    $noList = Get-Refusal { Invoke-WithOther $panelsOf @{ 'Get-WindowRows' = { throw [InvalidOperationException]::new('no list') } } { Get-HarnessMacPanels 7 } }
    $broken = Get-Refusal { Invoke-WithOther $panelsOf @{ 'Get-WindowRows' = { throw [EntryPointNotFoundException]::new('x') } } { Get-HarnessMacPanels 7 } }
    $kept = Invoke-WithOther $panelsOf @{ 'Get-WindowRows' = { foreach ($level in -1, 0, 1, 7, 8, 9, 100, 101, 200) { "5`t$level`ttold`tx" } } } { @(Get-HarnessMacPanels 7 | ForEach-Object { ($_ -split "`t")[1] }) -join ' ' }
    & $add "a dialog is a window from the level of modal panels up to that of menus ($kept)" $true ($kept -ceq '8 9 100')
    & $add "where no windows are listed that is a refusal that says why, not a Mac without dialogs ($([bool]$compiled); $listless)" $true ($compiled -and ($IsMacOS -or $listless -clike 'REFUSED: the windows on the screen could not be listed (*Exception), so *') -and
        $noList -clike 'REFUSED: macOS lists no windows to this process (*remote login), so *' -and $broken -clike 'REFUSED: the windows on the screen could not be listed (EntryPointNotFoundException), so *')
    if ($IsWindows) { return $cases }

    # ---- with real processes
    $own = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-process'); $app = "$own/Fake.app"
    $null = [IO.Directory]::CreateDirectory("$app/Contents/MacOS")
    $runnable = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
    foreach ($made in @{ 'open' = $script:FakeOpen; 'scanner' = $script:FakeScanner; 'Fake.app/Contents/MacOS/REAPER' = $script:FakeReaper }.GetEnumerator()) {
        [IO.File]::WriteAllText("$own/$($made.Key)", $made.Value.Replace("`r`n", "`n") + "`n"); [IO.File]::SetUnixFileMode("$own/$($made.Key)", $runnable)
    }
    $tool = @{ 'Get-OpenTool' = { "$own/open" }.GetNewClosure(); 'Get-CrashReportNames' = { throw 'not asked here' } }
    $start = { param([string]$Name, [hashtable]$Words = @{}, [string[]]$Rest = @(), [hashtable]$More = @{})
        $info = [Diagnostics.ProcessStartInfo]::new($app); $info.UseShellExecute = $false
        foreach ($element in @($switch, "$own/$Name/reaper.ini") + $Rest) { $info.ArgumentList.Add($element) }
        foreach ($k in $Words.get_Keys()) { $info.Environment[$k] = $Words[$k] }
        $with = $tool.Clone(); foreach ($k in $More.get_Keys()) { $with[$k] = $More[$k] }
        Invoke-WithOther $macStart $with { Start-HarnessMacReaper $info "$switch $own/$Name/reaper.ini" 2 0.5 } }
    $opened = { [IO.File]::Exists("$own/opened") ? @([IO.File]::ReadAllLines("$own/opened")).Count : 0 }
    $alive = { param($Process) $Process.Refresh(); -not $Process.HasExited }
    $startOf = { param($Process) $Process.get_StartTime().ToUniversalTime() }
    try {
        $one = & $start 'one' @{ FAKE_WORD = 'handed on' } @('-noactivate', 'a b', '', '--args')
        $seen = ([IO.File]::ReadAllLines("$own/seen")) -join '|'
        & $add "it is started through open in the background, as a process of its own, with its arguments and its environment ($seen)" $false (
            $one.Process -and $one.Why -ceq '' -and (& $alive $one.Process) -and $seen -ceq "$switch|$own/one/reaper.ini|-noactivate|a b||--args|handed on" -and ([IO.File]::ReadAllText("$own/opened")).Trim() -ceq '-g -n --args')
        $before = & $opened
        $twice = & $start 'one'
        $unlisted = & $start 'unlisted' @{} @() @{ 'Get-ProcessLines' = { } }
        & $add 'while one runs with this configuration file, or that cannot be told, no other is started, and that is no exception' $true (
            $null -eq $twice.Process -and $twice.Why -ceq 'a process with this configuration file is running already, so none was started' -and
            $null -eq $unlisted.Process -and $unlisted.Why -ceq 'REFUSED: the list of processes cannot be read, so none was started' -and (& $opened) -eq $before)
        [IO.File]::WriteAllText("$own/list", "#!/bin/sh`necho `"`$*`" > `"`${0%/*}/list-args`"`necho '$PID 1 pwsh'`nexit `$FAKE_LIST`n"); [IO.File]::SetUnixFileMode("$own/list", $runnable)
        $asked = foreach ($code in 0, 3) {
            $env:FAKE_LIST = $code
            Get-Refusal { Invoke-WithOther $macStart @{ 'Get-ListTool' = { "$own/list" } } { Wait-HarnessMacGone "$switch $own/one/reaper.ini" 0.1 } }
        }
        $env:FAKE_LIST = $null
        & $add "a list from a ps that failed is none, whatever is in it ($($asked -join '|'))" $true (($asked -join '|') -ceq '|REFUSED: ps ended with exit code 3, so the list of processes cannot be read')
        & $add 'each column of the list is asked for by itself: macOS takes the rest of an -o for its title' $true (([IO.File]::ReadAllText("$own/list-args")).Trim() -ceq '-axww -o pid= -o ppid= -o command=')
        $scan = & $start 'scan' @{ FAKE_REAPER = 'scan' }
        Start-Sleep -Milliseconds 500
        $scanRows = @(& $module { Get-ProcessLines } | Where-Object { $_.Contains("$own/scan/reaper.ini") })
        & $add "a process REAPER starts itself is not taken for REAPER ($($scanRows.Count))" $true ($scan.Process -and $scanRows.Count -eq 2 -and (& $idsOf "$own/scan/reaper.ini") -ceq "$($scan.Process.Id)")
        $none = & $start 'none' @{ FAKE_OPEN = 'none' }
        & $add "when no process comes that is said, with the exit code of open ($($none.Why))" $true ($null -eq $none.Process -and $none.Why -ceq '0 processes with this configuration file, open ended with exit code 1')
        $two = & $start 'two' @{ FAKE_OPEN = 'two' }
        & $add "when two come neither is taken, and neither is ended ($($two.Why))" $true ($null -eq $two.Process -and $two.Why -clike '2 processes*' -and (& $idsOf "$own/two/reaper.ini").Split(' ').Count -eq 2)
        $noOpen = & $start 'no-open' @{} @() @{ 'Get-OpenTool' = { '/no/such/tool' } }
        & $add 'when open itself cannot be started that is said, and is no exception' $true ($null -eq $noOpen.Process -and $noOpen.Why -clike '*/no/such/tool*')
        $slow = & $start 'slow' @{ FAKE_OPEN = 'slow' }
        & $add "open that does not end is not taken for REAPER, though it carries the same path, and is ended ($($slow.Why))" $true (
            $null -eq $slow.Process -and $slow.Why -ceq '0 processes with this configuration file, open did not end by itself' -and (& $idsOf "$own/slow/reaper.ini") -ceq '')
        $held = & $start 'held' @{ FAKE_OPEN = 'deaf' } @() @{ 'Get-MacReaperIds' = { if ([IO.File]::Exists("$own/held.pid")) { [int][IO.File]::ReadAllText("$own/held.pid") } }.GetNewClosure() }
        & $add "open is not taken for REAPER either when it is still there after it was told to end ($($held.Why))" $true (
            [IO.File]::Exists("$own/held.pid") -and $null -eq $held.Process -and $held.Why -ceq '0 processes with this configuration file, open did not end by itself')
        $stays = & $start 'stays' @{ FAKE_OPEN = 'stays' }
        & $add "a REAPER that open had started before it was ended is found ($($stays.Why))" $false (
            $stays.Process -and (& $alive $stays.Process) -and (& $idsOf "$own/stays/reaper.ini") -ceq "$($stays.Process.Id)")
        $turn = @{ N = 0 }; $real = & $module { (Get-Item function:Get-ProcessLines).ScriptBlock }
        $blind = & $start 'blind' @{} @() @{ 'Get-ProcessLines' = { $turn.N++; if ($turn.N -eq 1) { & $real } }.GetNewClosure() }
        & $add "a list that cannot be read after the start is no exception: it may run, and that is said ($($blind.Why))" $true ($null -eq $blind.Process -and $blind.Why -ceq 'REFUSED: the list of processes cannot be read' -and (& $idsOf "$own/blind/reaper.ini") -cne '')

        $turn.N = 0
        $again = & $start 'again' @{} @() @{ 'Get-ProcessLines' = { $turn.N++; if ($turn.N -ne 2) { & $real } }.GetNewClosure() }
        & $add "a list that could not be read once is asked for again ($($again.Why))" $false ($again.Process -and $turn.N -eq 3)

        # ---- ending it
        $oneMark = "$switch $own/one/reaper.ini"
        $wrong = Get-Refusal { Stop-HarnessMacReaper $one.Process.Id (& $startOf $one.Process).AddSeconds(-1) $oneMark }
        $untold = Get-Refusal { Stop-HarnessMacReaper $one.Process.Id $null $oneMark }
        Stop-HarnessMacReaper $scan.Process.Id (& $startOf $scan.Process) $oneMark # not with this configuration file
        Start-Sleep -Milliseconds 300
        & $add 'one that started at another time, at an unknown one, or without this configuration file is not ended' $true (
            $wrong -ceq 'REFUSED: this process was not started by this run' -and $untold -ceq $wrong -and (& $alive $one.Process) -and (& $alive $scan.Process))
        $still = Wait-HarnessMacGone $oneMark 0.3
        Stop-HarnessMacReaper $one.Process.Id (& $startOf $one.Process) $oneMark
        & $add 'the one that was started is ended, no other, and then it is gone' $false ($false -eq $still -and $one.Process.WaitForExit(5000) -and (Wait-HarnessMacGone $oneMark) -and (& $alive $scan.Process))

        # ---- stopped half way, as by Ctrl+C: when open has not ended yet, when it never does, and when two have come
        $stopIn = { param([string]$Name, [string]$Word)
            $shell = [powershell]::Create()
            $null = $shell.AddScript({ param($ModuleFile, $Place, $Name, $Option, $Word)
                    Import-Module $ModuleFile
                    & (Get-Module MacProcess) { param($Place, $Name, $Word)
                        $script:OrphanSec = 2
                        Set-Item function:script:Get-OpenTool ([scriptblock]::Create("'$Place/open'"))
                        Set-Item function:script:Write-LeftBehind ([scriptblock]::Create("param(`$Text) [IO.File]::WriteAllText('$Place/$Name.left', `$Text)"))
                        if ($Word -ceq 'unlisted') { $script:unlisted = 0; Set-Item function:script:Get-ProcessLines { if ($script:unlisted++) { throw "no process, in $Place" }; "$PID 1 pwsh" } }
                        if ($Word -ceq 'deaf') { Set-Item function:script:Get-MacReaperIds ([scriptblock]::Create("[IO.File]::Exists('$Place/$Name.pid') ? [int][IO.File]::ReadAllText('$Place/$Name.pid') : @()")) }
                    } $Place $Name $Word
                    $info = [Diagnostics.ProcessStartInfo]::new("$Place/Fake.app"); $info.Environment['FAKE_OPEN'] = $Word
                    foreach ($element in $Option, "$Place/$Name/reaper.ini") { $info.ArgumentList.Add($element) }
                    [IO.File]::WriteAllText("$Place/$Name.at", 'x')
                    Start-HarnessMacReaper $info "$Option $Place/$Name/reaper.ini" 20 0.1 }).AddArgument($macStart.Module.Path).AddArgument($own).AddArgument($Name).AddArgument($switch).AddArgument($Word)
            $before = & $opened
            $null = $shell.BeginInvoke()
            $clock = [Diagnostics.Stopwatch]::StartNew()
            while ((& $opened) -eq $before -and $clock.Elapsed.TotalSeconds -lt 15) { Start-Sleep -Milliseconds 50 }
            if ($Word -ceq 'two') { Start-Sleep -Milliseconds 700 }
            $clock.Restart()
            $shell.Stop(); $shell.Dispose()
            if ($clock.Elapsed.TotalSeconds -gt 12) { return "the stop took $($clock.Elapsed.TotalSeconds) s" }
            [IO.File]::Exists("$own/$Name.left") ? [IO.File]::ReadAllText("$own/$Name.left") : '' }
        $lateSaid = & $stopIn 'stop-late' 'late'
        & $add "stopped before REAPER was found: it is waited for and ended, and there is nothing to say ($lateSaid)" $true ($lateSaid -ceq '' -and (& $idsOf "$own/stop-late/reaper.ini") -ceq '' -and ([IO.File]::ReadAllLines("$own/seen"))[1] -ceq "$own/stop-late/reaper.ini")
        $stuckSaid = & $stopIn 'stop-stuck' 'stuck'
        $twoSaid = & $stopIn 'stop-two' 'two'
        $unlistedSaid = & $stopIn 'stop-unlisted' 'unlisted'
        $deafSaid = & $stopIn 'stop-deaf' 'deaf'
        $left = 'stopped while REAPER was being started, and a REAPER with the private configuration may be running: '
        & $add "stopped, and it cannot be told what came of it: that is said, and none of two is ended ($stuckSaid | $twoSaid)" $true (
            $stuckSaid -ceq "${left}0 were found" -and $twoSaid -ceq "${left}2 were found" -and (& $idsOf "$own/stop-two/reaper.ini").Split(' ').Count -eq 2)

        & $add "what is said then has no words of the system in it, which can name a directory ($unlistedSaid)" $true ($unlistedSaid -ceq "${left}the processes could not be listed or ended")
        & $add "open, which has the path in its command line too, is not taken for REAPER ($deafSaid)" $true ($deafSaid -ceq "${left}0 were found")

        # ---- Invoke-HarnessHost as a whole; the platform, the lock and the configuration are let through here, which no run is
        $launch = { param([string]$Name, [hashtable]$Words, [hashtable]$More)
            $itsIni = "$own/$Name/reaper.ini"
            $let = @{ 'Get-HarnessCfgArgument' = { $itsIni }.GetNewClosure(); 'Test-HarnessLockHeld' = { $true } }
            Invoke-WithOther $macStart $tool { Invoke-WithOther $panelsOf @{ 'Get-WindowRows' = $panels.Rows } { Invoke-WithOther $hostRun $let { Invoke-HarnessHost -ReaperExe $app -Environment $Words @More } } } }
        $panels = @{ Rows = { } }
        $rows = [Collections.Generic.List[object]]::new()
        $quick = & $launch 'host-quick' @{ FAKE_REAPER = 'quick' } @{ ReaperArgs = @('/w/driver.lua'); StartedList = $rows; TimeoutSec = 20 }
        $given = ([IO.File]::ReadAllLines("$own/seen")) -join '|'
        & $add "a launch that ends by itself has no exit code, and that is not taken for a good one ($($quick.Status))" $true (
            $quick.Status -ceq 'Exited' -and $null -eq $quick.ExitCode -and -not $quick.StillRunning -and $quick.Pid -gt 0 -and $rows.Count -eq 1 -and $rows[0].Pid -eq $quick.Pid -and $null -ne $rows[0].StartUtc -and
            (Get-HarnessHostFailure $quick) -clike 'no exit code:*' -and $given -ceq "-nosplash|-newinst|$switch|$own/host-quick/reaper.ini|-noactivate|/w/driver.lua|")
        & $forget
        $withList = { param([string]$Name, [scriptblock]$Names) $tool['Get-CrashReportNames'] = $Names; & $launch $Name @{ FAKE_REAPER = 'quick' } @{ TimeoutSec = 20 } }
        $calm = & $withList 'host-calm' { 'REAPER-old.ips' }
        $crashed = & $withList 'host-crashed' { 'REAPER-old.ips', 'REAPER-new.ips' }
        $tool['Get-CrashReportNames'] = { throw 'not asked here' }; & $forget
        & $add "the reports there before the first start are no matter, and one that came after it is ($($calm.CrashReport) $($crashed.CrashReport))" $true (
            $calm.CrashReport -eq $false -and $null -eq (Get-HarnessHostFailure $calm) -and $crashed.CrashReport -eq $true -and (Get-HarnessHostFailure $crashed) -clike 'macOS wrote a crash report about REAPER*')
        $sampler = { "$own/cfg/A.vst3/Contents/MacOS/A", '/Library/Audio/Plug-Ins/VST3/A.vst3/Contents/MacOS/A', '/Library/Audio/Plug-Ins/VST3/A.vst3/Contents/MacOS/A2', '/Library/Audio/Plug-Ins/VST3/B.vst3/Contents/MacOS/A', '/Library/Audio/Plug-Ins/Components/A.component/Contents/MacOS/A' }.GetNewClosure()
        $watched = & $launch 'host-watched' @{ FAKE_REAPER = 'quick' } @{ WatchModules = @('A.vst3/Contents/MacOS/A'); ModuleSampler = $sampler; TimeoutSec = 20 }
        $itsFiles = @($watched.Modules['A.vst3/Contents/MacOS/A'])
        & $add "the files a launch loaded are kept by bundle: ours, those of that name from elsewhere whatever their program is called, other VST3 plugins, and no AU ($($watched.PluginModules.Count))" $true (
            $watched.ModuleScans -gt 0 -and $itsFiles.Count -eq 3 -and "$own/cfg/A.vst3/Contents/MacOS/A" -cin $itsFiles -and $watched.PluginModules.Count -eq 4 -and -not @($watched.PluginModules -clike '*.component/*').Count)
        $late = & $launch 'host-late' @{} @{ TimeoutSec = 1 }
        & $add "one that takes too long is ended ($($late.Status))" $true ($late.Status -ceq 'Timeout' -and $late.StillRunning -eq $false -and (& $idsOf "$own/host-late/reaper.ini") -ceq '')
        $left = & $launch 'host-left' @{ FAKE_REAPER = 'scan' } @{ TimeoutSec = 1 }
        & $add "when a process it started is left behind it counts as still running ($($left.Status))" $true ($left.Status -ceq 'Timeout' -and $left.StillRunning -eq $true -and (& $idsOf "$own/host-left/reaper.ini") -cne '')
        $gone = & $launch 'host-gone' @{ FAKE_REAPER = 'leave' } @{ TimeoutSec = 20 }
        & $add "and when REAPER ended by itself ($($gone.Status))" $true ($gone.Status -ceq 'Exited' -and $gone.StillRunning -eq $true -and (& $idsOf "$own/host-gone/reaper.ini") -cne '' -and
            (Get-HarnessHostFailure $gone) -clike 'REAPER ended by itself, but a process it had started may still be running:*')
        $lost = Invoke-WithOther $hostRun @{ 'Start-HarnessMacReaper' = { [pscustomobject]@{ Process = $null; Why = "0`nprocesses" } } } { & $launch 'host-lost' @{} @{ StartedList = $rows } }
        $fieldsOf = { param($Result) ($Result.PSObject.Properties.Name | Sort-Object) -join ' ' }
        & $add 'one that cannot be found counts as still running, with everything a launch says' $true ($lost.StillRunning -eq $true -and $lost.Pid -eq 0 -and $lost.Status -ceq 'Error' -and $lost.Error -ceq '0 processes' -and $rows.Count -eq 1 -and (& $fieldsOf $lost) -ceq (& $fieldsOf $quick))
        $coded = Invoke-WithOther $hostRun @{ 'Start-HarnessMacReaper' = { [pscustomobject]@{ Process = [Diagnostics.Process]::Start('/bin/sh', '-c "exit 0"'); Why = '' } } } { & $launch 'host-coded' @{} @{ TimeoutSec = 20 } }
        & $add 'none is taken from the system either, should it have one: nobody knows whose it is' $true ($coded.Status -ceq 'Exited' -and $null -eq $coded.ExitCode)
        # The rows a stand-in gives: of the REAPER that was started, once it runs, and none of this process, which is asked first
        $withPanel = { param([string]$Name, [string]$Row, [double]$Sec)
            $panels.Rows = { param([int]$Id) if ($Id -ne $PID) { ($Row -ceq 'none') ? $(throw [InvalidOperationException]::new('no list')) : "$Row" } }.GetNewClosure()
            try { & $launch $Name @{} @{ TimeoutSec = $Sec } } finally { $panels.Rows = { } } }
        $nag = & $withPanel 'host-nag' "31`t8`ttold`tAbout REAPER v7.99 [evaluation]" 20
        & $add "a dialog that holds it up ends the launch long before the time is up, and is named ($($nag.Status) $($nag.Modal) $($nag.Seconds) s)" $true (
            $nag.Status -ceq 'Modal' -and $nag.Modal -ceq 'license-nag' -and $nag.Seconds -lt 10 -and -not $nag.StillRunning -and (& $idsOf "$own/host-nag/reaper.ini") -ceq '')
        $asks = & $withPanel 'host-asks' "32`t8`ttold`tREAPER Query" 20
        & $add "the save prompt is not answered, but ends the launch ($($asks.Status) $($asks.Modal))" $true ($asks.Status -ceq 'Modal' -and $asks.Modal -ceq 'save-prompt' -and -not $asks.Dismissed.Count)
        $untold = & $withPanel 'host-untold' "33`t8`tuntold`t" 2
        & $add "one without a title is left to the time limit ($($untold.Status) $($untold.Windows))" $true ($untold.Status -ceq 'Timeout' -and ($untold.Windows -join ' ') -ceq 'dialog-without-title')
        $unseen = & $withPanel 'host-unseen' 'none' 20
        & $add "when the windows can no longer be listed the launch is ended ($($unseen.Status))" $true ($unseen.Status -ceq 'Error' -and $unseen.Error -clike 'REFUSED: macOS lists no windows*' -and -not $unseen.StillRunning)
        $before = & $opened
        $panels.Rows = { throw [InvalidOperationException]::new('no list') }; $dark = Get-Refusal { & $launch 'host-dark' @{} @{} }; $panels.Rows = { }
        & $add 'when they cannot be listed at all nothing is started' $true ($dark -clike 'REFUSED: macOS lists no windows*' -and (& $opened) -eq $before)
        $shot = Get-Refusal { & $launch 'host-shot' @{} @{ Captures = @([pscustomobject]@{ Req = 'r'; Png = 'p'; Done = 'd'; Err = 'e' }) } }
        & $add 'shots of a window are refused before anything is started' $true ($shot -clike 'REFUSED: shots of a window are taken on Windows only' -and (& $opened) -eq $before)
    } finally { [IO.File]::WriteAllText("$own/stop", '') } # every script here ends on it
    $cases
}

Export-ModuleMember -Function Get-MacProcessCases
