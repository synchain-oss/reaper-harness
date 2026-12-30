# SPDX-License-Identifier: MIT
#
# Self-test cases of a VST3 plugin as macOS has it: a bundle whose program its Info.plist names, copied into the private
# configuration, and proven by what lsof says the process has loaded and by what REAPER says it added. No plugin is loaded:
# the bundles are made up, and so are the answers of lsof and plutil, which only macOS has.
#   Get-MacPluginCases -Tmp <scratch>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'MacFiles', 'MacProcess', 'Host', 'Rpp', 'Plugins', 'Learn', 'Suite') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }
Import-Module (Join-Path $PSScriptRoot 'MacFileCases.psm1') -ErrorAction Stop

$script:Head = '<?xml version="1.0" encoding="UTF-8"?>' + "`n" + '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' + "`n"

function Get-MacPluginCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "mac plugin: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $loadedOf = Get-Command Get-HarnessMacLoadedFiles; $hostRun = Get-Command Invoke-HarnessHost; $install = Get-Command Install-HarnessPlugins
    $asMac = { param([scriptblock]$Body, [hashtable]$More = @{}) Invoke-WithOther $install (@{ 'Test-HarnessMac' = { $true } } + $More) $Body }

    # ---- names and paths
    $private = '/Users/runner/cfg/plugins/My Gain.vst3'; $program = "$private/Contents/MacOS/Gain"
    $names = @($program, '/Library/Audio/Plug-Ins/Components/My Gain.component/Contents/MacOS/Gain', "$private/Contents/Frameworks/libx.dylib", '/usr/lib/libz.dylib' | ForEach-Object { Get-HarnessModuleName $_ })
    & $add 'the program of a VST3 bundle goes by the bundle too, so the AU of the same product is another one' $false (($names -join '|') -ceq 'My Gain.vst3/Contents/MacOS/Gain|Gain|libx.dylib|libz.dylib')
    $inner = '/a/Outer.vst3/Contents/MacOS/In.clap/Contents/MacOS/x'
    $single = [IO.Path]::Join('d', 'My Gain.vst3', 'Contents', 'x86_64-win', 'My Gain.vst3')
    & $add 'REAPER names the bundle around the program, and any other file by its own path' $false (
        (Get-HarnessIdentPath $program) -ceq $private -and (Get-HarnessIdentPath $inner) -ceq '/a/Outer.vst3/Contents/MacOS/In.clap' -and (Get-HarnessIdentPath $single) -ceq $single -and (Get-HarnessModuleName $single) -ceq 'My Gain.vst3')

    # ---- what lsof says
    $listOf = { param([scriptblock]$Lines) Invoke-WithOther $loadedOf @{ 'Get-LoadedLines' = $Lines } { Get-HarnessMacLoadedFiles 70 } }
    $files = & $listOf { 'p70', 'ftxt', 'n/Applications/REAPER.app/Contents/MacOS/REAPER', 'ftxt', "n$program", 'p71', 'ftxt', 'n/not/ours' }.GetNewClosure()
    & $add 'the files of the process that was asked for are listed, and of no other' $false (($files -join '|') -ceq "/Applications/REAPER.app/Contents/MacOS/REAPER|$program")
    $nothing = @({ }, { '' }, { 'p70' }, { 'p71', 'ftxt', 'n/not/ours' }, { 'n/before/any/process' }, { 'p70', 'ftxt', 'npipe' }, { 'lsof: no such process' }, { throw 'no such program' } | Where-Object { $null -ne (& $listOf $_) })
    & $add 'an answer without a file of this process is no list, not an empty one' $true ($nothing.Count -eq 0)
    $own = [Diagnostics.Process]::GetCurrentProcess()
    $asked = Invoke-WithOther $hostRun @{ 'Test-HarnessMac' = { $true }; 'Get-HarnessMacLoadedFiles' = { param([int]$Id) "/loaded/by/$Id" } } { Get-HarnessProcessModulePaths $own }
    & $add 'a launch on macOS asks lsof, about its own process' $false ($asked -ceq "/loaded/by/$PID")

    # ---- the bundle
    $made = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-plugins')
    $bundle = { param([string]$Name, [string]$List, [string]$ProgramFile = 'Gain')
        $null = [IO.Directory]::CreateDirectory([IO.Path]::Join($made, $Name, 'Contents/MacOS')); $null = [IO.Directory]::CreateDirectory([IO.Path]::Join($made, $Name, 'Contents/Resources'))
        if ($List) { [IO.File]::WriteAllText([IO.Path]::Join($made, $Name, 'Contents/Info.plist'), $List) }
        if ($ProgramFile) { [IO.File]::WriteAllText([IO.Path]::Join($made, $Name, 'Contents/MacOS', $ProgramFile), "program of $Name") }
        [IO.File]::WriteAllText([IO.Path]::Join($made, $Name, 'Contents/Resources/moduleinfo.json'), '{ "Name": "x", "Version": "1.0", "Factory Info": { "Vendor": "Fixture Audio" }, "Classes": [ { "CID": "5A1B2C3D4E5F60718293A4B5C6D7E8F9", "Category": "Audio Module Class", "Name": "My Gain" } ] }') }
    $plist = { param([string]$Inside) "$($script:Head)<plist version=`"1.0`"><dict>$Inside</dict></plist>" }
    $naming = { param([string]$Called) "<key>CFBundleExecutable</key><string>$Called</string>" }
    $entryOf = { param([string]$Name, [hashtable]$More = @{}) & $asMac { Get-HarnessPluginEntry $made ([pscustomobject]@{ Id = 'gain'; Bundle = $Name; Class = $null }) } $More }
    & $bundle 'My Gain.vst3' (& $plist "<key>Other</key><dict>$(& $naming 'Wrong')</dict><key>CFBundleName</key><string>x</string>$(& $naming 'A &amp; B')") 'A & B'
    $good = & $entryOf 'My Gain.vst3'
    & $add "the program of a bundle is the one its Info.plist names, whatever the bundle is called ($($good.Why))" $false (
        $good.Why -ceq '' -and $good.Layout -ceq 'bundle' -and $good.Info.Name -ceq 'My Gain' -and $good.Binary -ceq [IO.Path]::Join($made, 'My Gain.vst3', 'Contents/MacOS', 'A & B'))
    & $bundle 'Binary.vst3' "bplist00$([char]1)" 'Gain'
    $converted = & $entryOf 'Binary.vst3' @{ 'Get-PropertyListText' = { param([string]$File) "<plist><dict><key>CFBundleExecutable</key><string>$([IO.Path]::GetFileName($File) -ceq 'Info.plist' ? 'Gain' : '')</string></dict></plist>" } }
    $failed = & $entryOf 'Binary.vst3' @{ 'Get-PropertyListText' = { throw 'plutil ended with exit code 1' } }
    & $add "a property list that is not kept as text is converted, and one that cannot be converted is refused ($($failed.Why))" $true (
        $converted.Why -ceq '' -and $converted.Binary.EndsWith('Gain') -and $failed.Why -ceq 'Binary.vst3 Contents/Info.plist cannot be read: plutil ended with exit code 1')

    $secret = [IO.Path]::Join($made, 'secret.txt'); [IO.File]::WriteAllText($secret, 'Gain')
    $texts = [ordered]@{
        'none'     = & $plist '<key>CFBundleName</key><string>Gain</string>'
        'nested'   = & $plist "<key>Other</key><dict>$(& $naming 'Gain')</dict>"
        'no-text'  = & $plist '<key>CFBundleExecutable</key><true/><key>x</key><string>Gain</string>'
        'twice'    = & $plist "$(& $naming 'Gain')$(& $naming 'Gain')"
        'empty'    = & $plist (& $naming '')
        'above'    = & $plist (& $naming '..')
        'elsewhere' = & $plist (& $naming '../MacOS/Gain')
        'line'     = & $plist (& $naming "Gain`n")
    }
    foreach ($k in $texts.get_Keys()) { & $bundle "$k.vst3" $texts[$k] }
    $unnamed = @($texts.get_Keys() | Where-Object { (& $entryOf "$_.vst3").Why -cne "$_.vst3 Contents/Info.plist does not name its program (CFBundleExecutable)" })
    & $add "a property list that names no program, or something that is no file name, is refused ($($unnamed -join ', '))" $true ($unnamed.Count -eq 0)
    & $bundle 'broken.vst3' '<plist><dict>'
    & $bundle 'entity.vst3' "<!DOCTYPE plist [<!ENTITY a SYSTEM `"$([Uri]::new($secret).AbsoluteUri)`">]><plist><dict>$(& $naming '&a;')</dict></plist>"
    $unreadable = @('broken', 'entity' | Where-Object { (& $entryOf "$_.vst3").Why -cnotlike "$_.vst3 Contents/Info.plist cannot be read: *" })
    & $add 'one that is no property list is refused, and nothing a property list refers to is read' $true ($unreadable.Count -eq 0)
    & $bundle 'windows.vst3' ''
    & $bundle 'empty-one.vst3' (& $plist (& $naming 'Gain')) ''
    [IO.File]::WriteAllText([IO.Path]::Join($made, 'file.vst3'), 'x')
    $whys = @('windows', 'empty-one', 'file' | ForEach-Object { (& $entryOf "$_.vst3").Why }) -join '|'
    & $add "a bundle for another system, one without its program and a single file are refused ($whys)" $true (
        $whys -ceq 'windows.vst3 has no Contents/Info.plist, so it is no bundle for macOS|empty-one.vst3 has no macOS program (Contents/MacOS/Gain)|file.vst3 is a single file; on macOS a VST3 plugin is a bundle, which is a directory')

    # ---- REAPER itself
    $appOf = { param([string]$Called, [string]$List, [string]$ProgramFile = 'REAPER') & $bundle $Called $List $ProgramFile; [IO.Path]::Join($made, $Called) }
    $isReaper = & $naming 'REAPER'; $short = '<key>CFBundleShortVersionString</key><string>7.86.0</string>'; $long = '<key>CFBundleVersion</key><string>7.86.0_abc</string>'
    $app = & $appOf 'REAPER.app' (& $plist "$long$isReaper$short")
    $older = & $appOf 'Only Long.app' (& $plist "$isReaper$long")
    $told = @($app, "$app/", $older | ForEach-Object { Get-HarnessMacReaperVersion $_ }) -join ' '
    & $add "the version of REAPER is the one its Info.plist tells ($told)" $false ($told -ceq '7.86.0 7.86.0 7.86.0_abc')
    [IO.File]::WriteAllText([IO.Path]::Join($made, 'File.app'), 'x')
    $notReaper = [ordered]@{
        'nothing there' = [IO.Path]::Join($made, 'None.app'), 'REAPER.app not found*'; 'a file' = [IO.Path]::Join($made, 'File.app'), 'REAPER.app not found*'
        'the program in it' = [IO.Path]::Join($app, 'Contents/MacOS/REAPER'), 'REAPER.app not found*'; 'no app' = [IO.Path]::Join($made, 'My Gain.vst3'), 'REAPER.app not found*'
        'another app' = (& $appOf 'Other.app' (& $plist "$(& $naming 'Other')$short") 'Other'), 'Other.app is not REAPER*'; 'its program gone' = (& $appOf 'Gone.app' (& $plist "$isReaper$short") ''), 'Gone.app is not REAPER*'
        'no version' = (& $appOf 'Bare.app' (& $plist $isReaper)), 'Bare.app does not tell its version'; 'no property list' = (& $appOf 'Empty.app' ''), 'Empty.app has no Contents/Info.plist*'
    }
    $taken = @($notReaper.get_Keys() | Where-Object { $case = $notReaper[$_]; (Get-Refusal { Get-HarnessMacReaperVersion $case[0] }) -cnotlike "PLUGIN: $($case[1])" })
    & $add "anything else is refused: $($notReaper.get_Keys() -join ', ') ($($taken -join ', '))" $true (-not $taken)
    $preflight = Get-Command Get-HarnessPreflight
    $look = { param([string]$Exe) Invoke-WithOther $preflight @{ 'Test-HarnessMac' = { $true }; 'Get-HarnessReaperProcessIds' = { } } { Get-HarnessPreflight -ReaperExe $Exe -PluginDir $made -Config ([pscustomobject]@{ Plugins = [ordered]@{} }) } }
    $there = & $look $app; $absent = & $look ([IO.Path]::Join($made, 'None.app'))
    & $add "the preflight on macOS tells that version, or why there is no REAPER ($($there.Reasons -join '; '))" $true (
        $there.ReaperVersion -ceq '7.86.0' -and $there.Reasons.Count -eq 0 -and $absent.ReaperVersion -ceq '' -and $absent.Reasons.Count -eq 1 -and $absent.Reasons[0] -clike 'REAPER.app not found*')
    $usual = Invoke-WithOther $preflight @{ 'Test-HarnessMac' = { $true }; 'Assert-HarnessPlatform' = { } } { Get-HarnessDefaultReaperExe }
    & $add 'without -ReaperExe it is the one in /Applications' $false ($usual -ceq '/Applications/REAPER.app')

    # ---- what REAPER says it added
    $cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9'; $shown = 'VST3: My Gain (Fixture Audio)'
    $row = [pscustomobject]@{ Binary = $program; BinaryLeaf = 'My Gain.vst3/Contents/MacOS/Gain'; Info = [pscustomobject]@{ Name = 'My Gain'; Vendor = 'Fixture Audio'; Cid = $cid } }
    $same = { param($a, $b) [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase) }
    $one = @([pscustomobject]@{ Key = 'gain|'; Plugin = 'gain'; State = ''; Params = [ordered]@{} })
    $saved = Get-HarnessFxBlocks "<REAPER_PROJECT`n  <TRACK`n    NAME `"learn-1`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      <VST `"$shown`" x 0 `"`" 1{$cid} `"`"`n        S`n      >`n    >`n  >`n>`n"
    $said = { param([string]$Path)
        $learned = Test-HarnessLearnReport -Variants $one -Installed @{ gain = $row } -Saved $saved -SameFile $same -Report @{ fx1_idx = '0'; fx1_name = $shown; fx1_offline = 'false'; fx1_ident = "$Path<1{$cid" }
        $swept = Read-HarnessParamListing -Key 'fx1_' -Sweep @{ Names = @('Gain') } -Installed $row -SameFile $same -Report @{
            fx1_name = $shown; fx1_nparams = '1'; fx1_lcount = '1'; fx1_lcount_end = '1'; fx1_l0_name = 'Gain'; fx1_l0_exact = 'true'; fx1_l0_value = '0.5'; fx1_l0_display = '1'; fx1_l0_dexact = 'true'; fx1_l0_ident = '0'
            fx1_s1_idx = '0'; fx1_s1_name = $shown; fx1_s1_ident = "$Path<1{$cid"; fx1_s1_index = 'missing' }
        $classed = (Read-HarnessClassListing -Installed @{ gain = $row } -SameFile $same -Report @{ classes = '1'; c1_name = $shown; c1_ident = $private; c1_idx = '0'; c1_fxname = $shown; c1_fxident = "$Path<1{$cid"; c1_nparams = '1' }).ByPlugin.gain
        "$($learned.Fail.Count) $($learned.Foreign.Count) $($learned.Blocks.Count) $([bool]("$($swept.Problem) $($swept | ConvertTo-Json -Depth 5 -Compress)" -clike '*is not the plugin that was learned*')) $($classed.Classes.Count) $($classed.Whys.Count)" }
    $right = & $said $private; $wrong = & $said '/Library/Audio/Plug-Ins/VST3/My Gain.vst3'
    & $add "a plugin is the private copy when REAPER names its bundle ($right)" $false ($right -ceq '0 0 1 False 1 0')
    & $add "one of the same name from another directory is not ($wrong)" $true ($wrong -ceq '0 1 0 True 0 1')
    $jobs = [Collections.Generic.List[object]]::new()
    $ctx = [pscustomobject]@{ Config = [pscustomobject]@{ Plugins = [ordered]@{ gain = $null } }; Installed = @{ gain = $row }; Limits = @{ learnTimeoutSec = 1 } }
    $noLaunch = @{ 'Invoke-HarnessLuaStep' = { param($Job) $jobs.Add($Job); throw 'far enough' }.GetNewClosure() }
    $stopped = Get-Refusal { Invoke-WithOther (Get-Command Invoke-HarnessClassListing) $noLaunch { Invoke-HarnessClassListing -Ctx $ctx } }
    & $add 'the driver is given the bundle too, to find the classes of a plugin by' $false ($stopped -ceq 'far enough' -and (@($jobs[0].binaries) -join '|') -ceq $private)
    $seen = { param([string[]]$Paths) (Get-HarnessModuleVerdict -Expected @{ $row.BinaryLeaf = $row.Binary } -Seen @{ $row.BinaryLeaf = $Paths } -SameFile $same).Verdict }
    & $add 'the loaded file proves it, and the same bundle loaded from elsewhere does the opposite' $true ((& $seen @($program)) -ceq 'Proven' -and (& $seen @($program, '/Library/Audio/Plug-Ins/VST3/My Gain.vst3/Contents/MacOS/Gain')) -ceq 'Foreign' -and (& $seen @()) -ceq 'Unseen')
    $beside = "$private/Contents/MacOS/libx.dylib"; $renamed = '/Library/Audio/Plug-Ins/VST3/My Gain.vst3/Contents/MacOS/Gain Dev'
    $states = (& $seen @($beside)), (& $seen @($beside, $program)), (& $seen @($program, $renamed)) -join ' '
    & $add "a library beside the program is neither proof nor another plugin, and a bundle of the same name with another program is one ($states)" $true ($states -ceq 'Unseen Proven Foreign')
    $round = { param([string[]]$Paths)
        $launch = [pscustomobject]@{ Scenario = 's'; Label = ''; Plugins = @('gain'); Status = 'Exited'; ModuleScans = 1; Modules = @{ $row.BinaryLeaf = @($Paths) }; PluginModules = @($Paths) }
        $verdict = Get-HarnessModuleCheck -Ctx @{ Installed = @{ gain = $row }; Jsfx = @{}; LaunchLog = @($launch) } -SameFile $same
        "$($verdict.Status) $($verdict.Facts.otherPlugins) $($verdict.Facts.unseen.Count) $($verdict.Facts.foreign.Count)" }
    $rounds = (& $round @($beside, $program)), (& $round @($beside)), (& $round @($program, $renamed)) -join '|'
    & $add "and so it is for the whole round: such a library is not counted, and the other bundle ends it ($rounds)" $true ($rounds -ceq 'PASS 0 0 0|PASS 0 1 0|INCOMPLETE 1 0 1')
    if ($IsWindows) { return $cases }

    # ---- the tools: what they are asked, and that what they complain about goes nowhere
    $tools = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-tools'); $null = [IO.Directory]::CreateDirectory($tools)
    foreach ($toolName in 'lsof', 'plutil') {
        [IO.File]::WriteAllText("$tools/$toolName", "#!/bin/sh`necho `"cannot read /Users/runner/x`" >&2`nprintf '%s|' `"`$@`"`n")
        [IO.File]::SetUnixFileMode("$tools/$toolName", [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    }
    $lsofSaid = @(Invoke-WithOther $loadedOf @{ 'Get-FilesTool' = { "$tools/lsof" }.GetNewClosure() } { & $loadedOf.Module { Get-LoadedLines 70 } } 2>&1) -join ' '
    $listSaid = @(Invoke-WithOther $install @{ 'Get-PlistTool' = { "$tools/plutil" }.GetNewClosure() } { & $install.Module { Get-PropertyListText '/a b/Info.plist' } } 2>&1) -join ' '
    & $add "lsof is asked for what one process has loaded, plutil for the list as text, and neither shows a path when it fails ($lsofSaid $listSaid)" $true ($lsofSaid -ceq '-w|-a|-p|70|-d|txt|-Fn|' -and $listSaid -ceq '-convert|xml1|-o|-|--|/a b/Info.plist|')

    # ---- the private copy
    $cfg = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-plugin-cfg'); $null = [IO.Directory]::CreateDirectory($cfg)
    $source = $good.Binary; $modes = [IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, OtherRead'
    [IO.File]::SetUnixFileMode($source, $modes)
    $plugins = [ordered]@{ gain = [pscustomobject]@{ Id = 'gain'; Kind = 'vst3'; Bundle = 'My Gain.vst3'; Class = $null; Resources = @() } }
    $copies = @(& $asMac { Install-HarnessPlugins -Plugins $plugins -PluginDir $made } @{ 'Get-HarnessPinnedCfgDir' = { $cfg }.GetNewClosure() })
    $copy = $copies[0]
    & $add "the private copy is the whole bundle, its program can still be run, and it goes by the bundle ($($copy.BinaryLeaf))" $false (
        $copies.Count -eq 1 -and $copy.Binary -ceq "$cfg/plugins/My Gain.vst3/Contents/MacOS/A & B" -and $copy.BinaryLeaf -ceq 'My Gain.vst3/Contents/MacOS/A & B' -and $copy.Sha256 -ceq (Get-HarnessSha256 $source) -and
        [IO.File]::GetUnixFileMode($copy.Binary) -eq $modes -and [IO.File]::Exists("$cfg/plugins/My Gain.vst3/Contents/Resources/moduleinfo.json"))

    # ---- one that is running already. On a Mac a copy of a program of the system was not there to be found, so there this
    # process is asked for, by its own name in capitals. That a real REAPER is found has to be seen there.
    if ($IsMacOS) {
        $me = Get-Process -Id $PID; $now = @(Get-HarnessReaperProcessIds $me.ProcessName.ToUpperInvariant())
        & $add "a program that is running is found by its name in capitals ($($now -join ','))" $true ($PID -in $now -and $PID -notin @(Get-HarnessReaperProcessIds))
    } else {
        $running = "$cfg/REAPER"; Copy-Item -LiteralPath '/bin/sleep' -Destination $running
        $before = @(Get-HarnessReaperProcessIds); $somebodys = Start-Process -FilePath $running -ArgumentList '60' -PassThru
        try { $now = @(Get-HarnessReaperProcessIds) } finally { $somebodys.Kill() }
        & $add "a REAPER that is running is found, by the name its program has on macOS ($($now -join ','))" $true ($somebodys.Id -in $now -and $somebodys.Id -notin $before)
    }
    $cases
}

Export-ModuleMember -Function Get-MacPluginCases
