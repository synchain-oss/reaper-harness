# SPDX-License-Identifier: MIT
#
# Self-test cases of the scan shield and the plugin path as macOS has them (src/Plugins.psm1): where REAPER looks for
# plugins there, and the lines in its cache that keep it from loading any but the ones under test. The plugins are made up;
# nothing of the machine is listed.
#   Get-MacScanCases -Tmp <scratch>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'Plugins') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }
Import-Module (Join-Path $PSScriptRoot 'MacFileCases.psm1') -ErrorAction Stop

function Get-MacScanCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "mac scan: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $install = Get-Command Install-HarnessPlugins; $module = $install.Module
    $dir = [IO.Path]::Join((Resolve-HarnessRealPath $Tmp), 'mac-scan'); $own = "$dir/home"; $cfg = "$dir/cfg"
    $null = [IO.Directory]::CreateDirectory($own); $null = [IO.Directory]::CreateDirectory("$cfg/plugins")
    $mac = @{ 'Test-HarnessMac' = { $true }; 'Get-MacArchitecture' = { 'Arm64' }; 'Get-HarnessAccountHome' = { $own }.GetNewClosure(); 'Get-HarnessPinnedCfgDir' = { $cfg }.GetNewClosure() }
    $asMac = { param([scriptblock]$Body, [hashtable]$More = @{}) $with = $mac.Clone(); foreach ($k in $More.get_Keys()) { $with[$k] = $More[$k] }; Invoke-WithOther $install $with $Body }
    $keysOf = { param([string]$Of) @(& $module { param($n) Get-MacCacheKeys $n } $Of) }

    # ---- names
    $plain = & $keysOf 'My Gain-2.vst3'
    $accent = & $keysOf "Pl$([char]0xFC)g [x].vst3"
    & $add "a plain name has the spelling REAPER was seen to use ($($plain -join '|'))" $false ($plain[0] -ceq 'My_Gain_2.vst3' -and $plain.Count -eq 2 -and $plain[1] -ceq 'My_Gain-2.vst3')
    & $add 'any other name has every spelling it could have, an accent as one character, as its bytes and in both of its forms' $true (
        @('Pl_g__x_.vst3', 'Pl__g__x_.vst3', "Pl$([char]0xC3)$([char]0xBC)g__x_.vst3", 'Plu_g__x_.vst3', 'Plu__g__x_.vst3', "Plu$([char]0xCC)$([char]0x88)g__x_.vst3" | Where-Object { $_ -cnotin $accent }).Count -eq 0 -and $accent.Count -eq 6)
    $loadable = { param([string]$Name) [IO.File]::WriteAllText("$dir/$Name", 'x'); [bool](Get-HarnessTreeScan "$dir/$Name").Loadable }
    $asOthers = & $asMac { 'a.vst', 'a.dylib', 'a.vst3', 'a.txt' | ForEach-Object { & $loadable $_ } }
    & $add 'a resource that REAPER for macOS would load is one there, and only there' $true (($asOthers -join ' ') -ceq 'True True True False' -and -not (Invoke-WithOther $install @{ 'Test-HarnessMac' = { $false } } { & $loadable 'a.vst' }))
    $intel = Get-Refusal { & $asMac { Get-HarnessForeignScanDirs } @{ 'Get-MacArchitecture' = { 'X64' } } }
    & $add 'a Mac whose names for all this are not known is refused' $true ($intel -clike 'PLUGIN: this Mac has no Apple silicon: *')

    if ($IsWindows) { return $cases }

    # ---- the plugin path
    $written = [Collections.Generic.List[string]]::new()
    $writer = @{ 'Set-HarnessIniValue' = { param($Section, $Key, $Value) $written.Add("[$Section]$Key=$Value") }.GetNewClosure() }
    $private = [IO.Path]::Join($cfg, 'plugins')
    $want = "vstpath_arm64=~/mine;/Library/Audio/Plug-Ins/VST3;$([IO.Path]::Join($own, 'Library'))/Audio/Plug-Ins/VST3;$private"
    foreach ($before in "vstpath_arm64=$private;~/mine", $want) {
        [IO.File]::WriteAllText("$cfg/reaper.ini", "[REAPER]`nvstpath64=/other`n$before`n")
        & $asMac { Set-HarnessPluginPath } $writer
    }
    & $add 'the private plugins directory is last in the path of this platform, after the system directories, and stays like that' $false (
        ($written -join '|') -ceq "[REAPER]$want|[REAPER]$want")
    $dirs = & $asMac { Get-HarnessForeignScanDirs }
    & $add 'everything REAPER could look into is listed: the path, with ~ as the home directory, and the system directories for VST3 and VST' $false (
        ($dirs -join '|') -ceq "$own/mine|/Library/Audio/Plug-Ins/VST3|$own/Library/Audio/Plug-Ins/VST3|/Library/Audio/Plug-Ins/VST|$own/Library/Audio/Plug-Ins/VST")

    # The ini in bytes: REAPER has UTF-8 in it, and what is written goes through the real Set-HarnessIniValue.
    # The last byte of the last letter here is a space of its own (A0) to whoever reads byte by byte
    $accented = "$own/Pl$([char]0xFC)gins $([char]0x97F3) l$([char]0xE0)"; $iniFile = "$cfg/reaper.ini"
    [IO.File]::WriteAllText($iniFile, "[REAPER]`nvstpath_arm64=$accented`n", [Text.UTF8Encoding]::new($false))
    $pin = { param([scriptblock]$Body) $guard = (Get-Command Set-HarnessIniValue).Module # nothing is pinned in this process, and nothing is afterwards
        try { & $guard { param($f) New-Variable -Name HarnessPinnedCfgIni -Value $f -Scope Script } $iniFile; Invoke-WithOther 'Set-HarnessIniValue' @{ 'Get-HarnessCfgArgument' = { } } $Body } finally { & $guard { Remove-Variable -Name HarnessPinnedCfgIni -Scope Script } } }
    $wrote = & $pin { & $asMac { Set-HarnessPluginPath } }
    $nowThere = [IO.File]::ReadAllText($iniFile, [Text.UTF8Encoding]::new($false, $true)) # throws where it is not UTF-8
    $wroteAgain = & $pin { & $asMac { Set-HarnessPluginPath } }
    & $add "a directory with an accent in its name is looked into, and is written back as it was ($wrote $wroteAgain)" $true (
        $wrote -and -not $wroteAgain -and $nowThere.Contains("`nvstpath_arm64=$accented;/Library/Audio/") -and (& $asMac { Get-HarnessForeignScanDirs })[0] -ceq $accented)
    $wide = "$own/Wide$([char]0x3000)"; [IO.File]::WriteAllText($iniFile, "[REAPER]`nvstpath_arm64= $wide `n", [Text.UTF8Encoding]::new($false))
    & $add 'a space that is not one of an ini is part of the name' $true ((& $asMac { Get-HarnessForeignScanDirs })[0] -ceq $wide -and (Get-HarnessPluginPathValue -Current " $wide ;$own/mine" -Private $private -System @()) -ceq "$wide;$own/mine;$private")
    [IO.File]::WriteAllText($iniFile, "[REAPER]`nvstpath_arm64=$accented`n", [Text.UTF8Encoding]::new($false))
    $asThere = & $asMac { & $module { Get-IniPluginPath 'vstpath_arm64' } } @{ 'Test-HarnessMac' = { $false } }
    & $add 'on Windows it is read the same way' $false ($asThere -ceq $accented)

    # ---- what is there. Time: whole seconds, of the bundle itself
    $at = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc); $stampOf = { param([datetime]$When) ConvertTo-HarnessCacheStamp $When }
    $place = { param([string]$Path, [switch]$AsFile, [datetime]$When = $at)
        $null = [IO.Directory]::CreateDirectory(($AsFile ? [IO.Path]::GetDirectoryName($Path) : "$Path/Contents/MacOS"))
        if ($AsFile) { [IO.File]::WriteAllText($Path, 'x'); [IO.File]::SetLastWriteTimeUtc($Path, $When) } else { [IO.File]::WriteAllText("$Path/Contents/MacOS/Inner.vst3", 'x'); [IO.Directory]::SetLastWriteTimeUtc($Path, $When) } }
    & $place "$own/mine/Maker/Deep.vst3" -When $at.AddMilliseconds(700)
    & $place "$own/mine/Old.vst"; & $place "$own/mine/Lib-1.dylib" -AsFile; & $place "$own/mine/notes.txt" -AsFile
    & $place "$own/elsewhere/Linked.vst3" -When $at.AddHours(1); & $place "$own/elsewhere/dir/Far.vst3"
    $null = [IO.Directory]::CreateSymbolicLink("$own/mine/Linked.vst3", "$own/elsewhere/Linked.vst3")
    $null = [IO.Directory]::CreateSymbolicLink("$own/mine/more", "$own/elsewhere/dir")
    $null = [IO.Directory]::CreateSymbolicLink("$own/mine/round", "$own/mine")
    $null = [IO.File]::CreateSymbolicLink("$own/mine/Gone.vst3", "$own/none")
    & $place "$own/mine/My-Gain.vst3"
    $scan = & $asMac { Get-HarnessScanItems @("$own/mine", "$own/none", "$own/mine") }
    $shown = @($scan.Items | ForEach-Object { "$($_.Key)=$($_.Stamp)" } | Sort-Object -Unique)
    $expected = @("Deep.vst3=$(& $stampOf $at)", "Far.vst3=$(& $stampOf $at)", "Lib_1.dylib=$(& $stampOf $at)", "Lib-1.dylib=$(& $stampOf $at)", "Linked.vst3=$(& $stampOf $at.AddHours(1))", "My_Gain.vst3=$(& $stampOf $at)", "My-Gain.vst3=$(& $stampOf $at)", "Old.vst=$(& $stampOf $at)")
    & $add "bundles, libraries and what links lead to are found, each directory once, with the time in whole seconds; nothing inside a bundle ($($scan.Files))" $true (
        ($shown -join '|') -ceq (($expected | Sort-Object -Unique) -join '|') -and $scan.Files -eq 6 -and $scan.Unshielded -eq 0)

    $null = [IO.Directory]::CreateDirectory("$own/partly/a\b"); & $place "$own/partly/Seen.vst3"; & $place "$own/partly/shut/Hidden.vst3"
    [IO.File]::SetUnixFileMode("$own/partly/shut", [IO.UnixFileMode]::None)
    try {
        $isShut = try { $null = [IO.Directory]::GetFileSystemEntries("$own/partly/shut"); 0 } catch { 1 } # root is refused nothing
        $partly = & $asMac { Get-HarnessScanItems @("$own/partly", "$own/none") }
        $partlyUnits = & $module { param($d) Get-MacUnits @($d) } "$own/partly"
    } finally { [IO.File]::SetUnixFileMode("$own/partly/shut", [IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
    & $add "a directory that is there and cannot be looked into is told in the result and stops nothing; one that is not there is not ($($partly.Unshielded) $($partlyUnits.Unshielded))" $true (
        $partly.Files -eq 2 - $isShut -and $partly.Unshielded -eq 1 + $isShut -and $partlyUnits.Unshielded -eq 1 + $isShut)

    # ---- the cache
    $cacheFile = "$cfg/reaper-vstplugins_arm64.ini"
    $library = { "$own/Library" }.GetNewClosure() # only this one: a Mac has plugins in /Library, which are not to be read here
    $listed = @{ 'Get-HarnessForeignScanDirs' = { , @("$own/mine") }.GetNewClosure(); 'Get-MacLibraries' = $library }
    $shield = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    $text = [IO.File]::ReadAllText($cacheFile)
    & $add "every plugin but the one under test gets a line that says it was scanned ($($shield.Scanned) files, $($shield.Added) lines)" $false (
        $shield.Scanned -eq 6 -and $shield.Added -eq 6 -and $shield.Unshielded -eq 0 -and $text.StartsWith("[vstcache]`n") -and $text.Contains("`nDeep.vst3=$(& $stampOf $at)`n") -and -not $text.Contains('Gain') -and -not [IO.File]::Exists("$cfg/reaper-vstplugins64.ini"))
    [IO.File]::WriteAllText($cacheFile, $text.Replace("Old.vst=$(& $stampOf $at)", "Old.vst=$(& $stampOf $at),123{45,Old (Maker)") + "My_Gain.vst3=00,1{2,My Gain`nMy_Gain.vst3<1=x`nMy-Gain.vst3=00`n")
    & $place "$own/mine/Pl$([char]0xFC)g.vst3"
    [IO.Directory]::SetLastWriteTimeUtc("$own/mine/Maker/Deep.vst3", $at.AddSeconds(1))
    $again = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    $text = [IO.File]::ReadAllText($cacheFile)
    & $add "a line that is up to date stays, one of another time is replaced, those of the one under test go, and an accent is written as REAPER would ($($again.Replaced) $($again.Removed))" $true (
        $again.Replaced -eq 1 -and $again.Removed -eq 3 -and $text.Contains("`nOld.vst=$(& $stampOf $at),123{45,Old (Maker)`n") -and $text.Contains("`nDeep.vst3=$(& $stampOf $at.AddSeconds(1))`n") -and
        -not $text.Contains('Gain') -and $text.Contains("`nPl$([char]0xFC)g.vst3=$(& $stampOf $at)`n"))
    $strange = "$own/strange"; & $place "$strange/two`nlines.vst3"; & $place "$strange/less<than.vst3"
    $listedStrange = @{ 'Get-HarnessForeignScanDirs' = { , @($strange) }.GetNewClosure(); 'Get-MacLibraries' = $library }
    $before = @([IO.File]::ReadAllLines($cacheFile)); $one = & $asMac { Update-HarnessScanCache } $listedStrange; $two = & $asMac { Update-HarnessScanCache } $listedStrange
    $after = @([IO.File]::ReadAllLines($cacheFile))
    & $add "a name with a line break or a < gets one line, once ($($one.Added) $($two.Added))" $true (
        $one.Added -eq 2 -and $two.Added -eq 0 -and $after.Count -eq $before.Count + 2 -and "two_lines.vst3=$(& $stampOf $at)" -cin $after -and "less_than.vst3=$(& $stampOf $at)" -cin $after)
    & $add 'where there is no Audio Unit nothing is written about them' $false (-not [IO.File]::Exists("$cfg/reaper-auplugins_arm64.ini") -and -not [IO.File]::Exists("$cfg/reaper-auplugins_arm64-bc.ini"))

    # ---- Audio Units
    $units = "$own/Library/Audio/Plug-Ins/Components"
    $unit = { param([string]$Name, [string]$Type, [string]$Sub = 'Gain', [string]$Maker = 'Made') "<dict><key>description</key><string>x</string><key>manufacturer</key><string>$Maker</string><key>name</key><string>$Name</string><key>subtype</key><string>$Sub</string><key>type</key><string>$Type</string><key>version</key><integer>1</integer></dict>" }
    $bundle = { param([string]$Folder, [string]$Says)
        $null = [IO.Directory]::CreateDirectory("$Folder/Contents")
        [IO.File]::WriteAllText("$Folder/Contents/Info.plist", "<?xml version=`"1.0`" encoding=`"UTF-8`"?>`n<!DOCTYPE plist PUBLIC `"-//Apple//DTD PLIST 1.0//EN`" `"http://www.apple.com/DTDs/PropertyList-1.0.dtd`">`n<plist version=`"1.0`"><dict><key>CFBundleExecutable</key><string>x</string>$Says</dict></plist>") }
    $array = { param([string[]]$Rows) "<key>AudioComponents</key><array>$($Rows -join '')</array>" }
    & $bundle "$units/Two.component" (& $array @((& $unit 'Maker: My Gain' 'aufx'), (& $unit 'Maker:Keys' 'aumu' 'Key1')))
    & $bundle "$own/elsewhere/Far.component" (& $array @(, (& $unit "Maker: Pl$([char]0xFC)g" 'aumf')))
    $null = [IO.Directory]::CreateSymbolicLink("$units/more", "$own/elsewhere")
    $first = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    $mainFile = "$cfg/reaper-auplugins_arm64.ini"; $restFile = "$cfg/reaper-auplugins_arm64-bc.ini"
    $keyLine = 'AU Maker:Keys Maker:Keys 1635085685 8 1635085685 1264941361 1298228325'; $gainLine = 'AU "Maker: My Gain" "Maker: My Gain" 1635083896 8 1635083896 1197566318 1298228325'
    $farLine = "AU `"Maker: Pl$([char]0xFC)g`" `"Maker: Pl$([char]0xFC)g`" 1635085670 8 1635085670 1197566318 1298228325"
    $sorted = { param([string]$Path) (@([IO.File]::ReadAllLines($Path)) | Sort-Object -CaseSensitive) -join '|' }
    & $add "every Audio Unit is one REAPER has seen already: what it is, and its codes as numbers ($($first.Scanned) $($first.Added))" $true (
        [IO.File]::ReadAllText($mainFile).StartsWith("[auplugins]`n") -and
        (& $sorted $mainFile) -ceq ((@('[auplugins]', 'Maker: My Gain=<!inst>', 'Maker:Keys=<inst>', "Maker: Pl$([char]0xFC)g=<!inst>") | Sort-Object -CaseSensitive) -join '|') -and
        (& $sorted $restFile) -ceq ((@($keyLine, $gainLine, $farLine) | Sort-Object -CaseSensitive) -join '|') -and $first.Scanned -eq 10 -and $first.Added -eq 6 -and $first.Unshielded -eq 0)
    $asRead = [IO.File]::ReadAllText($mainFile) + [IO.File]::ReadAllText($restFile)
    $null = [IO.Directory]::CreateDirectory("$units/Broken.component")
    $second = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    & $add 'a second time there is nothing to add; a bundle without a list is told in the result' $true ($second.Added -eq 0 -and $second.Unshielded -eq 1 -and $asRead -ceq [IO.File]::ReadAllText($mainFile) + [IO.File]::ReadAllText($restFile))
    [IO.File]::WriteAllText($mainFile, "Maker: My Gain=nor here`n[other]`na=1`nMaker: My Gain=not here`n[auplugins]`nMaker:Keys=REAPER wrote this`nApple: Delay=<!inst>`n"); [IO.File]::WriteAllText($restFile, "$gainLine`nAU Apple Apple 1 8 1 2 3`n")
    $null = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    $kept = [IO.File]::ReadAllText($mainFile); $keptRest = @([IO.File]::ReadAllLines($restFile))
    & $add 'what REAPER wrote there itself stays, and the new lines go into the right section' $true (
        $kept.StartsWith("Maker: My Gain=nor here`n[other]`na=1`nMaker: My Gain=not here`n[auplugins]`n") -and $kept.EndsWith("Maker:Keys=REAPER wrote this`nApple: Delay=<!inst>`n") -and $kept.Contains("`nMaker: My Gain=<!inst>`n") -and -not $kept.Contains('Keys=<inst>') -and
        $keptRest.Count -eq 4 -and @($keptRest | Where-Object { $_ -ceq $gainLine }).Count -eq 1 -and 'AU Apple Apple 1 8 1 2 3' -cin $keptRest)
    [IO.File]::WriteAllText($mainFile, "Maker:Keys=REAPER wrote this`n")
    $null = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    $allThere = [IO.File]::ReadAllText($mainFile); [IO.File]::WriteAllText($mainFile, $allThere.Replace("[auplugins]`n", ''))
    $fourth = & $asMac { Update-HarnessScanCache -Keep @('My-Gain.vst3') } $listed
    & $add 'also when nothing else is missing there' $true ($fourth.Added -eq 0 -and $allThere.StartsWith("[auplugins]`n") -and [IO.File]::ReadAllText($mainFile) -ceq $allThere)
    & $add 'without that section the lines at the top come into it, and none is written twice' $true ((& $sorted $mainFile) -ceq ((@('[auplugins]', 'Maker: My Gain=<!inst>', 'Maker:Keys=REAPER wrote this', "Maker: Pl$([char]0xFC)g=<!inst>") | Sort-Object -CaseSensitive) -join '|'))
    $odd = [ordered]@{
        'no list' = ''; 'no units' = (& $array @()); 'a code of three' = (& $array @(, (& $unit 'M: a' 'auf'))); 'a code beyond ASCII' = (& $array @(, (& $unit 'M: b' "auf$([char]0xFC)")))
        'no name' = (& $array @(, (& $unit ' ' 'aufx'))); 'an equals sign' = (& $array @(, (& $unit 'M: c=d' 'aufx'))); 'a quote' = (& $array @(, (& $unit 'M: "e"' 'aufx')))
        'two lines' = (& $array @(, (& $unit "M: f`ng" 'aufx'))); 'a section' = (& $array @(, (& $unit '[M: h]' 'aufx'))); 'two names' = (& $array @(, (& $unit 'M: i</string><key>name</key><string>M: j' 'aufx')))
        'deeper' = "<key>More</key><dict>$(& $array @(, (& $unit 'M: k' 'aufx')))</dict>"; 'no property list' = '<'
    }
    $wrong = foreach ($what in $odd.get_Keys()) {
        $there = "$dir/odd-$($what -replace ' ', '-')"
        & $bundle "$there/Odd.component" $odd[$what]
        $said = & $module { param($d) Get-MacUnits @($d) } $there
        if ($said.Units.Count -or $said.Unshielded -ne 1) { "$what ($($said.Units.Count) $($said.Unshielded))" }
    }
    & $add "one that cannot be written down is counted as not shielded, and spoils no line: $($odd.get_Keys() -join ', ') ($($wrong -join '; '))" $true (-not $wrong)
    $cases
}

Export-ModuleMember -Function Get-MacScanCases
