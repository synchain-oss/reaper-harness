# SPDX-License-Identifier: MIT
#
# Self-test cases of a run as macOS would have it: which scenarios it may have, and the sound device REAPER is given.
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
    { "id": "many", "kind": "instances", "plugins": ["gain"] }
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
    $fit = @(& $unfitOf @(@($conf.Scenarios | Where-Object { $_.id -cin 'fast', 'slow', 'saved' }) + @((Select-HarnessScenarios -Config $conf).Negative | Where-Object { $_.builtin })))
    & $add "offline renders, those at 1x, saving and reopening and the built-in negative cases can be run ($($fit -join ', '))" $false ($fit.Count -eq 0)
    $unfit = @(& $unfitOf @(@($conf.Scenarios) + @([pscustomobject]@{ id = 'reports'; kind = 'render'; mode = 'offline'; report = [ordered]@{ blocks = 1 } }, [pscustomobject]@{ id = 'moves'; kind = 'transport' }, [pscustomobject]@{ id = 'theirs'; kind = 'their-kind' })))
    & $add "what needs the silent sound device or a count of handles cannot, nor a kind nothing is known about ($($unfit -join ', '))" $true (
        (@($unfit | ForEach-Object { ($_ -split ' ')[0] }) -join ' ') -ceq 'live saved-live sound many reports moves theirs' -and $unfit[5] -ceq 'moves (it needs the silent sound device)')
    # The suite itself, let through the guards as no run is, up to the preflight
    $asked = { param([bool]$Mac, [hashtable]$More)
        $let = @{ 'Initialize-HarnessCfg' = { }; 'Assert-HarnessResultDir' = { }; 'Get-HarnessGuiLockSet' = { }; 'Test-HarnessMac' = { $Mac }.GetNewClosure(); 'Get-HarnessPreflight' = { throw 'far enough' } }
        Get-Refusal { Invoke-WithOther $suite $let { Invoke-HarnessSuite -Config $file -PluginDir $place -ResultDir $place -ReaperExe 'x' @More } } }
    $all = & $asked $true @{}; $some = & $asked $true @{ Tags = 'mac' }; $elsewhere = & $asked $false @{}
    & $add "a scenario that is picked and cannot be run there is refused by name, not left out ($all)" $true ($all -clike 'USAGE: 5 of the picked scenarios cannot be run on macOS, pick others with -Only or -Tags: live (*), saved-live (*), sound (*), many (*), neg-live (*)')
    & $add "without those the run goes on, and on Windows it does with them ($some, $elsewhere)" $false ($some -ceq 'far enough' -and $elsewhere -ceq 'far enough')

    # ---- the sound device
    $iniOf = { param([string]$Name, [bool]$Mac)
        $cfgDir = [IO.Path]::Join($place, $Name)
        $let = @{ 'Assert-HarnessOutsideDefaultDir' = { $cfgDir }.GetNewClosure(); 'Assert-HarnessCfgDir' = { }; 'Test-HarnessMac' = { $Mac }.GetNewClosure() }
        $null = Invoke-WithOther $config $let { New-HarnessCfgDir $cfgDir }
        [IO.File]::ReadAllText([IO.Path]::Join($cfgDir, 'reaper.ini')) }
    $here = & $iniOf 'cfg-windows' $false; $there = & $iniOf 'cfg-mac' $true
    & $add '-Init: on Windows the new reaper.ini has the silent device' $false ($here -ceq "[REAPER]`npromptendrec=0`nverchk=0`n[audioconfig]`nmode=4`ndummy_srate=48000`ndummy_blocksize=512`n")
    & $add '-Init: on macOS it has no input, and the default output at the rate it has' $false (
        $there -ceq "[REAPER]`npromptendrec=0`nverchk=0`ncoreaudioindevnew=<none>`ncoreaudiooutdevnew=<default system devices>`ncoreaudiosrateuse=0`ncoreaudiobsuse=0`n")
    $written = { param([bool]$Mac)
        $lines = [Collections.Generic.List[string]]::new()
        $let = @{ 'Set-HarnessIniValue' = { param($Section, $Key, $Value) $lines.Add("$Section/$Key=$Value") }.GetNewClosure(); 'Get-HarnessIniValue' = { } }
        Invoke-WithOther $config @{ 'Test-HarnessMac' = { $Mac }.GetNewClosure() } { Invoke-WithOther $setter $let { Set-HarnessAudioConfig -Sr 44100 -Block 256 } }
        @($lines) -join ' ' }
    $onWindows = & $written $false; $onMac = & $written $true
    & $add "a scenario sets its rate and block size where they are those of the silent device, and never the ones of a real one ($onMac)" $true (
        $onWindows.StartsWith('audioconfig/mode=4 audioconfig/dummy_srate=44100 audioconfig/dummy_blocksize=256 REAPER/promptendrec=0 ') -and
        $onMac.StartsWith('REAPER/coreaudioindevnew=<none> REAPER/coreaudiooutdevnew=<default system devices> REAPER/coreaudiosrateuse=0 REAPER/coreaudiobsuse=0 REAPER/promptendrec=0 ') -and -not $onMac.Contains('44100'))
    $cases
}

Export-ModuleMember -Function Get-MacRunCases
