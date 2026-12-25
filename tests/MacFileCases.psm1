# SPDX-License-Identifier: MIT
#
# Self-test cases of src/MacFiles.psm1 and of what Guard.psm1 makes of it: which file a path leads to, and where a private
# configuration directory may not be on macOS. They need a file system with links, permissions and inodes, so Linux does as
# well as macOS, and Windows only runs those that need none. The home directory is one of the self-test, never the real one.
#   Get-MacFileCases -Tmp <scratch>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'MacFiles') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }

function Get-Refusal([scriptblock]$Action) { try { $null = & $Action; '' } catch { $_.Exception.Message } }

# Functions of a module are others for one action, and are put back whatever happens. Of: a function of that module, by
# its name or, where this file does not know it, as Get-Command gives it
function Invoke-WithOther($Of, [hashtable]$Others, [scriptblock]$Action) {
    $module = ($Of -is [string] ? (Get-Command $Of) : $Of).Module
    $were = @{}
    foreach ($fn in $Others.get_Keys()) { $were[$fn] = & $module { param($n) (Get-Item "function:$n").ScriptBlock } $fn }
    $put = { param($n, $code) Set-Item "function:script:$n" $code }
    try {
        foreach ($fn in $Others.get_Keys()) { & $module $put $fn $Others[$fn] }
        & $Action
    } finally { foreach ($fn in $Others.get_Keys()) { & $module $put $fn $were[$fn] } }
}

function Get-MacFileCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "mac files: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $dir = Resolve-HarnessRealPath $Tmp
    $own = [IO.Path]::Join($dir, 'mac-home'); $null = [IO.Directory]::CreateDirectory($own)
    $lineOf = { param([string]$Place) "someone:********:501:20::0:0:Some One:${Place}:/bin/zsh" }
    $askWith = { param([scriptblock]$Line) Get-Refusal { Invoke-WithOther 'Get-HarnessAccountHome' @{ 'Get-AccountLine' = $Line } { Get-HarnessAccountHome } } }

    $noHome = 'REFUSED: the home directory of this account cannot be read from the system*'
    $answers = @({ }, { '' }, { throw 'no such program' }, { "someone:*:501:20:Some One:${own}:/bin/zsh" }.GetNewClosure(), { & $lineOf 'relative/home' }.GetNewClosure(), { & $lineOf "$own/none" }.GetNewClosure() | ForEach-Object { & $askWith $_ })
    & $add 'an account whose home directory the system does not tell, or that is not there, is refused' $true ($answers.Count -eq 6 -and -not @($answers -cnotlike $noHome).Count)
    $places = Get-HarnessMacPlaces '/Users/runner'
    $slashes = { param([string[]]$Listed) $Listed.Replace('\', '/') -join ' ' }
    & $add 'the default resource directory, and the four directories a private one must stay out of' $false (
        (& $slashes $places.Default) -ceq '/Users/runner/Library/Application Support/REAPER' -and (& $slashes $places.Closed) -ceq '/Users/runner/Library /Users/runner/Desktop /Users/runner/Documents /Users/runner/Downloads')
    if ($IsWindows) { return $cases }

    # ---- what the system says about a path
    $default = "$own/Library/Application Support/REAPER"
    foreach ($made in $default, "$own/Desktop", "$own/Documents", "$own/cfg", "$own/shut/in") { $null = [IO.Directory]::CreateDirectory($made) } # no Downloads
    [IO.File]::WriteAllText("$default/reaper.ini", '[REAPER]')
    $link = { param([string]$From, [string]$To) $null = [IO.Directory]::CreateSymbolicLink($From, $To) }
    & $link "$own/to-cfg" "$own/cfg"; & $link "$own/loop-a" "$own/loop-b"; & $link "$own/loop-b" "$own/loop-a"; & $link "$own/to-none" "$own/none"
    $id = Get-HarnessFileIdentity "$own/cfg"
    & $add 'a directory has one identity, through a link, with a / at its end and with .. in the path too' $false (
        $id -cmatch '\A-?\d+:\d+\z' -and @("$own/cfg/", "$own/to-cfg", "$own/to-cfg/", "$own/Desktop/../cfg" | Where-Object { (Get-HarnessFileIdentity $_) -cne $id }).Count -eq 0)
    & $add 'another directory has another one, and what is not there has none, a link to nothing included' $true (
        (Get-HarnessFileIdentity "$own/Desktop") -cne $id -and $null -eq (Get-HarnessFileIdentity "$own/none") -and $null -eq (Get-HarnessFileIdentity "$own/cfg/none/x") -and $null -eq (Get-HarnessFileIdentity "$own/to-none"))
    & $add 'links that go round in a circle are neither: that cannot be told' $true ((Get-HarnessFileIdentity "$own/loop-a") -clike 'ERROR:*')
    [IO.File]::WriteAllText("$own/one", '1')
    $null = New-Item -ItemType HardLink -Path "$own/two" -Target "$own/one"
    & $link "$own/to-one" "$own/one"
    $names = @('cfg/none', 'one', 'two', 'to-one' | ForEach-Object { Get-HarnessPosixLinkCount "$own/$_" })
    & $add "a file with a second name has two, a link counts for itself, and what is not there cannot be read ($($names -join ' '))" $true (($names -join ' ') -ceq '-1 2 2 1')
    [IO.File]::SetLastWriteTimeUtc("$own/one", [DateTime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
    $changed = Get-HarnessFileChangeUtc "$own/one"
    & $add 'the time of the last change is not set back with the time of writing, and there is none for what is not there' $true (
        $changed.Kind -eq [DateTimeKind]::Utc -and [Math]::Abs(([DateTime]::UtcNow - $changed).TotalSeconds) -lt 300 -and $null -eq (Get-HarnessFileChangeUtc "$own/none"))

    # ---- where the private directory may be. The platform is let through here, which no run is
    $savedHome = $env:HOME; $savedFixed = $env:CFFIXED_USER_HOME
    $guard = (Get-Command Assert-HarnessCfgDir).Module
    $accept = { param([string]$Asked) & $guard { param($p) Assert-HarnessOutsideDefaultDir $p } $Asked }
    $ownLine = { & $lineOf $own }.GetNewClosure()
    $guarded = { param([scriptblock]$Body, [hashtable]$More = @{}) # not $Action: the blocks would find the one of Invoke-WithOther
        Invoke-WithOther 'Get-HarnessAccountHome' @{ 'Get-AccountLine' = $ownLine } { Invoke-WithOther 'Assert-HarnessCfgDir' (@{ 'Assert-HarnessPlatform' = { } } + $More) $Body } }
    $check = { param([string]$Place, [hashtable]$More = @{}) & $guarded { Get-Refusal { & $accept $Place } } $More }
    $inside = 'REFUSED: the configuration directory is in Library, Desktop, Documents or Downloads*'; $byIdentity = "$inside(detected by file identity)"
    $unmarked = { param([string[]]$Refusals) @($Refusals | Where-Object { $_ -cnotlike $inside -or $_ -clike $byIdentity }).Count }
    try {
        $env:HOME = $own; $env:CFFIXED_USER_HOME = $null
        $given = @(& $guarded { "$own/cfg", "$own/cfg/", "$own/to-cfg", "$own/new/deep" | ForEach-Object { & $accept $_ } })
        & $add 'a directory of its own in the home directory is accepted, there or not, and its real path comes back' $false (($given -join '|') -ceq "$own/cfg|$own/cfg|$own/cfg|$own/new/deep")
        $spelled = @($default, "$default/", "$default/x/y", "$own/cfg/../Library/Application Support/REAPER", $default.ToUpperInvariant().Replace($own.ToUpperInvariant(), $own), "$own/Library", "$own/Library/Mobile Documents/x" | ForEach-Object { & $check $_ })
        & $add 'the default resource directory is refused in every spelling, and so is all of Library' $true ($spelled.Count -eq 7 -and (& $unmarked $spelled) -eq 0)
        $prompting = @("$own/Desktop", "$own/Documents/x", "$own/Downloads/x" | ForEach-Object { & $check $_ })
        & $add 'so are Desktop, Documents and Downloads, which macOS may keep REAPER out of, there or not' $true ($prompting.Count -eq 3 -and (& $unmarked $prompting) -eq 0)
        & $link "$own/to-default" $default; & $link "$own/to-new" "$own/Library/new"; & $link "$own/cfg/up" "$own/Documents"
        $through = @("$own/to-default", "$own/to-default/x", "$own/to-new", "$own/cfg/up/x" | ForEach-Object { & $check $_ })
        & $add 'a link into one of them is refused, one to a directory that is not there yet included' $true ($through.Count -eq 4 -and (& $unmarked $through) -eq 0)
        # A mount point or a firmlink shows nothing in the path: here the comparison of paths is taken away
        $blind = @{ 'Test-HarnessUnder' = { $false } }
        $known = @("$default/x/y", "$own/to-default", "$own/Desktop" | ForEach-Object { & $check $_ $blind })
        & $add 'without the comparison of paths the file identity still finds all of them' $true ($known.Count -eq 3 -and -not @($known -cnotlike $byIdentity).Count)
        # Somebody who keeps the configuration in a synchronised directory has a link in the place of the default one
        $null = [IO.Directory]::CreateDirectory("$own/synced/Scripts"); [IO.File]::WriteAllText("$own/synced/reaper.ini", '[REAPER]')
        [IO.Directory]::Move($default, "$default.aside"); & $link $default "$own/synced"
        try {
            $linked = @("$own/synced", "$own/synced/x", "$own/synced/Scripts/x", "$own/SYNCED/x" | ForEach-Object { & $check $_ })
            $linkedKnown = @("$own/synced/x", "$own/synced/Scripts" | ForEach-Object { & $check $_ $blind })
            $throughLink = & $guarded { Get-HarnessDefaultCfgSnapshot }
        } finally { [IO.File]::Delete($default); [IO.Directory]::Move("$default.aside", $default) }
        & $add 'where the default resource directory is a link, the directory it leads to is refused by its path and by its identity, and is the one listed' $true (
            (& $unmarked $linked) -eq 0 -and $linkedKnown.Count -eq 2 -and -not @($linkedKnown -cnotlike $byIdentity).Count -and $throughLink.Contains('reaper.ini'))
        $identityOf = & $guard { (Get-Item function:Get-HarnessFileIdentity).ScriptBlock }
        $sealed = @{ 'Get-HarnessFileIdentity' = { param([string]$Path) $Path.EndsWith('/Library') ? 'ERROR:Test' : (& $identityOf $Path) }.GetNewClosure() }
        $empty = @{ 'Get-HarnessFileIdentity' = { } }
        & $add 'when the identity of one of them cannot be read, or none of them has one, nothing is proven' $true (-not @((& $check "$own/cfg" $sealed), (& $check "$own/cfg" $empty) -cnotlike 'REFUSED: the file identity of Library,*').Count)
        $shutFor = [IO.File]::GetUnixFileMode("$own/shut")
        try {
            [IO.File]::SetUnixFileMode("$own/shut", [IO.UnixFileMode]::None)
            $isShut = (Get-HarnessFileIdentity "$own/shut/in") -clike 'ERROR:*' # not for root
            $said = & $check "$own/shut/in/x"
        } finally { [IO.File]::SetUnixFileMode("$own/shut", $shutFor) }
        & $add "a directory below one that may not be looked into is refused$($isShut ? '' : ' (this account may look everywhere; not run for real)')" $true (-not $isShut -or $said -clike 'REFUSED: the file identity of the configuration directory or one of its parents cannot be read (ERROR:*')

        # ---- the volume
        $far = 'REFUSED: -CfgDir must be on the volume of your home directory*'
        & $add 'another volume has another number' $true ((Get-HarnessPosixDevice $own) -cmatch '\A-?\d+\z' -and (Get-HarnessPosixDevice '/dev') -cne (Get-HarnessPosixDevice $own) -and (& $check '/dev/x') -clike $far)
        $null = [IO.Directory]::CreateDirectory("$own/drive/there"); & $link "$own/to-drive" "$own/drive/not-there"
        $mounted = @{ 'Get-HarnessPosixDevice' = { param([string]$Path) $Path.StartsWith("$own/drive") ? '4242' : '1' }.GetNewClosure() }
        $away = @("$own/drive/there", "$own/drive/there/x", "$own/to-drive" | ForEach-Object { & $check $_ $mounted })
        & $add 'a directory on another volume is refused, also one that is not there yet behind a link' $true ($away.Count -eq 3 -and -not @($away -cnotlike $far).Count -and (& $check "$own/cfg" $mounted) -ceq '')

        # ---- the private directory as a whole, the default one and the results
        $new = & $guarded { New-HarnessCfgDir "$own/made" }
        & $add '-Init makes a directory that passes the check of a start' $false ($new.Dir -ceq "$own/made" -and (& $guarded { Assert-HarnessCfgDir "$own/made" }).Ini -ceq "$own/made/reaper.ini")
        $null = New-Item -ItemType HardLink -Path "$own/made/second.ini" -Target "$default/reaper.ini"
        $hard = & $guarded { Get-Refusal { Assert-HarnessCfgDir "$own/made" } }
        [IO.File]::Delete("$own/made/second.ini"); $null = [IO.File]::CreateSymbolicLink("$own/made/second.ini", "$default/reaper.ini")
        $soft = & $guarded { Get-Refusal { Assert-HarnessCfgDir "$own/made" } }
        [IO.File]::Delete("$own/made/second.ini")
        & $add 'a hard link and a symbolic link in it are refused' $true ($hard -clike 'REFUSED: second.ini *is a hard link*' -and $soft -clike 'REFUSED: *holds a link*(second.ini)*' -and [IO.File]::Exists("$default/reaper.ini"))
        & $link "$default/to-none" "$own/none"
        $listing = { & $guarded { Get-HarnessDefaultCfgSnapshot } }
        $first = & $listing; $same = Compare-HarnessDefaultCfgSnapshot -Before $first -After (& $listing)
        [IO.File]::WriteAllText("$default/reaper.ini", '[REAPER]x')
        $other = Compare-HarnessDefaultCfgSnapshot -Before $first -After (& $listing)
        & $add 'the default resource directory is the one listed before and after, and a change in it shows' $true ($first.Contains('reaper.ini') -and $first.Contains('to-none') -and $same.Same -and ($other.Changed -join ' ') -ceq 'changed:reaper.ini')
        $results = @($default, "$default/x", "$own/to-default/x", "$own/Documents/x" | ForEach-Object { $asResult = $_; & $guarded { Get-Refusal { Assert-HarnessResultDir $asResult } } })
        & $add 'results may go to Documents, but never into the default resource directory' $true (-not @($results[0..2] -cnotlike 'REFUSED: -ResultDir is the default REAPER resource directory*').Count -and $results[3] -ceq '')

        # ---- HOME
        $elsewhere = 'REFUSED: HOME or CFFIXED_USER_HOME is not the home directory macOS has for this account*'
        $env:HOME = "$own/cfg"; $moved = & $check "$own/new"
        $env:HOME = "$own/none"; $lost = & $check "$own/new"
        $null = [IO.Directory]::CreateSymbolicLink("$own/again", $own); $env:HOME = "$own/again"; $alias = & $check "$own/new"
        & $add 'a HOME that is another directory, or none, is refused; another path to the same one is not' $true ($moved -clike $elsewhere -and $lost -clike $elsewhere -and $alias -ceq '')
        $env:HOME = $own
        $fixed = @("$own/cfg", "$own/none", "$own/again" | ForEach-Object { $env:CFFIXED_USER_HOME = $_; & $check "$own/new" })
        & $add 'the same goes for CFFIXED_USER_HOME, which CoreFoundation looks at first' $true ($fixed[0] -clike $elsewhere -and $fixed[1] -clike $elsewhere -and $fixed[2] -ceq '')
    } finally { $env:HOME = $savedHome; $env:CFFIXED_USER_HOME = $savedFixed }
    & $add "the system tells the home directory of this account$($IsMacOS ? '' : ' (about macOS; not run for real on this platform)')" $false (-not $IsMacOS -or (Get-HarnessAccountHome).StartsWith('/'))
    $failing = $IsMacOS ? '' : (Get-Refusal { & (Get-Command Get-HarnessAccountHome).Module { Get-AccountLine 2>$null } }) # the id of other systems has no -P
    & $add "a system tool that fails is not listened to$($IsMacOS ? ' (it does not fail on macOS; not run for real)' : '')" $true ($IsMacOS -or $failing -clike 'id ended with exit code *')
    & $add 'no run gets here: off Windows the platform is still refused first' $true ((Get-Refusal { & $accept "$own/cfg" }) -clike 'REFUSED: reaper-harness runs REAPER on Windows only*')
    $cases
}

Export-ModuleMember -Function Get-MacFileCases, Get-Refusal, Invoke-WithOther # the last two for MacProcessCases.psm1
