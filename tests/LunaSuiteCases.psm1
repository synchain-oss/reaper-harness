# SPDX-License-Identifier: MIT
#
# Self-test cases of a whole run of the LUNA preview (src/LunaSuite.psm1, luna.ps1). No LUNA and no luna-tools: most runs
# answer in this process, a few start tests/FakeLunaTools.ps1 as luna-tools would be started.
# A real LUNA is out of reach of these cases. A run gets its program from Get-LunaProgram alone, which takes nothing but
# the pinned files of luna-tools, and no case has those: where Get-LunaProgram is not stood in for, the run is refused.
#   Get-LunaSuiteCases -Tmp <scratch> -RepoRoot <repository>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'Json', 'Locks', 'Wav', 'LunaSuite', 'LunaTools') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }

$script:Fake = Join-Path $PSScriptRoot 'FakeLunaTools.ps1'
$script:State = $null

# Sets functions of a module for one action (or a cmdlet it calls), and puts them back whatever happens
# (calls can be nested, so its variables have names nobody else uses: the action sees them)
function Invoke-WithStubs($Into, [Collections.IDictionary]$Replacing, [scriptblock]$Action) {
    $originals = @{}
    foreach ($Name in $Replacing.get_Keys()) { $originals[$Name] = & $Into { param($n) if (Test-Path "function:$n") { (Get-Item "function:$n").ScriptBlock } } $Name }
    $put = { param($n, $S) if ($S) { Set-Item "function:script:$n" $S } else { Remove-Item "function:$n" } }
    try {
        foreach ($Name in $Replacing.get_Keys()) { & $Into $put $Name $Replacing[$Name] }
        & $Action
    } finally { foreach ($Name in $Replacing.get_Keys()) { & $Into $put $Name $originals[$Name] } }
}

# An answer of Invoke-HarnessLunaTool, for the runs in this process
function New-Said([string]$Command, [hashtable]$Set = @{}, [hashtable]$Answer = @{}) {
    $fields = @{ lunaVersion = '3.1.3'; sdkVersion = '1.0.0' }
    if ($Command -ceq 'status') { $fields += @{ bufferSize = 512; sampleRate = 8000; sessions = 0; scratchSessions = 0; otherSessions = 0 } }
    foreach ($k in $Answer.get_Keys()) { $fields[$k] = $Answer[$k] }
    $said = [pscustomobject]@{ Exit = 0; Answer = $fields; Code = ''; Status = 'OK'; Why = ''; Stopped = ''; LeftBehind = $false }
    foreach ($k in $Set.get_Keys()) { $said.$k = $Set[$k] }
    if ($said.Code -and $said.Status -ceq 'OK') { $said.Status = 'INCOMPLETE' }
    if ($said.Status -cne 'OK' -and -not $said.Why) { $said.Why = "luna-tools ${Command}: said $($said.Code)" }
    $said
}

# luna-tools in this process. The scene of a run: status (the n-th answer, or the last one), plugins (LUNA id -> answer),
# exports (name -> what the plugins are taken for: a variant of Write-Export, or an answer), on (name -> run before it).
function Invoke-SceneTool($Tool, [string]$Command, $Options, [double]$TimeoutSec, [bool]$First) {
    $S = $script:State
    $Name = ($Command -ceq 'render') ? [IO.Path]::GetFileNameWithoutExtension($Options['Out']) : ($Command -ceq 'plugins') ? $Options['Id'] : ''
    $nth = @($S.Calls | Where-Object Command -CEQ $Command).Count
    $S.Calls.Add([pscustomobject]@{ Command = $Command; Name = $Name; Limit = $TimeoutSec; First = $First; Realtime = [bool]$Options['Realtime']; Inserts = @($Options['Inserts'] | Where-Object { $_ }); Wav = $Options['Wav']; Locked = $S.Locked })
    Write-Host "CALL $Command $Name"
    $Scene = $S.Scene
    if ($Scene['on'] -and $Scene['on'][$Name]) { & $Scene['on'][$Name] $Tool }
    if ($Command -ceq 'status') { $list = @($Scene['status']); if ($list) { return $list[[Math]::Min($nth, $list.Count - 1)] }; return New-Said status }
    if ($Command -ceq 'plugins') { if ($Scene['plugins'] -and $Scene['plugins'][$Name]) { return $Scene['plugins'][$Name] }; return New-Said plugins }
    $wish = $Scene['exports'] ? $Scene['exports'][$Name] : $null
    if ($wish -isnot [string] -and $wish) { if ($wish.LeftBehind) { $Tool.LeftBehind = $true }; if ($wish.Status -cne 'OK') { return $wish } }
    Write-Export $Options (($wish -is [string]) ? $wish : '')
    ($wish -and $wish -isnot [string]) ? $wish : (New-Said render)
}

# The export: the source, at half its level for every insert that is "half", then changed by the variant
function Write-Export($Options, [string]$Variant) {
    $key = "$(@($Options['Inserts']) -join ',')|$Variant|$((Get-Item -LiteralPath $Options['Wav']).Length)"
    if (-not $script:State.Files.ContainsKey($key)) {
        $data = Read-HarnessWav $Options['Wav']
        $samples = $data.Samples
        if (@($Options['Inserts']) -ccontains 'vst3-fx:half') { for ($i = 0; $i -lt $samples.Length; $i++) { $samples[$i] *= 0.5 } }
        switch ($Variant) {
            'silent' { [Array]::Clear($samples, 0, $samples.Length) }
            'drop' { [Array]::Clear($samples, 6000, 200) }
            'drop-later' { [Array]::Clear($samples, 12000, 200) }
            'drop-head' { [Array]::Clear($samples, 400, 200) }
            'only-head' { [Array]::Clear($samples, 8000, $samples.Length - 8000) }
            'short' { $samples = $samples[0..1599] }
        }
        Write-HarnessWav -Path $Options['Out'] -Rate $data.Rate -Channels $data.Channels -Format $data.Format -Samples $samples
        $script:State.Files[$key] = [IO.File]::ReadAllBytes($Options['Out'])
    } else { [IO.File]::WriteAllBytes($Options['Out'], $script:State.Files[$key]) }
}

# What of Needles stands in Text, as it is, with either slash and as JSON writes it
function Find-Leak([string]$Text, [string[]]$Needles) {
    @($Needles | Where-Object { $_ } | ForEach-Object { $_; $_.Replace('\', '/'); $_.Replace('/', '\'); $_.Replace('\', '\\') } | Where-Object { $Text.Contains($_, [StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
}

function Get-LunaSuiteCases([Parameter(Mandatory)][string]$Tmp, [Parameter(Mandatory)][string]$RepoRoot) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "luna run: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    # A case that needs Windows itself keeps its line elsewhere, and says there that it was not run for real
    $addWindows = { param($Label, $Bad, [scriptblock]$Check) & $add ($IsWindows ? $Label : "$Label (about Windows; not run for real on this platform)") $Bad ($IsWindows ? (& $Check) : $true) }
    $Module = Get-Module LunaSuite
    $dir = [IO.Directory]::CreateDirectory((Join-Path $Tmp 'luna-suite')).FullName
    $folder = { param([string]$Name) [IO.Directory]::CreateDirectory((Join-Path $dir $Name)).FullName }
    $sdk = & $folder 'sdk-place'; $tools = & $folder 'tools-place'; $build = & $folder 'build-place'; $vst3 = & $folder 'vst3-place'; $results = & $folder 'results-place'
    foreach ($root in $build, $vst3) {
        $null = [IO.Directory]::CreateDirectory((Join-Path $root 'Half.vst3/Contents/x86_64-win'))
        [IO.File]::WriteAllText((Join-Path $root 'Half.vst3/Contents/x86_64-win/Half.vst3'), 'binary of half')
        [IO.File]::WriteAllText((Join-Path $root 'Half.vst3/Contents/moduleinfo.json'), '{}')
        [IO.File]::WriteAllText((Join-Path $root 'Same.vst3'), 'binary of same')
    }
    $good = '{"schema":"luna-preview-1","source":{"seconds":1},"plugins":{"half":{"lunaId":"vst3-fx:half","bundle":"Half.vst3"},"same":{"lunaId":"vst3-fx:same","bundle":"Same.vst3"}},"checks":[' +
    '{"id":"changes","plugins":["half"],"expect":{"changedAtLeastDb":-40},"realtime":true},{"id":"null","plugins":["same"],"expect":{"same":true}}]}'
    $config = Join-Path $dir 'luna.json'
    [IO.File]::WriteAllText($config, $good)
    $configWith = { param([scriptblock]$Change)
        $raw = ConvertFrom-HarnessJson $good
        & $Change $raw
        $to = Join-Path $dir "luna-$([guid]::NewGuid().ToString('N')).json"
        [IO.File]::WriteAllText($to, (ConvertTo-HarnessJsonText $raw))
        $to }

    # A luna-tools of three files, with a lock file of its own: these files are compared in every call, by the real check
    $toolFile = Join-Path $tools 'src/a.mjs'
    $pinned = [pscustomobject]@{ Version = '0.2.0'; Commit = 'c' * 40; Files = [ordered]@{} }
    foreach ($rel in 'package.json', 'bin/luna-tools.mjs', 'src/a.mjs') {
        $null = [IO.Directory]::CreateDirectory((Split-Path (Join-Path $tools $rel)))
        [IO.File]::WriteAllText((Join-Path $tools $rel), "// no luna-tools: $rel`n")
        $pinned.Files[$rel] = Get-HarnessLunaFileHash (Join-Path $tools $rel)
    }

    $lockName = "Local\ReaperHarness-selftest-$PID-luna"
    $script:State = [pscustomobject]@{ Scene = @{}; Calls = [Collections.Generic.List[object]]::new(); Files = @{}; Locked = $false; LockNames = @(); Runs = 0; Errors = [Collections.Generic.List[string]]::new(); StartUtc = $null; ScreenAndFiles = [Text.StringBuilder]::new(); Scratch = '' }
    $State = $script:State
    $Answer = { param($Tool, $Command, $Options, $TimeoutSec, $First) $null = Assert-HarnessLunaTools -Directory $Tool.Directory -Lock $Tool.Lock; Invoke-SceneTool $Tool $Command $Options $TimeoutSec $First }
    $Stubs = @{
        'Test-HarnessWindows' = { $true }
        'Get-LunaProgram' = { [pscustomobject]@{ Node = 'no program'; Directory = $tools; Lock = $pinned } }.GetNewClosure()
        'Get-LunaStartUtc' = { $State.StartUtc }.GetNewClosure()
        'Get-LunaVst3Folder' = { $vst3 }.GetNewClosure()
        'Get-HarnessReaperProcessIds' = { }
        'Enter-HarnessLocks' = { param($Names, $TimeoutSeconds) $State.Locked = $true; $State.LockNames = $Names; 'held' }.GetNewClosure()
        'Exit-HarnessLocks' = { param($Lock) if ($Lock -ceq 'held') { $State.Locked = $false } }.GetNewClosure()
        'Get-HarnessToolVersion' = { @{ version = '0'; commit = $null } } # the real one reads the .git of this checkout
        'Invoke-HarnessLunaTool' = { param($Tool, $Command, $Options = @{}, $TimeoutSec, [switch]$First) & $Answer $Tool $Command $Options $TimeoutSec $First.IsPresent }.GetNewClosure()
    }
    if (-not $IsWindows) { # these are about Windows alone
        $Stubs['Get-HarnessFileIdentity'] = { param($Path) $Path }
        $Stubs['Assert-HarnessResultDir'] = { }
        $Stubs['Get-HarnessFileChangeUtc'] = { param($Path) (Get-Item -LiteralPath $Path -Force).LastWriteTimeUtc }
    }
    # One run: Scene as above, With over the parameters of the suite, Stub over the stand-ins ($null: the real function)
    $go = { param([hashtable]$Scene = @{}, [hashtable]$With = @{}, [hashtable]$Stub = @{})
        $State.Scene = $Scene; $State.Calls.Clear(); $State.Runs++; $State.LockNames = @(); $State.Locked = $false
        $State.StartUtc = [DateTime]::UtcNow.AddMinutes(1)
        $Params = @{ Config = $config; LunaTools = $tools; LunaSdk = $sdk; ResultDir = (Join-Path $results "run-$($State.Runs)"); PluginDir = $build }
        foreach ($k in $With.get_Keys()) { $Params[$k] = $With[$k] }
        $all = @{}
        foreach ($k in $Stubs.get_Keys()) { $all[$k] = $Stubs[$k] }
        foreach ($k in $Stub.get_Keys()) { if ($null -eq $Stub[$k]) { $all.Remove($k) } else { $all[$k] = $Stub[$k] } }
        $out = @(Invoke-WithStubs $Module $all { try { Invoke-HarnessLunaSuite @Params 6>&1 } catch { "THROWN $($_.Exception.Message)" } })
        $screen = @($out | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_ })
        $rest = @($out | Where-Object { $_ -isnot [Management.Automation.InformationRecord] })
        $made = @(if ($Params.ResultDir -and -not (Test-Path -LiteralPath $Params.ResultDir -PathType Leaf)) { Get-ChildItem -LiteralPath $Params.ResultDir -Recurse -File -Force -ErrorAction Ignore })
        $file = @($made | Where-Object Name -CEQ 'result.json')
        $json = ($file.Count -eq 1) ? (ConvertFrom-HarnessJson ([IO.File]::ReadAllText($file[0].FullName))) : $null
        foreach ($Line in $screen) { if ($Line -cnotlike 'CALL *') { $null = $State.ScreenAndFiles.AppendLine($Line) } }
        foreach ($f in $made | Where-Object Extension -In '.json', '.md') { $null = $State.ScreenAndFiles.AppendLine($f.Name).AppendLine([IO.File]::ReadAllText($f.FullName)) }
        # A run that is INCOMPLETE only for an error in a stand-in would prove nothing: the last case of the group looks at these
        if ($json -and "$($json['endedEarly']) $($json['rows'] | ForEach-Object { $_['detail'] })" -cmatch 'error of its own \(([^)]*)\)') { $State.Errors.Add($Matches[1]) }
        $status = @{}; $detail = @{}
        if ($json) { foreach ($row in $json['rows']) { $k = ($row['id'] ? "$($row['id']) " : '') + $row['kind']; $status[$k] = $row['status']; $detail[$k] = $row['detail'] } }
        [pscustomobject]@{
            Code = ($rest.Count -eq 1 -and $rest[0] -is [int]) ? $rest[0] : $null; Thrown = [string]($rest | Where-Object { $_ -is [string] } | Select-Object -First 1); Last = [string]($screen | Select-Object -Last 1); Screen = $screen -join "`n"
            Json = $json; Status = $status; Detail = $detail; Kept = @($made | Where-Object Extension -EQ '.wav' | ForEach-Object Name | Sort-Object); Files = @($made | ForEach-Object Name | Sort-Object)
            Exports = @($State.Calls | Where-Object Command -CEQ 'render' | ForEach-Object Name); Calls = $State.Calls.ToArray(); Released = -not $State.Locked; LockNames = $State.LockNames
        } }
    # The statuses of the rows named, one after the other
    $rows = { param($Run, [string[]]$Names) (@($Names | ForEach-Object { $Run.Status[$_] }) -join ' ') }
    $pending = { param($Run) @($Run.Detail.get_Values() -clike 'not carried out: *').Count }

    # ---- a run where everything is as it should be
    $r = & $go -With @{ AllowSound = $true }
    & $add 'every row PASS is exit code 0, PASS on the last line, and no export is kept' $false (
        $r.Code -eq 0 -and $r.Last -clike 'LUNA PREVIEW: PASS (12 passed, 0 failed, 0 incomplete, 0 not asked for)' -and $r.Json['verdict'] -ceq 'PASS' -and $r.Status.Count -eq 12 -and ($r.Files -join ' ') -ceq 'result.json summary.md')
    & $add 'the calls come in the order of the flow, LUNA is asked again at the end, and only the realtime exports are realtime' $false (
        (@($r.Calls | ForEach-Object { "$($_.Command) $($_.Name)".Trim() }) -join ', ') -ceq ('status, plugins vst3-fx:half, plugins vst3-fx:same, render control.offline.1, render control.offline.2, render check.changes.offline.1, render check.changes.offline.2, ' +
            'render check.null.offline.1, render check.null.offline.2, render control.realtime.1, render control.realtime.2, render check.changes.realtime.1, render check.changes.realtime.2, status') -and
        (@($r.Calls | Where-Object Realtime | ForEach-Object Name) -join ' ') -ceq 'control.realtime.1 control.realtime.2 check.changes.realtime.1 check.changes.realtime.2')
    & $add 'the exports have the plugins of their check, the controls none, and each kind of call its own time limit' $false (
        (@($r.Calls | Where-Object Command -CEQ 'render' | ForEach-Object { "$($_.Inserts -join '+')=$($_.Limit)" }) -join ' ') -ceq '=662 =662 vst3-fx:half=662 vst3-fx:half=662 vst3-fx:same=662 vst3-fx:same=662 =663 =663 vst3-fx:half=663 vst3-fx:half=663' -and
        -not @($r.Calls | Where-Object { $_.Command -cne 'render' -and $_.Limit -ne 300 }))
    & $add 'only the first status and the first export may end the run as SKIPPED or refused' $true ((@($r.Calls | Where-Object First | ForEach-Object { "$($_.Command) $($_.Name)" }) -join ', ') -ceq 'status , render control.offline.1')
    & $add 'the warning that LUNA will play comes before the first realtime export' $true ($r.Screen.IndexOf('[sound] LUNA now plays 4 times') -gt 0 -and $r.Screen.IndexOf('[sound]') -lt $r.Screen.IndexOf('CALL render control.realtime.1') -and $r.Screen.IndexOf('[sound]') -gt $r.Screen.IndexOf('CALL render check.null.offline.2'))
    & $add 'the result says what was run: tool, configuration, luna-tools, LUNA, installed bundles' $false (
        $r.Json['schema'] -ceq 'luna-preview-1' -and $r.Json['config']['name'] -ceq 'luna.json' -and $r.Json['config']['sha256'] -ceq (Get-FileHash -LiteralPath $config).Hash.ToLowerInvariant() -and $r.Json['lunaTools']['commit'] -ceq 'c' * 40 -and
        $r.Json['luna']['version'] -ceq '3.1.3' -and $r.Json['luna']['bufferSize'] -eq 512 -and $r.Json['luna']['sampleRate'] -eq 8000 -and $r.Json['allowSound'] -and $r.Json['rows'][0]['facts']['files'] -eq 2 -and $r.Json['rows'][0]['facts']['sha256'].Length -eq 16)
    & $add 'the GUI locks are held during every call, extra ones too, and released at the end' $true ($r.Released -and -not @($r.Calls | Where-Object { -not $_.Locked }) -and
        ((& $go -With @{ ExtraGuiLock = @('Local\Other-gui') }).LockNames -join ' ') -ceq 'Local\Other-gui Local\ReaperHarness-gui')
    $r = & $go
    & $add 'without -AllowSound nothing is exported in realtime; the row says so and does not count' $true (
        $r.Code -eq 0 -and $r.Last -clike 'LUNA PREVIEW: PASS (11 passed, 0 failed, 0 incomplete, 1 not asked for)' -and $r.Status['changes realtime'] -ceq 'not asked for' -and -not @($r.Calls | Where-Object Realtime) -and $r.Screen -cnotlike '*[[]sound]*')
    $dirs = @(1, 2, 3 | ForEach-Object { (& $go -With @{ ResultDir = (Join-Path $results 'shared') }).Code })
    & $add 'runs into the same directory never share or overwrite a result' $true (($dirs -join ' ') -ceq '0 0 0' -and @(Get-ChildItem -LiteralPath (Join-Path $results 'shared/luna-preview') -Directory).Count -eq 3)

    # Two that overlap: the second one starts and ends while the first one, which has its directory already, waits for the lock
    $both = Join-Path $results 'both'
    $enterReal = $Stubs['Enter-HarnessLocks']; $inner = [pscustomobject]@{ Code = $null }
    $other = { param($Names) if ($null -eq $inner.Code) { $inner.Code = 0; $mine = $State.Scene; $inner.Code = (& $go @{} @{ ResultDir = $both }).Code; $State.Scene = $mine; $State.Calls.Clear() }; & $enterReal $Names }.GetNewClosure()
    $r = & $go @{ exports = @{ 'check.null.offline.1' = 'drop'; 'check.null.offline.2' = 'drop' } } @{ ResultDir = $both } @{ 'Enter-HarnessLocks' = $other }
    $verdicts = @(Get-ChildItem -LiteralPath $both -Recurse -Filter 'result.json' | ForEach-Object { (ConvertFrom-HarnessJson ([IO.File]::ReadAllText($_.FullName)))['verdict'] } | Sort-Object)
    & $add 'two runs that overlap have a result of their own each: a FAIL is not replaced by the PASS of the other' $true ($r.Code -eq 1 -and $inner.Code -eq 0 -and ($verdicts -join ' ') -ceq 'FAIL PASS')
    $chosen = @(1..20 | ForEach-Object { & $Module { param($Base) New-LunaRunPath $Base } $both })
    & $add 'a directory that is not made yet is not chosen a second time in the same second' $true (@($chosen | Sort-Object -Unique).Count -eq 20)

    # A link from the directory for the results to somewhere else: nothing may be written there
    $elsewhere = & $folder 'elsewhere'
    $linkAt = { param([string]$ResultAt) $null = [IO.Directory]::CreateDirectory($ResultAt); $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $ResultAt 'luna-preview') -Value $elsewhere }.GetNewClosure()
    $linkedOne = Join-Path $results 'linked-1'; $linkedTwo = Join-Path $results 'linked-2'
    & $linkAt $linkedOne
    $r = & $go @{} @{ ResultDir = $linkedOne }
    $later = & $go @{} @{ ResultDir = $linkedTwo } @{ 'Enter-HarnessLocks' = { param($Names) & $linkAt $linkedTwo; & $enterReal $Names }.GetNewClosure() }
    & $add 'a luna-preview that is a link out of the directory for the results is refused, also one that came while waiting for the lock; nothing is written there' $true (
        $r.Thrown -clike 'THROWN REFUSED: luna-preview*is a link*' -and -not $r.Calls.Count -and $later.Thrown -clike 'THROWN REFUSED: luna-preview*is a link*' -and -not $later.Exports.Count -and $later.Released -and -not @([IO.Directory]::GetFileSystemEntries($elsewhere)).Count)
    foreach ($at in $linkedOne, $linkedTwo) { [IO.Directory]::Delete((Join-Path $at 'luna-preview')) }
    $r = & $go -Stub @{ 'Assert-HarnessResultDir' = { param($Path) if ((Split-Path -Leaf (Split-Path -Parent $Path)) -ceq 'luna-preview') { throw 'REFUSED: of the guard' } } }
    & $add 'the guard of -ResultDir looks at the directory of the run as well, before luna-tools is called' $true ($r.Thrown -ceq 'THROWN REFUSED: of the guard' -and -not $r.Calls.Count)

    # ---- what is refused or a usage error: 64, nothing written, luna-tools never called
    $file = Join-Path $dir 'a-file'; [IO.File]::WriteAllText($file, '')
    foreach ($row in @(
            @('no configuration', @{ Config = '' }, 'USAGE: -Config is required'), @('no luna-tools', @{ LunaTools = '' }, 'USAGE: -LunaTools is required'), @('no SDK', @{ LunaSdk = '' }, 'USAGE: -LunaSdk is required'), @('no directory for the results', @{ ResultDir = '' }, 'USAGE: -ResultDir is required')
            @('a configuration with a problem', @{ Config = (& $configWith { param($r) $r.source.seconds = 0 }) }, 'USAGE: config has 1 problem*'), @('an SDK directory that is not there', @{ LunaSdk = (Join-Path $dir 'none') }, 'USAGE: -LunaSdk is not a directory')
            @('the folder of the installed plugins as the build', @{ PluginDir = (Join-Path $vst3 '../vst3-place') }, 'USAGE: -PluginDir is the folder*'), @('a build without one of the bundles', @{ PluginDir = $sdk }, 'USAGE: -PluginDir holds no Half.vst3'), @('a file as the directory for the results', @{ ResultDir = $file }, 'USAGE: -ResultDir is a file'), @('the name of a lock that is none', @{ ExtraGuiLock = @('Global\x') }, 'USAGE: -ExtraGuiLock*'))) {
        $r = & $go -With $row[1]
        & $add "$($row[0]) is a usage error, and luna-tools is not called" $true ($r.Thrown -clike "THROWN $($row[2])" -and -not $r.Calls.Count -and -not $r.Files.Count)
    }
    $twin = & $folder 'twin-place'
    [IO.File]::WriteAllText((Join-Path $twin 'Same.vst3'), 'binary of same'); $null = [IO.Directory]::CreateDirectory((Join-Path $twin 'Half.vst3'))
    $twinSeen = @('the same', 'ERROR:5', 'another' | ForEach-Object { $seen = $_; & $go @{} @{ PluginDir = $twin } @{ 'Get-HarnessFileIdentity' = { param($Path) ($Path -ceq $vst3) ? 'the same' : ($Path -ceq $twin) ? $seen : 'some other' }.GetNewClosure() } })
    & $add 'the folder of the installed plugins in another spelling, or a folder that cannot be told from it, is no build' $true ($twinSeen[0].Thrown -clike 'THROWN USAGE: -PluginDir is the folder*' -and $twinSeen[1].Thrown -clike 'THROWN USAGE: -PluginDir is the folder*' -and -not $twinSeen[2].Thrown)
    $r = & $go -Stub @{ 'Test-HarnessWindows' = { $false } }
    & $add 'on another platform than Windows the preview refuses' $true ($r.Thrown -clike 'THROWN REFUSED: *Windows only*' -and -not $r.Calls.Count)
    $r = & $go -Stub @{ 'Get-LunaProgram' = $null }
    & $add "without its stand-in a run of this self-test is refused: it has no luna-tools ($($r.Thrown))" $true ($r.Thrown -clike 'THROWN REFUSED: -LunaTools is not luna-tools*' -and -not $r.Calls.Count -and -not $r.Files.Count)
    & $addWindows 'the default REAPER resource directory is refused for the results' $true { $r = & $go -With @{ ResultDir = (Join-Path (Get-HarnessDefaultCfgDir) 'luna') }; $r.Thrown -clike 'THROWN REFUSED: -ResultDir is the default REAPER*' -and -not $r.Calls.Count }
    $r = & $go @{ status = (New-Said status @{ Status = 'REFUSED'; Code = 'sdk_missing' }) }
    & $add 'an SDK that luna-tools does not accept is refused, without a result, and the locks are released' $true ($r.Thrown -clike 'THROWN REFUSED: luna-tools status: *' -and $r.Calls.Count -eq 1 -and -not $r.Files.Count -and $r.Released)

    # ---- SKIPPED as a whole: exit code 3, no rows, no export
    $marker = Join-Path $dir 'in-use.marker'; [IO.File]::WriteAllText($marker, '')
    $late = Join-Path $dir 'late.marker'
    $lockThenMarker = { param($Names) [IO.File]::WriteAllText($late, ''); 'held' }.GetNewClosure()
    foreach ($row in @(
            @('a skip marker', @{}, @{ SkipMarker = @($marker) }, @{}, 'skip marker present: in-use.marker*', 0), @('a skip marker that came while waiting for the lock', @{}, @{ SkipMarker = @($late) }, @{ 'Enter-HarnessLocks' = $lockThenMarker }, 'skip marker present: late.marker*', 0)
            @('a running REAPER', @{}, @{}, @{ 'Get-HarnessReaperProcessIds' = { 4 } }, 'a reaper.exe is running', 0), @('a LUNA that is not running', @{ status = (New-Said status @{ Status = 'SKIPPED'; Code = 'not_running' }) }, @{}, @{}, 'luna-tools status: *', 1)
            , @('a session open in LUNA', @{ status = (New-Said status @{} @{ sessions = 1; otherSessions = 1 }) }, @{}, @{}, 'a session is open in LUNA*', 1)
            , @('a session opened just before the first export', @{ exports = @{ 'control.offline.1' = (New-Said render @{ Status = 'SKIPPED'; Code = 'session_open' }) } }, @{}, @{}, 'luna-tools render: *', 4))) {
        $r = & $go $row[1] $row[2] $row[3]
        & $add "$($row[0]) skips the whole run ($($r.Last))" $true ($r.Code -eq 3 -and $r.Last -clike "LUNA PREVIEW: SKIPPED ($($row[4]))" -and $r.Calls.Count -eq $row[5] -and $r.Json['verdict'] -ceq 'SKIPPED' -and $r.Status.Count -eq 0 -and $r.Released)
    }

    & $add 'a skip marker and a running REAPER are seen before the lock is waited for' $true (-not (& $go -With @{ SkipMarker = @($marker) }).LockNames.Count -and -not (& $go -Stub @{ 'Get-HarnessReaperProcessIds' = { 4 } }).LockNames.Count)

    # ---- INCOMPLETE before anything could be judged: exit code 2, and every row says why
    foreach ($row in @(
            @('a GUI lock that is not to be had', @{}, @{ 'Enter-HarnessLocks' = { } }, '*GUI lock*', 0), @('an answer of LUNA that cannot be used', @{ status = (New-Said status @{ Status = 'INCOMPLETE'; Why = 'LUNA did not say whether a session is open' }) }, @{}, '*did not say*', 1)
            , @('a scratch session of an earlier run', @{ status = (New-Said status @{} @{ sessions = 1; scratchSessions = 1 }) }, @{}, '*luna-tools clean*', 1))) {
        $r = & $go $row[1] @{ AllowSound = $true } $row[2]
        & $add "$($row[0]) leaves every row INCOMPLETE, and nothing is created or cleaned" $true ($r.Code -eq 2 -and (& $pending $r) -eq 12 -and -not @($r.Detail.get_Values() -cnotlike $row[3]) -and $r.Calls.Count -eq $row[4] -and -not $r.Exports.Count -and $r.Released)
    }

    # ---- plugins: listed, installed, the build, LUNA newer than it
    $r = & $go @{ plugins = @{ 'vst3-fx:half' = (New-Said plugins @{ Code = 'plugin_not_listed'; Why = 'not listed' }) } } @{ AllowSound = $true }
    & $add 'a plugin LUNA does not list makes its checks INCOMPLETE without an export; the other check is judged' $true (
        $r.Code -eq 2 -and (& $rows $r 'changes load', 'changes compare', 'changes repeat', 'changes realtime', 'null load', 'null compare', 'null repeat', 'control', 'cleanup') -ceq 'INCOMPLETE INCOMPLETE INCOMPLETE INCOMPLETE PASS PASS PASS PASS PASS' -and $r.Detail['changes compare'] -clike '*half: not listed' -and -not ($r.Exports -clike '*changes*'))
    $r = & $go @{ plugins = @{ 'vst3-fx:half' = (New-Said plugins @{ Code = 'plugin_not_listed' }) } } @{ Config = (& $configWith { param($r) $r.checks[0].id = 'half' }) }
    & $add 'a check with the name of its plugin has rows of its own' $false ((& $rows $r 'half installed', 'half load', 'half realtime') -ceq 'PASS INCOMPLETE not asked for')
    $r = & $go @{ plugins = @{ 'vst3-fx:half' = (New-Said plugins @{ Code = 'disconnected' }) } }
    & $add 'any other error while the plugins are looked up ends the run' $true ($r.Code -eq 2 -and $r.Calls.Count -eq 2 -and (& $pending $r) -eq 11)
    $r = & $go @{ exports = @{ 'check.null.offline.1' = 'drop' } } @{ PluginDir = '' }
    & $add 'without -PluginDir the run is INCOMPLETE at best, but the checks are judged, FAIL included' $true (
        $r.Status['half installed'] -ceq 'INCOMPLETE' -and $r.Detail['half installed'] -clike '*which build was tested' -and $r.Status['changes compare'] -ceq 'PASS' -and $r.Status['null compare'] -ceq 'FAIL' -and (& $go @{} @{ PluginDir = '' }).Code -eq 2)
    $binary = Join-Path $vst3 'Half.vst3/Contents/x86_64-win/Half.vst3'
    $hold = { param([scriptblock]$Break, [scriptblock]$Mend, [hashtable]$Stub = @{}) try { & $Break; & $go @{} @{} $Stub } finally { & $Mend } }
    $write = { param([string]$Text) [IO.File]::WriteAllText($binary, $Text) }
    foreach ($row in @(
            @('another binary installed', { & $write 'binary of HALF' }, { & $write 'binary of half' }, '*not the build*'), @('a file too many installed', { [IO.File]::WriteAllText("$binary.pdb", '') }, { [IO.File]::Delete("$binary.pdb") }, '*not the build*')
            , @('no bundle installed', { [IO.Directory]::Move((Join-Path $vst3 'Half.vst3'), (Join-Path $dir 'away')) }, { [IO.Directory]::Move((Join-Path $dir 'away'), (Join-Path $vst3 'Half.vst3')) }, '*not installed*')
            , @('an installed bundle without a file', { [IO.Directory]::Move((Join-Path $vst3 'Half.vst3/Contents'), (Join-Path $dir 'away')) }, { [IO.Directory]::Move((Join-Path $dir 'away'), (Join-Path $vst3 'Half.vst3/Contents')) }, '*holds no file'))) {
        $r = & $hold $row[1] $row[2]
        & $add "$($row[0]) is INCOMPLETE, and the checks of that plugin are not carried out" $true ($r.Code -eq 2 -and $r.Detail['half installed'] -clike $row[3] -and (& $rows $r 'half installed', 'changes compare', 'same installed', 'null compare') -ceq 'INCOMPLETE INCOMPLETE PASS PASS' -and -not ($r.Exports -clike '*changes*'))
    }
    # Installed in the folder of a vendor below the VST3 folder, which is where most installers put it
    $vendor = Join-Path $vst3 'My Company/Audio'; $top = Join-Path $vst3 'Half.vst3'
    $move = { $null = [IO.Directory]::CreateDirectory($vendor); [IO.Directory]::Move($top, (Join-Path $vendor 'Half.vst3')) }
    $moveBack = { [IO.Directory]::Move((Join-Path $vendor 'Half.vst3'), $top); [IO.Directory]::Delete((Join-Path $vst3 'My Company'), $true) }
    $r = & $hold $move $moveBack
    & $add 'a bundle in the folder of a vendor below the VST3 folder is found and compared' $false ($r.Code -eq 0 -and $r.Status['half installed'] -ceq 'PASS')
    $r = & $hold { & $move; [IO.File]::WriteAllText((Join-Path $vendor 'Half.vst3/Contents/moduleinfo.json'), '{ }') } { [IO.File]::WriteAllText((Join-Path $vendor 'Half.vst3/Contents/moduleinfo.json'), '{}'); & $moveBack }
    & $add 'another build there is found out as well' $true ($r.Code -eq 2 -and $r.Detail['half installed'] -clike '*not the build*')
    $r = & $hold { $null = [IO.Directory]::CreateDirectory((Join-Path $vendor 'Half.vst3')) } { [IO.Directory]::Delete((Join-Path $vst3 'My Company'), $true) }
    & $add 'a bundle that is installed twice is INCOMPLETE: nobody knows which one LUNA uses' $true ($r.Code -eq 2 -and $r.Detail['half installed'] -clike 'it is installed 2 times*' -and $r.Status['changes compare'] -ceq 'INCOMPLETE')
    $r = & $hold { $null = [IO.Directory]::CreateDirectory((Join-Path $vst3 'Suite.vst3/Contents/Half.vst3')); $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path (Join-Path $vst3 'Linked') -Value $build } { [IO.Directory]::Delete((Join-Path $vst3 'Linked')); [IO.Directory]::Delete((Join-Path $vst3 'Suite.vst3'), $true) }
    & $add 'one inside another bundle, or behind a link, is not taken for an installed one' $false ($r.Code -eq 0)
    try { & $move; [IO.File]::Copy((Join-Path $vst3 'Same.vst3'), (Join-Path $vendor 'Same.vst3')); $r = & $go @{} @{ PluginDir = $vendor } } finally { & $moveBack }
    & $add 'a folder below the VST3 folder is no build either' $true ($r.Thrown -clike 'THROWN USAGE: -PluginDir is the folder*' -and -not $r.Calls.Count)
    # What a machine rarely does, stood in for: a folder that cannot be listed, a time that cannot be read
    foreach ($row in @(@('a bundle that cannot be listed', @{ 'Get-HarnessTreeScan' = { [pscustomobject]@{ Link = ''; Unreadable = 'x'; Files = @{ x = 1 } } } }, '*cannot be read, or holds no file'), @('a folder below the VST3 folder that cannot be listed', @{ 'Find-LunaInstalled' = { throw [UnauthorizedAccessException]::new('LEAK') } }, 'the VST3 folder*cannot be listed*'),
            @('a time of change that cannot be read', @{ 'Get-HarnessFileChangeUtc' = { param($Path) ($Path -clike '*x86_64-win') ? $null : [DateTime]::UtcNow.AddDays(-1) } }, 'it could not be found out*'))) {
        $r = & $go -Stub $row[1]
        & $add "$($row[0]) is INCOMPLETE" $true ($r.Code -eq 2 -and $r.Detail['half installed'] -clike $row[2] -and $r.Status['changes compare'] -ceq 'INCOMPLETE')
    }
    & $addWindows 'the time of change of a file that is not there is none' $true { $null -eq (Get-HarnessFileChangeUtc (Join-Path $dir 'none')) -and (Get-HarnessFileChangeUtc $config) -gt [DateTime]::UtcNow.AddHours(-1) }
    # An ID of LUNA that ends with a class ID, and a bundle that says which classes it has
    $classA = '0123456789ABCDEF0123456789ABCDEF'; $classB = 'FEDCBA9876543210FEDCBA9876543210'
    $says = { param([string]$Text) foreach ($root in $build, $vst3) { $at = Join-Path $root 'Half.vst3/Contents/Resources'; if ($Text) { $null = [IO.Directory]::CreateDirectory($at); [IO.File]::WriteAllText((Join-Path $at 'moduleinfo.json'), $Text) } elseif (Test-Path -LiteralPath $at) { [IO.Directory]::Delete($at, $true) } } }
    $classes = '{"Name":"Half","Version":"1","Factory Info":{"Vendor":"My Company"},"Classes":[{"CID":"' + $classA + '","Category":"Audio Module Class","Name":"Half"}]}'
    $withClass = { param([string]$Class) & $configWith { param($r) $r.plugins.half.lunaId = "com.my-company.vst3.$Class" }.GetNewClosure() }
    try {
        & $says $classes
        $right = & $go @{} @{ Config = (& $withClass $classA.ToLowerInvariant()) }; $wrong = & $go @{} @{ Config = (& $withClass $classB) }
        & $says 'no JSON'; $unread = & $go @{} @{ Config = (& $withClass $classA) }
    } finally { & $says '' }
    $silentOne = & $go @{} @{ Config = (& $withClass $classB) }
    & $add 'a lunaId whose class ID is not in the moduleinfo.json of the bundle is another plugin: INCOMPLETE; so is a moduleinfo.json that cannot be read' $true ($wrong.Code -eq 2 -and $wrong.Detail['half installed'] -clike 'its lunaId is another plugin*' -and $wrong.Status['changes load'] -ceq 'INCOMPLETE' -and $unread.Detail['half installed'] -clike 'its moduleinfo.json cannot be read*')
    & $add 'one that is there is fine, in either case of its letters, and so is a bundle that does not say its classes' $false ($right.Status['half installed'] -ceq 'PASS' -and $silentOne.Status['half installed'] -ceq 'PASS')
    $linked = Join-Path $build 'Half.vst3/Contents/linked'
    $r = & $hold { $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $linked -Value $sdk } { [IO.Directory]::Delete($linked) }
    & $add 'a link in a bundle is INCOMPLETE and not followed' $true ($r.Detail['half installed'] -clike 'the build holds a link (Half.vst3/Contents/linked)' -and $r.Status['changes load'] -ceq 'INCOMPLETE')
    foreach ($row in @(@('was started before the plugin was installed', { [DateTime]::UtcNow.AddDays(-1) }, 'the plugin or the VST3 folder was changed after LUNA was started*'), @('has a start time nobody can read', { $null }, 'it could not be found out*'))) {
        $r = & $go -Stub @{ 'Get-LunaStartUtc' = $row[1] }
        & $add "a LUNA that $($row[0]) is INCOMPLETE" $true ($r.Code -eq 2 -and $r.Detail['half installed'] -clike $row[2] -and $r.Status['changes compare'] -ceq 'INCOMPLETE')
    }
    # Ways to put another build in the place of the installed one that leave the times of the file old. On a volume with
    # short names Windows even gives the new file the time of creation of the one that was there
    $target = Join-Path $vst3 'Same.vst3'; $source = Join-Path $build 'Same.vst3'; $half = Join-Path $vst3 'Half.vst3'; $inner = Join-Path $build 'Half.vst3/Contents/x86_64-win/Half.vst3'
    $swapped = { param([scriptblock]$Swap)
        foreach ($f in $source, $target, $inner, $binary) { [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddDays(-30)); [IO.File]::SetCreationTimeUtc($f, [DateTime]::UtcNow.AddDays(-30)) }
        Start-Sleep -Milliseconds 50
        $between = [DateTime]::UtcNow
        Start-Sleep -Milliseconds 50
        & $Swap
        (& $go -Stub @{ 'Get-LunaStartUtc' = { $between }.GetNewClosure() }).Detail }
    $anew = { param([string]$FromFile, [string]$ToFile) [IO.File]::Move($ToFile, "$ToFile.old"); [IO.File]::Copy($FromFile, $ToFile); [IO.File]::Delete("$ToFile.old") }
    $changedLater = 'the plugin or the VST3 folder was changed after LUNA was started*'; $still = 'what is installed is the build*'
    & $addWindows 'a plugin that is one file, moved away and copied anew, is seen as new by the VST3 folder' $true { (& $swapped { & $anew $source $target })['same installed'] -clike $changedLater }
    & $addWindows 'a file in a bundle, moved away and copied anew, is seen as new by its directory, and only for that bundle' $true { $seen = & $swapped { & $anew $inner $binary }; $seen['half installed'] -clike $changedLater -and $seen['same installed'] -clike $still }
    & $addWindows 'a file written in place is seen as new, though its time of writing was set back' $true { (& $swapped { [IO.File]::WriteAllText($target, 'binary of same'); [IO.File]::SetLastWriteTimeUtc($target, [DateTime]::UtcNow.AddDays(-30)) })['same installed'] -clike $changedLater }
    & $addWindows 'a bundle that had one file more at its top when LUNA was started is seen as changed' $true { [IO.File]::WriteAllText("$half/more.txt", ''); $seen = & $swapped { [IO.File]::Delete("$half/more.txt") }; $seen['half installed'] -clike $changedLater -and $seen['same installed'] -clike $still }
    & $addWindows 'an old bundle renamed into the place is seen as new' $true { (& $swapped { [IO.Directory]::Move($half, "$half.old"); [IO.Directory]::Move("$half.old", $half) })['half installed'] -clike $changedLater }
    & $addWindows 'nothing touched since LUNA was started is not seen as new' $false { $seen = & $swapped { }; $seen['same installed'] -clike $still -and $seen['half installed'] -clike $still }
    $unsure = Invoke-WithStubs $Module @{ 'Get-Process' = { [pscustomobject]@{ Id = 1 }; [pscustomobject]@{ Id = 2 } }; 'Get-HarnessProcessStartUtc' = { param($Process) ($Process.Id -eq 1) ? [DateTime]::UtcNow : $null } } { & $Module { Get-LunaStartUtc } }
    & $add 'when one process of LUNA does not say when it was started, no other one answers for it' $true ($null -eq $unsure)
    & $addWindows 'the start of a process is read by its name, the oldest one counts, and none is no time' $false {
        $mine = [Diagnostics.Process]::GetCurrentProcess()
        $none = Invoke-WithStubs $Module @{ 'Get-Process' = { } } { & $Module { Get-LunaStartUtc } }
        $two = Invoke-WithStubs $Module @{ 'Get-Process' = { $mine; [pscustomobject]@{ Id = 0 } }.GetNewClosure(); 'Get-HarnessProcessStartUtc' = { param($Process) ($Process.Id) ? $mine.StartTime.ToUniversalTime() : $mine.StartTime.ToUniversalTime().AddHours(-1) }.GetNewClosure() } { & $Module { Get-LunaStartUtc } }
        $null -eq $none -and $two -eq $mine.StartTime.ToUniversalTime().AddHours(-1) }

    # ---- the control and the counter-examples
    foreach ($row in @(@('that differ', @{ 'control.offline.2' = 'drop' }, '*differ*'), @('that are silent', @{ 'control.offline.1' = 'silent'; 'control.offline.2' = 'silent' }, '*silent*'), @('of which one failed', @{ 'control.offline.2' = (New-Said render @{ Code = 'render_failed' }) }, '*render_failed'), @('that hold only a part of the source', @{ 'control.offline.1' = 'short'; 'control.offline.2' = 'short' }, 'the exports are 0.1 s long, the source has 1 s'))) {
        $r = & $go @{ exports = $row[1] }
        & $add "two exports without a plugin $($row[0]) are no control: every check is INCOMPLETE and not exported" $true ($r.Code -eq 2 -and $r.Detail['control'] -clike $row[2] -and (& $rows $r 'control', 'counter-examples', 'changes compare', 'null compare') -ceq 'INCOMPLETE INCOMPLETE INCOMPLETE INCOMPLETE' -and $r.Exports.Count -eq 2)
    }
    $readWav = Get-Command Read-HarnessWav; $writeWav = Get-Command Write-HarnessWav # a closure does not see the modules of this file
    foreach ($row in @(@('shifted', 'quieter'), @('quieter', 'shifted'))) {
        $kind, $other = $row
        $lame = { param($Control, $Into) $made = [ordered]@{}; foreach ($n in 'shifted', 'quieter') { $made[$n] = Join-Path $Into "counter-$n.wav" }; [IO.File]::Copy($Control, $made[$kind]); $d = & $readWav $Control
            $S = [double[]]::new($d.Samples.Length); if ($other -ceq 'shifted') { [Array]::Copy($d.Samples, 0, $S, 2, $S.Length - 2) } else { for ($i = 0; $i -lt $S.Length; $i++) { $S[$i] = 0.5 * $d.Samples[$i] } }
            & $writeWav -Path $made[$other] -Rate $d.Rate -Channels $d.Channels -Format $d.Format -Samples $S; $made }.GetNewClosure()
        $lameHere = { param($Control, $Into) & $lame $Control $Into }.GetNewClosure()
        $r = & $go -Stub @{ 'New-HarnessLunaCounterExamples' = $lameHere }
        & $add "a $kind counter-example that is not judged as different makes every check INCOMPLETE" $true ($r.Code -eq 2 -and (& $rows $r 'control', 'counter-examples', 'changes compare', 'null compare') -ceq 'PASS INCOMPLETE INCOMPLETE INCOMPLETE' -and $r.Exports.Count -eq 2 -and $r.Json['endedEarly'] -clike 'a counter-example was not judged*')
    }

    # ---- the checks
    $r = & $go @{ exports = @{ 'check.null.offline.1' = 'drop'; 'check.null.offline.2' = 'drop' } }
    & $add 'an export that is not as expected is FAIL and exit code 1; only what its row needs is kept' $true (
        $r.Code -eq 1 -and $r.Last -clike 'LUNA PREVIEW: FAIL (10 passed, 1 failed, *' -and (& $rows $r 'null load', 'null compare', 'null repeat') -ceq 'PASS FAIL PASS' -and ($r.Kept -join ' ') -ceq 'check.null.offline.1.wav control.offline.1.wav' -and
        (@($r.Json['rows'] | Where-Object { $_['exports'].Count } | ForEach-Object { "$($_['id']) $($_['kind']): $($_['exports'] -join ' ')" }) -join '|') -ceq 'null compare: control.offline.1.wav check.null.offline.1.wav')
    $r = & $go @{ exports = @{ 'check.null.offline.2' = 'drop' } }
    & $add 'two exports of a check that differ are FAIL' $true ($r.Code -eq 1 -and (& $rows $r 'null compare', 'null repeat') -ceq 'PASS FAIL')
    $loose = & $configWith { param($r) foreach ($c in $r.checks) { $c.repeatIdentical = $false } }
    $r = & $go @{ exports = @{ 'check.changes.offline.2' = 'drop' } } @{ Config = $loose }
    & $add 'with repeatIdentical: false there is no such row, and two exports that differ are fine when both are as expected' $false ($r.Code -eq 0 -and -not $r.Status.ContainsKey('changes repeat') -and -not $r.Status.ContainsKey('null repeat'))
    foreach ($row in @(@('silent', 'changes', 'silent', '*is silent*'), @('not as expected', 'null', 'drop', '*not identical*'))) {
        $r = & $go @{ exports = @{ "check.$($row[1]).offline.2" = $row[2] } } @{ Config = $loose }
        & $add "without a repeat row a second export that is $($row[0]) is FAIL, and it is the one that is kept" $true ($r.Code -eq 1 -and $r.Status["$($row[1]) compare"] -ceq 'FAIL' -and $r.Detail["$($row[1]) compare"] -clike "the second export: $($row[3])" -and ($r.Kept -join ' ') -ceq "check.$($row[1]).offline.2.wav control.offline.1.wav")
    }
    $mute = @{ 'check.changes.offline.1' = 'silent'; 'check.changes.offline.2' = 'silent' }
    & $add 'a silent export is FAIL where a change is expected, and PASS only with silent: true' $true ((& $go @{ exports = $mute }).Status['changes compare'] -ceq 'FAIL' -and (& $go @{ exports = $mute } @{ Config = (& $configWith { param($r) $r.checks[0].silent = $true }) }).Status['changes compare'] -ceq 'PASS')
    $failed = New-Said render @{ Code = 'plugin_load_failed' }
    $r = & $go @{ exports = @{ 'check.changes.offline.1' = $failed; 'check.changes.offline.2' = $failed } } @{ AllowSound = $true }
    & $add 'a plugin LUNA cannot load makes the rows of its check INCOMPLETE; the next check goes on, and nothing is played' $true ($r.Code -eq 2 -and (& $rows $r 'changes load', 'changes compare', 'changes repeat', 'changes realtime', 'null compare', 'cleanup') -ceq 'INCOMPLETE INCOMPLETE INCOMPLETE INCOMPLETE PASS PASS' -and -not @($r.Calls | Where-Object Realtime))
    $r = & $go @{ exports = @{ 'check.changes.offline.2' = $failed } }
    & $add 'when only the second export fails the first one is still judged' $true ((& $rows $r 'changes load', 'changes compare', 'changes repeat') -ceq 'INCOMPLETE PASS INCOMPLETE')
    foreach ($code in 'plugin_load_failed', 'plugin_load_timeout', 'render_failed', 'render_file_missing') {
        $r = & $go @{ exports = @{ 'check.changes.offline.1' = (New-Said render @{ Code = $code }) } }
        & $add "after $code the next export is made, and only this check has no verdict" $false ($r.Code -eq 2 -and $r.Exports.Count -eq 6 -and (& $rows $r 'changes load', 'changes compare', 'changes repeat', 'null compare', 'cleanup') -ceq 'INCOMPLETE INCOMPLETE INCOMPLETE PASS PASS')
    }
    foreach ($code in 'disconnected', 'session_open', 'luna_error', 'unknown', 'import_failed', 'session_gone', 'no_effect', 'internal', 'interrupted') {
        $r = & $go @{ exports = @{ 'check.changes.offline.2' = (New-Said render @{ Code = $code }) } }
        & $add "after $code in the middle nothing more is exported, and what was not judged is INCOMPLETE" $true ($r.Code -eq 2 -and $r.Exports.Count -eq 4 -and (& $rows $r 'control', 'changes load', 'null compare') -ceq 'PASS INCOMPLETE INCOMPLETE' -and $r.Detail['null compare'] -clike "not carried out: *said $code")
    }

    # ---- realtime: every line of the table in docs/LUNA.md
    foreach ($row in @(
            @('neither control as offline', @{ 'control.realtime.1' = 'drop'; 'control.realtime.2' = 'drop-later' }, 'INCOMPLETE', 2, $true), @('the first run as offline, whatever the second', @{ 'check.changes.realtime.2' = 'drop' }, 'PASS', 0, $false)
            @('only the second run as offline', @{ 'check.changes.realtime.1' = 'drop' }, 'INCOMPLETE', 2, $true), @('both runs different, and from each other', @{ 'check.changes.realtime.1' = 'drop'; 'check.changes.realtime.2' = 'drop-later' }, 'INCOMPLETE', 2, $true)
            , @('both runs different in the same way, both controls good', @{ 'check.changes.realtime.1' = 'drop'; 'check.changes.realtime.2' = 'drop' }, 'FAIL', 1, $true)
            , @('both runs different in the same way, one control good', @{ 'control.realtime.2' = 'drop-later'; 'check.changes.realtime.1' = 'drop'; 'check.changes.realtime.2' = 'drop' }, 'INCOMPLETE', 2, $true)
            , @('one control good, the first run as offline', @{ 'control.realtime.1' = 'drop' }, 'PASS', 0, $false))) {
        $r = & $go @{ exports = $row[1] } @{ AllowSound = $true }
        & $add "realtime, $($row[0]): $($row[2])" $row[4] ($r.Status['changes realtime'] -ceq $row[2] -and $r.Code -eq $row[3] -and $r.Exports.Count -eq 10 -and (($r.Kept.Count -eq 0) -eq ($row[2] -ceq 'PASS')))
    }
    $head = @{ 'check.changes.realtime.1' = 'drop-head'; 'check.changes.realtime.2' = 'drop-head' }
    $r = & $go @{ exports = $head } @{ AllowSound = $true; Config = (& $configWith { param($r) $r.checks[0].realtimeHeadSec = 0.1 }) }
    & $add 'realtimeHeadSec leaves out the start and reports its greatest difference; without it the same start is FAIL' $true ($r.Status['changes realtime'] -ceq 'PASS' -and $r.Detail['changes realtime'] -clike '*the first 0.1 s were not compared, greatest difference there -*' -and (& $go @{ exports = $head } @{ AllowSound = $true }).Status['changes realtime'] -ceq 'FAIL')
    $twice = @{ 'check.changes.offline.2' = 'drop-later'; 'check.changes.realtime.1' = 'drop'; 'check.changes.realtime.2' = 'drop' }
    $r = & $go @{ exports = $twice } @{ AllowSound = $true; Config = $loose }; $strict = & $go @{ exports = $twice } @{ AllowSound = $true }
    & $add 'realtime exports that differ from an offline one that is not the same twice are INCOMPLETE, with a repeat row and without' $true ($r.Code -eq 2 -and $r.Status['changes realtime'] -ceq 'INCOMPLETE' -and $strict.Status['changes realtime'] -ceq 'INCOMPLETE' -and $strict.Status['changes repeat'] -ceq 'FAIL')
    $start = @{}; foreach ($n in 'offline.1', 'offline.2', 'realtime.1', 'realtime.2') { $start["check.changes.$n"] = 'only-head' }
    $r = & $go @{ exports = $start } @{ AllowSound = $true; Config = (& $configWith { param($r) $r.checks[0].realtimeHeadSec = 0.5 }) }
    & $add 'a realtime row is INCOMPLETE when only silence is left after the skipped head' $true ($r.Code -eq 2 -and $r.Status['changes compare'] -ceq 'PASS' -and $r.Status['changes realtime'] -ceq 'INCOMPLETE' -and $r.Detail['changes realtime'] -clike '*silent in both*')
    foreach ($n in @($start.get_Keys())) { $start[$n] = 'silent' }
    & $add 'a check that says its export is silent has a realtime export that is silent too' $false ((& $go @{ exports = $start } @{ AllowSound = $true; Config = (& $configWith { param($r) $r.checks[0].silent = $true }) }).Code -eq 0)
    $r = & $go @{ exports = @{ 'control.realtime.2' = (New-Said render @{ Code = 'render_failed' }) } } @{ AllowSound = $true }
    & $add 'a realtime control that failed is INCOMPLETE, and the plugin is not played for nothing' $true ($r.Status['changes realtime'] -ceq 'INCOMPLETE' -and $r.Detail['changes realtime'] -clike 'an export is missing: *' -and $r.Exports[-1] -ceq 'control.realtime.2' -and $r.Status['changes compare'] -ceq 'PASS')

    # ---- the end: what may be left, and a LUNA that changed
    $r = & $go @{ exports = @{ 'check.changes.offline.1' = (New-Said render @{ LeftBehind = $true }) } }
    & $add 'a session left behind ends the run, is INCOMPLETE whatever the export says, and names the command for it without a local path' $true (
        $r.Code -eq 2 -and $r.Exports.Count -eq 3 -and $r.Status['cleanup'] -ceq 'INCOMPLETE' -and $r.Detail['cleanup'] -cmatch 'in PowerShell, in the directory of luna-tools: node bin/luna-tools\.mjs clean --sdk <.*?> --scratch-dir "\$\(\[IO\.Path\]::GetTempPath\(\)\)reaper-harness-luna-[0-9a-f]{32}"\z' -and -not @($r.Calls | Where-Object { $_.Command -cnotin 'status', 'plugins', 'render' }))
    $r = & $go @{ on = @{ 'check.null.offline.2' = { param($Tool) $State.Scratch = $Tool.ScratchDir; $null = [IO.Directory]::CreateDirectory((Join-Path $Tool.ScratchDir 'left')) } } }
    & $add 'a file or directory left in the scratch directory is INCOMPLETE, and stays where it is' $true ($r.Code -eq 2 -and $r.Status['cleanup'] -ceq 'INCOMPLETE' -and $r.Detail['cleanup'] -clike '*clean --sdk*' -and (Test-Path -LiteralPath (Join-Path $State.Scratch 'left')))
    $tidy = { if ($State.Scratch) { [IO.Directory]::Delete((Join-Path $State.Scratch 'left')); [IO.Directory]::Delete($State.Scratch); $State.Scratch = '' } }
    & $tidy
    $r = & $go @{ on = @{ 'control.offline.1' = { param($Tool) $State.Scratch = $Tool.ScratchDir; $null = [IO.Directory]::CreateDirectory((Join-Path $Tool.ScratchDir 'left')) } }; exports = @{ 'control.offline.1' = (New-Said render @{ Status = 'SKIPPED'; Code = 'session_open' }) } }
    & $tidy
    & $add 'a run that would be SKIPPED is INCOMPLETE when it left something behind' $true ($r.Code -eq 2 -and $r.Status['cleanup'] -ceq 'INCOMPLETE' -and $r.Status.Count -eq 12)
    # The files of luna-tools: changed while the run waits for the lock, and between two calls
    $toolText = [IO.File]::ReadAllText($toolFile)
    $edit = { [IO.File]::WriteAllText($toolFile, '// changed') }.GetNewClosure()
    try { $r = & $go -Stub @{ 'Enter-HarnessLocks' = { param($Names) & $edit; & $enterReal $Names }.GetNewClosure() } } finally { [IO.File]::WriteAllText($toolFile, $toolText) }
    & $add 'luna-tools changed while the run waited for the lock: INCOMPLETE, and it is never called' $true ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Detail['control'] -clike 'not carried out: the files of luna-tools changed during the run: *src/a.mjs differs')
    try { $r = & $go @{ on = @{ 'check.changes.offline.1' = $edit } } } finally { [IO.File]::WriteAllText($toolFile, $toolText) }
    & $add 'luna-tools changed between two calls: it is not called again, and the run is INCOMPLETE' $true ($r.Code -eq 2 -and $r.Calls[-1].Name -ceq 'check.changes.offline.1' -and $r.Detail['null compare'] -clike '*src/a.mjs differs' -and $r.Detail['cleanup'] -clike 'what is open in LUNA at the end is not known: the files of luna-tools changed*')
    $looped = Join-Path $dir 'looped place'
    $r = & $go @{ on = @{ 'check.changes.offline.1' = { throw [System.InvalidOperationException]::new("REFUSED: links nested too deep: $looped") }.GetNewClosure() } }
    & $add 'files of luna-tools that could not be looked at are not said to have changed, and the reason is told without the path in it' $true ($r.Code -eq 2 -and $r.Detail['null compare'] -clike 'not carried out: the files of luna-tools could not be checked again: links nested too deep: <path>*' -and -not (Find-Leak "$($r.Screen)$(ConvertTo-HarnessJsonText $r.Json)" $looped))
    $start = New-Said status
    foreach ($row in @(
            @('a scratch session still open at the end', (New-Said status @{} @{ sessions = 1; scratchSessions = 1 }), '*clean --sdk*'), @('another version of LUNA at the end', (New-Said status @{} @{ lunaVersion = '3.1.4' }), '*another version*'), @('a LUNA that does not answer at the end', (New-Said status @{ Code = 'not_running' }), '*not known*'), @('a LUNA that does not say its version at the end', (New-Said status @{} @{ lunaVersion = $null }), 'LUNA did not say its version*'))) {
        $r = & $go @{ status = @($start, $row[1]) }
        & $add "$($row[0]) is INCOMPLETE; what was judged stays" $true ($r.Code -eq 2 -and $r.Status['cleanup'] -ceq 'INCOMPLETE' -and $r.Detail['cleanup'] -clike $row[2] -and $r.Status['null compare'] -ceq 'PASS')
    }
    $r = & $go @{ status = (New-Said status @{} @{ lunaVersion = $null }) }
    & $add 'a LUNA that says its version neither at the start nor at the end is not the same version' $true ($r.Code -eq 2 -and $r.Detail['cleanup'] -clike 'LUNA did not say its version*' -and $null -eq $r.Json['luna']['version'])
    $lookReal = & $Module { (Get-Item function:Invoke-LunaLastLook).ScriptBlock }
    $r = & $hold { } { & $write 'binary of half' } @{ 'Invoke-LunaLastLook' = { param($Run) [IO.File]::WriteAllText($binary, 'a new build'); & $lookReal $Run }.GetNewClosure() }
    & $add 'a plugin that was installed again during the run is INCOMPLETE' $true ($r.Code -eq 2 -and $r.Detail['half installed'] -clike 'during the run something changed: another build*')
    $swapNull = { [IO.File]::WriteAllText($target, 'a new build') }.GetNewClosure(); $gone = New-Said status @{ Code = 'not_running' }
    foreach ($row in @(@('', @{}, $start), @(' when LUNA does not answer at the end', @{}, $gone), @(' without -PluginDir', @{ PluginDir = '' }, $start))) {
        try { $r = & $go @{ status = @($start, $row[2]); on = @{ 'check.null.offline.2' = $swapNull }; exports = @{ 'check.null.offline.1' = 'drop' } } $row[1] } finally { [IO.File]::WriteAllText($target, 'binary of same') }
        & $add "a FAIL about a plugin that was changed during the run does not stand$($row[0]); what was judged with another one does" $true (
            $r.Code -eq 2 -and (& $rows $r 'null load', 'null compare', 'null repeat', 'changes compare', 'changes repeat', 'control') -ceq 'INCOMPLETE INCOMPLETE INCOMPLETE PASS PASS PASS' -and $r.Detail['null compare'] -clike 'same was changed during the run*(FAIL: not identical*' -and $r.Kept -ccontains 'check.null.offline.1.wav')
    }
    $r = & $go @{ status = @($start, $gone); exports = @{ 'check.null.offline.1' = 'drop'; 'check.null.offline.2' = 'drop' } } @{} @{ 'Get-LunaStartUtc' = { @($State.Calls | Where-Object Command -CEQ 'render').Count ? $null : $State.StartUtc }.GetNewClosure() }
    & $add 'a FAIL stands when nothing was changed and only LUNA is gone at the end' $true ($r.Code -eq 1 -and $r.Status['null compare'] -ceq 'FAIL' -and $r.Status['same installed'] -ceq 'PASS')

    # ---- stopped in the middle
    [IO.File]::Delete($late)
    $r = & $go @{ on = @{ 'check.null.offline.1' = { [IO.File]::WriteAllText($late, '') } } } @{ SkipMarker = @($late); AllowSound = $true } 
    & $add 'a skip marker that comes during the run ends it before the next export: INCOMPLETE, and LUNA is asked once more' $true ($r.Code -eq 2 -and $r.Exports[-1] -ceq 'check.null.offline.1' -and $r.Detail['null compare'] -clike 'not carried out: skip marker present*' -and $r.Status['changes compare'] -ceq 'PASS' -and $r.Status['cleanup'] -ceq 'PASS')
    $r = & $go -Stub @{ 'Get-HarnessLunaRepeatVerdict' = { throw "no access to $sdk" }.GetNewClosure() }
    & $add 'an error of the harness in the middle is INCOMPLETE, told by its place and not by its text, with a result and the locks released' $true ($r.Code -eq 2 -and $r.Detail['changes repeat'] -cmatch 'the harness met an error of its own \(RuntimeException, ' -and $r.Json['endedEarly'] -clike 'the harness met*' -and $r.Status['cleanup'] -ceq 'PASS' -and $r.Released)
    $setReal = & $Module { (Get-Item function:Set-LunaRow).ScriptBlock }
    $r = & $go -Stub @{ 'Set-LunaRow' = { param($Run, $RowKind, $RowId, $RowStatus, $RowDetail, $RowFacts, $RowFiles = @()) & $setReal $Run $RowKind $RowId $RowStatus $RowDetail $RowFacts $RowFiles; if ("$RowKind $RowId" -ceq 'repeat null') { throw 'after the last row' } }.GetNewClosure() }
    & $add 'an error after the last check was judged is INCOMPLETE too, though every row is PASS' $true ($r.Code -eq 2 -and $r.Last -clike 'LUNA PREVIEW: INCOMPLETE (the harness met an error*' -and -not @($r.Status.get_Values() -ceq 'INCOMPLETE'))
    $writeReal = & $Module { (Get-Item function:Write-LunaText).ScriptBlock }
    foreach ($output in 'summary.md', 'result.json') {
        $r = & $go -Stub @{ 'Write-LunaText' = { param($Path, $Text) if ((Split-Path -Leaf $Path) -ceq $output) { throw 'full' }; & $writeReal $Path $Text }.GetNewClosure() }
        & $add "when only $output cannot be written, the other one is not left saying PASS" $true ($r.Code -eq 2 -and $r.Last -ceq 'LUNA PREVIEW: INCOMPLETE (the result could not be written)' -and -not $r.Files.Count)
    }
    $r = & $go @{ exports = @{ 'check.null.offline.1' = 'drop' } } @{} @{ 'Write-LunaText' = { throw 'full' } }
    & $add 'a result that cannot be written is INCOMPLETE, not the FAIL nobody could read about' $true ($r.Code -eq 2 -and $r.Last -ceq 'LUNA PREVIEW: INCOMPLETE (the result could not be written)' -and $r.Released)

    # ---- the source
    $made = Join-Path $dir 'made.wav'
    & $Module { param($p) New-LunaSource $p 2 44100 } $made
    $data = Read-HarnessWav $made
    $peak = 0.0; $gap = 0; $longest = 0; $alike = 0
    for ($i = 0; $i -lt $data.Samples.Length; $i += 2) {
        $peak = [Math]::Max($peak, [Math]::Max([Math]::Abs($data.Samples[$i]), [Math]::Abs($data.Samples[$i + 1])))
        if ([Math]::Abs($data.Samples[$i]) -lt 0.001 -or [Math]::Abs($data.Samples[$i + 1]) -lt 0.001) { $gap++ } else { $gap = 0 }
        $longest = [Math]::Max($longest, $gap)
        if ($data.Samples[$i] -eq $data.Samples[$i + 1]) { $alike++ }
    }
    & $add 'the generated source has the rate of LUNA and both channels of their own, is never silent for long, and stays clear of full scale' $true ($data.Rate -eq 44100 -and $data.Channels -eq 2 -and $data.Frames -eq 88200 -and $peak -eq 0.5 -and $longest -lt 50 -and $alike -lt 10)
    $same = Join-Path $dir 'made-2.wav'; $unsaid = Join-Path $dir 'made-3.wav'
    & $Module { param($p, $q) New-LunaSource $p 2 44100; New-LunaSource $q 1 $null } $same $unsaid
    & $add 'it is the same every time, and has 48000 Hz when LUNA did not say' $false ((Get-FileHash -LiteralPath $same).Hash -ceq (Get-FileHash -LiteralPath $made).Hash -and (Read-HarnessWavHeader $unsaid).Rate -eq 48000)
    # Each case has a file of its own as the source, which it may change
    $withWav = { param([hashtable]$Scene = @{}, [hashtable]$Stub = @{}, [switch]$ReadOnly)
        $leaf = "own-$([guid]::NewGuid().ToString('N')).wav"; $script:TakenWav = Join-Path $dir $leaf
        [IO.File]::Copy($made, $script:TakenWav)
        if ($ReadOnly) { [IO.File]::SetAttributes($script:TakenWav, 'ReadOnly') }
        & $go $Scene @{ Config = (& $configWith { param($r) $r.source = @{ file = $leaf } }) } $Stub }
    $madeHash = (Get-FileHash -LiteralPath $made).Hash.ToLowerInvariant()
    $given = { param($Run) @($Run.Calls | Where-Object Command -CEQ 'render' | ForEach-Object Wav | Sort-Object -Unique) }
    $r = & $withWav -ReadOnly
    & $add 'a file as the source is given to LUNA as one copy for all exports, which is gone afterwards; its hash is in the result' $false (
        $r.Code -eq 0 -and @(& $given $r).Count -eq 1 -and (& $given $r) -clike '*luna-preview*exports*source.wav' -and $r.Json['source']['sha256'] -ceq $madeHash -and ($r.Files -join ' ') -ceq 'result.json summary.md' -and (Get-FileHash -LiteralPath $script:TakenWav).Hash -ieq $madeHash)
    $other = [IO.File]::ReadAllBytes($unsaid)
    $r = & $withWav @{ on = @{ 'check.changes.offline.1' = { [IO.File]::WriteAllBytes($script:TakenWav, $other) } } }
    $gone = & $withWav @{ on = @{ 'check.null.offline.2' = { [IO.File]::Delete($script:TakenWav) } } }
    & $add 'a source that is written to or deleted between two exports changes nothing: every export has the copy, and the result names what that is' $true (
        $r.Code -eq 0 -and $gone.Code -eq 0 -and @(& $given $r).Count -eq 1 -and $r.Json['source']['sha256'] -ceq $madeHash -and $gone.Json['source']['sha256'] -ceq $madeHash)
    $before = { param([scriptblock]$Do) & $withWav @{} @{ 'Enter-HarnessLocks' = { param($Names) & $Do; 'held' }.GetNewClosure() } }
    $r = & $before { [IO.File]::WriteAllBytes($script:TakenWav, $other) }
    $gone = & $before { [IO.File]::Delete($script:TakenWav) }
    & $add 'one that was changed, or is gone, after the configuration was checked ends the run before the first export' $true (
        $r.Code -eq 2 -and $r.Json['endedEarly'] -ceq 'the source file was changed after the run began' -and $gone.Code -eq 2 -and $gone.Json['endedEarly'] -ceq 'the source file could not be copied' -and -not $r.Exports.Count -and -not $gone.Exports.Count -and -not $r.Kept.Count)

    # ---- the real runner with the stand-in for luna-tools as its program
    $log = Join-Path $dir 'calls.log'; $plan = Join-Path $dir 'plan.json'
    $Fake = $script:Fake
    $program = { [pscustomobject]@{ Node = [Environment]::ProcessPath; Directory = $tools; Lock = $pinned } }.GetNewClosure()
    $standing = @{ 'Get-LunaToolsProgram' = { param($Node, $Directory) $Node, '-NoProfile', '-File', $Fake, $plan }.GetNewClosure() }
    $goOwn = { param([hashtable]$With = @{}) Invoke-WithStubs (Get-Command Invoke-HarnessLunaTool).Module $standing { & $go @{} $With $own } }
    $own = @{ 'Get-LunaProgram' = $program; 'Get-HarnessToolVersion' = $null; 'Invoke-HarnessLunaTool' = $null; 'Enter-HarnessLocks' = $null; 'Exit-HarnessLocks' = $null; 'Get-HarnessGuiLockSet' = { , @($lockName) }.GetNewClosure() }
    $planned = { param([hashtable]$Steps = @{}) [IO.File]::Delete($log); [IO.File]::WriteAllText($plan, (ConvertTo-Json -Depth 8 @{ log = $log; plugins = @{ 'vst3-fx:half' = 0.5; 'vst3-fx:same' = 1 }; steps = $Steps })) }
    $logged = { @([IO.File]::ReadAllLines($log) | ForEach-Object { ConvertFrom-HarnessJson $_ }) }
    $small = @{ set = @{ sampleRate = 8000 } } # a short source: every export starts a process that computes it
    & $planned @{ status = @($small) }
    $r = & $goOwn @{ AllowSound = $true }
    $calls = & $logged
    & $add "the whole flow passes with a program in the place of luna-tools ($($r.Last))" $false ($r.Code -eq 0 -and $r.Status.Count -eq 12 -and $calls.Count -eq 14 -and @($calls | Where-Object { $_['args'] -ccontains '--realtime' }).Count -eq 4)
    $places = @($calls | Where-Object { $_['command'] -ceq 'render' } | ForEach-Object { $_['args'][[Array]::IndexOf($_['args'], '--scratch-dir') + 1] } | Sort-Object -Unique)
    & $add 'that program gets the SDK through its environment only, one scratch directory below the temp directory that is gone afterwards, no --url and never clean' $true (
        -not @($calls | Where-Object { $_['env']['LUNA_SDK'] -cne $sdk -or $_['args'] -ccontains $sdk -or $_['args'] -ccontains ('--' + 'url') -or $_['command'] -cnotin 'status', 'plugins', 'render' }) -and
        $places.Count -eq 1 -and (Split-Path -Parent $places[0]) -ceq (Remove-HarnessEndSeparator (Resolve-HarnessRealPath ([IO.Path]::GetTempPath()))) -and -not (Test-Path -LiteralPath $places[0]))
    & $planned @{ status = @($small); render = @(@{}, @{}, @{ wav = @{ shift = 1 } }, @{ error = 'close_failed'; set = @{ 'cleanup.leftBehind' = $true } }) }
    $r = & $goOwn
    & $add 'the errors of that program end as rows in our own words, and what it left behind is INCOMPLETE' $true ($r.Code -eq 2 -and $r.Status['cleanup'] -ceq 'INCOMPLETE' -and $r.Detail['changes compare'] -clike 'not carried out: luna-tools render: the scratch session could not be closed' -and (& $logged)[-1]['command'] -ceq 'status')
    & $planned @{ status = @(@{ error = 'sdk_missing' }) }
    $r = & $goOwn
    & $add 'the SDK that is not there is refused after one call' $true ($r.Thrown -clike 'THROWN REFUSED: *no LUNA Builder SDK*' -and @(& $logged).Count -eq 1)

    # A copy of the harness with stand-ins behind its LunaSuite.psm1, for the runs that are stopped: in a runspace or a process
    # of its own nothing can be stood in for from here. It has a lock of its own too, so that one an earlier run did not give
    # back makes a case red and does not hang this one
    $copyOf = { param([string]$Name)
        $to = & $folder $Name
        $null = [IO.Directory]::CreateDirectory((Join-Path $to 'src'))
        foreach ($f in @(Get-Item -LiteralPath (Join-Path $RepoRoot 'luna.ps1')) + @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -File)) { [IO.File]::Copy($f.FullName, (Join-Path $to (($f.Name -ceq 'luna.ps1') ? $f.Name : "src/$($f.Name)"))) }
        $to }
    $stoppable = & $copyOf 'stoppable'
    [IO.File]::WriteAllText((Join-Path $stoppable 'src/standing.json'), (ConvertTo-Json -Depth 5 @{ Fake = $script:Fake; Plan = $plan; Log = $log; Vst3 = $vst3; Lock = "$lockName-stopped"; Tools = $tools; Pinned = $pinned }))
    [IO.File]::AppendAllText((Join-Path $stoppable 'src/LunaSuite.psm1'), @'

$script:Standing = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'standing.json'))) -AsHashtable
function Test-HarnessWindows { $true }
function Get-LunaProgram { [pscustomobject]@{ Node = [Environment]::ProcessPath; Directory = $script:Standing.Tools; Lock = [pscustomobject]$script:Standing.Pinned } }
function Get-LunaStartUtc { [DateTime]::UtcNow.AddMinutes(1) }
function Get-LunaVst3Folder {
    # Asked for once more in the closing part, after LUNA was asked for the second time: with slow.txt that takes its time, once
    $slow = Join-Path $PSScriptRoot 'slow.txt'
    if ((Test-Path -LiteralPath $slow) -and -not (Get-Item -LiteralPath $slow).Length -and (Test-Path -LiteralPath $script:Standing.Log) -and @([IO.File]::ReadAllLines($script:Standing.Log) -clike '{"command":"status"*').Count -gt 1) { [IO.File]::WriteAllText($slow, 'closing'); Start-Sleep -Seconds 3 }
    $script:Standing.Vst3
}
function Get-HarnessReaperProcessIds { }
function Get-HarnessGuiLockSet { , @($script:Standing.Lock) }
if (-not $IsWindows) { function Assert-HarnessResultDir { }; function Get-HarnessFileIdentity { param($Path) $Path }; function Get-HarnessFileChangeUtc { param($Path) (Get-Item -LiteralPath $Path -Force).LastWriteTimeUtc } }
'@)
    [IO.File]::AppendAllText((Join-Path $stoppable 'src/LunaTools.psm1'), @'

$script:Standing = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'standing.json'))) -AsHashtable
function Get-LunaToolsProgram([string]$Node, [string]$Directory) { $Node, '-NoProfile', '-File', $script:Standing.Fake, $script:Standing.Plan }
'@)
    # What was logged so far, while others still write to it: an append fails when the reader does not share the file for writing
    $lines = { param([string]$Watched) try { $stream = [IO.FileStream]::new($Watched, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite) } catch { return 0 }
        $reader = [IO.StreamReader]::new($stream); try { @($reader.ReadToEnd().Split("`n") | Where-Object { $_ }).Count } finally { $reader.Dispose() } }
    # Free because it was given back. One whose thread ended without doing that is free as well, but abandoned
    $givenBack = { param([string]$Lock)
        $free = [Threading.Mutex]::new($false, $Lock); $left = $false
        try { $got = try { $free.WaitOne(0) } catch [Threading.AbandonedMutexException] { $left = $true; $true }; if ($got) { $free.ReleaseMutex() }; $got -and -not $left } finally { $free.Dispose() } }
    # Ctrl+C stops a pipeline; so does Stop(), which returns when every finally has run
    $hanging = @{ status = @($small); render = @(@{}, @{}, @{ hang = 'stdin' }) }
    $stopWhen = { param([string]$Into, [scriptblock]$When)
        $stopped = Join-Path $results $Into; $ended = @{}
        $shell = [powershell]::Create()
        $null = $shell.AddScript('param($Path, $Params) Import-Module $Path; Invoke-HarnessLunaSuite @Params').AddArgument((Join-Path $stoppable 'src/LunaSuite.psm1')).AddArgument(@{ Config = $config; LunaTools = $tools; LunaSdk = $sdk; ResultDir = $stopped; PluginDir = $build; Ended = $ended })
        $null = $shell.BeginInvoke()
        $limit = [DateTime]::UtcNow.AddSeconds(120)
        while (-not (& $When) -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 100 }
        $shell.Stop()
        $screen = @($shell.Streams.Information | ForEach-Object { [string]$_ })
        $null = $State.ScreenAndFiles.AppendLine($screen -join "`n")
        $shell.Dispose()
        $file = @(Get-ChildItem -LiteralPath $stopped -Recurse -File -Filter 'result.json' -ErrorAction Ignore)
        $json = $file.Count ? (ConvertFrom-HarnessJson ([IO.File]::ReadAllText($file[0].FullName))) : $null
        $null = $State.ScreenAndFiles.AppendLine(($file.Count ? [IO.File]::ReadAllText($file[0].FullName) : ''))
        [pscustomobject]@{ Screen = $screen; Json = $json; Ended = $ended; Files = @(Get-ChildItem -LiteralPath $stopped -Recurse -File -ErrorAction Ignore | ForEach-Object Name | Sort-Object) } }
    & $planned $hanging
    $halt = & $stopWhen 'stopped' { (& $lines $log) -ge 6 } # status, two plugins, the third export
    $screen = $halt.Screen; $json = $halt.Json; $ended = $halt.Ended
    & $add 'Ctrl+C in the middle of an export lets luna-tools clean up and end, and still writes the result: INCOMPLETE, with what luna-tools said about its cleanup' $true (
        (& $logged)[-1]['ended'] -ceq 'stdin' -and $json -and $json['verdict'] -ceq 'INCOMPLETE' -and $json['rows'].Count -eq 12 -and $json['rows'][-1]['status'] -ceq 'INCOMPLETE' -and $json['rows'][-1]['detail'] -ceq 'luna-tools says it removed everything it made, but LUNA was not asked once more: the run was stopped before it was finished' -and
        @($json['rows'] | Where-Object { $_['detail'] -ceq 'not carried out: the run was stopped before it was finished' }).Count -eq 6 -and $screen[-1] -clike 'LUNA PREVIEW: INCOMPLETE (*')
    & $add 'a stopped run returns nothing, so it leaves its exit code in the table it was given' $true ($ended['Code'] -eq 2)
    & $add 'after Ctrl+C the GUI lock is free again, given back and not abandoned' $true (& $givenBack "$lockName-stopped")
    # The same while the run closes: every export is made and judged, and what is installed is read once more
    & $planned @{ status = @($small) }
    $slow = Join-Path $stoppable 'src/slow.txt'; [IO.File]::WriteAllText($slow, '')
    $halt = & $stopWhen 'stopped-late' { (Get-Item -LiteralPath $slow).Length }
    [IO.File]::Delete($slow)
    & $add 'Ctrl+C while the run closes does not cut that off: the result is whole, and no export is left lying about' $true (
        $halt.Json -and $halt.Json['verdict'] -ceq 'PASS' -and $halt.Json['rows'][-1]['status'] -ceq 'PASS' -and $halt.Ended['Code'] -eq 0 -and $halt.Screen[-1] -clike 'LUNA PREVIEW: PASS (11 passed,*' -and ($halt.Files -join ' ') -ceq 'result.json summary.md' -and (& $givenBack "$lockName-stopped"))

    & $add "no run above met an error of the harness but the two that were made to$($State.Errors.Count -eq 2 ? '' : " (met: $($State.Errors -join '; '))")" $true ($State.Errors.Count -eq 2 -and -not @($State.Errors -cnotlike 'RuntimeException, LunaSuiteCases.psm1 *'))

    # ---- luna.ps1 as a process of its own. It can get no further than its options, or luna-tools, which nobody here has
    # Line as another program gives it, or with -Prompt one text as it is typed at a prompt of PowerShell, which hands options over in another way
    $entry = { param([string[]]$Line, [string]$From = $RepoRoot, [switch]$Prompt)
        $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        $script = Join-Path $From 'luna.ps1'
        $start = $Prompt ? @('-NoProfile', '-Command', "& '$($script -replace "'", "''")' $Line; exit `$LASTEXITCODE") : @('-NoProfile', '-File', $script) + $Line
        foreach ($a in $start) { $psi.ArgumentList.Add($a) }
        $psi.WorkingDirectory = $dir; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
        $p = [Diagnostics.Process]::Start($psi)
        $said = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        $null = $State.ScreenAndFiles.AppendLine($said)
        [pscustomobject]@{ Code = $p.ExitCode; Last = @($said.TrimEnd().Split("`n"))[-1].TrimEnd("`r") } }
    $full = '-Config', 'luna.json', '-LunaTools', 'tools-place', '-LunaSdk', 'sdk-place', '-ResultDir', 'results-place/entry'
    $r = & $entry $full
    & $add 'luna.ps1: a directory that is not the pinned luna-tools is refused (64), as is any platform but Windows' $true ($r.Code -eq 64 -and $r.Last -clike ($IsWindows ? 'LUNA PREVIEW: REFUSED: -LunaTools is not luna-tools*' : 'LUNA PREVIEW: REFUSED: *Windows only*') -and -not (Test-Path -LiteralPath (Join-Path $results 'entry')))
    & $addWindows 'luna.ps1: a problem of the configuration is a usage error (64)' $true { [IO.File]::WriteAllText((Join-Path $dir 'bad.json'), '{}'); $r = & $entry (@('-Config', 'bad.json') + $full[2..7]); $r.Code -eq 64 -and $r.Last -clike 'LUNA PREVIEW: USAGE: config has 4 problem(s): *' }

    # The same script in a copy whose suite only writes down what it was given, and then does what do.txt says. It takes the
    # parameters of the real one, so an option that has none there is an error here too
    $stubbed = & $copyOf 'entry-stub'
    $realParams = (Get-Command -Module LunaSuite -Name Invoke-HarnessLunaSuite).ScriptBlock.Ast.Body.ParamBlock.Extent.Text
    [IO.File]::WriteAllText((Join-Path $stubbed 'src/LunaSuite.psm1'), "function Invoke-HarnessLunaSuite {`n    $realParams" + @'

    $given = [ordered]@{}; foreach ($key in @($PSBoundParameters.get_Keys() | Where-Object { $_ -cne 'Ended' } | Sort-Object)) { $value = $PSBoundParameters[$key]; $given[$key] = ($value -is [switch]) ? [bool]$value : $value }
    [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'given.json'), (ConvertTo-Json $given -Compress))
    $what = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'do.txt'))
    if ($what -clike 'hang*') { if ($what -ceq 'hang begun') { $Ended['Begun'] = $true }; try { while ($true) { Start-Sleep -Milliseconds 50 } } finally { if ($what -ceq 'hang 1') { $Ended['Code'] = 1; Write-Host 'LUNA PREVIEW: FAIL' } } }
    if ($what -notmatch '\A\d\z') { throw $what }
    Write-Host 'LUNA PREVIEW: of the stub'
    [int]$what
}
Export-ModuleMember -Function Invoke-HarnessLunaSuite
'@)
    $given = Join-Path $stubbed 'src/given.json'
    $via = { param([string]$Do, [string[]]$Line, [switch]$Prompt) [IO.File]::Delete($given); [IO.File]::WriteAllText((Join-Path $stubbed 'src/do.txt'), $Do); $r = & $entry $Line $stubbed -Prompt:$Prompt; $r | Add-Member -PassThru Given ((Test-Path -LiteralPath $given) ? [IO.File]::ReadAllText($given) : '') }
    $r = & $via '0' ($full + '-PluginDir', 'build-place', '-Node', 'node-place', '-allowsound', '-SkipMarker', 'one', '-ExtraGuiLock', 'Local\A', '-SkipMarker', 'two', '-ExtraGuiLock', 'Local\B')
    $wanted = [ordered]@{ AllowSound = $true; Config = (Join-Path $dir 'luna.json'); ExtraGuiLock = 'Local\A', 'Local\B'; LunaSdk = $sdk; LunaTools = $tools; Node = (Join-Path $dir 'node-place'); PluginDir = $build; ResultDir = ([IO.Path]::GetFullPath('results-place/entry', $dir)); SkipMarker = 'one', 'two' }
    & $add 'luna.ps1: every option reaches the run, paths as full paths from the current directory, -SkipMarker and -ExtraGuiLock as often as they are given' $false ($r.Code -eq 0 -and $r.Given -ceq (ConvertTo-Json $wanted -Compress))
    $r = & $via '0' '-Config:x', '-AllowSound:$false'
    & $add 'luna.ps1: a value after a colon is taken too, and -AllowSound:$false makes no sound; what is not given is not handed over' $false ($r.Code -eq 0 -and $r.Given -ceq (ConvertTo-Json ([ordered]@{ AllowSound = $false; Config = (Join-Path $dir 'x') }) -Compress))
    $r = & $via '0' '-Config:x -AllowSound:$false -SkipMarker one,two -ExtraGuiLock:Local\A' -Prompt
    & $add 'luna.ps1: typed at a prompt of PowerShell, where the colon stays with the option and a,b is a list, the same is taken' $false ($r.Code -eq 0 -and $r.Given -ceq (ConvertTo-Json ([ordered]@{ AllowSound = $false; Config = (Join-Path $dir 'x'); ExtraGuiLock = @('Local\A'); SkipMarker = 'one', 'two' }) -Compress))
    $codes = @(foreach ($what in '0', '1', '2', '3', 'REFUSED: no', 'USAGE: no', 'an error nobody expected') { (& $via $what $full).Code })
    & $add "luna.ps1: the exit code is that of the run, 64 for what is refused, and 2 for an error nobody expected ($($codes -join ' '))" $true (($codes -join ' ') -ceq '0 1 2 3 64 64 2')
    $r = & $via "Access to the path '$made' is denied." $full
    & $add "luna.ps1: a path in the message of such an error is not shown ($($r.Last))" $true ($r.Code -eq 2 -and $r.Last -clike "LUNA PREVIEW: INCOMPLETE (*Access to the path '<path>' is denied.)")
    # What the binder of PowerShell would end with exit code 1, which is FAIL
    foreach ($row in @(
            @('an option it does not have', @('-Url', 'x'), 'unknown option or value: -Url'), @('a value without an option', @('stray'), 'unknown option or value: stray'), @('an option cut short', @('-Skip', 'x'), 'unknown option or value: -Skip')
            @('an option without its value at the end', @('-Node'), '-Node needs a value'), @('an option without its value before another one', @('-Node', '-AllowSound'), '-Node needs a value'), @('an empty value', @('-SkipMarker', ''), '-SkipMarker needs a value')
            @('an option given twice', @('-Config', 'x'), '-Config is given twice'), @('a switch with a value that is none', @('-AllowSound:maybe'), 'unknown option or value: maybe'), @('two skip markers in one value', @('-SkipMarker', 'one,two'), '-SkipMarker takes one value without a comma*'), @('two locks in one value', @('-ExtraGuiLock', 'Local\A,Local\B'), '-ExtraGuiLock takes one value without a comma*'))) {
        $r = & $via '0' ($full + $row[1])
        & $add "luna.ps1: $($row[0]) is a usage error (64) on the last line, and nothing is run" $true ($r.Code -eq 64 -and $r.Last -clike "LUNA PREVIEW: USAGE: $($row[2])" -and -not $r.Given)
    }
    # A real Ctrl+C. This process must not get it, so a helper has a console of its own, without a window, and starts luna.ps1
    # there; it waits until a file has so many lines, and answers with the exit code of luna.ps1 and what that printed
    $helper = Join-Path $dir 'ctrl-c.ps1'
    [IO.File]::WriteAllText($helper, @'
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
'@)
    $interrupt = { param([string]$From, [string]$Watched, [int]$Count, [string[]]$Line)
        $psi = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        $shown = Join-Path $dir 'ctrl-c.txt'; [IO.File]::Delete($shown)
        foreach ($a in @('-NoProfile', '-File', $helper, $Watched, "$Count", $shown, (Join-Path $From 'luna.ps1')) + $Line) { $psi.ArgumentList.Add($a) }
        $psi.WorkingDirectory = $dir; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($psi); $p.WaitForExit()
        if (Test-Path -LiteralPath $shown) { $null = $State.ScreenAndFiles.AppendLine([IO.File]::ReadAllText($shown)) }
        [pscustomobject]@{ Code = $p.ExitCode; Last = ((Test-Path -LiteralPath $shown) ? [string]@([IO.File]::ReadAllLines($shown) | Where-Object { $_ })[-1] : '') } }
    & $addWindows 'luna.ps1: Ctrl+C in the middle of an export ends the process with 2, as the last line and the result say, and gives back the GUI lock' $true {
        & $planned $hanging
        $r = & $interrupt $stoppable $log 6 ($full[0..5] + '-ResultDir', 'results-place/ctrl-c', '-PluginDir', 'build-place')
        $file = @(Get-ChildItem -LiteralPath (Join-Path $results 'ctrl-c') -Recurse -File -Filter 'result.json' -ErrorAction Ignore)
        foreach ($f in $file) { $null = $State.ScreenAndFiles.AppendLine([IO.File]::ReadAllText($f.FullName)) }
        $r.Code -eq 2 -and $r.Last -clike 'LUNA PREVIEW: INCOMPLETE (4 passed, 0 failed, *' -and $file.Count -eq 1 -and (ConvertFrom-HarnessJson ([IO.File]::ReadAllText($file[0].FullName)))['exitCode'] -eq 2 -and (& $logged)[-1]['ended'] -ceq 'stdin' -and (Test-HarnessLockFree "$lockName-stopped") }
    foreach ($row in @(@('before the run came to anything is 2, with a last line', 'hang', 2, 'LUNA PREVIEW: INCOMPLETE (stopped before anything was run)'), @('in a run that cannot write its result any more is 2, and the last line does not say that nothing was run', 'hang begun', 2, 'LUNA PREVIEW: INCOMPLETE (stopped, and there is no result; docs/LUNA.md says how to find a scratch session that was left)'), @('after a FAIL is what the run says', 'hang 1', 1, 'LUNA PREVIEW: FAIL'))) {
        & $addWindows "luna.ps1: Ctrl+C $($row[0])" $true { [IO.File]::Delete($given); [IO.File]::WriteAllText((Join-Path $stubbed 'src/do.txt'), $row[1]); $r = & $interrupt $stubbed $given 1 $full; $r.Code -eq $row[2] -and $r.Last -ceq $row[3] }
    }

    # ---- nothing of this machine in what was written or shown, by any run of this group
    $Needles = @($dir, $sdk, $tools, $build, $vst3, $results, [IO.Path]::GetTempPath(), $RepoRoot, [Environment]::GetFolderPath('UserProfile'), 'LEAK') + @($dir, [IO.Path]::GetTempPath(), $RepoRoot | ForEach-Object { Remove-HarnessEndSeparator $_ })
    $all = $State.ScreenAndFiles.ToString()
    $leak = Find-Leak $all $Needles
    & $add "no result, summary or screen of these runs, luna.ps1 included, holds a local path, or a text of luna-tools$($leak ? " (found: $($leak.Length) characters)" : '')" $true (-not $leak -and $all.Length -gt 50000)
    & $add 'the search for local paths finds one in either slash form and as JSON writes it' $true ((Find-Leak 'x c:/a b/c' @('C:\a b')) -and (Find-Leak 'x C:\a b' @('C:/a b')) -and (Find-Leak '"C:\\a b\\c"' @('C:\a b\c')) -and -not (Find-Leak 'C: a b' @('C:\a b')))
    $cases
}

Export-ModuleMember -Function Get-LunaSuiteCases
