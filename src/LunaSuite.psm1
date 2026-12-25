# SPDX-License-Identifier: MIT
#
# One run of the LUNA preview (luna.ps1): the LUNA the user opened and signed in to exports audio with and without the
# plugins of a configuration, and the harness judges the files. It reaches LUNA only through luna-tools (LunaTools.psm1),
# never clicks, closes or ends it, and has nothing to do with a REAPER verdict.
#   Invoke-HarnessLunaSuite -Config -LunaTools -LunaSdk -ResultDir [-PluginDir] [-Node] [-AllowSound] [-SkipMarker] [-ExtraGuiLock] [-Ended]
#       returns the exit code: 0 PASS, 1 FAIL, 2 INCOMPLETE, 3 SKIPPED. What is refused, and any usage error, throws
#       "REFUSED: ..." or "USAGE: ..." (64), before anything was created in LUNA. The last line on screen is the outcome.
#       Ended: a table that gets the exit code as Code too. After Ctrl+C nothing is returned, and that is where it is.
#       Begun is true in it from the moment on from which something can have been done.
# What it writes: <ResultDir>/luna-preview/<time>-<random>/result.json (schema "luna-preview-1", see docs/LUNA.md),
# summary.md, and exports/ with the files of the rows that are not PASS.
# Every row there will be exists from the start, not judged yet, so whatever ends a run leaves no check without one.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'Locks', 'Json', 'Wav', 'Config', 'Plugins', 'Host', 'Renders', 'Scenarios', 'LunaConfig', 'LunaTools', 'LunaJudge') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -ErrorAction Stop }

$script:Schema = 'luna-preview-1'
$script:PluginTimeoutSec = 60
$script:Stopped = 'the run was stopped before it was finished'
# After these the next export can go on. Any other error, and anything left behind, ends the run: what state LUNA is in
# is not known then, and it is somebody's LUNA.
$script:GoOn = 'plugin_load_failed', 'plugin_load_timeout', 'render_failed', 'render_file_missing'

# STOP ends the run with what it has: every row not judged yet is INCOMPLETE. SKIP: nothing was started, so there are no rows.
function Stop-LunaRun([string]$Why) { throw [System.InvalidOperationException]::new("STOP: $Why") }
function Stop-LunaSkip([string]$Why) { throw [System.InvalidOperationException]::new("SKIP: $Why") }

# An error nobody expected. Its message can hold a path, so only its kind and place are told.
function Format-LunaError($Record) {
    $at = $Record.InvocationInfo
    "the harness met an error of its own ($($Record.Exception.GetBaseException().GetType().Name), $($at.ScriptName ? "$(Split-Path -Leaf $at.ScriptName) line $($at.ScriptLineNumber)" : 'no place known'))"
}

# ---- what the self-test stands in for, so that it never gets near a LUNA

# What the program that is luna-tools is made of, after its files were compared with the pinned ones
function Get-LunaProgram([string]$LunaTools, [string]$Node) {
    $lock = Get-HarnessLunaToolsLock
    $dir = Assert-HarnessLunaTools -Directory $LunaTools -Lock $lock
    [pscustomobject]@{ Node = (Resolve-HarnessNode $Node); Directory = $dir; Lock = $lock }
}

# When the oldest process of LUNA was started (UTC), $null when there is none or one does not say. Only read: a process
# found by its name is never touched.
function Get-LunaStartUtc {
    $since = @(Get-Process -Name LUNA -ErrorAction Ignore | ForEach-Object { Get-HarnessProcessStartUtc $_ })
    ($since.Count -and $since -notcontains $null) ? ($since | Sort-Object)[0] : $null
}

function Get-LunaVst3Folder { Join-Path $env:CommonProgramFiles 'VST3' }

# ---- before LUNA

# Somebody is using this machine, or REAPER is running and would share the sound device and the processor; '' if neither
function Get-LunaBusyReason([string[]]$Markers) {
    $hit = Get-HarnessSkipMarkerHit $Markers
    if ($hit) { return "skip marker present: $(Split-Path -Leaf $hit) (someone is using this machine)" }
    if (@(Get-HarnessReaperProcessIds).Count) { return 'a reaper.exe is running' }
    ''
}

function Get-LunaBundleFacts([string]$Bundle, $Installed) { [ordered]@{ bundle = $Bundle; files = $Installed.Files; sha256 = ($Installed.Hash ? $Installed.Hash.Substring(0, 16) : $null) } }

function New-LunaRow([string]$Kind, [string]$Id = '') { [ordered]@{ kind = $Kind; id = $Id; status = 'INCOMPLETE'; detail = ''; exports = @(); facts = $null } }

function New-LunaRowSet($Config, [bool]$AllowSound) {
    foreach ($Id in $Config.Plugins.get_Keys()) { New-LunaRow 'installed' $Id }
    New-LunaRow 'control'
    New-LunaRow 'counter-examples'
    foreach ($Check in $Config.Checks) {
        New-LunaRow 'load' $Check.Id
        New-LunaRow 'compare' $Check.Id
        if ($Check.RepeatIdentical) { New-LunaRow 'repeat' $Check.Id }
        if ($Check.Realtime) {
            $row = New-LunaRow 'realtime' $Check.Id
            if (-not $AllowSound) { $row.status = 'not asked for'; $row.detail = 'a realtime export plays sound and needs -AllowSound' }
            $row
        }
    }
    New-LunaRow 'cleanup'
}

function Set-LunaRow($Run, [string]$Kind, [string]$Id, [string]$Status, [string]$Detail, $Facts = $null, [string[]]$Files = @()) {
    $row = @($Run.Rows | Where-Object { $_.kind -ceq $Kind -and $_.id -ceq $Id })[0]
    $row.status = $Status; $row.detail = $Detail; $row.facts = $Facts
    $row.exports = @($Files | ForEach-Object { Split-Path -Leaf $_ })
    Write-Host "  [$Status] $($Id ? "$Id " : '')${Kind}: $Detail"
}

# The signal of source.seconds: seeded noise of its own on each channel, which has energy at every frequency all the time,
# and one impulse. Signal puts that at exactly full scale, which some formats cannot hold; half of it is clear of that.
function New-LunaSource([string]$Path, [double]$Seconds, $Rate) {
    $hz = ($Rate -ge 8000 -and $Rate -le 384000) ? [int]$Rate : 48000 # LUNA did not say, or said what no device runs at
    $samples = [HarnessWav]::Signal($hz, 2, $Seconds, 1, -20, 0, 0, 0)
    $at = 2 * [int][Math]::Round(0.25 * $hz)
    $samples[$at] = $samples[$at + 1] = 0.5
    Write-HarnessWav -Path $Path -Rate $hz -Channels 2 -Format 'float32' -Samples $samples
}

# Where a bundle is installed: directly in the VST3 folder or in one below it (many vendors have their own), which LUNA scans
# too. Every place there is; no bundle and no link is gone into.
function Find-LunaInstalled([string]$Folder, [string]$Bundle) {
    $todo = [Collections.Generic.Stack[string]]::new()
    $todo.Push($Folder)
    while ($todo.Count) {
        foreach ($i in [IO.DirectoryInfo]::new($todo.Pop()).EnumerateFileSystemInfos()) {
            if ([string]::Equals($i.Name, $Bundle, [StringComparison]::OrdinalIgnoreCase)) { $i.FullName }
            elseif ($i -is [IO.DirectoryInfo] -and $i.Extension -ne '.vst3' -and -not ($i.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $todo.Push($i.FullName) }
        }
    }
}

# A bundle, read only: how many files and one hash over all of them, or Why neither is known. Changed is for the next function.
function Read-LunaBundle([string]$Path, [string]$What) {
    $scan = Get-HarnessTreeScan $Path
    $Why = $scan.Link ? "$What holds a link ($($scan.Link))" : ($scan.Unreadable -or -not $scan.Files.Count) ? "$What cannot be read, or holds no file" : ''
    [pscustomobject]@{ Why = $Why; Files = ($Why ? $null : $scan.Files.Count); Hash = ($Why ? '' : (Get-HarnessResourceHash $scan)); Changed = $null }
}

# The installed bundle, and when it was last changed ($null when that cannot be read).
# LUNA may still hold a plugin it loaded before that was replaced. The times of a file do not say so: a copy takes over
# those of writing and of change, and Windows gives a file the time of creation of the one that had its name seconds
# before. What a copy cannot hide is that the directory it went into was changed. So the directories of the bundle count,
# and those it is in up to the VST3 folder, though installing another plugin there changes them as well: to start LUNA
# again is all it takes.
function Read-LunaInstalled([string]$Bundle) {
    $vst3 = Get-LunaVst3Folder
    $none = { param([string]$Why) [pscustomobject]@{ Why = $Why; Files = $null; Hash = ''; Changed = $null } }
    try { $at = @(if (Test-Path -LiteralPath $vst3) { Find-LunaInstalled $vst3 $Bundle }) } catch { return & $none 'the VST3 folder of this machine cannot be listed completely, so it is not known where it is installed' }
    if (-not $at.Count) { return & $none 'it is not installed in the VST3 folder of this machine, nor in a folder below it' }
    if ($at.Count -gt 1) { return & $none "it is installed $($at.Count) times in the VST3 folder and the folders below it, and which one LUNA uses is not known" }
    $made = Read-LunaBundle $at[0] 'the installed bundle'
    if ($made.Why) { return $made }
    $above = @(for ($up = Split-Path -Parent $at[0]; $up.Length -gt $vst3.Length; $up = Split-Path -Parent $up) { $up }) + $vst3
    $times = @(@($at[0]) + $above + @(Get-ChildItem -LiteralPath $at[0] -Recurse -Force | ForEach-Object FullName) | ForEach-Object { Get-HarnessFileChangeUtc $_ })
    if ($times -notcontains $null) { $made.Changed = ($times | Sort-Object)[-1] }
    $made
}

# Why it is not known that LUNA runs the build, '' when it is. Installed: what Read-LunaInstalled says.
function Test-LunaInstalled($Plugin, [string]$PluginDir, $Installed) {
    if (-not $PluginDir) { return 'without -PluginDir it is not known which build was tested' }
    if ($Installed.Why) { return $Installed.Why }
    $built = Join-Path $PluginDir $Plugin.Bundle
    $build = Read-LunaBundle $built 'the build'
    if ($build.Why) { return $build.Why }
    if ($build.Hash -cne $Installed.Hash) { return 'what is installed is not the build in -PluginDir' }
    # LUNA is asked for lunaId and the files are those of the bundle. That both are one plugin shows only where a bundle says
    # what classes it has: the ID of a VST3 in LUNA ends with the class ID, as moduleinfo.json writes it
    $classId = [regex]::Match($Plugin.LunaId, '(?i)\.vst3\.([0-9a-f]{32})\z').Groups[1].Value
    if ($classId) {
        try { $classes = Read-HarnessModuleInfo $built } catch { return 'its moduleinfo.json cannot be read, so it is not known whether its lunaId is one of its plugins' }
        if ($classes -and $classId -notin $classes.Cid) { return 'its lunaId is another plugin: the class ID at the end is not in the moduleinfo.json of the bundle' }
    }
    $since = Get-LunaStartUtc
    if ($null -eq $since -or $null -eq $Installed.Changed) { return 'it could not be found out whether LUNA was started after the plugin was installed' }
    if ($Installed.Changed -ge $since) { return 'the plugin or the VST3 folder was changed after LUNA was started, and LUNA may still use an older build: close LUNA and open it again' }
    ''
}

# Whether a directory is the VST3 folder or below it, however it is written (a share or a drive of its own can lead there
# too), or cannot be told from it.
function Test-LunaInVst3([string]$Folder) {
    $vst3 = Resolve-HarnessRealPath (Get-LunaVst3Folder)
    $real = Resolve-HarnessRealPath $Folder
    if (Test-HarnessUnder $real $vst3) { return $true }
    $own = Get-HarnessFileIdentity $vst3
    if (-not $own) { return $false } # there is none
    for ($p = $real; $p; $p = [IO.Path]::GetDirectoryName($p)) {
        $found = [string](Get-HarnessFileIdentity $p)
        if ($found -ceq $own -or $found.StartsWith('ERROR:')) { return $true }
    }
    $own.StartsWith('ERROR:')
}

# The directory of a run, by a name no other run has: two can start in the same second, and both choose theirs before they
# wait for the locks.
function New-LunaRunPath([string]$ResultDir) {
    do { $at = Join-Path $ResultDir "luna-preview/$([DateTime]::Now.ToString('yyyyMMdd-HHmmss'))-$([guid]::NewGuid().ToString('N').Substring(0, 8))" } while (Test-Path -LiteralPath $at)
    $at
}

# Asked before anything is written there: with a link on the way from -ResultDir to it the files would go where that leads.
function Assert-LunaRunPath([string]$ResultDir, [string]$Path) {
    Assert-HarnessResultDir $Path
    if (-not (Test-HarnessUnder (Resolve-HarnessRealPath $Path) (Resolve-HarnessRealPath $ResultDir) -Required)) { throw [System.InvalidOperationException]::new('REFUSED: luna-preview in the directory given as -ResultDir is a link that leads out of it') }
}

# ---- with LUNA

# The only way to luna-tools. Its files are compared with the pinned ones in every call, and a checkout that somebody updated
# since the run began ends the run here.
function Invoke-LunaCall($Run, [string]$Command, [hashtable]$Options = @{}, [double]$TimeoutSec = (Get-HarnessLunaTimeLimit -Command $Command), [switch]$First) {
    try { Invoke-HarnessLunaTool -Tool $Run.Tool -Command $Command -Options $Options -TimeoutSec $TimeoutSec -First:$First }
    catch {
        if ($_.Exception.Message -cnotlike 'REFUSED: *') { throw }
        # Any other refusal, and a directory that cannot be listed, says that they could not be looked at, not that somebody
        # changed them
        $changed = $_.Exception.Message -clike 'REFUSED: -LunaTools is not luna-tools *' -and $_.Exception.Message -cnotlike '* cannot be listed'
        $told = $changed ? 'changed during the run' : 'could not be checked again'
        Stop-LunaRun "the files of luna-tools ${told}: $(Hide-HarnessPaths $_.Exception.Message.Substring(9))"
    }
}

# One export below the exports of the run: { File; Why }, File '' when there is none. Why it failed is for the row; what
# makes going on pointless or unsafe ends the run here.
function New-LunaExport($Run, [string]$Name, [string[]]$PluginIds = @(), [switch]$Realtime) {
    $busy = Get-LunaBusyReason $Run.SkipMarker
    if ($busy) { Stop-LunaRun $busy }
    $file = Join-Path $Run.Exports "$Name.wav"
    $Options = @{ Wav = $Run.Source; Out = $file; Inserts = @($PluginIds | ForEach-Object { $Run.Config.Plugins[$_].LunaId }); PluginTimeoutSec = $script:PluginTimeoutSec; Realtime = $Realtime.IsPresent }
    $limit = Get-HarnessLunaTimeLimit -Command render -LengthSec $Run.Config.Source.Seconds -PluginTimeoutSec $script:PluginTimeoutSec -Realtime:$Realtime
    $First = -not $Run.Renders
    $Run.Renders++
    $said = Invoke-LunaCall $Run render $Options $limit -First:$First
    if ($said.Status -ceq 'SKIPPED') { Stop-LunaSkip $said.Why }
    if ($said.LeftBehind) { Stop-LunaRun ($said.Why ? $said.Why : 'a scratch session may still be open in LUNA') }
    if ($said.Status -ceq 'OK') { return [pscustomobject]@{ File = $file; Why = '' } }
    if ($said.Code -cnotin $script:GoOn) { Stop-LunaRun $said.Why }
    [pscustomobject]@{ File = ''; Why = $said.Why }
}

function Invoke-LunaSteps($Run) {
    $said = Invoke-LunaCall $Run status -First
    if ($said.Status -ceq 'REFUSED') { throw [System.InvalidOperationException]::new("REFUSED: $($said.Why)") }
    if ($said.Status -ceq 'SKIPPED') { Stop-LunaSkip $said.Why }
    if ($said.Status -cne 'OK') { Stop-LunaRun $said.Why }
    $Run.Luna = [ordered]@{ version = $said.Answer.lunaVersion; sdkVersion = $said.Answer.sdkVersion; bufferSize = $said.Answer.bufferSize; sampleRate = $said.Answer.sampleRate }
    if ($said.Answer.otherSessions -gt 0) { Stop-LunaSkip 'a session is open in LUNA; it is yours to save and close' }
    if ($said.Answer.scratchSessions -gt 0) { Stop-LunaRun 'a scratch session of an earlier run is still open in LUNA: remove it with luna-tools clean, as docs/LUNA.md says' }

    foreach ($p in $Run.Config.Plugins.get_Values()) {
        $said = Invoke-LunaCall $Run plugins @{ Id = $p.LunaId }
        if ($said.Code -ceq 'plugin_not_listed') { $Run.Blocked[$p.Id] = $said.Why } elseif ($said.Status -cne 'OK') { Stop-LunaRun $said.Why }
        $Run.Installed[$p.Id] = Read-LunaInstalled $p.Bundle
        $Why = Test-LunaInstalled $p $Run.PluginDir $Run.Installed[$p.Id]
        Set-LunaRow $Run 'installed' $p.Id ($Why ? 'INCOMPLETE' : 'PASS') ($Why ? $Why : 'what is installed is the build, and LUNA was started after that') (Get-LunaBundleFacts $p.Bundle $Run.Installed[$p.Id])
        # A verdict about another build would be worse than none, FAIL included. Without -PluginDir nobody named a build
        if ($Why -and $Run.PluginDir -and -not $Run.Blocked[$p.Id]) { $Run.Blocked[$p.Id] = $Why }
    }

    Assert-LunaRunPath $Run.ResultDir $Run.Exports # again: the locks can have taken half an hour
    $null = [IO.Directory]::CreateDirectory($Run.Exports)
    $Run.Source = Join-Path $Run.Exports 'source.wav'
    if (-not $Run.Config.Source.File) { New-LunaSource $Run.Source $Run.Config.Source.Seconds $Run.Luna.sampleRate }
    else {
        # LUNA reads the source again for every export. Your file may be written to meanwhile, and then the control and the
        # checks would be about different sounds; a copy that is the file the configuration was checked with is not
        try { [IO.File]::Copy($Run.Config.Source.File, $Run.Source); [IO.File]::SetAttributes($Run.Source, 'Normal') } catch { Stop-LunaRun 'the source file could not be copied' }
        if ((Get-HarnessSha256 $Run.Source) -cne $Run.Config.Source.Sha256) { Stop-LunaRun 'the source file was changed after the run began' }
    }

    $Control = @('control.offline.1', 'control.offline.2' | ForEach-Object { New-LunaExport $Run $_ })
    $failed = @($Control | Where-Object Why)
    if ($failed) { Set-LunaRow $Run 'control' '' 'INCOMPLETE' $failed[0].Why; Stop-LunaRun 'there is no control to compare with' }
    $Control = @($Control.File)
    $Facts = Compare-HarnessLunaExports $Control[0] $Control[1]
    $verdict = Get-HarnessLunaControlVerdict $Facts -Seconds $Run.Config.Source.Seconds
    Set-LunaRow $Run 'control' '' $verdict.Status $verdict.Detail $Facts $Control
    if ($verdict.Status -cne 'PASS') { Stop-LunaRun 'there is no control to compare with' }

    $made = New-HarnessLunaCounterExamples -Control $Control[0] -Into $Run.Exports
    $Facts = [ordered]@{}
    foreach ($Name in $made.get_Keys()) { $Facts[$Name] = Compare-HarnessLunaExports $Control[0] $made[$Name] }
    $verdict = Get-HarnessLunaCounterVerdict -Shifted $Facts.shifted -Quieter $Facts.quieter
    Set-LunaRow $Run 'counter-examples' '' $verdict.Status $verdict.Detail $Facts (@($Control[0]) + @($made.get_Values()))
    if ($verdict.Status -cne 'PASS') { Stop-LunaRun 'a counter-example was not judged as it has to be, so no verdict of this run could be trusted' }

    foreach ($Check in $Run.Config.Checks) { Invoke-LunaCheck $Run $Check $Control[0] }
    $live = @($Run.Config.Checks | Where-Object { $_.Realtime -and $Run.Offline[$_.Id] })
    if ($Run.AllowSound -and $live) { Invoke-LunaRealtime $Run $live $Control[0] }
}

# The offline rows of one check
function Invoke-LunaCheck($Run, $Check, [string]$Control) {
    $Id = $Check.Id
    $blocked = @($Check.Plugins | Where-Object { $Run.Blocked[$_] })
    if ($blocked) {
        foreach ($row in $Run.Rows | Where-Object { $_.id -ceq $Id -and -not $_.detail }) { Set-LunaRow $Run $row.kind $Id 'INCOMPLETE' "not carried out, for $($blocked[0]): $($Run.Blocked[$blocked[0]])" }
        return
    }
    $made = @(1, 2 | ForEach-Object { New-LunaExport $Run "check.$Id.offline.$_" $Check.Plugins })
    $failed = @($made | Where-Object Why)
    $between = $failed ? $null : (Compare-HarnessLunaExports $made[0].File $made[1].File)
    if ($failed) { Set-LunaRow $Run 'load' $Id 'INCOMPLETE' $failed[0].Why } else { Set-LunaRow $Run 'load' $Id 'PASS' 'LUNA loaded every plugin without an error, both times' }
    if ($made[0].File) {
        # Where they need not be identical there is no repeat row, and nothing but this looks at the second export
        $judged = @(foreach ($n in 0, 1) {
                if (-not $made[$n].File -or ($n -and $Check.RepeatIdentical)) { continue }
                $Facts = Compare-HarnessLunaExports $Control $made[$n].File
                [pscustomobject]@{ File = $made[$n].File; Facts = $Facts; Verdict = (Get-HarnessLunaExpectVerdict $Facts $Check.Expect); Said = ($n ? 'the second export: ' : '') }
            })
        $worst = @(foreach ($Status in 'FAIL', 'INCOMPLETE', 'PASS') { $judged | Where-Object { $_.Verdict.Status -ceq $Status } })[0]
        Set-LunaRow $Run 'compare' $Id $worst.Verdict.Status "$($worst.Said)$($worst.Verdict.Detail)" ([ordered]@{ expect = $Check.Expect } + $worst.Facts) @($Control, $worst.File)
        $Run.Offline[$Id] = [pscustomobject]@{ File = $made[0].File; Between = $between }
    } else { foreach ($row in $Run.Rows | Where-Object { $_.id -ceq $Id -and $_.kind -cin 'compare', 'realtime' -and -not $_.detail }) { Set-LunaRow $Run $row.kind $Id 'INCOMPLETE' "there is no export to compare: $($made[0].Why)" } }
    if (-not $Check.RepeatIdentical) { return }
    if ($failed) { Set-LunaRow $Run 'repeat' $Id 'INCOMPLETE' "there are not two exports to compare: $($failed[0].Why)"; return }
    $verdict = Get-HarnessLunaRepeatVerdict $between
    Set-LunaRow $Run 'repeat' $Id $verdict.Status $verdict.Detail $between @($made.File)
}

# The realtime rows. The two exports without a plugin are made once and count for every check.
function Invoke-LunaRealtime($Run, [object[]]$Checks, [string]$Control) {
    Write-Host "  [sound] LUNA now plays $(2 + 2 * $Checks.Count) times about $([Math]::Round($Run.Config.Source.Seconds)) s through its own output. The volume and mute of the system may not change that: turn down your speakers and take off your headphones."
    $plain = @(1, 2 | ForEach-Object { New-LunaExport $Run "control.realtime.$_" -Realtime })
    foreach ($Check in $Checks) {
        $Id = $Check.Id
        $made = @(if (-not @($plain | Where-Object Why)) { 1, 2 | ForEach-Object { New-LunaExport $Run "check.$Id.realtime.$_" $Check.Plugins -Realtime } })
        $failed = @(@($plain) + $made | Where-Object Why)
        if ($failed) { Set-LunaRow $Run 'realtime' $Id 'INCOMPLETE' "an export is missing: $($failed[0].Why)"; continue }
        $Facts = [ordered]@{
            controls = @($plain | ForEach-Object { Compare-HarnessLunaExports $Control $_.File })
            runs = @($made | ForEach-Object { Compare-HarnessLunaExports $Run.Offline[$Id].File $_.File -SkipHeadSec $Check.RealtimeHeadSec })
            between = Compare-HarnessLunaExports $made[0].File $made[1].File -SkipHeadSec $Check.RealtimeHeadSec
        }
        $verdict = Get-HarnessLunaRealtimeVerdict -Controls $Facts.controls -Runs $Facts.runs -Between $Facts.between -Offline $Run.Offline[$Id].Between -Silent:($Check.Expect['silent'] -eq $true)
        Set-LunaRow $Run 'realtime' $Id $verdict.Status $verdict.Detail $Facts (@($Control, $Run.Offline[$Id].File) + @($plain.File) + @($made.File))
    }
}

# Asks LUNA once more at the end. Whatever it says is INCOMPLETE at most: it is not about a plugin.
function Invoke-LunaLastLook($Run) {
    $said = try { Invoke-LunaCall $Run status } catch { [pscustomobject]@{ Status = ''; Why = ($_.Exception.Message -clike 'STOP: *' ? $_.Exception.Message.Substring(6) : (Format-LunaError $_)) } }
    if ($said.Status -cne 'OK') { return "what is open in LUNA at the end is not known: $($said.Why)" }
    if ($said.Answer.scratchSessions -gt 0) { $Run.Tool.LeftBehind = $true }
    if (-not $Run.Luna.version -or -not $said.Answer.lunaVersion) { return 'LUNA did not say its version, so it is not known whether it is the same as at the start of the run' }
    ($said.Answer.lunaVersion -ceq $Run.Luna.version) ? '' : 'LUNA has another version than at the start of the run'
}

# ---- the end, also after Ctrl+C or an error

# Looks at the installed bundles once more. If one was changed during the run nobody knows which build an export was made
# with, so nothing that was judged with it stands, FAIL no more than PASS. What was said is kept in the text.
function Update-LunaInstalled($Run) {
    foreach ($Id in @($Run.Installed.get_Keys())) {
        $before = $Run.Installed[$Id]
        $Bundle = $Run.Config.Plugins[$Id].Bundle
        $now = try { Read-LunaInstalled $Bundle } catch { [pscustomobject]@{ Why = (Format-LunaError $_); Files = $null; Hash = ''; Changed = $null } }
        if ($now.Why -ceq $before.Why -and $now.Hash -ceq $before.Hash -and $now.Changed -eq $before.Changed) { continue }
        Set-LunaRow $Run 'installed' $Id 'INCOMPLETE' "during the run something changed: $($now.Why ? $now.Why : ($now.Hash -cne $before.Hash) ? 'another build is installed now' : 'the plugin or the VST3 folder was written to')" (Get-LunaBundleFacts $Bundle $now)
        $with = @($Run.Config.Checks | Where-Object { $Id -cin $_.Plugins } | ForEach-Object Id)
        foreach ($row in $Run.Rows | Where-Object { $_.kind -cne 'installed' -and $_.id -and $_.id -cin $with -and $_.status -cin 'PASS', 'FAIL' }) {
            Set-LunaRow $Run $row.kind $row.id 'INCOMPLETE' "$Id was changed during the run, so it is not known which build this is about ($($row.status): $($row.detail))" $row.facts $row.exports
        }
    }
}

function Write-LunaText([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText("$Path.tmp", $Text, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move("$Path.tmp", $Path, $true)
}

# Fills the rows nobody judged, removes the exports nobody needs, writes the result and prints the last line; returns the
# exit code. Skipped: Why is the reason nothing was run. Looked: the last look at LUNA was taken, and Look what it found.
function Close-LunaRun($Run, [string]$Why, [bool]$Skipped, [bool]$Looked, [string]$Look) {
    if ($Skipped -and -not $Run.Tool.LeftBehind) { $Run.Rows = @(); $verdict = [pscustomobject]@{ Status = 'SKIPPED'; ExitCode = 3; Line = "LUNA PREVIEW: SKIPPED ($Why)" } }
    else {
        if ($Run.Tool.LeftBehind) {
            Set-LunaRow $Run 'cleanup' '' 'INCOMPLETE' ('a scratch session of this run may still be open in LUNA, or its files may be left. Nothing was done about it. By hand, with no other session open, in PowerShell, in the directory of luna-tools: ' +
                "node bin/luna-tools.mjs clean --sdk <the directory given as -LunaSdk> --scratch-dir `"`$([IO.Path]::GetTempPath())$(Split-Path -Leaf $Run.Tool.ScratchDir)`"")
        } elseif ($Looked) { Set-LunaRow $Run 'cleanup' '' ($Look ? 'INCOMPLETE' : 'PASS') ($Look ? $Look : 'nothing of this run is left in LUNA, and LUNA is the same version as at the start') }
        elseif ($Run.Renders) { Set-LunaRow $Run 'cleanup' '' 'INCOMPLETE' "luna-tools says it removed everything it made, but LUNA was not asked once more: $($Why ? $Why : $script:Stopped)" }
        foreach ($row in $Run.Rows | Where-Object { -not $_.detail }) { Set-LunaRow $Run $row.kind $row.id 'INCOMPLETE' "not carried out: $($Why ? $Why : $script:Stopped)" }
        $verdict = Get-HarnessLunaRunVerdict $Run.Rows
        # An error can come after the last row was judged: a run that did not get to its end is never PASS
        if ($Why -and $verdict.Status -ceq 'PASS') { $verdict = [pscustomobject]@{ Status = 'INCOMPLETE'; ExitCode = 2; Line = "LUNA PREVIEW: INCOMPLETE ($Why)" } }
    }
    try {
        $needed = @($Run.Rows | Where-Object { $_.status -cne 'PASS' } | ForEach-Object { $_.exports })
        foreach ($row in $Run.Rows | Where-Object { $_.status -ceq 'PASS' }) { $row.exports = @() }
        Assert-LunaRunPath $Run.ResultDir $Run.Dir
        $null = [IO.Directory]::CreateDirectory($Run.Dir)
        if (Test-Path -LiteralPath $Run.Exports) {
            foreach ($f in Get-ChildItem -LiteralPath $Run.Exports -File -Force) { if ($f.Name -cnotin $needed) { try { $f.Delete() } catch { $null = $_ } } } # one that is still in use stays
            if (-not $needed) { try { [IO.Directory]::Delete($Run.Exports) } catch { $null = $_ } }
        }
        $tool = Get-HarnessToolVersion
        $source = $Run.Config.Source
        $document = [ordered]@{
            schema = $script:Schema; toolVersion = $tool.version; toolCommit = $tool.commit; startedUtc = $Run.StartedUtc.ToString('o'); endedUtc = [DateTime]::UtcNow.ToString('o')
            verdict = $verdict.Status; exitCode = $verdict.ExitCode; line = $verdict.Line; endedEarly = $Why
            config = [ordered]@{ name = $Run.ConfigName; sha256 = $Run.Config.FileSha256 }
            source = [ordered]@{ generated = -not $source.File; seconds = $source.Seconds; sha256 = $source.Sha256 }
            lunaTools = [ordered]@{ version = $Run.Program.Lock.Version; commit = $Run.Program.Lock.Commit }; luna = $Run.Luna; allowSound = $Run.AllowSound; rows = $Run.Rows
        }
        $table = foreach ($row in $Run.Rows) { "| $($row.id) | $($row.kind) | $($row.status) | $($row.detail.Replace('|', '&#124;').Replace('<', '&lt;')) |" }
        $summary = @("# $($verdict.Line)", '', 'This is a preview. It is no part of any REAPER verdict; docs/LUNA.md says what a row means and what it cannot tell.', '') + ($table ? @('| For | Row | Status | Detail |', '|---|---|---|---|') + $table : @())
        # result.json is the last one: where it is, the run ended with what it says
        Write-LunaText (Join-Path $Run.Dir 'summary.md') (($summary -join "`n") + "`n")
        Write-LunaText (Join-Path $Run.Dir 'result.json') ((ConvertTo-HarnessJsonText -Value $document -Indent 2) + "`n")
        Write-Host "  result: luna-preview/$(Split-Path -Leaf $Run.Dir)/summary.md in the directory given as -ResultDir"
    } catch {
        Write-Host "  the result could not be written: $(Format-LunaError $_)"
        foreach ($Name in 'summary.md', 'summary.md.tmp', 'result.json.tmp') { try { [IO.File]::Delete((Join-Path $Run.Dir $Name)) } catch { $null = $_ } } # it may say PASS
        $verdict = [pscustomobject]@{ Status = 'INCOMPLETE'; ExitCode = 2; Line = 'LUNA PREVIEW: INCOMPLETE (the result could not be written)' }
    }
    Write-Host $verdict.Line
    $verdict.ExitCode
}

function Invoke-HarnessLunaSuite {
    param([string]$Config = '', [string]$LunaTools = '', [string]$LunaSdk = '', [string]$ResultDir = '', [string]$PluginDir = '', [string]$Node = '', [switch]$AllowSound, [string[]]$SkipMarker = @(), [string[]]$ExtraGuiLock = @(), [Collections.IDictionary]$Ended = @{})
    if (-not (Test-HarnessWindows)) { throw [System.InvalidOperationException]::new('REFUSED: the LUNA preview runs on Windows only') }
    foreach ($need in @('-Config', $Config), @('-LunaTools', $LunaTools), @('-LunaSdk', $LunaSdk), @('-ResultDir', $ResultDir)) { if (-not $need[1]) { Stop-Usage "$($need[0]) is required" } }
    $wanted = Read-HarnessLunaConfig $Config
    if (-not (Test-Path -LiteralPath $LunaSdk -PathType Container)) { Stop-Usage '-LunaSdk is not a directory' }
    foreach ($p in $wanted.Plugins.get_Values()) { if ($PluginDir -and -not (Test-Path -LiteralPath (Join-Path $PluginDir $p.Bundle))) { Stop-Usage "-PluginDir holds no $($p.Bundle)" } }
    # Compared with itself the installed bundle would always be the build
    if ($PluginDir -and (Test-LunaInVst3 $PluginDir)) { Stop-Usage '-PluginDir is the folder the plugins are installed in, or below it, or cannot be told from it; name the directory of your build' }
    Assert-HarnessResultDir $ResultDir
    if (Test-Path -LiteralPath $ResultDir -PathType Leaf) { Stop-Usage '-ResultDir is a file' }
    $names = Get-HarnessGuiLockSet -Extra $ExtraGuiLock
    $dir = New-LunaRunPath $ResultDir
    Assert-LunaRunPath $ResultDir $dir
    $program = Get-LunaProgram -LunaTools $LunaTools -Node $Node

    $Run = [pscustomobject]@{
        Config = $wanted; ConfigName = Split-Path -Leaf $Config; PluginDir = $PluginDir; AllowSound = [bool]$AllowSound; SkipMarker = $SkipMarker; Program = $program; StartedUtc = [DateTime]::UtcNow
        Tool = New-HarnessLunaTool -Node $program.Node -Directory $program.Directory -Lock $program.Lock -SdkDirectory $LunaSdk -ScratchDir (New-HarnessLunaScratch) -AllowSound:$AllowSound
        ResultDir = $ResultDir; Dir = $dir; Exports = Join-Path $dir 'exports'; Source = ''; Rows = @(New-LunaRowSet $wanted $AllowSound); Luna = $null; Installed = [ordered]@{}; Blocked = @{}; Offline = @{}; Renders = 0
    }
    $held = $null; $refused = $false; $Skipped = $false; $Looked = $false; $Look = ''
    $Why = $script:Stopped # unless something below says otherwise: Ctrl+C runs no catch
    $Ended['Begun'] = $true
    try {
        try {
            $busy = Get-LunaBusyReason $SkipMarker
            if ($busy) { Stop-LunaSkip $busy }
            $held = Enter-HarnessLocks -Names $names
            if (-not $held) { Stop-LunaRun 'a GUI lock was not to be had in time: another test is running' }
            $busy = Get-LunaBusyReason $SkipMarker # that can have been half an hour
            if ($busy) { Stop-LunaSkip $busy }
            Invoke-LunaSteps $Run
            $Why = ''
        } catch {
            $said = $_.Exception.Message
            if ($said -clike 'REFUSED: *') { $refused = $true; throw }
            $Skipped = $said -clike 'SKIP: *'
            $Why = ($Skipped -or $said -clike 'STOP: *') ? $said.Substring(6) : (Format-LunaError $_)
        }
        if ($Run.Renders -and -not $Skipped) {
            $Look = try { Invoke-LunaLastLook $Run } catch { Format-LunaError $_ }
            $Looked = $true
        }
    } finally {
        try {
            $end = {
                if (-not (Remove-HarnessLunaScratch $Run.Tool.ScratchDir)) { $Run.Tool.LeftBehind = $true }
                if ($Run.Renders -and -not $Skipped) { Update-LunaInstalled $Run }
                $code = $refused ? 64 : (Close-LunaRun $Run $Why $Skipped $Looked $Look)
                $Ended['Code'] = $code
            }
            # As in Invoke-HarnessLunaTool: Ctrl+C while this runs would cut it off, and then all of it is done again
            $whole = $false
            try { . $end; $whole = $true } finally { if (-not $whole) { . $end } }
        } finally { Exit-HarnessLocks $held }
    }
    $code
}

Export-ModuleMember -Function Invoke-HarnessLunaSuite
