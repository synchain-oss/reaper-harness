# SPDX-License-Identifier: MIT
#
# Running scenarios: make the signal, write the project, start REAPER to render or to run a Lua driver step, judge.
# Every scenario returns @{ Status; Detail [; Facts] }: PASS / FAIL / INCOMPLETE. INCOMPLETE means no conclusion
# could be reached (timeout, killed, stuck dialog, no output file, lock not available, skip marker appeared) and is
# never treated as PASS. FAIL is only for a criterion that was checked and not met.
# Built-in kinds (handlers in $script:Handlers):
#   render      render a layout (and the stems asked for) and compare with the same layout without FX (dry), the
#               same render again (repeat) or another variant (layout / block / mode / bypass), or judge it on its
#               own (none); the residual may be reported instead of judged (maxDiffDb "report"), and every render of
#               it may run past the end of its sources (tailSeconds)
#   device      device block size, sample rate and anticipative FX setting read back; every FX reports the
#               configured latency; FX with a named state are saved back unchanged
#   savereopen  FX state survives save and reopen (cycles times); the reopened project renders bit-identical to the
#               original
#   instances   add and remove instances many times; handle and memory growth stay below the limits
#   transport   a sequence of transport, arm and monitoring states of one track: whether its FX chain is run in each,
#               and what it gets (Transport.psm1)
#   hang        a driver step that never finishes (only for the built-in watchdog negative cases)
# Extension kinds are registered through Extensions.psm1 and receive the same context and the API in Ctx.Api.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Guard.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Host.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Locks.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'MacFiles.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Rpp.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Wav.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Config.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Probe.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Capture.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Plugins.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Transport.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Report.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Sources.psm1') -ErrorAction Stop

function New-HarnessOutcome([string]$Status, [string]$Detail = '', $Facts = $null) {
    $o = [ordered]@{ Status = $Status; Detail = $Detail }
    if ($null -ne $Facts) { $o.Facts = $Facts }
    [pscustomobject]$o
}

# Paths in any text that leaves the machine (result json, console) are masked. Where one starts is in one place, for a
# Windows and for a POSIX path: Get-HarnessPathPattern (Guard.psm1). A path can hold spaces, apostrophes, semicolons and
# commas (a user name, for one), so none of those ends it; what does is a character no Windows file name can have (a double
# quote, < > | ? *, a colon that is not followed by a slash) or the end of the line. A POSIX name can have all of those: only
# a colon or a double quote ends such a path, and only where a message can go on after it (see that function). So whatever
# follows an unquoted path on its line goes with it: a sentence cut short is the price, a user name in a result file is not.
# A path in single quotes, the way .NET and PowerShell write them, ends at the last single quote of that stretch that a
# blank, a punctuation mark or the end of the text follows, and the sentence around it stays, unless a \ or / still comes
# after it on that line: then that quote was an apostrophe followed by a blank inside a name ('D:\Jane O' Neil\x.wav' goes
# on past it), and the whole stretch is masked like an unquoted path, the rest of the line with it. Any other single quote
# is an apostrophe in a name: with no closing quote the path is masked like an unquoted one. What cannot be told apart: an
# apostrophe followed by a blank in the last part of a path, with no separator after it on the line
# ('D:\a\Jane O' Neil.wav'), reads as the closing quote, and the end of that file name stays in the text. So does the end of
# a last part of an unquoted POSIX path with a colon or a double quote before a blank or a digit (/tmp/take 10:30.wav); in
# quotes it does not, the closing quote tells where the name ends.
$script:AnyPath = Get-HarnessPathPattern -WindowsBody '[^"<>|?*:\r\n]|:[\\/]' -PosixEnds '":'
$script:QuoteEnd = '(?=[\s.,;:)\]]|$)(?![^\\/\r\n]*[\\/])'
function Hide-HarnessPaths([AllowNull()][string]$Text) {
    if (-not $Text) { return '' }
    $Text -replace "'$($script:AnyPath)'$($script:QuoteEnd)", "'<path>'" -replace $script:AnyPath, '<path>'
}

# The same for the facts of an outcome, which an extension fills with whatever it likes: every string at any depth, keys
# too. Numbers, booleans, characters, dates and enums stay as they are; any other value type (a pair of strings, for one)
# can hold a path in its text, so it is masked as text. Anything nested deeper than any real result is cut off, not
# written out.
function Hide-HarnessFacts([AllowNull()]$Value, [int]$Depth = 0) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return Hide-HarnessPaths $Value }
    if ($Value -is [bool] -or $Value -is [decimal] -or $Value -is [DateTime] -or $Value -is [DateTimeOffset] -or $Value -is [Enum] -or ($Value -is [ValueType] -and $Value.GetType().IsPrimitive)) { return $Value }
    if ($Value -is [ValueType]) { return Hide-HarnessPaths ([string]$Value) }
    if ($Depth -ge 32) { return '<too deep>' }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $props = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $props[$p.Name] = $p.Value }
        return Hide-HarnessFacts $props $Depth
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $masked = [ordered]@{}
        foreach ($k in @($Value.get_Keys())) { $masked[(Hide-HarnessPaths ([string]$k))] = Hide-HarnessFacts $Value[$k] ($Depth + 1) }
        return $masked
    }
    if ($Value -is [System.Collections.IEnumerable]) { return , @(foreach ($item in $Value) { , (Hide-HarnessFacts $item ($Depth + 1)) }) }
    Hide-HarnessPaths ([string]$Value)
}

# The context of one round. Installed: rows from Install-HarnessPlugins. Locks: full mutex names (fixed order).
function New-HarnessContext {
    param(
        [Parameter(Mandatory)][string]$ReaperExe, [Parameter(Mandatory)][string]$WorkDir, [Parameter(Mandatory)][string]$Driver,
        [Parameter(Mandatory)]$Config, [object[]]$Installed = @(), [object[]]$Jsfx = @(), $States = $null, [Parameter(Mandatory)][string[]]$Locks, [string[]]$SkipMarkers = @(),
        [string[]]$LuaExtensions = @(), [hashtable]$Kinds = @{}, [hashtable]$ToolJsfx = @{}
    )
    $byId = @{}
    foreach ($row in $Installed) { $byId[$row.Id] = $row }
    $jsById = @{}
    foreach ($row in $Jsfx) { $jsById[$row.Id] = $row }
    @{
        Exe = $ReaperExe; Work = $WorkDir; Driver = $Driver; Config = $Config; Limits = $Config.Limits; Signal = $Config.Signal
        Locks = $Locks; LockWaitSec = [double]$Config.Limits.lockWaitSec; SkipMarkers = $SkipMarkers; LuaExtensions = $LuaExtensions; Kinds = $Kinds
        Installed = $byId; Jsfx = $jsById; States = ($States ?? [ordered]@{}); Blocks = @{}; Names = @{}; AddNames = @{}; Launches = 0; LaunchLog = [Collections.Generic.List[object]]::new()
        Signals = @{}; Refs = @{}; Files = [Collections.Generic.List[string]]::new(); ToolJsfx = $ToolJsfx
        SourceCopies = @{} # file key -> the checked copy of this round (Copy-HarnessSourceFiles)
        LearnReads = @{} # variant key -> what the learn launch read back (Invoke-HarnessLearn)
        Listing = @{} # variant key -> what a parameter listing read of it (Invoke-HarnessLearn -WithListing)
        LearnBatchOf = @{}; LearnBatchCount = 0 # variant key -> the learn batch planned to learn it, and how many there are
        Retries = [Collections.Generic.List[object]]::new() # launches started once more (see Invoke-HarnessLaunch)
        Started = [Collections.Generic.List[object]]::new() # every process started: Pid, StartUtc
        PluginEnvNames = @(Get-HarnessPluginEnvNames $Config) # removed from what every launch inherits, unless it sets them
        ReportEnvNames = @(Get-HarnessPluginEnvNames $Config -OnlyReports) # held to the released deny list at launch
        ProbeFiles = @{} # probe file key -> the file checked before the start (Read-HarnessProbeFiles)
        ProbeRuns = @{} # scenario id -> @{ From }: its probe run was made, after From processes had been started
        Dirs = [Collections.Generic.List[string]]::new() # probe and shot directories made in the work directory
        CaptureLeft = [Collections.Generic.List[string]]::new() # shot directories whose capture service did not stop in time, or whose host threw
        StillRunning = $null # set when the watchdog could not end a process: Pid, Label, Lock
        Scenario = '' # the id of the scenario that is running, for the names of its launches in the module check
        Launcher = $null; ModuleSampler = $null; Stopper = $null # self-test only
        Api = $null # filled in below
    }
}

# REAPER keeps "anticipative FX processing" in bit 0 of [REAPER] workrender; without the key it uses 17 (bit 0 set).
# Both measured on REAPER 7.82 (see docs/CONFIG.md). Pure function: the value to write, other bits kept.
$script:WorkrenderDefault = 17
function Get-HarnessWorkrender([AllowNull()][AllowEmptyString()][string]$Current, [bool]$AnticipativeFx) {
    $v = 0
    if (-not [int]::TryParse($Current, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { $v = $script:WorkrenderDefault }
    $AnticipativeFx ? ($v -bor 1) : ($v -band -bnot 1)
}

# "Run FX when stopped" is bit 0 of [REAPER] runallonstop; without the key REAPER uses 1. Measured on REAPER 7.82 (see
# docs/CONFIG.md). Pure function: the value to write, other bits kept.
function Get-HarnessRunAllOnStop([AllowNull()][AllowEmptyString()][string]$Current, [bool]$RunFxWhenStopped) {
    $v = 0
    if (-not [int]::TryParse($Current, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { $v = 1 }
    $RunFxWhenStopped ? ($v -bor 1) : ($v -band -bnot 1)
}

# "Inform plug-ins of offline rendering state" is bit 8 of [REAPER] vstfullstate; without the key REAPER reads 49989,
# which has it on. Measured on REAPER 7.82 (see docs/CONFIG.md). Pure function: the value to write, other bits kept.
$script:VstFullStateDefault = 49989
function Get-HarnessVstFullState([AllowNull()][AllowEmptyString()][string]$Current, [bool]$InformOfflineState) {
    $v = 0
    if (-not [int]::TryParse($Current, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { $v = $script:VstFullStateDefault }
    $InformOfflineState ? ($v -bor 256) : ($v -band -bnot 256)
}

# Private ini: the sound device (Get-HarnessAudioValues; on Windows with this sample rate and block size); no save prompt after recording;
# anticipative FX processing on or off; "Run FX when stopped" and "Inform plug-ins of offline rendering state" on or off
# (written every time, so they are never left over from an earlier scenario).
function Set-HarnessAudioConfig([int]$Sr, [int]$Block, [bool]$AnticipativeFx = $true, [bool]$RunFxWhenStopped = $true, [bool]$InformOfflineState = $true) {
    $sound = Get-HarnessAudioValues $Sr $Block
    foreach ($named in $sound.Named.get_Keys()) { $null = Set-HarnessIniValue -Section $sound.Section -Key $named -Value $sound.Named[$named] }
    $null = Set-HarnessIniValue -Section REAPER -Key promptendrec -Value 0
    $null = Set-HarnessIniValue -Section REAPER -Key workrender -Value (Get-HarnessWorkrender (Get-HarnessIniValue -Section REAPER -Key workrender) $AnticipativeFx)
    $null = Set-HarnessIniValue -Section REAPER -Key runallonstop -Value (Get-HarnessRunAllOnStop (Get-HarnessIniValue -Section REAPER -Key runallonstop) $RunFxWhenStopped)
    $null = Set-HarnessIniValue -Section REAPER -Key vstfullstate -Value (Get-HarnessVstFullState (Get-HarnessIniValue -Section REAPER -Key vstfullstate) $InformOfflineState)
}

function Get-HarnessSkipMarkerHit([string[]]$Markers) { @($Markers | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) | Select-Object -First 1 }

# The locks of a launch whose process could not be ended stay held until this process exits, when the kernel takes them
# back. Referenced from here so that no garbage collection closes them earlier, which would end them just the same.
$script:KeptLocks = [Collections.Generic.List[object]]::new()

# Starts REAPER while holding every lock of the set. Lock not available -> Status LockBusy; a skip marker that
# appeared since the preflight -> Status SkipMarker; an earlier process of this context that could not be ended ->
# Status Blocked. In all three REAPER is not started (the caller records INCOMPLETE; the harness never runs REAPER
# without its locks, nor next to a REAPER it could not end). The launch that reports StillRunning keeps its locks: its
# window may still be on the desktop, and the next start of any harness has to wait for it.
# REAPER's evaluation licence reminder comes up now and then at the start of a launch and ends it (stuck dialog): it is
# never clicked away, the launch is ended by its PID as always, and then the whole launch is done once more, through
# every guard again (skip marker, locks, the configuration directory), after deleting Outputs (the files the launch
# is to write, so that nothing the first attempt left counts for the second). Only once, never after StillRunning; a
# second reminder ends the launch like any stuck dialog. Each retry is listed in Ctx.Retries (the result has them).
# A directory among Outputs (a probe directory) stays and must be empty. A launch that is not started again because of
# what the first one left says why in NotRetried, which the reason of its row repeats (Get-HarnessHostFailure).
# Plugins: the ids of the plugins this launch is given to load (none: @()), for the module check; $null, or an id that is
# no plugin of the round: not known.
function Invoke-HarnessLaunch {
    param([Parameter(Mandatory)]$Ctx, [Parameter(Mandatory)][hashtable]$HostArgs, [string]$Label = '', [string[]]$Outputs = @(), [AllowNull()][string[]]$Plugins = $null)
    $Run = Invoke-HarnessLaunchOnce -Ctx $Ctx -HostArgs $HostArgs -Label $Label -Plugins $Plugins
    if ($Run.Status -ceq 'Modal' -and $Run.Modal -ceq 'license-nag' -and -not $Run.StillRunning) {
        # What the first launch left behind must not be read as the second one's: when it cannot be removed, no retry
        # An output that is a directory (a probe directory) stays, and must be empty: the plugin is told its path again
        $skip = { param([string]$Because) $Run | Add-Member -NotePropertyName NotRetried -NotePropertyValue $Because -Force -PassThru }
        foreach ($f in $Outputs) {
            $leaf = Split-Path -Leaf $f
            if (Test-Path -LiteralPath $f -PathType Container) { if (@(Get-ChildItem -LiteralPath $f -Force).Count) { return & $skip "the first launch wrote into $leaf" }; continue }
            if (Test-Path -LiteralPath $f) { try { Remove-Item -LiteralPath $f -Force } catch { return & $skip "$leaf of the first launch could not be deleted" } }
        }
        # The label goes into the result and onto the console, and an extension names its launches as it likes
        $shownLabel = Hide-HarnessPaths $Label
        $Ctx.Retries.Add([pscustomobject]@{ Label = $shownLabel; Reason = 'license-nag' })
        Write-Host "  [retry] $shownLabel`: the evaluation licence reminder ended the launch; starting it once more"
        $Run = Invoke-HarnessLaunchOnce -Ctx $Ctx -HostArgs $HostArgs -Label $Label -Plugins $Plugins
    }
    $Run
}

# Every value a launch sets in the environment of REAPER must be a full path strictly inside the work directory, under a
# name that passes the deny list (the job variable aside), whoever asks for it (an extension too). A declared report name
# (ReportNames, exact) is held to the list of a report, every other name to the strict one (Test-HarnessReportEnvName
# -Strict). The first problem, or $null. Pure.
function Test-HarnessLaunchEnvironment([hashtable]$LaunchEnv, [string]$Work, [string[]]$ReportNames = @()) {
    if ($null -eq $LaunchEnv) { return $null }
    $root = Remove-HarnessEndSeparator ([IO.Path]::GetFullPath($Work))
    foreach ($k in $LaunchEnv.get_Keys()) {
        $varName = [string]$k
        if ($varName -cne 'REAPER_HARNESS_JOB') { $why = Test-HarnessReportEnvName $varName -What 'the harness' -Strict:($varName -cnotin $ReportNames); if ($why) { return $why } }
        $where = Get-HarnessWorkPathProblem ([string]$LaunchEnv[$k]) $root
        if ($where) { return "the value of $varName is $where" }
    }
    $null
}

# What keeps a value from being a full path strictly inside the work directory (Inside: its full path, no separator at
# the end), or ''. Pure. The values of the environment and the shot files of a launch are held to it.
function Get-HarnessWorkPathProblem([string]$Value, [string]$Inside) {
    if (-not [IO.Path]::IsPathFullyQualified($Value)) { return 'not a full path' }
    $full = Remove-HarnessEndSeparator ([IO.Path]::GetFullPath($Value))
    if (-not (Test-HarnessUnder $full $Inside -Required) -or $full -ieq $Inside) { return 'not a path inside the work directory' }
    ''
}

# The shot files of a launch (Captures: entries of a capture plan, Capture.psm1), whoever asks (an extension too):
# every entry has Req, Png, Done and Err, each a full path strictly inside the work directory, no two the same, all in
# one directory. The first problem, or $null. Pure.
function Test-HarnessLaunchCaptures([object[]]$Captures, [string]$Work) {
    $root = Remove-HarnessEndSeparator ([IO.Path]::GetFullPath($Work))
    $named = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $parents = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($c in $Captures) {
        foreach ($part in 'Req', 'Png', 'Done', 'Err') {
            $given = ($c -and $c.PSObject.Properties[$part]) ? [string]$c.$part : ''
            if (-not $given) { return 'a shot lacks one of its files' }
            if (Get-HarnessWorkPathProblem $given $root) { return 'a shot file is not a path inside the work directory' }
            $given = [IO.Path]::GetFullPath($given)
            if (-not $named.Add($given)) { return 'two shot files have the same path' }
            $null = $parents.Add([IO.Path]::GetDirectoryName($given))
        }
    }
    if ($parents.Count -gt 1) { return 'the shot files are not all in one directory' }
    $null
}

function Invoke-HarnessLaunchOnce {
    param([Parameter(Mandatory)]$Ctx, [Parameter(Mandatory)][hashtable]$HostArgs, [string]$Label = '', [AllowNull()][string[]]$Plugins = $null)
    # Before anything is taken, so nothing has to be released; the scenario is INCOMPLETE through its caller's catch
    $why = Test-HarnessLaunchEnvironment ($HostArgs['Environment'] ?? @{}) $Ctx.Work @($Ctx['ReportEnvNames'] | Where-Object { $_ })
    if ($why) { throw "REAPER was not started: $why" }
    # The shot files likewise; the capture service is built here too, so a failure leaves nothing to release
    $shotFiles = @($HostArgs['Captures'] | Where-Object { $_ })
    $why = Test-HarnessLaunchCaptures $shotFiles $Ctx.Work
    if ($why) { throw "REAPER was not started: $why" }
    if ($shotFiles.Count) { Initialize-HarnessCapture }
    # All the launch's shot files are in one directory (Test-HarnessLaunchCaptures sees to that)
    $shotDir = $shotFiles.Count ? [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath([string]$shotFiles[0].Png)) : $null
    $none = { param($s) [pscustomobject]@{ Status = $s; ExitCode = $null; Seconds = 0; Pid = 0; Modal = $null; Dismissed = @(); Windows = @(); Marks = @{}; SampleLost = @(); Modules = @{}; ModuleScans = 0; PluginModules = @(); StillRunning = $false } }
    if ($Ctx.StillRunning) { return & $none 'Blocked' }
    if (Get-HarnessSkipMarkerHit $Ctx.SkipMarkers) { return & $none 'SkipMarker' }
    $lock = Enter-HarnessLocks -Names $Ctx.Locks -TimeoutSeconds $Ctx.LockWaitSec
    if (-not $lock) { return & $none 'LockBusy' }
    $keepLock = $false
    try {
        # The marker is checked again while holding the locks: someone may have started a manual test meanwhile
        if (Get-HarnessSkipMarkerHit $Ctx.SkipMarkers) { return & $none 'SkipMarker' }
        $Ctx.Launches++
        # REAPER looks for a new version about once a day and, when there is one, shows a notification that ends the launch
        # as stuck (INCOMPLETE). [REAPER] verchk=0 turns that check off; written on every launch, so that a directory
        # initialised without it is covered too. Measured on REAPER 7.82: with the key a week-old [verchk] lastt stays as it
        # was and no notification comes; without it the notification shows within about 2 s.
        $null = Set-HarnessIniValue -Section REAPER -Key verchk -Value 0
        $Watch = @($Ctx.Installed.get_Values() | ForEach-Object { $_.BinaryLeaf })
        # The plugin variables of the configuration reach no launch from the environment this process inherited
        $extra = @{ WatchModules = $Watch; StartedList = $Ctx.Started; Unset = @($Ctx['PluginEnvNames'] | Where-Object { $_ }) }
        if ($Ctx.Launcher) { $extra.Launcher = $Ctx.Launcher }
        if ($Ctx.ModuleSampler) { $extra.ModuleSampler = $Ctx.ModuleSampler }
        if ($Ctx.Stopper) { $extra.Stopper = $Ctx.Stopper }
        # A capture service that did not stop may still write: collection reads nothing from its directory. A host that
        # threw counts as one: whether its service stopped is not known
        try { $Run = Invoke-HarnessHost -ReaperExe $Ctx.Exe -WorkDir $Ctx.Work -Lock $lock @HostArgs @extra }
        catch { if ($shotDir -and $null -ne $Ctx['CaptureLeft']) { $Ctx.CaptureLeft.Add($shotDir) }; throw }
        $Ctx.LaunchLog.Add([pscustomobject]@{ Label = $Label; Scenario = [string]$Ctx['Scenario']; Status = $Run.Status; Plugins = $Plugins; ModuleScans = $Run.ModuleScans; Modules = $Run.Modules; PluginModules = @($Run.PluginModules) })
        if ($shotDir -and $null -ne $Ctx['CaptureLeft'] -and $Run.PSObject.Properties['CaptureStopped'] -and $false -eq $Run.CaptureStopped) { $Ctx.CaptureLeft.Add($shotDir) }
        if ($Run.StillRunning) {
            $keepLock = $true
            $script:KeptLocks.Add($lock)
            $Ctx.StillRunning = [pscustomobject]@{ Pid = $Run.Pid; Label = $Label; Lock = $lock }
        }
        $Run
    } finally { if (-not $keepLock) { Exit-HarnessLocks $lock } }
}

# Did this launch end normally; if not, how it ended (the start of these texts is what the negative cases match, so a
# process that is still there has a text of its own: the watchdog did not do its job).
function Get-HarnessHostFailure($Run) {
    if ($Run.PSObject.Properties['StillRunning'] -and $Run.StillRunning -and -not $Run.Pid) { return "which process REAPER is could not be told ($($Run.Error)): the GUI locks stay held and REAPER is not started again" }
    if ($Run.PSObject.Properties['StillRunning'] -and $Run.StillRunning -and $Run.Status -ceq 'Exited') { return 'REAPER ended by itself, but a process it had started may still be running: the GUI locks stay held and REAPER is not started again' }
    if ($Run.PSObject.Properties['StillRunning'] -and $Run.StillRunning) { return "the watchdog could not end process $($Run.Pid) ($($Run.Status) after $($Run.Seconds) s): the GUI locks stay held and REAPER is not started again" }
    switch ($Run.Status) {
        'Blocked' { return 'an earlier REAPER of this round could not be ended; REAPER was not started' }
        'LockBusy' { return 'the GUI locks were not available in time; REAPER was not started' }
        'SkipMarker' { return 'a skip marker appeared; REAPER was not started' }
        'Timeout' {
            $untold = $Run.PSObject.Properties['Windows'] -and 'dialog-without-title' -cin @($Run.Windows)
            return "timed out after $($Run.Seconds) s and was ended" + ($untold ? '; it had a dialog or a window that shows progress open, and macOS tells which only to a terminal that may record the screen' : '')
        }
        'Killed' { return "killed at the deadline ($($Run.Seconds) s)" }
        'Modal' { return "stuck on dialog $($Run.Modal) (seen: $($Run.Windows -join ', ')), ended" + ($Run.PSObject.Properties['NotRetried'] ? "; not retried: $($Run.NotRetried)" : '') }
        'Error' { return "watching the process failed and it was ended: $($Run.Error)" }
    }
    if ($null -eq $Run.ExitCode) { # macOS: what the launch should have left is looked at by the caller all the same
        $crashed = $Run.PSObject.Properties['CrashReport'] ? $Run.CrashReport : $null
        if ($null -eq $crashed) { return 'no exit code: whether it ended well cannot be told' }
        return $crashed ? 'macOS wrote a crash report about REAPER, for this launch or one before it' : $null
    }
    if ($Run.ExitCode -ne 0) { return "exit code $($Run.ExitCode)" }
    $null
}

# The signal file for a rate and channel count. Spec: a track's own signal (seed, noise, sine; Config.psm1), or none
# for the top-level one. The same settings always give the same file, whichever track or layout asks.
function Get-HarnessSignal {
    param([Parameter(Mandatory)]$Ctx, [int]$Sr, [int]$Channels, [int]$OffsetSamples = 0, $Spec = $null)
    $key = "$Sr-$Channels-$OffsetSamples"
    $s = $Ctx.Signal
    if ($null -ne $Spec) {
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $specText = '{0}|{1}|{2}|{3}' -f $Spec.Seed, $Spec.NoiseDb.ToString('R', $inv), $Spec.SineHz.ToString('R', $inv), $Spec.SineDb.ToString('R', $inv)
        $key += '-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($specText))).Substring(0, 8).ToLowerInvariant()
        $s = [pscustomobject]@{ Seconds = $Ctx.Signal.Seconds; Seed = $Spec.Seed; NoiseDb = $Spec.NoiseDb; SineHz = $Spec.SineHz; SineDb = $Spec.SineDb }
    }
    if (-not $Ctx.Signals.ContainsKey($key)) {
        $path = Join-Path $Ctx.Work "_signal-$key.wav"
        New-HarnessSignalFile -Path $path -Rate $Sr -Channels $Channels -Seconds $s.Seconds -Seed $s.Seed -NoiseDb $s.NoiseDb -SineHz $s.SineHz -SineDb $s.SineDb -OffsetSamples $OffsetSamples
        $Ctx.Files.Add($path)
        $Ctx.Signals[$key] = $path
    }
    $Ctx.Signals[$key]
}

function Get-HarnessLayout($Ctx, [string]$Id) { ($Id -ceq '@dry') ? (Get-HarnessDryLayout) : $Ctx.Config.Layouts[$Id] }

# The layout a scenario renders: the one of its variant (its layout with the variant on top) when it has one, else its
# layout as Get-HarnessLayout gives it; $null without a layout
function Get-HarnessScenarioLayout([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Scenario) {
    $p = $Scenario.PSObject.Properties
    if ($p['variantLayout'] -and $Scenario.variantLayout) { return $Scenario.variantLayout }
    if (-not ($p['layout'] -and $Scenario.layout -is [string])) { return $null }
    ($Scenario.layout -ceq '@dry') ? (Get-HarnessDryLayout) : $Config.Layouts[$Scenario.layout]
}

# The files of one render in the work directory (pure): Project, Wav (the master) and Stems (track name -> file).
# With stems REAPER writes <Name>-stem-<track>.wav per stem and <Name>-stem-Master.wav for the master (the render
# pattern of New-HarnessProjectText), so a stem never takes the name of another render of the scenario
# (<id>-first, <id>-variant). The files the scenarios of a round share (the signals, the dry references) start with
# '_', which no scenario id does, so no scenario renders into them either.
function Get-HarnessRunFiles([string]$Work, [string]$Name, [string[]]$Stems = @()) {
    $stemFiles = [ordered]@{}
    foreach ($st in $Stems) { $stemFiles[$st] = Join-Path $Work "$Name-stem-$st.wav" }
    [pscustomobject]@{ Project = (Join-Path $Work "$Name.rpp"); Wav = (Join-Path $Work ($Stems.Count ? "$Name-stem-Master.wav" : "$Name.wav")); Stems = $stemFiles }
}

# Writes the project and sets the audio configuration; returns the project path, the path of its (master) render and
# Stems (track name -> path of its stem), named as Get-HarnessRunFiles says. A track with a file plays the round's
# checked copy; a file at another rate than -Sr, or with more channels than -Channels, throws before the project is written.
# TailFrames: every item is that many frames longer than its source and plays it once (LOOP 0); Frames is then the
# length the render must have (the longest source and the tail), 0 without a tail or without items.
function New-HarnessRun {
    param([Parameter(Mandatory)]$Ctx, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Layout, [int]$Sr = 48000, [int]$Block = 512,
          [string]$Mode = 'offline', [int]$Channels = 2, [string[]]$Bypass = @(), [double]$VolumeScale = 1.0, [int]$OffsetSamples = 0, [switch]$NoFx,
          [hashtable]$Blocks = $null, [string[]]$Stems = @(), [bool]$AnticipativeFx = $true, [bool]$RunFxWhenStopped = $true, [bool]$InformOfflineState = $true, [switch]$NoItems,
          [long]$TailFrames = 0)
    $files = Get-HarnessRunFiles $Ctx.Work $Name $Stems
    $Project = $files.Project
    $Wav = $files.Wav
    $stemFiles = $files.Stems
    foreach ($f in @($Wav) + @($stemFiles.get_Values())) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f } }
    $sources = @{}
    $lengths = @{}
    $tailed = $TailFrames -gt 0 -and -not $NoItems
    # The frames of the test signal as its writer counts them (round half to even); an offset does not change them
    $sigFrames = [long][Math]::Round([double]$Ctx.Signal.Seconds * $Sr)
    $longest = [long]0
    foreach ($t in $Layout.Tracks) {
        $file = Get-HarnessTrackFile $t
        # A file plays as it is, in place of the test signal: never shifted (OffsetSamples), checked copy only, and for
        # every caller (kinds of extensions too) never resampled or mixed down
        if ($t.Source -and $file -and -not $NoItems) {
            $copy = Get-HarnessSourceCopy -Ctx $Ctx -File $file
            if ($copy.File.Rate -ne $Sr) { throw "source $($copy.File.Rel) is at $($copy.File.Rate) Hz and the render runs at $Sr Hz: nothing is resampled" }
            if ($copy.File.Channels -gt $Channels) { throw "source $($copy.File.Rel) has $($copy.File.Channels) channels and the render $($Channels): nothing is mixed down" }
            $sources[$t.Name] = $copy.Path; $lengths[$t.Name] = $copy.Length
            if ($tailed) { $lengths[$t.Name] = Get-HarnessItemLength ($copy.File.Frames + $TailFrames) $Sr; $longest = [Math]::Max($longest, $copy.File.Frames + $TailFrames) }
        }
        elseif ($t.Source -and $null -ne $t.Signal) { $sources[$t.Name] = Get-HarnessSignal $Ctx $Sr $Channels $OffsetSamples -Spec $t.Signal }
        if ($tailed -and $t.Source -and -not $file) { $lengths[$t.Name] = Get-HarnessItemLength ($sigFrames + $TailFrames) $Sr; $longest = [Math]::Max($longest, $sigFrames + $TailFrames) }
    }
    $Text = New-HarnessProjectText -Layout $Layout -Blocks ($Blocks ?? $Ctx.Blocks) -SourceWav (Get-HarnessSignal $Ctx $Sr $Channels $OffsetSamples) -Sources $sources -Lengths $lengths -RenderDir $Ctx.Work -RenderName $Name `
        -SampleRate $Sr -Channels $Channels -Mode $Mode -Bypass $Bypass -Seconds $Ctx.Signal.Seconds -VolumeScale $VolumeScale -Stems $Stems -NoFx:$NoFx -NoItems:$NoItems -NoLoop:$tailed
    Write-HarnessText -Path $Project -Text $Text
    Set-HarnessAudioConfig -Sr $Sr -Block $Block -AnticipativeFx $AnticipativeFx -RunFxWhenStopped $RunFxWhenStopped -InformOfflineState $InformOfflineState
    $Ctx.Files.Add($Project); $Ctx.Files.Add($Wav); foreach ($f in $stemFiles.get_Values()) { $Ctx.Files.Add($f) }
    [pscustomobject]@{ Project = $Project; Wav = $Wav; Stems = $stemFiles; Frames = ($tailed ? $longest : [long]0) }
}

# What a render left undone: its file or a further file (a stem) is not there, or (Frames above 0: a render with a
# tail) one of them has not exactly Frames frames, or (Whole: no exit code said that REAPER got to the end) one of them is
# not finished. $null when nothing is missing. Files are named by their leaf.
function Get-HarnessRenderGap([string]$Wav, [string[]]$Also = @(), [long]$Frames = 0, [switch]$Whole) {
    if (-not (Test-Path -LiteralPath $Wav)) { return 'the render produced no file' }
    $missing = @($Also | Where-Object { -not (Test-Path -LiteralPath $_) } | ForEach-Object { Split-Path -Leaf $_ })
    if ($missing.Count) { return "the render produced no stem file $($missing -join ', ')" }
    if ($Frames -gt 0 -or $Whole) {
        foreach ($out in @($Wav) + $Also) {
            $leaf = Split-Path -Leaf $out
            try { $n = (Read-HarnessWavHeader $out).Frames } catch { return "the render $leaf cannot be read: $($_.Exception.Message)" }
            if ($Frames -gt 0 -and $n -ne $Frames) { return "the render $leaf has $n frames, not ${Frames}: the tail was not rendered as asked" }
        }
    }
    $null
}

# The directories among the values of probe variables: outputs a retry keeps, empty (Invoke-HarnessLaunch).
function Get-HarnessEnvDirs([hashtable]$Values) { @($Values.get_Values() | Where-Object { Test-Path -LiteralPath $_ -PathType Container }) }

# The ids of the installed plugins a project file holds, by the class ID in their blocks (a learned block has it, and
# REAPER keeps it when it saves). $null when the file cannot be read: then nobody knows.
function Get-HarnessProjectPlugins($Ctx, [string]$Project) {
    try { $projectText = [IO.File]::ReadAllText($Project) } catch { return $null }
    , @($Ctx.Installed.get_Keys() | Where-Object { $projectText.Contains("{$($Ctx.Installed[$_].Info.Cid)}", [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
}

# Renders a project. Also: further files the render must produce (stems). Frames: the length they must have (a tail).
# ProbeEnv: the probe variables of the scenario's own render (New-HarnessProbeRun), set for this REAPER only.
function Invoke-HarnessRender($Ctx, [string]$Project, [string]$Wav, [string]$Label = 'render', [string[]]$Also = @(), [long]$Frames = 0, [hashtable]$ProbeEnv = @{}) {
    $launchArgs = @{ ReaperArgs = @('-renderproject', $Project); TimeoutSec = [double]$Ctx.Limits.renderTimeoutSec }
    if ($ProbeEnv.Count) { $launchArgs.Environment = $ProbeEnv }
    $Run = Invoke-HarnessLaunch -Ctx $Ctx -Label $Label -HostArgs $launchArgs -Outputs (@($Wav) + $Also + (Get-HarnessEnvDirs $ProbeEnv)) -Plugins (Get-HarnessProjectPlugins $Ctx $Project)
    $why = Get-HarnessHostFailure $Run
    if (-not $why) { $why = Get-HarnessRenderGap $Wav $Also $Frames -Whole:($null -eq $Run.ExitCode) }
    [pscustomobject]@{ Run = $Run; Why = $why }
}

# Runs one driver step. Job: extra fields for the job file. Watch: label -> mark file (process counters are sampled
# when it appears). ReportEnv: environment variable -> report file of a plugin (Report.psm1), set for this REAPER only;
# the files are deleted before the start, like the result. Copies: the copies of those files the driver may write
# (Get-HarnessReportCopies), deleted before the start and before a retry; the caller deletes them once read, and this
# function when the launch throws (then nobody reads them). Outputs: further files the step writes, for the retry after
# a licence reminder. Label: what the launch is called in Ctx.LaunchLog and Ctx.Retries (default: Step). ProbeEnv: as for
# Invoke-HarnessRender (never deleted before the start: the copy is the plugin's input). Captures: the shots of the
# step's held windows (Capture.psm1), the harness's own; their directory is among Outputs. Plugins: the ids of the
# plugins the step loads, whether its project holds them or it adds them by name (Invoke-HarnessLaunch). Result: the
# key=value lines as a hashtable.
function Invoke-HarnessLuaStep {
    param([Parameter(Mandatory)]$Ctx, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Step, [hashtable]$Job = @{}, [hashtable]$Watch = @{},
          [double]$TimeoutSec = 0, [double]$KillAfterSec = 0, [hashtable]$ReportEnv = @{}, [string[]]$Copies = @(), [string[]]$Outputs = @(), [string]$Label = '', [hashtable]$ProbeEnv = @{},
          [object[]]$Captures = @(), [AllowNull()][string[]]$Plugins = $null)
    $jobFile = Join-Path $Ctx.Work "$Name.job.lua"
    $resultFile = Join-Path $Ctx.Work "$Name.result"
    $environment = @{ REAPER_HARNESS_JOB = $jobFile }
    foreach ($k in $ReportEnv.get_Keys()) { if ($environment.ContainsKey($k)) { throw "the report variable $k is taken" }; $environment[$k] = $ReportEnv[$k] }
    foreach ($k in $ProbeEnv.get_Keys()) { if ($environment.ContainsKey($k)) { throw "the variable $k is taken" }; $environment[$k] = $ProbeEnv[$k] }
    foreach ($f in @($resultFile) + @($Watch.get_Values()) + @($ReportEnv.get_Values()) + $Copies) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
    $Ctx.Files.Add($jobFile); $Ctx.Files.Add($resultFile); foreach ($f in @($Watch.get_Values()) + @($ReportEnv.get_Values())) { $Ctx.Files.Add($f) }
    $full = @{ step = $Step; result = $resultFile; extensions = @($Ctx.LuaExtensions) }
    foreach ($k in $Job.get_Keys()) { $full[$k] = $Job[$k] }
    if (Test-HarnessMac) { # nobody answers the save prompt there, so the driver changes to this empty project before it quits
        $full.harnessBlank = Join-Path $Ctx.Work '_blank.rpp' # no scenario id begins like that
        $Ctx.Files.Add($full.harnessBlank)
        Write-HarnessText -Path $full.harnessBlank -Text "<REAPER_PROJECT 0.1 `"7.0`" 0`n>`n"
    }
    Write-HarnessText -Path $jobFile -Text (ConvertTo-HarnessLuaTable $full)
    $launchHost = @{
        ReaperArgs = @($Ctx.Driver); Environment = $environment; WatchFiles = $Watch
        TimeoutSec = ($TimeoutSec -gt 0 ? $TimeoutSec : [double]$Ctx.Limits.luaTimeoutSec); KillAfterSec = $KillAfterSec
    }
    if ($Captures.Count) { $launchHost.Captures = $Captures }
    try {
        $Run = Invoke-HarnessLaunch -Ctx $Ctx -Label ($Label ? $Label : $Step) -Outputs (@($resultFile) + @($Watch.get_Values()) + @($ReportEnv.get_Values()) + $Copies + @($Job['saveAs'] | Where-Object { $_ }) + $Outputs + (Get-HarnessEnvDirs $ProbeEnv)) -HostArgs $launchHost -Plugins $Plugins
    } catch {
        # The error that ended the launch is what the caller gets, not one about a copy that could not be deleted
        foreach ($f in $Copies) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        throw
    }
    $report = @{}
    if (Test-Path -LiteralPath $resultFile) {
        foreach ($line in [IO.File]::ReadAllLines($resultFile)) { $i = $line.IndexOf('='); if ($i -gt 0) { $report[$line.Substring(0, $i)] = $line.Substring($i + 1) } }
    }
    $why = Get-HarnessHostFailure $Run
    if (-not $why -and $report['done'] -ne '1') { $why = 'the Lua driver wrote no result' }
    if (-not $why -and $report.ContainsKey('error')) { $why = "the Lua driver reported an error: $($report['error'])" }
    [pscustomobject]@{ Run = $Run; Result = $report; Why = $why }
}

# Parameter reads for the driver (device, savereopen): one entry per configured parameter of every FX of the layout,
# with what is expected back.
function Get-HarnessParamReads($Layout) {
    $Reads = [Collections.Generic.List[object]]::new()
    for ($t = 0; $t -lt $Layout.Tracks.Count; $t++) {
        $fxs = @($Layout.Tracks[$t].Fx)
        for ($f = 0; $f -lt $fxs.Count; $f++) {
            foreach ($pn in $fxs[$f].Params.get_Keys()) {
                $p = $fxs[$f].Params[$pn]
                $Reads.Add([pscustomobject]@{ t = $t; f = $f; name = $pn; Normalized = $p.Normalized; Display = $p.Display })
            }
        }
    }
    , $Reads.ToArray()
}

function ConvertTo-LuaReads([object[]]$Reads) { , @($Reads | ForEach-Object { @{ t = $_.t; f = $_.f; name = $_.name } }) }

# Pure function: is a parameter read back what was asked for? With a display text, the text decides; otherwise the
# normalized value must be within 1e-6 (REAPER reports 9 decimals).
function Test-HarnessParamValue([string]$Read, [string]$Display, $Want) {
    if ($Read -ceq 'missing' -or -not $Read) { return 'no such parameter' }
    if ($null -ne $Want.Display) { return ($Display -ceq [string]$Want.Display) ? $null : "shows '$Display', expected '$($Want.Display)'" }
    $v = 0.0
    if (-not [double]::TryParse($Read, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return "unreadable value '$Read'" }
    ([Math]::Abs($v - [double]$Want.Normalized) -le 1e-6) ? $null : "reads $Read, expected $(([double]$Want.Normalized).ToString('0.000000', [Globalization.CultureInfo]::InvariantCulture))"
}

# Pure function: the driver's report of one project (prefix '' / before_ / after_) against the layout. Checks the
# track and FX counts, the learned names, the bypass states, the latency (pdc == expectPdc), that no FX is
# offline, and the configured parameters. Bypass: plugin ids bypassed on top of the layout ('*' = all). The latency of a
# plugin with expectPdc "report" is not compared: a reading that is not there goes into Gaps (no evidence); without
# Gaps it throws.
function Test-HarnessFxReport {
    param([Parameter(Mandatory)][hashtable]$Facts, [string]$Prefix = '', [Parameter(Mandatory)]$Layout, [hashtable]$Names = @{}, $Plugins, [string[]]$Bypass = @(), [object[]]$Reads = @(),
          [Collections.Generic.List[string]]$Gaps = $null)
    $bad = [Collections.Generic.List[string]]::new()
    $p = $Prefix
    if ($Facts["${p}tracks"] -ne "$($Layout.Tracks.Count)") { $bad.Add("${p}tracks=$($Facts["${p}tracks"]), expected $($Layout.Tracks.Count)") }
    for ($t = 0; $t -lt $Layout.Tracks.Count; $t++) {
        $fxs = @($Layout.Tracks[$t].Fx)
        $k = "${p}t${t}_"
        if ($Facts["${k}fx_count"] -ne "$($fxs.Count)") { $bad.Add("${k}fx_count=$($Facts["${k}fx_count"]), expected $($fxs.Count)"); continue }
        for ($f = 0; $f -lt $fxs.Count; $f++) {
            $fx = $fxs[$f]
            $q = "${k}fx${f}_"
            $Want = $Names[$fx.Plugin]
            if ($Want -and $Facts["${q}name"] -cne $Want) { $bad.Add("${q}name='$($Facts["${q}name"])', expected '$Want'") }
            $pdc = $Plugins[$fx.Plugin].ExpectPdc
            # An integer or the word "report": the type says which (an integer -eq the word is merely false)
            if ($pdc -is [string]) {
                if ([string]$Facts["${q}pdc"] -cnotmatch '\A[0-9]{1,9}\z') {
                    $unread = "${q}pdc was not read (the latency of $($fx.Plugin) is only reported)"
                    # A caller without Gaps could not tell: no evidence never passes, so it throws (that scenario is INCOMPLETE)
                    if ($null -eq $Gaps) { throw "$unread, and the caller took no -Gaps" }
                    $Gaps.Add($unread)
                }
            }
            elseif ($Facts["${q}pdc"] -ne "$pdc") { $bad.Add("${q}pdc=$($Facts["${q}pdc"]), expected $pdc") }
            $off = ($fx.Bypass -or ('*' -cin $Bypass) -or ($fx.Plugin -cin $Bypass)) ? 'true' : 'false'
            if ($Facts["${q}bypassed"] -ne $off) { $bad.Add("${q}bypassed=$($Facts["${q}bypassed"]), expected $off") }
            if ($Facts["${q}offline"] -ne 'false') { $bad.Add("${q}offline=$($Facts["${q}offline"]) (the plugin did not load)") }
        }
    }
    for ($i = 0; $i -lt $Reads.Count; $i++) {
        $r = $Reads[$i]
        $q = "${p}t$($r.t)_fx$($r.f)_"
        $why = Test-HarnessParamValue $Facts["${q}param$($i + 1)"] $Facts["${q}display$($i + 1)"] $r
        if ($why) { $bad.Add("${q}parameter '$($r.name)' $why") }
    }
    , $bad.ToArray()
}

# Pure function: the latency each FX of a plugin with expectPdc "report" reported (prefix as above): track, index,
# plugin, pdc (null when it was not read)
function Get-HarnessPdcFacts([Parameter(Mandatory)][hashtable]$Facts, [string]$Prefix = '', [Parameter(Mandatory)]$Layout, $Plugins) {
    , @(for ($t = 0; $t -lt $Layout.Tracks.Count; $t++) {
            $fxs = @($Layout.Tracks[$t].Fx)
            for ($f = 0; $f -lt $fxs.Count; $f++) {
                if ($Plugins[$fxs[$f].Plugin].ExpectPdc -isnot [string]) { continue }
                $v = [string]$Facts["${Prefix}t${t}_fx${f}_pdc"]
                [ordered]@{ track = $Layout.Tracks[$t].Name; index = $f; plugin = $fxs[$f].Plugin; pdc = (($v -cmatch '\A[0-9]{1,9}\z') ? [int]$v : $null) }
            }
        })
}

# Pure function: the FX of the layout that run with a named state, against a project REAPER saved with them loaded
# (Saved: Get-HarnessFxBlocks of it). The block REAPER saves back must be the one it was given (the header line aside):
# then the plugin holds that state. Blocks: variant key -> the block lines written; States: "<plugin>@<state>" ->
# state (for the name and hash in the text). Returns @{ Problems; Proven (texts like "input a-ch1 0123456789ab") }.
function Test-HarnessStateProof {
    param([Parameter(Mandatory)]$Layout, [Parameter(Mandatory)][hashtable]$Blocks, [System.Collections.IDictionary]$States = @{}, $Saved)
    $bad = [Collections.Generic.List[string]]::new()
    $proven = [Collections.Generic.List[string]]::new()
    foreach ($t in $Layout.Tracks) {
        $fxs = @($t.Fx)
        for ($f = 0; $f -lt $fxs.Count; $f++) {
            $fx = $fxs[$f]
            if (-not $fx.State) { continue }
            $sk = "$($fx.Plugin)@$($fx.State)"
            $Label = "track '$($t.Name)' FX $($f + 1) ($($fx.Plugin) state $($fx.State))"
            $list = @(($null -ne $Saved -and $Saved.Contains($t.Name)) ? $Saved[$t.Name] : @())
            if ($f -ge $list.Count) { $bad.Add("${Label}: not in the saved project"); continue }
            $Want = @($Blocks[$fx.Variant] | Select-Object -Skip 1)
            $got = @($list[$f].Lines | Select-Object -Skip 1)
            if (($Want -join "`n") -cne ($got -join "`n")) { $bad.Add("${Label}: the block REAPER saved back differs from the one it loaded, so the plugin does not hold that state"); continue }
            $proven.Add("$($fx.Plugin) $($fx.State)$($States.Contains($sk) ? " $($States[$sk].Sha)" : '')")
        }
    }
    [pscustomobject]@{ Problems = $bad.ToArray(); Proven = $proven.ToArray() }
}

function Test-HarnessHasStates($Layout) { [bool]@($Layout.Tracks | ForEach-Object { $_.Fx } | Where-Object { $_.State }).Count }

# Pure function: the audio settings the device step read back (Facts: the driver's report) against the scenario's:
# block size, sample rate, anticipative FX processing (bit 0 of workrender) and, when given, "Run FX when stopped"
# (bit 0 of runallonstop) and "Inform plug-ins of offline rendering state" (bit 8 of vstfullstate). Returns the problems.
function Test-HarnessHostReadback([Parameter(Mandatory)][hashtable]$Facts, [int]$Block, [int]$Sr, [bool]$AnticipativeFx, [Nullable[bool]]$RunFxWhenStopped = $null, [Nullable[bool]]$InformOfflineState = $null) {
    $bad = [Collections.Generic.List[string]]::new()
    if ($Facts['dev_bsize'] -ne "$Block") { $bad.Add("block size reads $($Facts['dev_bsize']), expected $Block") }
    if ($Facts['dev_srate'] -ne "$Sr") { $bad.Add("sample rate reads $($Facts['dev_srate']), expected $Sr") }
    $wr = 0
    if (-not [int]::TryParse([string]$Facts['cfg_workrender'], [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$wr)) { $bad.Add("workrender reads '$($Facts['cfg_workrender'])'") }
    elseif ([bool]($wr -band 1) -ne $AnticipativeFx) { $bad.Add("anticipative FX processing reads $(($wr -band 1) ? 'on' : 'off'), expected $($AnticipativeFx ? 'on' : 'off')") }
    if ($null -ne $RunFxWhenStopped) {
        $ro = 0
        if (-not [int]::TryParse([string]$Facts['cfg_runallonstop'], [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$ro)) { $bad.Add("runallonstop reads '$($Facts['cfg_runallonstop'])'") }
        elseif ([bool]($ro -band 1) -ne $RunFxWhenStopped) { $bad.Add("Run FX when stopped reads $(($ro -band 1) ? 'on' : 'off'), expected $($RunFxWhenStopped ? 'on' : 'off')") }
    }
    if ($null -ne $InformOfflineState) {
        $vs = 0
        if (-not [int]::TryParse([string]$Facts['cfg_vstfullstate'], [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$vs)) { $bad.Add("vstfullstate reads '$($Facts['cfg_vstfullstate'])'") }
        elseif ([bool]($vs -band 256) -ne $InformOfflineState) { $bad.Add("Inform plug-ins of offline rendering state reads $(($vs -band 256) ? 'on' : 'off'), expected $($InformOfflineState ? 'on' : 'off')") }
    }
    , $bad.ToArray()
}

# Pure function: the savereopen report (Facts) after Cycles save and reopen cycles: every before_ value must read the
# same after each reopen (a value missing after a reopen counts as changed). Returns the problems, one per value
# (the first reopen it changed on).
function Test-HarnessReopenFacts([Parameter(Mandatory)][hashtable]$Facts, [int]$Cycles) {
    $bad = [Collections.Generic.List[string]]::new()
    foreach ($k in @($Facts.get_Keys() | Where-Object { $_ -like 'before_*' } | Sort-Object)) {
        foreach ($i in 1..$Cycles) {
            $a = "after${i}_" + $k.Substring(7)
            if ($Facts[$a] -cne $Facts[$k]) { $bad.Add("$($k.Substring(7)) changed on reopen $i of ${Cycles}: '$($Facts[$k])' -> '$($Facts[$a])'"); break }
        }
    }
    , $bad.ToArray()
}

# -------- kinds --------

# The name of a dry reference render (pure); it starts with '_' (see Get-HarnessRunFiles). A reference with a tail
# is another render than one without: its name ends in -tail<frames>.
function Get-HarnessReferenceName([string]$LayoutId, [int]$Sr, [int]$Block, [string]$Mode, [int]$Channels, [string[]]$Stems = @(), [bool]$AnticipativeFx = $true, [bool]$RunFxWhenStopped = $true, [long]$TailFrames = 0) {
    $key = "_dry-$($LayoutId.TrimStart('@'))-$Sr-$Block-$Mode-$Channels" + ($AnticipativeFx ? '' : '-noaf') + ($RunFxWhenStopped ? '' : '-norfs')
    if ($Stems.Count) { $key += '-stems-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Stems -join "`n"))).Substring(0, 8).ToLowerInvariant() }
    if ($TailFrames -gt 0) { $key += "-tail$TailFrames" }
    $key
}

# The dry reference: the layout without any FX. Stems: tracks rendered as stems as well. TailFrames: the tail of the
# render it is compared with. Cached per round.
function Get-HarnessReference($Ctx, [string]$LayoutId, [int]$Sr, [int]$Block, [string]$Mode, [int]$Channels, [string[]]$Stems = @(), [bool]$AnticipativeFx = $true, [bool]$RunFxWhenStopped = $true, [long]$TailFrames = 0) {
    $key = Get-HarnessReferenceName $LayoutId $Sr $Block $Mode $Channels $Stems $AnticipativeFx $RunFxWhenStopped $TailFrames
    if (-not $Ctx.Refs.ContainsKey($key)) {
        $r = New-HarnessRun -Ctx $Ctx -Name $key -Layout (Get-HarnessLayout $Ctx $LayoutId) -Sr $Sr -Block $Block -Mode $Mode -Channels $Channels -Stems $Stems -AnticipativeFx $AnticipativeFx -RunFxWhenStopped $RunFxWhenStopped -NoFx -TailFrames $TailFrames
        $res = Invoke-HarnessRender $Ctx $r.Project $r.Wav 'reference' -Also @($r.Stems.get_Values()) -Frames $r.Frames
        $Ctx.Refs[$key] = [pscustomobject]@{ Wav = $r.Wav; Stems = $r.Stems; Why = $res.Why }
    }
    $Ctx.Refs[$key]
}

# One render file against its criteria (the scenario's own or a stem's): with a reference compared with it, without
# one judged on its own. Only the exact word "report" as maxDiffDb means a residual measured and never judged; any
# other text is bound as a number, and one that is no number throws (no evidence: INCOMPLETE).
function Invoke-HarnessCompare($Ctx, $s, [string]$Reference, [string]$Test) {
    $levels = @{ RmsDb = $s.rmsDb; EnergyRatioDb = $s.energyRatioDb }
    if (-not $Reference) { return Test-HarnessWavFile -Path $Test -PeakMaxDb $s.peakMaxDb -NotSilent:([bool]$s.notSilent) @levels }
    $residualOnly = Test-HarnessResidualReported $s
    Compare-HarnessWavFiles -A $Reference -B $Test -MaxDiffDb ($residualOnly ? $null : $s.maxDiffDb) -ReportResidual:$residualOnly -Lag ([int]$s.lag) -LagSearch ([int]$Ctx.Limits.lagSearch) -PeakMaxDb $s.peakMaxDb `
        -NotSilent:([bool]$s.notSilent) -HeadSeconds ([double]$Ctx.Limits.headSeconds) -RmsChangeDb $s.rmsChangeDb @levels
}

function Get-HarnessOutcomeStatus([string[]]$StatusList) { foreach ($x in 'FAIL', 'INCOMPLETE') { if ($x -cin $StatusList) { return $x } }; 'PASS' }

# Pure function: the residuals of a render that reports one (its own or a stem's), the row's and the manifest's
# comparison: against (dry, repeat or variant), master (the Residual of the master's comparison, $null when it returned
# early) and stems, one entry per stem compared with the reference: its track, then its Residual (none when that
# comparison returned early). StemList: { Track; Compare; Result } per stem.
function New-HarnessComparisonFacts([string]$Against, $MasterResult, [object[]]$StemList = @()) {
    $residualOf = { param($x) ($x -and $x.PSObject.Properties['Residual']) ? $x.Residual : $null }
    $list = [Collections.Generic.List[object]]::new()
    foreach ($st in $StemList) {
        if ($st.Compare -cne 'reference') { continue }
        $entry = [ordered]@{ track = $st.Track }
        $got = & $residualOf $st.Result
        if ($got) { foreach ($k in $got.get_Keys()) { $entry[$k] = $got[$k] } }
        $list.Add($entry)
    }
    [ordered]@{ against = $Against; master = (& $residualOf $MasterResult); stems = $list.ToArray() }
}

# One fact of an outcome (comparison, tail, report), $null when it has none.
function Get-HarnessOutcomeFact($Done, [string]$Name) {
    $p = $Done.PSObject.Properties['Facts']
    ($p -and $p.Value -is [Collections.IDictionary] -and $p.Value.Contains($Name)) ? $p.Value[$Name] : $null
}

# A render whose plugin reports are judged: the driver's render step instead of -renderproject, because the readings
# need a moment before and after the render in one process (Report.psm1, lua/driver.lua). What was asked of the host is
# read back. Why: why there is no render to judge. Outcome: the report criteria as a part of the row. Facts: every
# declared field of the readings. ProbeEnv: as for Invoke-HarnessRender.
function Invoke-HarnessReportRender($Ctx, $s, $r, $Layout, [hashtable]$ProbeEnv = @{}) {
    $plan = Get-HarnessReportPlan -Plugins $Ctx.Config.Plugins -Layout $Layout -Work $Ctx.Work -Name $s.id
    $stemWavs = @($r.Stems.get_Values())
    $lua = Invoke-HarnessLuaStep -Ctx $Ctx -Name $s.id -Step render -Job @{ project = $r.Project; wav = $r.Wav; reports = (ConvertTo-HarnessReportJob $plan) } -ReportEnv (Get-HarnessReportEnvironment $plan) `
        -Copies (Get-HarnessReportCopies $plan 2) -Outputs (@($r.Wav) + $stemWavs) -ProbeEnv $ProbeEnv -Plugins $Layout.Plugins -TimeoutSec ([double]$Ctx.Limits.renderTimeoutSec + [double]$Ctx.Limits.luaTimeoutSec + 60)
    $taken = Read-HarnessReportReadings -Facts $lua.Result -Plan $plan -Count 2 -ProcessId $lua.Run.Pid
    $why = $lua.Why
    if (-not $why) { $why = Get-HarnessRenderGap $r.Wav $stemWavs $r.Frames -Whole:($null -eq $lua.Run.ExitCode) }
    if ($why) { return [pscustomobject]@{ Why = $why; Outcome = $null; Facts = $null } }
    $rep = Test-HarnessReportCriteria -Criteria $s.report -Start $taken[0] -End $taken[1]
    $bad = [Collections.Generic.List[string]]::new()
    foreach ($p in (Test-HarnessHostReadback -Facts $lua.Result -Block $s.block -Sr $s.sr -AnticipativeFx ([bool]$s.host.AnticipativeFx) -RunFxWhenStopped ([bool]$s.host.RunFxWhenStopped) -InformOfflineState ([bool]$s.host.InformOfflineState))) { $bad.Add($p) }
    foreach ($p in $rep.Problems) { $bad.Add($p) }
    $seen = "report $($rep.Text)"
    $outcome = if ($bad.Count) { New-HarnessOutcome FAIL "$seen; failed: $($bad -join '; ')" }
    elseif ($rep.Gaps.Count) { New-HarnessOutcome INCOMPLETE "$seen; no evidence: $($rep.Gaps -join '; ')" }
    else { New-HarnessOutcome PASS $seen }
    [pscustomobject]@{ Why = $null; Outcome = $outcome; Facts = $rep.Facts }
}

function Invoke-HarnessRenderScenario($Ctx, $s) {
    $ch = $s.mono ? 1 : 2
    $mut = $s.mutate
    $offset = $mut ? [int]$mut.sourceOffsetSamples : 0
    $vol = $mut ? [double]$mut.trackVolume : 1.0
    $af = [bool]$s.host.AnticipativeFx
    $rfs = [bool]$s.host.RunFxWhenStopped
    $inform = [bool]$s.host.InformOfflineState
    $Layout = Get-HarnessScenarioLayout $Ctx.Config $s
    $Stems = @($s.stems)
    $refStems = @($Stems | Where-Object { $_.Compare -eq 'reference' } | ForEach-Object { $_.Track })
    # Every render of the scenario, its references too, gets the same tail
    $tail = $s.PSObject.Properties['tailFrames'] ? [long]$s.tailFrames : [long]0
    $c = $s.compare
    $ref = $null
    switch ($c.Kind) {
        'dry' {
            $ref = Get-HarnessReference $Ctx $s.layout ([int]$s.sr) ([int]$s.block) $s.mode $ch -Stems $refStems -AnticipativeFx $af -RunFxWhenStopped $rfs -TailFrames $tail
            if ($ref.Why) { return New-HarnessOutcome INCOMPLETE "the dry reference render failed: $($ref.Why)" }
        }
        'repeat' {
            $ref = New-HarnessRun -Ctx $Ctx -Name "$($s.id)-first" -Layout $Layout -Sr $s.sr -Block $s.block -Mode $s.mode -Channels $ch -Bypass $s.bypass -Stems $refStems -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform -TailFrames $tail
            $res0 = Invoke-HarnessRender $Ctx $ref.Project $ref.Wav -Also @($ref.Stems.get_Values()) -Frames $ref.Frames
            if ($res0.Why) { return New-HarnessOutcome INCOMPLETE "the first render failed: $($res0.Why)" }
        }
        'variant' {
            $vLayout = ($c.PSObject.Properties['SameLayout'] -and $c.SameLayout) ? $Layout : (Get-HarnessLayout $Ctx $c.Layout)
            $ref = New-HarnessRun -Ctx $Ctx -Name "$($s.id)-variant" -Layout $vLayout -Sr $s.sr -Block $c.Block -Mode $c.Mode -Channels $ch -Bypass $c.Bypass -Stems $refStems -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform -TailFrames $tail
            $res0 = Invoke-HarnessRender $Ctx $ref.Project $ref.Wav -Also @($ref.Stems.get_Values()) -Frames $ref.Frames
            if ($res0.Why) { return New-HarnessOutcome INCOMPLETE "the variant render failed: $($res0.Why)" }
        }
    }
    $r = New-HarnessRun -Ctx $Ctx -Name $s.id -Layout $Layout -Sr $s.sr -Block $s.block -Mode $s.mode -Channels $ch -Bypass $s.bypass -VolumeScale $vol -OffsetSamples $offset `
        -Stems @($Stems | ForEach-Object { $_.Track }) -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform -TailFrames $tail
    # The probe's input copies and directory, made after every reference render: only this render is told their paths
    $probeRun = New-HarnessProbeRun -Ctx $Ctx -Scenario $s
    if ($probeRun.Why) { return New-HarnessOutcome INCOMPLETE $probeRun.Why }
    $judged = [bool]$s.report.get_Count()
    $res = $judged ? (Invoke-HarnessReportRender $Ctx $s $r $Layout -ProbeEnv $probeRun.Env) : (Invoke-HarnessRender $Ctx $r.Project $r.Wav -Also @($r.Stems.get_Values()) -Frames $r.Frames -ProbeEnv $probeRun.Env)
    if ($res.Why) { return New-HarnessOutcome INCOMPLETE $res.Why }
    $master = Invoke-HarnessCompare $Ctx $s ($ref ? $ref.Wav : '') $r.Wav
    $stemRuns = @(foreach ($st in $Stems) {
            [pscustomobject]@{ Track = $st.Track; Compare = $st.Compare; Result = (Invoke-HarnessCompare $Ctx $st.Criteria (($st.Compare -eq 'reference') ? $ref.Stems[$st.Track] : '') $r.Stems[$st.Track]) }
        })
    # What the row carries besides its line: what the plugins reported, the residuals when one is reported (a judged
    # render keeps the row of before), the tail and how far it decayed (recorded, never judged)
    $rowFacts = [ordered]@{}
    if ($judged) { $rowFacts.report = $res.Facts }
    if ($ref -and (Test-HarnessScenarioReports $s)) { $rowFacts.comparison = New-HarnessComparisonFacts $c.Kind $master $stemRuns }
    if ($tail -gt 0) {
        $rowFacts.tail = [ordered]@{ seconds = [double]$s.tailSeconds; frames = $tail; renderFrames = $r.Frames; endPeakDb = (Get-HarnessEndPeakDb $r.Wav)
            stems = @(foreach ($st in $Stems) { [ordered]@{ track = $st.Track; endPeakDb = (Get-HarnessEndPeakDb $r.Stems[$st.Track]) } }) }
    }
    if (-not $Stems.Count -and -not $rowFacts.Count) { return $master }
    # The master line first (negative cases match its start), then one part per stem, then what the plugins reported
    $outcomes = @($master) + @(foreach ($sx in $stemRuns) { [pscustomobject]@{ Status = $sx.Result.Status; Detail = "stem $($sx.Track): $($sx.Result.Detail)" } })
    if ($judged) { $outcomes += $res.Outcome }
    New-HarnessOutcome (Get-HarnessOutcomeStatus @($outcomes | ForEach-Object { $_.Status })) (@($outcomes | ForEach-Object { $_.Detail }) -join ' | ') ($rowFacts.Count ? $rowFacts : $null)
}

function Invoke-HarnessDeviceScenario($Ctx, $s) {
    $Layout = Get-HarnessLayout $Ctx $s.layout
    $af = [bool]$s.host.AnticipativeFx
    $rfs = [bool]$s.host.RunFxWhenStopped
    $inform = [bool]$s.host.InformOfflineState
    $r = New-HarnessRun -Ctx $Ctx -Name $s.id -Layout $Layout -Sr $s.sr -Block $s.block -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform
    $Reads = Get-HarnessParamReads $Layout
    $Job = @{ project = $r.Project; reads = (ConvertTo-LuaReads $Reads) }
    $hasStates = Test-HarnessHasStates $Layout
    if ($hasStates) {
        # A copy saved while the project is open shows what the plugins hold
        $Job.saveAs = Join-Path $Ctx.Work "$($s.id)-device.rpp"
        if (Test-Path -LiteralPath $Job.saveAs) { Remove-Item -LiteralPath $Job.saveAs }
        $Ctx.Files.Add($Job.saveAs)
    }
    $lua = Invoke-HarnessLuaStep -Ctx $Ctx -Name $s.id -Step device -Job $Job -Plugins $Layout.Plugins
    if ($lua.Why) { return New-HarnessOutcome INCOMPLETE $lua.Why }
    $bad = [Collections.Generic.List[string]]::new()
    $noEvidence = [Collections.Generic.List[string]]::new()
    foreach ($p in (Test-HarnessHostReadback -Facts $lua.Result -Block $s.block -Sr $s.sr -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform)) { $bad.Add($p) }
    foreach ($p in (Test-HarnessFxReport -Facts $lua.Result -Layout $Layout -Names $Ctx.Names -Plugins $Ctx.Config.Plugins -Reads $Reads -Gaps $noEvidence)) { $bad.Add($p) }
    $proof = $null
    if ($hasStates) {
        if ($lua.Result['saved'] -ne 'true' -or -not (Test-Path -LiteralPath $Job.saveAs)) { return New-HarnessOutcome INCOMPLETE 'the copy that proves the states was not saved' }
        $proof = Test-HarnessStateProof -Layout $Layout -Blocks $Ctx.Blocks -States $Ctx.States -Saved (Get-HarnessFxBlocks ([IO.File]::ReadAllText($Job.saveAs)))
        foreach ($p in $proof.Problems) { $bad.Add($p) }
    }
    if ($bad.Count) { return New-HarnessOutcome FAIL ($bad -join '; ') }
    $reportOnly = Get-HarnessPdcFacts $lua.Result '' $Layout $Ctx.Config.Plugins
    $fxCount = @($Layout.Tracks | ForEach-Object { $_.Fx }).Count - $reportOnly.Count
    $summary = "block $($s.block) and rate $($s.sr) read back, anticipative FX $($af ? 'on' : 'off'); $fxCount FX report the configured latency$($reportOnly.Count ? ", $($reportOnly.Count) report it only" : ''); $($Reads.Count) parameters read back"
    if ($proof) { $summary += "; states saved back unchanged: $($proof.Proven -join ', ')" }
    Get-HarnessGapOutcome PASS $summary $noEvidence $reportOnly
}

# An outcome with what could not be read on top (Gaps: INCOMPLETE unless it is FAIL already), and the latency of the
# report-only FX in its facts (only when there are any)
function Get-HarnessGapOutcome([string]$Status, [string]$Detail, [Collections.Generic.List[string]]$Gaps, [object[]]$PdcFacts, $Facts = $null) {
    if ($PdcFacts.Count) { if ($null -eq $Facts) { $Facts = [ordered]@{} }; $Facts['pdc'] = $PdcFacts }
    if ($Gaps.Count) { $Status = Get-HarnessOutcomeStatus @($Status, 'INCOMPLETE'); $Detail += "; no evidence: $($Gaps -join '; ')" }
    New-HarnessOutcome $Status $Detail $Facts
}

function Invoke-HarnessSaveReopenScenario($Ctx, $s) {
    $Layout = Get-HarnessLayout $Ctx $s.layout
    $af = [bool]$s.host.AnticipativeFx
    $reopens = [int]$s.cycles
    $r = New-HarnessRun -Ctx $Ctx -Name $s.id -Layout $Layout -Sr $s.sr -Block $s.block -Mode $s.mode -Bypass $s.bypass -AnticipativeFx $af -RunFxWhenStopped ([bool]$s.host.RunFxWhenStopped) -InformOfflineState ([bool]$s.host.InformOfflineState)
    $copy = Join-Path $Ctx.Work "$($s.id)-saved.rpp"
    if (Test-Path -LiteralPath $copy) { Remove-Item -LiteralPath $copy }
    $Ctx.Files.Add($copy)
    $Reads = Get-HarnessParamReads $Layout
    $lua = Invoke-HarnessLuaStep -Ctx $Ctx -Name $s.id -Step savereopen -Job @{ project = $r.Project; saveAs = $copy; reads = (ConvertTo-LuaReads $Reads); cycles = $reopens } -Plugins $Layout.Plugins
    if ($lua.Why) { return New-HarnessOutcome INCOMPLETE $lua.Why }
    $bad = [Collections.Generic.List[string]]::new()
    $noEvidence = [Collections.Generic.List[string]]::new()
    $prefixes = @('before_') + @(1..$reopens | ForEach-Object { "after${_}_" })
    foreach ($Prefix in $prefixes) {
        foreach ($p in (Test-HarnessFxReport -Facts $lua.Result -Prefix $Prefix -Layout $Layout -Names $Ctx.Names -Plugins $Ctx.Config.Plugins -Bypass $s.bypass -Reads $Reads -Gaps $noEvidence)) { $bad.Add($p) }
    }
    foreach ($p in (Test-HarnessReopenFacts -Facts $lua.Result -Cycles $reopens)) { $bad.Add($p) }
    if ($lua.Result['saved'] -ne 'true') { $bad.Add('no new project file was saved') }
    $proof = $null
    if ((Test-HarnessHasStates $Layout) -and (Test-Path -LiteralPath $copy)) {
        $proof = Test-HarnessStateProof -Layout $Layout -Blocks $Ctx.Blocks -States $Ctx.States -Saved (Get-HarnessFxBlocks ([IO.File]::ReadAllText($copy)))
        foreach ($p in $proof.Problems) { $bad.Add($p) }
    }
    if ($bad.Count) { return New-HarnessOutcome FAIL ($bad -join '; ') }
    $res = Invoke-HarnessRender $Ctx $r.Project $r.Wav
    if ($res.Why) { return New-HarnessOutcome INCOMPLETE "the render before saving failed: $($res.Why)" }
    $reopened = Join-Path $Ctx.Work "$($s.id)-saved.wav"
    if (Test-Path -LiteralPath $reopened) { Remove-Item -LiteralPath $reopened }
    # The saved copy keeps the render settings of the original, so it renders to the same name: move the first
    # render aside first.
    Move-Item -LiteralPath $r.Wav -Destination $reopened
    $Ctx.Files.Add($reopened)
    $res2 = Invoke-HarnessRender $Ctx $copy $r.Wav
    if ($res2.Why) { return New-HarnessOutcome INCOMPLETE "the render of the reopened project failed: $($res2.Why)" }
    $cmp = Compare-HarnessWavFiles -A $reopened -B $r.Wav -LagSearch ([int]$Ctx.Limits.lagSearch) -HeadSeconds ([double]$Ctx.Limits.headSeconds)
    $stateText = $proof ? "; states saved back unchanged: $($proof.Proven -join ', ')" : ''
    Get-HarnessGapOutcome $cmp.Status "FX state unchanged after $reopens save and reopen cycle$($reopens -eq 1 ? '' : 's') ($($Reads.Count) parameters)$stateText; reopened render vs original: $($cmp.Detail)" $noEvidence (Get-HarnessPdcFacts $lua.Result 'before_' $Layout $Ctx.Config.Plugins)
}

function Invoke-HarnessInstancesScenario($Ctx, $s) {
    $empty = [pscustomobject]@{ Id = '@empty'; Tracks = @(); Plugins = @() }
    $r = New-HarnessRun -Ctx $Ctx -Name $s.id -Layout $empty -Sr $s.sr -Block $s.block -AnticipativeFx ([bool]$s.host.AnticipativeFx) -RunFxWhenStopped ([bool]$s.host.RunFxWhenStopped) -InformOfflineState ([bool]$s.host.InformOfflineState)
    $Watch = @{ warm = (Join-Path $Ctx.Work "$($s.id).warm"); loop = (Join-Path $Ctx.Work "$($s.id).loop") }
    $Names = @($s.plugins | ForEach-Object { $Ctx.AddNames.ContainsKey($_) ? $Ctx.AddNames[$_] : $Ctx.Names[$_] })
    if (@($Names | Where-Object { -not $_ }).Count) { return New-HarnessOutcome INCOMPLETE 'a plugin of this scenario has no learned name' }
    $lua = Invoke-HarnessLuaStep -Ctx $Ctx -Name $s.id -Step instances -Watch $Watch -Plugins $s.plugins -Job @{
        project = $r.Project; names = $Names; cycles = [int]$s.cycles; warmup = [int]$s.warmup; play = [bool]$s.play; warmMark = $Watch.warm; loopMark = $Watch.loop
    }
    if ($lua.Why) { return New-HarnessOutcome INCOMPLETE $lua.Why }
    if ($lua.Result['cycles_done'] -ne "$($s.cycles)") { return New-HarnessOutcome FAIL "only $($lua.Result['cycles_done']) of $($s.cycles) cycles done" }
    $marks = $lua.Run.Marks
    $markWhy = Get-HarnessMarkProblem -Samples $marks -LostAt @($lua.Run.SampleLost) -Need 'warm', 'loop'
    if ($markWhy) { return New-HarnessOutcome INCOMPLETE $markWhy }
    $dh = $marks['loop'].Handles - $marks['warm'].Handles
    $dm = [math]::Round($marks['loop'].PrivateMB - $marks['warm'].PrivateMB, 1)
    $summary = "$($s.cycles) cycles ($($s.warmup) warm-up) of $($s.plugins -join '+'): handles $($dh -ge 0 ? '+' : '')$dh, private memory $($dm -ge 0 ? '+' : '')$dm MB, tracks left $($lua.Result['tracks_left'])"
    if ($dh -gt [int]$s.maxHandleGrowth -or $dm -gt [double]$s.maxPrivateGrowthMB) { return New-HarnessOutcome FAIL "growth above the limits (handles $($s.maxHandleGrowth), memory $($s.maxPrivateGrowthMB) MB): $summary" }
    New-HarnessOutcome PASS $summary
}

# The transport kind (Transport.psm1 builds the job and judges). A readback that differs from what was asked for (the
# device, anticipative FX, Run FX when stopped, the FX of the layout) or a file in the record directory is FAIL; a
# setup that leaves no evidence is INCOMPLETE; otherwise the worst of the states, raised to INCOMPLETE (a FAIL stays
# FAIL) when the latency of a plugin that only reports it was not read. The project has no items: what the
# tested track gets comes through its input. The Lua step gets the time its windows need on top of luaTimeoutSec
# (Get-HarnessTransportTimeout). Shots of held windows come from the capture plan (Capture.psm1): their directory, the
# job, the launch and each state's shots; a row that ends before its states are judged lists none of them.
function Invoke-HarnessTransportScenario($Ctx, $s) {
    if (-not $Ctx.ToolJsfx.Count) { return New-HarnessOutcome INCOMPLETE 'the block probe and the feed JSFX were not installed' }
    $Layout = Get-HarnessLayout $Ctx $s.layout
    $af = [bool]$s.host.AnticipativeFx
    $rfs = [bool]$s.host.RunFxWhenStopped
    $inform = [bool]$s.host.InformOfflineState
    $r = New-HarnessRun -Ctx $Ctx -Name $s.id -Layout $Layout -Sr $s.sr -Block $s.block -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform -NoItems
    $feed = $null
    if ($null -ne $s.feed) {
        Install-HarnessFeedWav -Source ($s.feed.File ? $s.feed.File : (Get-HarnessSignal $Ctx $s.sr 2))
        $feed = [ordered]@{ source = ($s.feed.Wav ? $s.feed.Wav : 'test signal'); sha256 = ($s.feed.Wav ? $s.feed.Sha256 : $null); channels = $s.feed.Channels }
    }
    $recordDir = Join-Path $Ctx.Work "$($s.id)-record"
    # The shot directory is made new and empty; the request and answer files are work files (a green round deletes them,
    # then the directory), the images are moved by the suite or stay for inspection. REAPER's C runtime writes the
    # requests, and the longest of these paths must stay within what it can write
    $shotPlan = Get-HarnessCapturePlan -Scenario $s -Work $Ctx.Work
    if ($shotPlan) {
        $tooLong = @(foreach ($x in $shotPlan.Shots) { foreach ($shotFile in $x.Req, "$($x.Png).part", "$($x.Done).part", "$($x.Err).part") { if ($shotFile.Length -gt 259) { $shotFile } } })
        if ($tooLong.Count) { return New-HarnessOutcome INCOMPLETE 'the shot files would have paths longer than 259 characters, too long for REAPER to write them' }
        # Never -Force: a directory that is there already is not reused
        try { $null = New-Item -ItemType Directory -Path $shotPlan.Dir }
        catch { return New-HarnessOutcome INCOMPLETE ((Test-Path -LiteralPath $shotPlan.Dir) ? "the shot directory $(Split-Path -Leaf $shotPlan.Dir) is there already" : "the shot directory $(Split-Path -Leaf $shotPlan.Dir) could not be made: $($_.Exception.Message -replace '\s+', ' ')") }
        $Ctx.Dirs.Add($shotPlan.Dir)
        foreach ($x in $shotPlan.Shots) { $Ctx.Files.Add($x.Req); $Ctx.Files.Add($x.Done); $Ctx.Files.Add($x.Err) }
    }
    $Reads = Get-HarnessParamReads $Layout
    $Job = Get-HarnessTransportJob -Scenario $s -Layout $Layout -Tools @{ 'harness-block-probe' = $Ctx.ToolJsfx['harness-block-probe'].AddName; 'harness-feed' = $Ctx.ToolJsfx['harness-feed'].AddName } -RecordDir $recordDir -Capture $shotPlan
    $Job.project = $r.Project
    $Job.reads = ConvertTo-LuaReads $Reads
    $plan = Get-HarnessReportPlan -Plugins $Ctx.Config.Plugins -Layout $Layout -Work $Ctx.Work -Name $s.id
    $Job.reports = ConvertTo-HarnessReportJob $plan
    $lua = Invoke-HarnessLuaStep -Ctx $Ctx -Name $s.id -Step transport -Job $Job -TimeoutSec (Get-HarnessTransportTimeout -Scenario $s -LuaTimeoutSec ([double]$Ctx.Limits.luaTimeoutSec) -Reports:([bool]$plan.Count)) `
        -ReportEnv (Get-HarnessReportEnvironment $plan) -Copies (Get-HarnessReportCopies $plan (2 * $s.states.Count)) -Captures @($shotPlan ? $shotPlan.Shots : @()) -Outputs @($shotPlan ? $shotPlan.Dir : @()) -Plugins $Layout.Plugins
    $shotsStopped = ($lua.Run -and $lua.Run.PSObject.Properties['CaptureStopped']) ? $lua.Run.CaptureStopped : $null
    $taken = Read-HarnessReportReadings -Facts $lua.Result -Plan $plan -Count (2 * $s.states.Count) -ProcessId $lua.Run.Pid
    $recorded = @(Get-ChildItem -LiteralPath $recordDir -Recurse -File -Force -ErrorAction SilentlyContinue)
    if ($recorded.Count) { return New-HarnessOutcome FAIL "$($recorded.Count) file(s) appeared in the record directory of the project: something was recorded" }
    if ($lua.Why) { return New-HarnessOutcome INCOMPLETE $lua.Why }
    $f = $lua.Result
    $bad = [Collections.Generic.List[string]]::new()
    $noEvidence = [Collections.Generic.List[string]]::new()
    foreach ($p in (Test-HarnessHostReadback -Facts $f -Block $s.block -Sr $s.sr -AnticipativeFx $af -RunFxWhenStopped $rfs -InformOfflineState $inform)) { $bad.Add($p) }
    foreach ($p in (Test-HarnessFxReport -Facts $f -Layout $Layout -Names $Ctx.Names -Plugins $Ctx.Config.Plugins -Reads $Reads -Gaps $noEvidence)) { $bad.Add($p) }
    if ($bad.Count) { return New-HarnessOutcome FAIL ($bad -join '; ') }
    $idents = @{ 'harness-block-probe' = $Ctx.ToolJsfx['harness-block-probe'].Ident; 'harness-feed' = $Ctx.ToolJsfx['harness-feed'].Ident }
    $gap = Test-HarnessTransportSetup -Facts $f -Scenario $s -Idents $idents -FxCount @($Layout.Tracks[$Job.track].Fx).Count
    $reportOnly = Get-HarnessPdcFacts $f '' $Layout $Ctx.Config.Plugins
    # A setup that leaves no evidence makes the readings of the states worthless; a latency only reported and not read
    # does not, so the states are still judged and it is added at the end (a FAIL stays FAIL)
    if ($gap.Count) { return New-HarnessOutcome INCOMPLETE ((@($gap) + @($noEvidence)) -join '; ') ($reportOnly.Count ? [ordered]@{ pdc = $reportOnly } : $null) }
    $perState = [Collections.Generic.List[object]]::new()
    $judged = for ($i = 0; $i -lt $s.states.Count; $i++) {
        $st = $s.states[$i]
        # Only a state that holds its windows open has its shortest hold read, and so in its facts
        $row = Read-HarnessTransportRow $f ($i + 1) -Held:((Get-HarnessTransportHoldMs $st.Windows) -gt 0)
        # Readings 2i+1 and 2i+2 of the reports were taken right before and after the state's window
        $readings = $plan.Count ? @{ Start = $taken[2 * $i]; End = $taken[2 * $i + 1] } : $null
        $stateShots = ($shotPlan -and @($shotPlan.Shots | Where-Object { $_.StateNo -eq $i + 1 }).Count) ? (Get-HarnessShotFacts -Plan $shotPlan -Facts $f -StateNo ($i + 1) -Stopped $shotsStopped) : $null
        $j = Test-HarnessTransportState -State $st -Row $row -HasFeed:($null -ne $s.feed) -Readings $readings -Shots $stateShots
        $one = [ordered]@{ name = $st.Name; transport = $st.Transport; arm = $st.Arm; monitor = $st.Monitor; windowSamples = $st.Samples; status = $j.Status; problems = @($j.Problems) }
        if ($row) { foreach ($p in $row.PSObject.Properties) { if ($null -ne $p.Value) { $one[$p.Name] = $p.Value } } }
        if ($null -ne $stateShots) { $one.shots = $stateShots }
        if ($readings) { $one.report = (Test-HarnessReportCriteria -Start $readings.Start -End $readings.End).Facts }
        $perState.Add($one)
        $j
    }
    $seen = [ordered]@{ track = $s.track; runFxWhenStopped = $rfs; runFxAfterStopMs = $f['cfg_runafterstop']; settleSamples = $f['settle']; feed = $feed; states = $perState.ToArray() }
    Get-HarnessGapOutcome (Get-HarnessOutcomeStatus @($judged | ForEach-Object { $_.Status })) (@($judged | ForEach-Object { $_.Line }) -join ' | ') $noEvidence $reportOnly $seen
}

# A driver step that never finishes: timeout and kill must both end as INCOMPLETE, with the process gone and every
# lock of the set free again. Returns INCOMPLETE when the watchdog did that; PASS (the hang ended by itself) or FAIL
# (process still alive though the launch says it is gone: the PID and its start time, since Windows hands out the number
# again once a process is gone) otherwise. A process the watchdog says it could not end is
# INCOMPLETE like every launch with StillRunning, and without the "free" text, so the negative case is not verified. A
# lock that is busy because another process took it right after ours was released cannot be told apart from ours not
# being released: that is INCOMPLETE without the "free" text as well.
function Invoke-HarnessHangScenario($Ctx, $s) {
    $lua = Invoke-HarnessLuaStep -Ctx $Ctx -Name $s.id -Step hang -TimeoutSec ([double]$s.timeoutSec) -KillAfterSec ([double]$s.killAfterSec) -Plugins @()
    if (-not $lua.Why) { return New-HarnessOutcome PASS 'the driver that should hang finished normally (the negative case did not take effect)' }
    if ($lua.Run.Status -in 'LockBusy', 'SkipMarker', 'Blocked') { return New-HarnessOutcome INCOMPLETE "$($lua.Why); the watchdog could not be checked" }
    if ($lua.Run.StillRunning) { return New-HarnessOutcome INCOMPLETE $lua.Why }
    if (@(Get-HarnessOwnProcessesLeft -Started $Ctx.Started.ToArray() | Where-Object { $_.Pid -eq $lua.Run.Pid }).Count) { return New-HarnessOutcome FAIL "process $($lua.Run.Pid) is still alive" }
    $busy = @()
    $deadline = (Get-Date).AddSeconds(20)
    do {
        $busy = @($Ctx.Locks | Where-Object { -not (Test-HarnessLockFree -FullName $_) })
        if ($busy.Count) { Start-Sleep -Milliseconds 500 }
    } while ($busy.Count -and (Get-Date) -lt $deadline)
    if ($busy.Count) { return New-HarnessOutcome INCOMPLETE "$($lua.Why); lock still busy 20 s after the process ended (held by another process, or not released): $($busy -join ', ')" }
    New-HarnessOutcome INCOMPLETE "$($lua.Why); the process has ended and the GUI locks are free"
}

$script:Handlers = @{
    render = ${function:Invoke-HarnessRenderScenario}; device = ${function:Invoke-HarnessDeviceScenario}; savereopen = ${function:Invoke-HarnessSaveReopenScenario}
    instances = ${function:Invoke-HarnessInstancesScenario}; transport = ${function:Invoke-HarnessTransportScenario}; hang = ${function:Invoke-HarnessHangScenario}
}

function Get-HarnessScenarioKinds { , @($script:Handlers.get_Keys() | Sort-Object) }

# The functions extension handlers get in Ctx.Api (see docs/EXTENDING.md).
function Get-HarnessApi {
    @{
        Outcome = ${function:New-HarnessOutcome}; NewRun = ${function:New-HarnessRun}; Render = ${function:Invoke-HarnessRender}; LuaStep = ${function:Invoke-HarnessLuaStep}
        Compare = ${function:Compare-HarnessWavFiles}; HostFailure = ${function:Get-HarnessHostFailure}; Layout = ${function:Get-HarnessLayout}; ScenarioLayout = ${function:Get-HarnessScenarioLayout}; Signal = ${function:Get-HarnessSignal}
        Reference = ${function:Get-HarnessReference}; HidePaths = ${function:Hide-HarnessPaths}; FxReport = ${function:Test-HarnessFxReport}; ParamReads = ${function:Get-HarnessParamReads}
        Judge = ${function:Invoke-HarnessCompare}; StateProof = ${function:Test-HarnessStateProof}; FxBlocks = ${function:Get-HarnessFxBlocks}
    }
}

# Runs one scenario of any kind; an exception inside a handler is INCOMPLETE (no conclusion), never PASS.
function Invoke-HarnessScenario {
    param([Parameter(Mandatory)]$Ctx, [Parameter(Mandatory)]$Scenario)
    if (-not $Ctx.Api) { $Ctx.Api = Get-HarnessApi }
    $handler = $script:Handlers[$Scenario.kind]
    $ext = $Ctx.Kinds.ContainsKey($Scenario.kind) ? $Ctx.Kinds[$Scenario.kind] : $null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $Ctx['Scenario'] = [string]$Scenario.id
    if (-not $handler -and -not $ext) { $o = New-HarnessOutcome INCOMPLETE "no handler for kind $($Scenario.kind)" }
    else {
        try {
            $gap = Get-HarnessSourceGap -Ctx $Ctx -Scenario $Scenario
            $o = $gap ? (New-HarnessOutcome INCOMPLETE $gap) : ($handler ? (& $handler $Ctx $Scenario) : (& $ext.Run $Ctx $Scenario))
            if ($null -eq $o -or $o.Status -cnotin 'PASS', 'FAIL', 'INCOMPLETE') { $o = New-HarnessOutcome INCOMPLETE "the handler of kind $($Scenario.kind) returned no valid outcome" }
        } catch { $o = New-HarnessOutcome INCOMPLETE "the scenario threw: $($_.Exception.Message -replace '\s+', ' ')" }
    }
    $Ctx['Scenario'] = ''
    $o | Add-Member -NotePropertyName Seconds -NotePropertyValue ([math]::Round($sw.Elapsed.TotalSeconds, 1)) -PassThru -Force
}

Export-ModuleMember -Function New-HarnessOutcome, Hide-HarnessPaths, Hide-HarnessFacts, New-HarnessContext, Set-HarnessAudioConfig, Invoke-HarnessLaunch, Get-HarnessHostFailure, Get-HarnessSignal,
    Get-HarnessLayout, Get-HarnessScenarioLayout, Get-HarnessPdcFacts, Get-HarnessRunFiles, Get-HarnessReferenceName, New-HarnessRun, Invoke-HarnessRender, Invoke-HarnessLuaStep, Get-HarnessParamReads, Test-HarnessParamValue, Test-HarnessFxReport, Get-HarnessReference,
    Get-HarnessScenarioKinds, Get-HarnessApi, Invoke-HarnessScenario, Get-HarnessSkipMarkerHit, Get-HarnessWorkrender, Test-HarnessStateProof, Invoke-HarnessCompare,
    Test-HarnessHostReadback, Test-HarnessReopenFacts, Get-HarnessRunAllOnStop, Get-HarnessVstFullState, Get-HarnessRenderGap, New-HarnessComparisonFacts, Get-HarnessOutcomeFact, Test-HarnessLaunchEnvironment, Test-HarnessLaunchCaptures
