# SPDX-License-Identifier: MIT
#
# Self-test cases of a run as macOS would have it: which scenarios it may have, the sound device REAPER is given, and whole
# runs of the entry scripts against a made-up REAPER.app (not on Windows; the time they take is mostly that of starting pwsh).
#   Get-MacRunCases -Tmp <scratch>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'MacFiles', 'Config', 'Scenarios', 'Suite') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }
Import-Module (Join-Path $PSScriptRoot 'MacFileCases.psm1') -ErrorAction Stop

$script:RunConfig = @'
{ "schema": 1, "name": "mac-run",
  "plugins": { "gain": { "bundle": "My Gain.vst3" } },
  "layouts": { "one": { "tracks": [ { "name": "A", "source": true, "fx": [ { "plugin": "gain" } ] } ] } },
  "scenarios": [
    { "id": "fast", "kind": "render", "layout": "one", "tags": ["mac"] },
    { "id": "slow", "kind": "render", "layout": "one", "mode": "1x", "tags": ["mac"] },
    { "id": "saved", "kind": "savereopen", "layout": "one", "tags": ["mac"] },
    { "id": "live", "kind": "render", "layout": "one", "mode": "online" },
    { "id": "saved-live", "kind": "savereopen", "layout": "one", "mode": "online" },
    { "id": "sound", "kind": "device", "layout": "one" },
    { "id": "many", "kind": "instances", "plugins": ["gain"] },
    { "id": "against-live", "kind": "render", "layout": "one", "compare": { "mode": "online" } },
    { "id": "own-block", "kind": "render", "layout": "one", "block": 256 },
    { "id": "blocks", "kind": "render", "layout": "one", "compare": { "block": 256 } },
    { "id": "saved-block", "kind": "savereopen", "layout": "one", "block": 1024 },
    { "id": "same-block", "kind": "render", "layout": "one", "tags": ["mac"], "block": 512, "compare": { "mode": "offline" } }
  ],
  "negative": [ { "id": "neg-live", "kind": "render", "layout": "one", "mode": "online", "expect": "FAIL", "expectDetail": "^identical=no " } ] }
'@

function Get-MacRunCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "mac run: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $suite = Get-Command Invoke-HarnessSuite; $config = Get-Command New-HarnessCfgDir; $setter = Get-Command Set-HarnessAudioConfig
    $place = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-run'); $null = [IO.Directory]::CreateDirectory($place)

    # ---- what can be run
    $file = [IO.Path]::Join($place, 'config.json'); [IO.File]::WriteAllText($file, $script:RunConfig)
    $conf = Read-HarnessConfig -Path $file
    $unfitOf = { param([object[]]$Listed) @(& $suite.Module { param($x) Get-HarnessMacUnfit $x } $Listed) }
    $fit = @(& $unfitOf @(@($conf.Scenarios | Where-Object { $_.id -cin 'fast', 'slow', 'saved', 'same-block' }) + @((Select-HarnessScenarios -Config $conf).Negative | Where-Object { $_.builtin })))
    & $add "offline renders, those at 1x, saving and reopening and the built-in negative cases can be run ($($fit -join ', '))" $false ($fit.Count -eq 0)
    $unfit = @(& $unfitOf @(@($conf.Scenarios) + @([pscustomobject]@{ id = 'reports'; kind = 'render'; mode = 'offline'; report = [ordered]@{ blocks = 1 } }, [pscustomobject]@{ id = 'moves'; kind = 'transport' }, [pscustomobject]@{ id = 'theirs'; kind = 'their-kind' })))
    & $add "what needs the silent sound device or a count of handles cannot, nor a kind nothing is known about ($($unfit -join ', '))" $true (
        (@($unfit | ForEach-Object { ($_ -split ' ')[0] }) -join ' ') -ceq 'live saved-live sound many against-live own-block blocks saved-block reports moves theirs' -and $unfit[9] -ceq 'moves (it needs the silent sound device, which is hardly known there)')
    & $add 'nor what compares with an online render, or asks for a block size, for itself or for what it is compared with' $true (
        $unfit[4] -ceq 'against-live (an online render)' -and @($unfit[5..7] -clike '* (only blocks of 512 have been seen there)').Count -eq 3)
    # The suite itself, let through the guards as no run is, up to the preflight
    $asked = { param([bool]$Mac, [hashtable]$More, [string[]]$reasons = @())
        $let = @{ 'Initialize-HarnessCfg' = { }; 'Assert-HarnessCfgSpelling' = { }; 'Assert-HarnessResultDir' = { }; 'Get-HarnessGuiLockSet' = { }; 'Test-HarnessMac' = { $Mac }.GetNewClosure(); 'Assert-HarnessStateIdentity' = { throw 'far enough' }
            'Get-HarnessPreflight' = { [pscustomobject]@{ Reasons = $reasons; Plugins = [ordered]@{}; ReaperVersion = '7.99' } }.GetNewClosure() }
        Get-Refusal { Invoke-WithOther $suite $let { Invoke-HarnessSuite -Config $file -PluginDir $place -ResultDir $place -ReaperExe 'x' @More } } }
    $all = & $asked $true @{}; $some = & $asked $true @{ Tags = 'mac' }; $elsewhere = & $asked $false @{}; $skipped = & $asked $true @{} 'a marker is there'
    & $add "a scenario that is picked and cannot be run there is refused by name, not left out ($all)" $true ($all -clike 'USAGE: 9 of the picked scenarios cannot be run on macOS, pick others with -Only or -Tags: live (*), saved-live (*), sound (*), many (*), against-live (*), *, neg-live (*)')
    & $add "without those the run goes on, and on Windows it does with them ($some, $elsewhere)" $false ($some -ceq 'far enough' -and $elsewhere -ceq 'far enough')
    & $add "a run that is skipped is skipped, whatever was picked: neg-skip-marker comes in with the first scenario of the configuration ($skipped)" $false ($skipped -cnotlike 'USAGE*' -and $skipped -cnotlike 'far*')

    # ---- the sound device
    $iniOf = { param([string]$Name, [bool]$Mac)
        $cfgDir = [IO.Path]::Join($place, $Name)
        $let = @{ 'Assert-HarnessOutsideDefaultDir' = { $cfgDir }.GetNewClosure(); 'Assert-HarnessCfgDir' = { }; 'Test-HarnessMac' = { $Mac }.GetNewClosure() }
        $null = Invoke-WithOther $config $let { New-HarnessCfgDir $cfgDir }
        [IO.File]::ReadAllText([IO.Path]::Join($cfgDir, 'reaper.ini')) }
    $here = & $iniOf 'cfg-windows' $false; $there = & $iniOf 'cfg-mac' $true
    & $add '-Init: on Windows the new reaper.ini has the silent device' $false ($here -ceq "[REAPER]`npromptendrec=0`nverchk=0`n[audioconfig]`nmode=4`ndummy_srate=48000`ndummy_blocksize=512`n")
    & $add '-Init: on macOS it has neither an input nor an output, which is the silent device there' $false (
        $there -ceq "[REAPER]`npromptendrec=0`nverchk=0`ncoreaudioindevnew=<none>`ncoreaudiooutdevnew=<none>`ncoreaudiosrate=48000`ncoreaudiosrateuse=1`ncoreaudiobs=512`ncoreaudiobsuse=1`n")
    $written = { param([bool]$Mac)
        $lines = [Collections.Generic.List[string]]::new()
        $let = @{ 'Set-HarnessIniValue' = { param($Section, $Key, $Value) $lines.Add("$Section/$Key=$Value") }.GetNewClosure(); 'Get-HarnessIniValue' = { } }
        Invoke-WithOther $config @{ 'Test-HarnessMac' = { $Mac }.GetNewClosure() } { Invoke-WithOther $setter $let { Set-HarnessAudioConfig -Sr 44100 -Block 256 } }
        @($lines) -join ' ' }
    $onWindows = & $written $false; $onMac = & $written $true
    & $add "a scenario sets the rate and block size of the silent device, and names no device of the Mac ($onMac)" $true (
        $onWindows.StartsWith('audioconfig/mode=4 audioconfig/dummy_srate=44100 audioconfig/dummy_blocksize=256 REAPER/promptendrec=0 ') -and
        $onMac.StartsWith('REAPER/coreaudioindevnew=<none> REAPER/coreaudiooutdevnew=<none> REAPER/coreaudiosrate=44100 REAPER/coreaudiosrateuse=1 REAPER/coreaudiobs=256 REAPER/coreaudiobsuse=1 REAPER/promptendrec=0 '))
    $luaText = [IO.File]::ReadAllText([IO.Path]::Join($PSScriptRoot, '../lua/driver.lua')).Replace("`r`n", "`n")
    & $add 'the driver quits in one place only, and puts a changed project away first when it was given an empty one' $true (
        [regex]::Matches($luaText, 'Main_OnCommand\(40004').Count -eq 1 -and $luaText.Contains("    pcall(flushResult)`n        quit(false)`n") -and $luaText.Contains("    flushResult()`n    quit(true)`nend)`n") -and
        $luaText.Contains("local function quit(canWait)`n    if job.harnessBlank then`n        reaper.Main_openProject(`"noprompt:`" .. job.harnessBlank)`n"))
    if ($IsWindows) { return $cases }

    # ---- whole runs, in a copy of the tool that differs only in the answers of the system: which one it is, where the home
    # directory is, what open and lsof do, and the refusal of every platform but Windows
    $own = "$place/home"; $repo = [IO.Path]::GetFullPath([IO.Path]::Join($PSScriptRoot, '..'))
    foreach ($made in 'tool', 'Library/Application Support/REAPER', 'Library/Logs', 'Library/Audio/Plug-Ins/VST3/Other.vst3', 'Library/Audio/Plug-Ins/Components/Other.component/Contents',
        'build/My Gain.vst3/Contents/MacOS', 'build/My Gain.vst3/Contents/Resources', 'REAPER.app/Contents/MacOS') { $null = [IO.Directory]::CreateDirectory("$own/$made") }
    foreach ($part in 'src', 'lua', 'jsfx', 'schema', 'tests', 'run.ps1', 'doctor.ps1', 'report.ps1') { Copy-Item -LiteralPath "$repo/$part" -Destination "$own/tool" -Recurse }
    $changed = @(foreach ($change in @(
                @('src/MacFiles.psm1', 'function Test-HarnessMac { $IsMacOS }', 'function Test-HarnessMac { $true }'),
                @('src/MacFiles.psm1', '& /usr/bin/id -P', "& /bin/echo 'me:*:501:20::0:0:Me:${own}:/bin/zsh'"),
                @('src/Guard.psm1', "    if (Test-HarnessWindows) { return }`n    Stop-Refuse", "    return`n    Stop-Refuse"),
                @('src/MacProcess.psm1', "'/usr/bin/open'", "'$own/open'"),
                @('src/MacProcess.psm1', "'/usr/sbin/lsof'", "'$own/lsof'"),
                @('src/MacWindows.psm1', '[HarnessMacWin]::Windows($Id)', "[IO.File]::ReadAllLines('$own/panels')"),
                @('src/Plugins.psm1', "function Get-MacLibraries { '/Library', ", 'function Get-MacLibraries { '),
                @('src/Plugins.psm1', 'function Get-MacArchitecture { [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture }', "function Get-MacArchitecture { 'Arm64' }"))) {
            $text = [IO.File]::ReadAllText("$own/tool/$($change[0])")
            if ($text.Split($change[1]).Count -eq 2) { [IO.File]::WriteAllText("$own/tool/$($change[0])", $text.Replace($change[1], $change[2])); 'done' }
        })
    $plist = { param([string]$Program, [string]$More = '') "<plist version=`"1.0`"><dict><key>CFBundleExecutable</key><string>$Program</string>$More</dict></plist>" }
    $pwsh = [Environment]::ProcessPath; $gain = "$own/build/My Gain.vst3/Contents"; $app = "$own/REAPER.app/Contents"; $loaded = "$own/cfg/plugins/My Gain.vst3/Contents/MacOS/Gain"
    foreach ($text in @(
            @("$gain/Info.plist", (& $plist 'Gain')), @("$gain/MacOS/Gain", 'the program'), @("$gain/Resources/moduleinfo.json",
                '{ "Name": "x", "Version": "1.0", "Factory Info": { "Vendor": "Fixture Audio" }, "Classes": [ { "CID": "5A1B2C3D4E5F60718293A4B5C6D7E8F9", "Category": "Audio Module Class", "Name": "My Gain" } ] }'),
            @("$app/Info.plist", (& $plist 'REAPER' '<key>CFBundleShortVersionString</key><string>7.99</string>')), @("$own/Library/Application Support/REAPER/reaper.ini", '[REAPER]'),
            @("$app/MacOS/REAPER", "#!/bin/sh`nFAKE_SPEC='$own/spec.json' exec '$pwsh' -NoProfile -NonInteractive -File '$own/tool/tests/FakeMacReaper.ps1' `"`$@`"`n"),
            @("$own/open", "#!/bin/sh`nshift 2; app=`"`$1`"; shift 2`nnohup `"`$app/Contents/MacOS/REAPER`" `"`$@`" > '$own/said' 2>&1 &`n"),
            @("$own/lsof", "#!/bin/sh`nprintf 'p%s\nftxt\nn%s\n' `"`$4`" '$loaded'`n"))) { [IO.File]::WriteAllText($text[0], $text[1]) }
    foreach ($standIn in "$app/MacOS/REAPER", "$own/open", "$own/lsof") { [IO.File]::SetUnixFileMode($standIn, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
    $wholeConfig = ConvertFrom-Json -AsHashtable $script:RunConfig
    $wholeConfig.scenarios = @($wholeConfig.scenarios | Where-Object { $_['tags'] }); $wholeConfig.Remove('negative')
    $wholeConfig.scenarios[2].id = 'blank' # the empty project the driver leaves for must not be the project of a scenario
    $wholeConfig.scenarios[0].keep = $true; $wholeConfig.signal = @{ seconds = 0.5 }
    [IO.File]::WriteAllText("$own/whole.json", (ConvertTo-Json $wholeConfig -Depth 20))
    $set = { param([hashtable]$More = @{}) [IO.File]::Delete("$own/log"); [IO.File]::WriteAllText("$own/panels", ''); [IO.File]::WriteAllText("$own/spec.json", (ConvertTo-Json -Depth 5 ($More + @{
                    CfgDir = "$own/cfg"; Seen = @(); Log = "$own/log"; Panels = "$own/panels"; Reports = "$own/Library/Logs/DiagnosticReports"; Plugins = @{ 'VST3: My Gain (Fixture Audio)' = @{ Bundle = 'My Gain.vst3'; Cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9'; Program = 'Gain' } } }))) }
    $script = { param([string[]]$Line)
        $savedHome = $env:HOME; $env:HOME = $own
        try { $out = & $pwsh -NoProfile -NonInteractive -File "$own/tool/$($Line[0])" @($Line | Select-Object -Skip 1) 2>&1 } finally { $env:HOME = $savedHome }
        [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out -join ' | ' } }
    $common = '-CfgDir', "$own/cfg", '-PluginDir', "$own/build", '-ReaperExe', "$own/REAPER.app"
    & $set
    $init = & $script @('doctor.ps1', '-Init', '-CfgDir', "$own/cfg")
    $ready = & $script (@('doctor.ps1', '-Config', "$own/whole.json") + $common)
    & $add "doctor.ps1 sets the private directory up and finds everything a run needs ($($changed.Count) changes; $($init.Out); $($ready.Out))" $false ($changed.Count -eq 8 -and $init.Exit -eq 0 -and $ready.Exit -eq 0 -and $ready.Out -clike '*REAPER 7.99*')
    $ran = & $script (@('run.ps1', '-Config', "$own/whole.json", '-ResultDir', "$own/results") + $common)
    $launchesOf = { @(try { [IO.File]::ReadAllLines("$own/log") } catch { }).Count }
    $found = @([IO.Directory]::GetFiles("$own/results", '*.json')); $result = ($found.Count -eq 1) ? (ConvertFrom-Json -AsHashtable ([IO.File]::ReadAllText($found[0]))) : $null
    & $add "a whole run passes: started through open, found and ended by its process, proven by lsof, and each negative case is what it should be ($($ran.Out))" $false (
        $ran.Exit -eq 0 -and $result.verdict -ceq 'PASS' -and $result.launches -eq (& $launchesOf) -and $result.reaper -ceq '7.99' -and $result.platform.system -ceq 'macOS' -and $result.platform.version -cmatch '^\d+\.\d' -and $result.platform.architecture -cin 'arm64', 'x64' -and $result.runs[0].moduleCheck.scanned -eq $result.launches -and
        $result.runs[0].scenarios[0].facts.modules -ceq 'Proven' -and (@($result.runs[0].scenarios | ForEach-Object { $_.id }) -join ' ') -ceq 'learn fast slow blank same-block neg-offset-1-sample neg-track-minus-6db neg-timeout neg-killed neg-skip-marker neg-sentinel-missing neg-default-dir')
    $kept = try { [IO.File]::ReadAllText("$own/results/$($result.manifest)") } catch { "$_" }
    & $add 'the manifest of the renders it kept says that no block size was asked for, nor for learning a rate' $true ($kept -clike '*"render":{"sr":48000,"block":null,"mode":"offline",*' -and $kept -clike '*"pdcReadAt":{"sr":null,"block":null}*')
    & $set; $list = & $script (@('run.ps1', '-List', 'params', '-Config', $file, '-ResultDir', "$own/listed") + $common)
    $listFile = @(try { [IO.Directory]::GetFiles("$own/listed", '*-list-params.json') } catch { }); $listResult = ($listFile.Count -eq 1) ? (ConvertFrom-Json -AsHashtable ([IO.File]::ReadAllText($listFile[0]))) : $null
    & $add "a listing runs no scenario, so none is in its way, and it does not say at which rate it read ($($list.Out))" $false (
        $list.Exit -eq 0 -and $listResult.listing.plugins.Count -eq 1 -and $listResult.listing.readAt.Contains('sr') -and $null -eq $listResult.listing.readAt.sr -and $listResult.listing.readAt.Contains('block') -and $null -eq $listResult.listing.readAt.block)
    $told = & $script @('report.ps1', '-Result', $found[0], '-Out', "$own/results/report.md")
    $toldText = try { [IO.File]::ReadAllText("$own/results/report.md") } catch { '' }
    & $add "report.ps1 reads its result and writes the report ($($told.Exit): $($told.Out))" $false ($told.Exit -eq 0 -and $toldText -clike '# reaper-harness PASS*mac-run*')
    & $set; $refused = & $script (@('run.ps1', '-Config', $file, '-ResultDir', "$own/none") + $common)
    & $add "with a scenario that cannot be run there nothing is started ($($refused.Out))" $true ($refused.Exit -eq 64 -and $refused.Out -clike '*USAGE: 9 of the picked*' -and (& $launchesOf) -eq 0 -and -not [IO.Directory]::Exists("$own/none"))
    $wholeConfig.scenarios = @($wholeConfig.scenarios[0], @{ id = 'sound'; kind = 'device'; layout = 'one' })[1, 0]; [IO.File]::WriteAllText("$own/first.json", (ConvertTo-Json $wholeConfig -Depth 20))
    & $set; $first = & $script (@('run.ps1', '-Config', "$own/first.json", '-ResultDir', "$own/results", '-Only', '^(fast|neg-(skip-marker|sentinel-missing))$') + $common)
    & $add "with a first scenario that cannot be run there, and is not picked, the negative cases are what they should be ($($first.Out))" $false ($first.Exit -eq 0 -and $first.Out -clike '*PASS] neg-skip-marker *PASS] neg-sentinel-missing *')
    $short = { param([hashtable]$More) & $set $More; & $script (@('run.ps1', '-Config', "$own/whole.json", '-ResultDir', "$own/results", '-Only', '^fast$', '-NoNegative') + $common) }
    $nagged = & $short @{ DialogAt = 2; Dialog = "41`t8`ttold`tAbout REAPER v7.99" }
    & $add "the reminder of an evaluation licence ends a launch, which is started once more, as on Windows ($($nagged.Out))" $false ($nagged.Exit -eq 0 -and $nagged.Out -clike '*`[retry`]*evaluation licence reminder*PASS] fast *' -and (& $launchesOf) -eq 4)
    $stuck = & $short @{ DialogAt = 2; Dialog = "42`t8`ttold`tWhat now?" }
    & $add "any other dialog is an INCOMPLETE that names it ($($stuck.Out))" $true ($stuck.Exit -eq 2 -and $stuck.Out -clike '*INCOMPLETE] fast *stuck on dialog unknown-dialog*What now?*')
    $crash = & $short @{ CrashAt = 2 }
    & $add "a REAPER that leaves a crash report has no good launch, though its files are there ($($crash.Out))" $true ($crash.Exit -eq 2 -and $crash.Out -clike '*INCOMPLETE] fast *crash report*' -and $crash.Out -cnotlike '*] crash-report *')
    $workFiles = { @([IO.Directory]::GetFiles("$own/results/work", '*', 'AllDirectories')).Count }
    $workBefore = & $workFiles; $late = & $short @{ CrashAt = 3; CrashLate = $true }; $workAfter = & $workFiles
    & $add "a report that comes after the last launch was looked at ends the round ($($late.Out))" $true ($late.Exit -eq 2 -and $late.Out -clike '*PASS] fast *INCOMPLETE] crash-report *')
    & $add "and leaves its work files ($workBefore, then $workAfter)" $true ($workAfter -gt $workBefore)
    $hidden = & $short @{ HideAt = 3 }; if ([IO.Directory]::Exists("$own/Library/Logs-hidden")) { [IO.Directory]::Move("$own/Library/Logs-hidden", "$own/Library/Logs") }
    & $add "so does a list of reports that cannot be read at the end ($($hidden.Out))" $true ($hidden.Exit -eq 2 -and $hidden.Out -clike '*PASS] fast *INCOMPLETE] crash-report *could not be listed*')
    $touched = & $short @{ Touch = "$own/Library/Application Support/REAPER/reaper.ini" }
    & $add "a REAPER that writes into its default resource directory is a FAIL ($($touched.Out))" $true ($touched.Exit -eq 1 -and $touched.Out -clike '*PASS] fast *default resource directory CHANGED: *')
    [IO.File]::AppendAllText("$own/lsof", "printf 'ftxt\nn/Library/Audio/Plug-Ins/VST3/My Gain.vst3/Contents/MacOS/Gain Dev\n'`n")
    $foreign = & $short
    & $add "one that loads a plugin of the same name from elsewhere proves nothing ($($foreign.Out))" $true ($foreign.Exit -eq 2 -and $foreign.Out -clike '*INCOMPLETE] learn *from outside the private*')
    $cases
}

Export-ModuleMember -Function Get-MacRunCases
