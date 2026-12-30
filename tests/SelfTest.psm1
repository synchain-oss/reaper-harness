# SPDX-License-Identifier: MIT
#
# The self-test of reaper-harness. It never starts REAPER: everything happens in a fake APPDATA and in a scratch
# directory under the system temporary directory; the real %APPDATA%\REAPER is only listed once at the start and once
# at the end, and the two listings must be equal.
# Each case is (label, bad, passed): a bad case is one that must be stopped or turned red, and passed means it was.
# Cases that need the configuration directory pinned into the process (irreversible once Initialize-HarnessCfg ran)
# run in a child process, tests/SelfTestChild.ps1, which also runs the whole suite against a stand-in for REAPER.
#   Invoke-HarnessSelfTest -RepoRoot <repo> [-CollisionSample <a .ps1 with variable names that differ only by case>]
#                          [-ExtraGuiLock <Local\name>]... [-PortableOnly]   returns the exit code (0 all passed, 1 otherwise)
# -PortableOnly runs only the groups listed in $script:PortableGroups. They need neither the fake APPDATA nor the child
# process nor a desktop, take no GUI lock, look at no default resource directory, and run on every platform.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Src = Join-Path $PSScriptRoot '../src'
foreach ($m in 'Guard', 'MacFiles', 'MacProcess', 'Host', 'Locks', 'LunaConfig', 'Json', 'Wav', 'Report', 'Config', 'Rpp', 'Plugins', 'Transport', 'Capture', 'Sources', 'Probe', 'Scenarios', 'Learn', 'Extensions', 'States', 'Renders', 'Suite', 'Summary') { Import-Module (Join-Path $script:Src "$m.psm1") -ErrorAction Stop }
Import-Module (Join-Path $PSScriptRoot 'TempDir.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'FakeReaper.psm1') -ErrorAction Stop
$script:CaseFiles = 'StopCases.psm1', 'MacFileCases.psm1', 'MacProcessCases.psm1', 'MacPluginCases.psm1', 'MacScanCases.psm1', 'MacRunCases.psm1', 'LunaToolsCases.psm1', 'LunaJudgeCases.psm1', 'LunaSuiteCases.psm1' | ForEach-Object { Join-Path $PSScriptRoot $_ }
foreach ($m in $script:CaseFiles) { Import-Module $m -ErrorAction Stop }

function Test-Refused([scriptblock]$Action, [string]$Like = '*') {
    try { $null = & $Action; $false } catch { $_.Exception.Message -like 'REFUSED:*' -and $_.Exception.Message -like $Like }
}
function Test-Usage([scriptblock]$Action, [string]$Like = '*') {
    try { $null = & $Action; $false } catch { $_.Exception.Message -like 'USAGE:*' -and $_.Exception.Message -like $Like }
}
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false); $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $p = [Diagnostics.Process]::Start($psi)
    $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    [pscustomobject]@{ Exit = $p.ExitCode; Out = $so.Result; Err = $se.Result }
}
function New-CaseList { , [Collections.Generic.List[object]]::new() }

# A case about something only Windows has (file identities, a deny entry, a file that cannot be deleted while it is open).
# Test decides there. Elsewhere the case keeps its line, which says that it did not run and is counted: never left out,
# and never green for a check nobody made.
function Get-WindowsCase([string]$Label, [bool]$Bad, [scriptblock]$Test, [bool]$OnWindows = $IsWindows) {
    [pscustomobject]@{ Label = ($OnWindows ? $Label : "$Label (about Windows; not $($script:NotRunWords) on this platform)"); Bad = $Bad; Passed = ($OnWindows ? [bool](& $Test) : $true) }
}

# A link to a directory: a junction on Windows, which needs no privilege, a symbolic link elsewhere, where there are no
# junctions. Only the link is removed; .NET takes one that leads nowhere for a file off Windows.
function New-DirLink([string]$Path, [string]$LeadsTo) { $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $Path -Target $LeadsTo }
function Remove-DirLink([string]$Path) { if ($IsWindows) { [IO.Directory]::Delete($Path) } else { [IO.File]::Delete($Path) } }

# Runs Action with one internal function of the guard module replaced, and always puts the original back. This reaches
# states the self-test must not or cannot make on the machine it runs on (a mapped network drive, a link count that
# cannot be read).
function Invoke-WithGuardStub([string]$Inner, [scriptblock]$Stub, [scriptblock]$Action) {
    $guard = (Get-Command Assert-HarnessCfgDir).Module
    $original = & $guard { param($n) (Get-Item "function:$n").ScriptBlock } $Inner
    & $guard { param($n, $s) Set-Item "function:script:$n" $s } $Inner $Stub
    try { & $Action } finally { & $guard { param($n, $s) Set-Item "function:script:$n" $s } $Inner $original }
}

# The same for the module that holds Command: one function as that module calls it (its own or one it imported) is
# replaced while Action runs. This reaches failures a real file cannot be made to show on demand (a file a scanner holds
# right after it was moved).
function Invoke-WithModuleStub([string]$Command, [string]$Inner, [scriptblock]$Stub, [scriptblock]$Action) {
    $module = (Get-Command $Command).Module
    $original = & $module { param($n) (Get-Item "function:$n").ScriptBlock } $Inner
    & $module { param($n, $s) Set-Item "function:script:$n" $s } $Inner $Stub
    try { & $Action } finally { & $module { param($n, $s) Set-Item "function:script:$n" $s } $Inner $original }
}

# Runs Action while a directory of this self-test cannot be listed (a deny entry for everyone, taken away again whatever
# happens). Denied says whether the listing really failed; where it did not, the caller's case has not run for real.
# Restored says whether the entry was taken away again: when it was not, the scratch directory cannot be deleted, so the
# caller turns that into a red case.
function Invoke-WithListingDenied([string]$Folder, [scriptblock]$Action) {
    $outcome = [pscustomobject]@{ Denied = $false; Result = $null; Restored = $true }
    & icacls.exe $Folder /deny '*S-1-1-0:(RD)' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return $outcome }
    try {
        $outcome.Denied = try { $null = Get-ChildItem -LiteralPath $Folder -Force -ErrorAction Stop; $false } catch { $true }
        if ($outcome.Denied) { $outcome.Result = & $Action }
    } finally {
        & icacls.exe $Folder /remove:d '*S-1-1-0' 2>&1 | Out-Null
        $outcome.Restored = $LASTEXITCODE -eq 0
    }
    $outcome
}

$script:ScratchPrefix = 'reaper-harness-selftest-' # New-HarnessTempDir appends 32 random hex digits
$script:SubstLetters = 'Z', 'Y', 'X', 'W', 'V', 'U' # letters the self-test borrows for subst (first free one), and the only ones cleaned up

# The scratch directory of a run, by its real path: some cases compare a path in it with one whose links were resolved,
# and the temporary directory can be reached through a link (on macOS it always is).
function New-SelfTestScratch { Resolve-HarnessRealPath (New-HarnessTempDir -Prefix $script:ScratchPrefix) }

# The scripts are run with private configuration directories below the temporary directory, so its path has to be one they
# take. A probe directory may be 140 characters long, and the deepest one here has 81 of its own.
$script:LongestTemp = 59
function Assert-SelfTestTemp([string]$Place = [IO.Path]::GetTempPath()) {
    $real = Remove-HarnessEndSeparator (Resolve-HarnessRealPath $Place); $name = $IsWindows ? 'TMP' : 'TMPDIR'
    if (-not (Test-HarnessPlainPath $real)) { throw "USAGE: the self-test needs a temporary directory with only plain ASCII characters in its path: set $name to one for this call" }
    if ($real.Length -gt $script:LongestTemp) { throw "USAGE: the self-test needs a temporary directory with at most $script:LongestTemp characters in its path, this one has $($real.Length): set $name to one for this call" }
}

# A subst mapping is visible to the whole logon session: when the self-test is ended hard (Ctrl+C twice, a watchdog,
# a closed terminal) the "subst /d" in its finally block never runs, and the letter keeps pointing at a scratch
# directory that was deleted. So the self-test cleans up first. Only mappings meeting both conditions are removed:
# the letter is one of Z..U, and the target is a directory named <prefix><32 hex digits> (the scratch naming) or
# below one. Any other mapping (the user's own) is left alone. Returns what was handled (letter, target, cleared) for
# the caller to print; targets only go to the local console.
function Get-SelfTestStalePrefix { [IO.Path]::Join((Resolve-HarnessRealPath ([IO.Path]::GetTempPath())), $script:ScratchPrefix) }

function Clear-HarnessSelftestSubst {
    param([string]$Prefix = (Get-SelfTestStalePrefix), [string[]]$Letters = $script:SubstLetters)
    $done = [Collections.Generic.List[object]]::new()
    $listing = try { (& subst.exe 2>&1 | Out-String) } catch { '' }
    $prefixFull = [IO.Path]::GetFullPath($Prefix)
    $owned = '^' + [regex]::Escape($prefixFull) + '[0-9a-f]{32}(\\|$)'
    foreach ($line in ($listing -split "`r?`n")) {
        $m = [regex]::Match($line, '^([A-Za-z]):\\: => (.+)$')
        if (-not $m.Success) { continue }
        $driveLetter = $m.Groups[1].Value.ToUpperInvariant()
        if ($driveLetter -notin $Letters) { continue }
        $target = $m.Groups[2].Value.Trim()
        $full = try { [IO.Path]::GetFullPath($target) } catch { '' }
        if (-not $full -or $full -inotmatch $owned) { continue }
        & subst.exe "${driveLetter}:" /d 2>&1 | Out-Null
        $done.Add([pscustomobject]@{ Letter = $driveLetter; Target = $target; Cleared = ($LASTEXITCODE -eq 0) })
    }
    $done.ToArray() # one by one (not wrapped): the caller collects with @(), so nothing left is an empty array
}

# ---------------------------------------------------------------- guards
function Get-GuardCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $defaultDir = Get-HarnessDefaultCfgDir
    # Two layers refuse with different reasons: the string layer (prefixes after expanding .. and links) and the file
    # identity layer. The cases assert the reason, so removing either layer turns a case red.
    $byString = '*under AppData (or points there): *never touched*'
    $byIdentity = '*detected by file identity*'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $defaultDir 'Data')
    & $add 'no -CfgDir is refused' $true (Test-Refused { Assert-HarnessCfgDir '' })
    & $add 'a relative path is refused' $true (Test-Refused { Assert-HarnessCfgDir 'reaper-cfg' } '*absolute path*')
    & $add 'the default resource directory itself is refused' $true (Test-Refused { Assert-HarnessCfgDir $defaultDir } $byString)
    & $add 'a directory below the default resource directory is refused (it need not exist)' $true (Test-Refused { Assert-HarnessCfgDir (Join-Path $defaultDir 'Data\x') } $byString)
    & $add 'the default resource directory written in upper case with forward slashes is refused' $true (Test-Refused { Assert-HarnessCfgDir ($defaultDir.ToUpperInvariant() -replace '\\', '/') } $byString)
    $junction = Join-Path $Tmp 'link-to-default'
    $null = New-Item -ItemType Junction -Path $junction -Target $defaultDir
    try { & $add 'a junction pointing at the default resource directory is refused' $true (Test-Refused { Assert-HarnessCfgDir $junction } $byString) }
    finally { [IO.Directory]::Delete($junction) } # removes the link only
    # Other spellings of the same directory (or its parent): all must be refused. All of them are paths in the fake
    # APPDATA, the real one is never used here.
    $roam = Split-Path -Parent $defaultDir
    $short = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($defaultDir).ShortPath
    $hasShort = $short -cne $defaultDir
    $noShort = $hasShort ? '' : ' (this volume has no 8.3 short names; not run for real)'
    & $add "the default resource directory as an 8.3 short name is refused (GetFullPath expands it; identity is the second layer)$noShort" $true ((-not $hasShort) -or (Test-Refused { Assert-HarnessCfgDir $short } '*never touched*'))
    & $add "a directory that does not exist yet below the 8.3 short name is refused too$noShort" $true ((-not $hasShort) -or (Test-Refused { Assert-HarnessCfgDir (Join-Path $short 'Data\not-yet') } '*never touched*'))
    & $add "file identity: the 8.3 short name and the long name are the same$noShort" $false ((-not $hasShort) -or ((Get-HarnessFileIdentity $short) -ceq (Get-HarnessFileIdentity $defaultDir)))
    & $add 'file identity: different directories differ, a missing path has none' $false ((Get-HarnessFileIdentity $defaultDir) -and (Get-HarnessFileIdentity $defaultDir) -cne (Get-HarnessFileIdentity $Tmp) -and $null -eq (Get-HarnessFileIdentity (Join-Path $Tmp 'nope-nope')))
    & $add "the 8.3 short name in lower case is refused too (short names are case insensitive)$noShort" $true ((-not $hasShort) -or (Test-Refused { Assert-HarnessCfgDir $short.ToLowerInvariant() } '*never touched*'))
    & $add 'the default resource directory with a \\?\ prefix is refused' $true (Test-Refused { Assert-HarnessCfgDir ('\\?\' + $defaultDir) } '*drive letter*')
    & $add 'the default resource directory as a \\.\ device path or with \??\ is refused' $true ((Test-Refused { Assert-HarnessCfgDir ('\\.\' + $defaultDir) } '*drive letter*') -and (Test-Refused { Assert-HarnessCfgDir ('\??\' + $defaultDir) } '*drive letter*'))
    $admin = '\\localhost\' + $defaultDir.Substring(0, 1) + '$' + $defaultDir.Substring(2)
    & $add 'the default resource directory through the \\localhost admin share is refused' $true (Test-Refused { Assert-HarnessCfgDir $admin } '*drive letter*')
    # Beyond the first layer (drive letters only) the identity layer itself recognises these spellings, so a bypass of
    # the first layer still meets a second one. The admin share only has an identity when it is enabled on this
    # machine; when it cannot be read this part is not judged.
    $idDefault = Get-HarnessFileIdentity $defaultDir
    $idAdmin = Get-HarnessFileIdentity $admin
    & $add 'file identity: the \\?\ and \\.\ spellings equal the directory; so does the admin share when it can be read' $false (($idDefault -ceq (Get-HarnessFileIdentity ('\\?\' + $defaultDir))) -and ($idDefault -ceq (Get-HarnessFileIdentity ('\\.\' + $defaultDir))) -and ((-not $idAdmin) -or $idAdmin.StartsWith('ERROR:') -or ($idAdmin -ceq $idDefault)))
    & $add 'trailing separators do not change the verdict' $true ((Test-Refused { Assert-HarnessCfgDir ($defaultDir + '\') } $byString) -and (Test-Refused { Assert-HarnessCfgDir ($defaultDir + '\\') } $byString))
    & $add 'trailing dots and spaces do not change the verdict (Win32 drops them)' $true ((Test-Refused { Assert-HarnessCfgDir ($defaultDir + '.') } $byString) -and (Test-Refused { Assert-HarnessCfgDir ($defaultDir + ' ') } $byString))
    # A subst drive: nothing in the string shows it is APPDATA, only the file identity catches it. The walk must go
    # up to the drive root, which is APPDATA itself here.
    $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
    $letter = @($script:SubstLetters) | Where-Object { $_ -notin $used } | Select-Object -First 1
    $substOk = $false
    if ($letter) { & subst.exe "${letter}:" $roam 2>&1 | Out-Null; $substOk = ($LASTEXITCODE -eq 0) }
    if ($substOk) {
        try {
            & $add 'with a subst drive pointing at APPDATA, \REAPER on that drive is refused (the directory and its parents up to the root compared by identity)' $true ((Test-Refused { Assert-HarnessCfgDir "${letter}:\REAPER" } $byIdentity) -and (Test-Refused { Assert-HarnessCfgDir "${letter}:\REAPER\Data\not-yet" } $byIdentity) -and (Test-Refused { Assert-HarnessCfgDir "${letter}:\" } $byIdentity))
            & $add 'file identity: the root of a subst drive equals the directory it points at' $false ((Get-HarnessFileIdentity "${letter}:\") -ceq (Get-HarnessFileIdentity $roam))
            & $add 'result directory: on a subst drive pointing at APPDATA it is refused by file identity, also when it does not exist yet' $true ((Test-Refused { Assert-HarnessResultDir "${letter}:\REAPER" } '*-ResultDir*detected by file identity*') -and (Test-Refused { Assert-HarnessResultDir "${letter}:\REAPER\Data\not-yet" } '*-ResultDir*detected by file identity*'))
        } finally {
            & subst.exe "${letter}:" /d 2>&1 | Out-Null
            & $add 'the subst drive pointing at APPDATA was removed again' $false ($LASTEXITCODE -eq 0)
        }
    } else {
        & $add '(no subst drive could be made on this machine: the subst cases did not run for real)' $false $true
    }
    # An identity that cannot be read is never let through: here an invalid file name causes a Win32 error other than "not found"
    & $add 'an unreadable file identity (invalid name) is refused, not let through' $true ((Test-Refused { Assert-HarnessCfgDir (Join-Path $Tmp 'bad|name') } '*file identity*cannot be read*') -and ((Get-HarnessFileIdentity (Join-Path $Tmp 'bad|name')) -like 'ERROR:*'))
    & $add 'spellings with .. that lead back into the default resource directory are refused' $true ((Test-Refused { Assert-HarnessCfgDir "$defaultDir\Data\..\Data\x" } $byString) -and (Test-Refused { Assert-HarnessCfgDir ($roam + '\..\' + (Split-Path -Leaf $roam) + '\REAPER') } $byString))
    $junctionUp = Join-Path $Tmp 'link-to-roaming'
    $null = New-Item -ItemType Junction -Path $junctionUp -Target $roam
    try { & $add 'directories below a junction pointing at APPDATA (also ones that do not exist yet) are refused' $true ((Test-Refused { Assert-HarnessCfgDir (Join-Path $junctionUp 'REAPER\Data') } $byString) -and (Test-Refused { Assert-HarnessCfgDir (Join-Path $junctionUp 'not\yet') } $byString)) }
    finally { [IO.Directory]::Delete($junctionUp) }
    $sibling = Join-Path $Tmp ((Split-Path -Leaf $roam) + '-Other')
    & $add 'a sibling whose name only starts with the APPDATA directory name is not refused' $false ((New-HarnessCfgDir $sibling).Dir -like '*-Other')
    & $add 'New-HarnessCfgDir refuses the default resource directory too and creates nothing' $true ((Test-Refused { New-HarnessCfgDir $defaultDir } $byString) -and -not (Test-Path -LiteralPath (Join-Path $defaultDir (Get-HarnessSentinel).Name)))
    foreach ($c in (Get-InitCases $Tmp $RepoRoot)) { $cases.Add($c) }
    foreach ($c in (Get-CfgEntryCases $Tmp)) { $cases.Add($c) }
    foreach ($c in (Get-DriveCases $Tmp)) { $cases.Add($c) }
    foreach ($c in (Get-ResultDirCases $Tmp)) { $cases.Add($c) }
    $gone = Join-Path $Tmp 'not-there'
    & $add 'a directory that does not exist is refused' $true (Test-Refused { Assert-HarnessCfgDir $gone } '*does not exist*')
    $bare = Join-Path $Tmp 'bare'; $null = New-Item -ItemType Directory -Path $bare; Set-Content -LiteralPath (Join-Path $bare 'reaper.ini') -Value '[REAPER]'
    & $add 'an ini without the sentinel is refused' $true (Test-Refused { Assert-HarnessCfgDir $bare } '*sentinel*')
    Set-Content -LiteralPath (Join-Path $bare (Get-HarnessSentinel).Name) -Value 'something else'
    & $add 'a sentinel with the wrong content is refused' $true (Test-Refused { Assert-HarnessCfgDir $bare } '*sentinel*')
    $good = Join-Path $Tmp 'good'
    $made = New-HarnessCfgDir $good
    & $add 'a properly initialised configuration directory passes' $false ($made.Ini -like '*good\reaper.ini' -and (Assert-HarnessCfgDir $good).Dir -eq $made.Dir)
    Remove-Item -LiteralPath (Join-Path $good 'reaper.ini')
    & $add 'sentinel present but reaper.ini gone is refused' $true (Test-Refused { Assert-HarnessCfgDir $good } '*reaper.ini*')
    $cases
}

# What lies in the configuration directory: a link or a hard link would carry the reads and writes of REAPER and of
# Set-HarnessIniValue out of it, and the checks of the directory itself cannot see that. The top level is looked at on
# every check, the whole tree when the path is pinned. A pin that is refused pins nothing, so those cases run here; what
# happens after a real pin is in the child process.
function Get-CfgEntryCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $defaultDir = Get-HarnessDefaultCfgDir
    # Files are written to the default resource directory below, so it has to be the fake one in the scratch directory
    if (-not $defaultDir.StartsWith($Tmp, [StringComparison]::OrdinalIgnoreCase)) { throw 'not writing to a default resource directory that is not the fake one of this self-test' }
    $twin = Join-Path $defaultDir 'reaper.ini'
    $newCfg = { param([string]$DirName) $dir = Join-Path $Tmp $DirName; $null = New-HarnessCfgDir $dir; $dir }
    # Both directories hold a reaper.ini from here on: same name, different files, which is the normal case
    [IO.File]::WriteAllText($twin, "[REAPER]`nuser=1`n")
    try {
        $plain = & $newCfg 'entries-plain'
        & $add 'top level: files named like those in the default resource directory but different files pass' $false ((Assert-HarnessCfgDir $plain).Dir -like '*entries-plain')
        # Puts another name of Source (made first when it is not there) at the path Inside a new configuration directory
        $hardFor = {
            param([string]$DirName, [string]$Inside, [string]$Source)
            $dir = & $newCfg $DirName
            $at = Join-Path $dir $Inside
            if (Test-Path -LiteralPath $at) { Remove-Item -LiteralPath $at }
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $at)
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Source)
            if (-not (Test-Path -LiteralPath $Source)) { [IO.File]::WriteAllText($Source, 'x') }
            $made = try { $null = New-Item -ItemType HardLink -Path $at -Target $Source -ErrorAction Stop; $true } catch { $false }
            [pscustomobject]@{ Dir = $dir; Made = $made; At = $at }
        }
        $hard = & $hardFor 'entries-hard' 'reaper.ini' $twin
        $noHard = $hard.Made ? '' : ' (hard links cannot be made here; not run for real)'
        & $add "top level: reaper.ini as a hard link to the one in the default resource directory is refused$noHard" $true ((-not $hard.Made) -or (Test-Refused { Assert-HarnessCfgDir $hard.Dir } '*hard link*'))
        $renamed = & $hardFor 'entries-hard-renamed' 'reaper.ini' (Join-Path $defaultDir 'reaper-render.ini')
        & $add "top level: reaper.ini as a hard link to a file of another name in the default resource directory is refused$noHard" $true ((-not $renamed.Made) -or (Test-Refused { Assert-HarnessCfgDir $renamed.Dir } '*hard link*'))
        $intoSub = & $hardFor 'entries-hard-into-sub' 'extra.ini' (Join-Path $defaultDir 'Data\reaper-deep.ini')
        & $add "top level: another file as a hard link to a file in a subdirectory of the default resource directory is refused$noHard" $true ((-not $intoSub.Made) -or (Test-Refused { Assert-HarnessCfgDir $intoSub.Dir } '*hard link*'))
        $unrelated = & $hardFor 'entries-hard-unrelated' 'extra.ini' (Join-Path $Tmp 'entries-unrelated.txt')
        & $add "top level: a hard link to a file that has nothing to do with REAPER is refused too$noHard" $true ((-not $unrelated.Made) -or (Test-Refused { Assert-HarnessCfgDir $unrelated.Dir } '*hard link*'))
        $initHard = & $hardFor 'entries-hard-init' 'reaper.ini' (Join-Path $defaultDir 'reaper-init.ini')
        $initSentinel = Join-Path $initHard.Dir (Get-HarnessSentinel).Name
        $sentinelWritten = (Get-Item -LiteralPath $initSentinel).LastWriteTimeUtc
        & $add "-Init: a directory with the sentinel and a hard link in it is refused before anything is written$noHard" $true ((-not $initHard.Made) -or ((Test-Refused { New-HarnessCfgDir $initHard.Dir } '*hard link*') -and (Get-Item -LiteralPath $initSentinel).LastWriteTimeUtc -eq $sentinelWritten))
        # The reader itself, and what is done with a count that cannot be read: nothing done to a real file gets there
        $linkCount = { param([string]$Path) & (Get-Command Assert-HarnessCfgDir).Module { param($p) Get-HarnessFileLinkCount $p } $Path }
        $ownIni = (Assert-HarnessCfgDir $plain).Ini
        & $add "link count: a file of its own has one name, a hard link and its source have two$noHard" $false ((& $linkCount $ownIni) -eq 1 -and ((-not $unrelated.Made) -or ((& $linkCount $unrelated.At) -eq 2 -and (& $linkCount (Join-Path $Tmp 'entries-unrelated.txt')) -eq 2)))
        & $add 'link count: a path that cannot be opened has no count (below 1), a missing file and an invalid name alike' $true ((& $linkCount (Join-Path $Tmp 'nope-nope')) -lt 1 -and (& $linkCount (Join-Path $Tmp 'bad|name')) -lt 1)
        $countSays = { param($Answer) { param([string]$Path) $Answer }.GetNewClosure() }
        & $add 'top level: a link count that cannot be read is refused' $true ((Invoke-WithGuardStub 'Get-HarnessFileLinkCount' (& $countSays (-1)) { Test-Refused { Assert-HarnessCfgDir $plain } '*number of names*cannot be read*' }) -and (Invoke-WithGuardStub 'Get-HarnessFileLinkCount' (& $countSays 0) { Test-Refused { Assert-HarnessCfgDir $plain } '*number of names*cannot be read*' }))
        # A name the default directory does not have is nothing special: the count is what decides
        $lonely = Join-Path $plain 'only-here.ini'
        [IO.File]::WriteAllText($lonely, 'x')
        & $add 'top level: a file of its own that the default resource directory has no namesake for passes' $false ((Assert-HarnessCfgDir $plain).Dir -like '*entries-plain')
        Remove-Item -LiteralPath $lonely
        # The whole tree, when the path is pinned
        $deep = 'plugins\Some Plugin.vst3\Contents'
        $deepHard = & $hardFor 'tree-hard' "$deep\x.dll" (Join-Path $defaultDir 'reaper-tree.ini')
        & $add "whole tree: a hard link in a subdirectory is refused when the path is pinned$noHard" $true ((-not $deepHard.Made) -or (Test-Refused { Initialize-HarnessCfg $deepHard.Dir } "*$deep\x.dll*hard link*"))
        # On purpose: the check before every start stays at the top level, a tree of thousands of entries is walked once
        & $add "top level only: the check before every start does not look below the top level$noHard" $false ((-not $deepHard.Made) -or (Assert-HarnessCfgDir $deepHard.Dir).Dir -like '*tree-hard')
        $treeJunction = & $newCfg 'tree-junction'
        $elsewhere = Join-Path $treeJunction "$deep\elsewhere"
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $elsewhere)
        $null = New-Item -ItemType Junction -Path $elsewhere -Target $defaultDir
        try { & $add 'whole tree: a junction in a subdirectory is refused when the path is pinned' $true (Test-Refused { Initialize-HarnessCfg $treeJunction } '*link or junction*') }
        finally { [IO.Directory]::Delete($elsewhere) } # removes the link only
        $treeClosed = & $newCfg 'tree-closed'
        $closedSub = Join-Path $treeClosed 'plugins\deep'
        $null = New-Item -ItemType Directory -Path $closedSub
        $refusalOf = { param([scriptblock]$Action) try { $null = & $Action; '' } catch { $_.Exception.Message } }
        $subDenied = Invoke-WithListingDenied $closedSub { & $refusalOf { Initialize-HarnessCfg $treeClosed } }
        $noSubDeny = $subDenied.Denied ? '' : ' (a deny entry has no effect here; not run for real)'
        & $add "whole tree: a subdirectory that cannot be listed is refused when the path is pinned$noSubDeny" $true ((-not $subDenied.Denied) -or $subDenied.Result -like 'REFUSED:*cannot be listed*')
        & $add "whole tree: that refusal names the level, relative to the configuration directory$noSubDeny" $true ((-not $subDenied.Denied) -or $subDenied.Result -clike 'REFUSED:*cannot be listed (plugins\deep),*')
        & $add 'whole tree: that deny entry was taken away again' $false ($subDenied.Restored -and (Assert-HarnessCfgDir $treeClosed).Dir -like '*tree-closed' -and @(Get-ChildItem -LiteralPath $closedSub -Force).Count -eq 0)
        # A symbolic link needs a privilege most sessions do not have (runners do); a junction does not
        $sym = & $newCfg 'entries-symlink'
        Remove-Item -LiteralPath (Join-Path $sym 'reaper.ini')
        $symMade = try { $null = New-Item -ItemType SymbolicLink -Path (Join-Path $sym 'reaper.ini') -Target $twin -ErrorAction Stop; $true } catch { $false }
        $noSym = $symMade ? '' : ' (symbolic links cannot be made in this session; not run for real)'
        & $add "top level: reaper.ini as a symbolic link is refused$noSym" $true ((-not $symMade) -or (Test-Refused { Assert-HarnessCfgDir $sym } '*link or junction*'))
        $junc = & $newCfg 'entries-junction'
        $plugins = Join-Path $junc 'plugins'
        Remove-Item -LiteralPath $plugins
        Remove-Item -LiteralPath (Join-Path $junc 'reaper.ini')
        $null = New-Item -ItemType Junction -Path $plugins -Target $defaultDir
        try {
            & $add 'top level: plugins as a junction is refused' $true (Test-Refused { Assert-HarnessCfgDir $junc } '*link or junction*')
            & $add '-Init: a directory with the sentinel and a junction in it is refused before anything is written through it' $true ((Test-Refused { New-HarnessCfgDir $junc } '*link or junction*') -and -not (Test-Path -LiteralPath (Join-Path $junc 'reaper.ini')))
        } finally { [IO.Directory]::Delete($plugins) } # removes the link only
        # A directory that cannot be listed: nothing in it can be proven to stay inside it
        $closed = & $newCfg 'entries-closed'
        $denied = Invoke-WithListingDenied $closed { & $refusalOf { Assert-HarnessCfgDir $closed } }
        $noDeny = $denied.Denied ? '' : ' (a deny entry has no effect here; not run for real)'
        & $add "top level: a configuration directory that cannot be listed is refused$noDeny" $true ((-not $denied.Denied) -or $denied.Result -like 'REFUSED:*cannot be listed*')
        & $add "top level: that refusal names the level as .$noDeny" $true ((-not $denied.Denied) -or $denied.Result -clike 'REFUSED:*cannot be listed (.),*')
        & $add 'top level: that deny entry was taken away again' $false ($denied.Restored -and (Assert-HarnessCfgDir $closed).Dir -like '*entries-closed')
    } finally { Get-ChildItem -LiteralPath $defaultDir -Recurse -Filter 'reaper*.ini' -File | Remove-Item } # only this self-test's fake directory
    $cases
}

# The result directory is written during a run: never the default resource directory, whatever leads there
function Get-ResultDirCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $defaultDir = Get-HarnessDefaultCfgDir
    $byPath = '*-ResultDir*never touched'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $defaultDir 'Data')
    & $add 'result directory: the default resource directory itself is refused' $true (Test-Refused { Assert-HarnessResultDir $defaultDir } $byPath)
    & $add 'result directory: below the default resource directory is refused, it need not exist' $true (Test-Refused { Assert-HarnessResultDir (Join-Path $defaultDir 'Data\results') } $byPath)
    & $add 'result directory: upper case and forward slashes change nothing' $true (Test-Refused { Assert-HarnessResultDir ($defaultDir.ToUpperInvariant() -replace '\\', '/') } $byPath)
    $toDefault = Join-Path $Tmp 'result-to-default'
    $toData = Join-Path $Tmp 'result-to-data'
    $null = New-Item -ItemType Junction -Path $toDefault -Target $defaultDir
    $null = New-Item -ItemType Junction -Path $toData -Target (Join-Path $defaultDir 'Data')
    try {
        & $add 'result directory: a junction pointing at the default resource directory is refused' $true (Test-Refused { Assert-HarnessResultDir $toDefault } $byPath)
        & $add 'result directory: below a junction pointing inside the default resource directory is refused' $true (Test-Refused { Assert-HarnessResultDir (Join-Path $toData 'results') } $byPath)
    } finally { [IO.Directory]::Delete($toDefault); [IO.Directory]::Delete($toData) } # removes the links only
    & $add 'result directory: a sibling whose name only starts the same way, elsewhere under AppData, is fine' $false (-not (Test-Refused { Assert-HarnessResultDir "$defaultDir-results" }))
    & $add 'result directory: anywhere else is fine, it need not exist' $false (-not (Test-Refused { Assert-HarnessResultDir (Join-Path $Tmp 'results\not-yet') }))
    # An identity that cannot be read proves nothing: that of the default resource directory, or of a parent on the way up
    $errorFor = { param([string]$Bad) { param([string]$Path) ([IO.Path]::GetFullPath($Path).TrimEnd('\') -ieq $Bad) ? 'ERROR:5' : [HarnessFileId]::Get($Path) }.GetNewClosure() }
    $unread = '*file identity*cannot be read (ERROR:5)*'
    & $add 'result directory: a default resource directory whose file identity cannot be read is refused' $true (
        Invoke-WithGuardStub 'Get-HarnessFileIdentity' (& $errorFor $defaultDir) { Test-Refused { Assert-HarnessResultDir (Join-Path $Tmp 'results\elsewhere') } $unread })
    $upper = Join-Path $Tmp 'result-parent'
    $null = New-Item -ItemType Directory -Force -Path $upper
    & $add 'result directory: a parent whose file identity cannot be read is refused' $true (
        Invoke-WithGuardStub 'Get-HarnessFileIdentity' (& $errorFor $upper) { Test-Refused { Assert-HarnessResultDir (Join-Path $upper 'results') } $unread })
    & $add 'result directory: the same directory with every identity readable is fine' $false (-not (Test-Refused { Assert-HarnessResultDir (Join-Path $upper 'results') }))
    # No default resource directory yet: there is no identity to compare, only the path can say it
    $savedAppData = $env:APPDATA
    $fresh = Join-Path $Tmp 'appdata-without-reaper'
    $freshLink = Join-Path $Tmp 'appdata-link'
    $null = New-Item -ItemType Directory -Force -Path $fresh
    $null = New-Item -ItemType Junction -Path $freshLink -Target $fresh
    try {
        $env:APPDATA = $fresh
        & $add 'result directory: with no default resource directory yet, the place it would be in is refused' $true (Test-Refused { Assert-HarnessResultDir (Join-Path $fresh 'REAPER\results') } $byPath)
        $env:APPDATA = $freshLink
        & $add 'result directory: the same when APPDATA itself is a link' $true (Test-Refused { Assert-HarnessResultDir (Join-Path $fresh 'REAPER\results') } $byPath)
    } finally { $env:APPDATA = $savedAppData; [IO.Directory]::Delete($freshLink) }
    $cases
}

# The drive the directory is on, as spelled and after expanding links. The types come through a stand-in: a real mapped
# drive would change the machine, so one is only made on a hosted runner, which is thrown away afterwards.
function Get-DriveCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $ok = Join-Path $Tmp 'drive-ok'
    $null = New-HarnessCfgDir $ok
    $alwaysType = { param([string]$Answer) { param([string]$Path) $Answer }.GetNewClosure() }
    $resolveTo = { param([string]$LeadsTo) { param([string]$Path, [int]$Depth = 0) $LeadsTo }.GetNewClosure() }
    # Network only on the letter Q, every other drive local
    $networkOnQ = { param([string]$Path) if ($Path -like 'Q:*') { 'Network' } else { 'Fixed' } }
    foreach ($kind in 'Network', 'Unknown', 'NoRootDirectory', '') {
        & $add "drive: a configuration directory on a drive of type '$kind' is refused" $true (Invoke-WithGuardStub 'Get-HarnessDriveType' (& $alwaysType $kind) { Test-Refused { Assert-HarnessCfgDir $ok } '*must be on a local drive*' })
    }
    foreach ($kind in 'Fixed', 'Removable') {
        & $add "drive: a configuration directory on a drive of type '$kind' passes" $false (Invoke-WithGuardStub 'Get-HarnessDriveType' (& $alwaysType $kind) { (Assert-HarnessCfgDir $ok).Dir -like '*drive-ok' })
    }
    & $add 'drive: a link that leads to a network drive is refused (the real path is checked too)' $true (
        Invoke-WithGuardStub 'Get-HarnessDriveType' $networkOnQ { Invoke-WithGuardStub 'Resolve-HarnessRealPath' (& $resolveTo 'Q:\cfg') { Test-Refused { Assert-HarnessCfgDir $ok } '*must be on a local drive*' } })
    & $add 'drive: a link that leads to a UNC path is refused (the real path is checked too)' $true (
        Invoke-WithGuardStub 'Resolve-HarnessRealPath' (& $resolveTo '\\server\share\cfg') { Test-Refused { Assert-HarnessCfgDir $ok } '*drive letter*' })
    & $add 'drive: a path on a network drive is refused even when its links lead back to a local path (the spelling is checked too)' $true (
        Invoke-WithGuardStub 'Get-HarnessDriveType' $networkOnQ { Invoke-WithGuardStub 'Resolve-HarnessRealPath' (& $resolveTo $ok) { Test-Refused { Assert-HarnessCfgDir 'Q:\cfg' } '*must be on a local drive*' } })
    & $add 'drive: a UNC path is refused even when its links lead back to a local path (the spelling is checked too)' $true (
        Invoke-WithGuardStub 'Resolve-HarnessRealPath' (& $resolveTo $ok) { Test-Refused { Assert-HarnessCfgDir '\\server\share\cfg' } '*drive letter*' })
    $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
    $free = @($script:SubstLetters | Where-Object { $_ -notin $used }) | Select-Object -First 1
    if (-not $free) {
        & $add '(no free letter among Z..U: the cases with a real drive letter did not run for real)' $false $true
        return $cases
    }
    & $add 'drive: a root whose type cannot be read gives no type at all (a UNC root has none)' $true (-not (& (Get-Command Assert-HarnessCfgDir).Module { Get-HarnessDriveType '\\server\share\cfg' }))
    # Without any stand-in: the real drive type of a letter nothing is mounted on
    & $add 'drive: a letter with nothing mounted on it is refused (the real type is read)' $true (Test-Refused { Assert-HarnessCfgDir "${free}:\cfg" } '*must be on a local drive*')
    # A subst drive stands for a local directory: it stays allowed
    $substHome = Join-Path $Tmp 'drive-subst'
    $null = New-Item -ItemType Directory -Path $substHome
    & subst.exe "${free}:" $substHome 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        try { & $add 'drive: a subst drive pointing at a local directory is not refused' $false ((New-HarnessCfgDir "${free}:\cfg").Dir -ieq "${free}:\cfg" -and (Assert-HarnessCfgDir "${free}:\cfg").Dir -ieq "${free}:\cfg") }
        finally {
            & subst.exe "${free}:" /d 2>&1 | Out-Null
            & $add 'drive: that subst drive was removed again' $false ($LASTEXITCODE -eq 0)
        }
    } else {
        & $add '(no subst drive could be made on this machine: the subst drive positive case did not run for real)' $false $true
    }
    # A real mapped drive only where the machine is thrown away afterwards
    $mapped = $false
    if ($env:GITHUB_ACTIONS -eq 'true' -and $env:RUNNER_ENVIRONMENT -eq 'github-hosted') {
        $share = '\\localhost\' + $ok.Substring(0, 1) + '$' + $ok.Substring(2)
        & net.exe use "${free}:" $share 2>&1 | Out-Null
        $mapped = $LASTEXITCODE -eq 0
    }
    if ($mapped) {
        try { & $add 'drive: a real mapped network drive leading back to this machine is refused' $true (Test-Refused { Assert-HarnessCfgDir "${free}:\" } '*must be on a local drive*') }
        finally {
            & net.exe use "${free}:" /delete /y 2>&1 | Out-Null
            & $add 'drive: that mapped drive was deleted again' $false ($LASTEXITCODE -eq 0)
        }
    } else {
        & $add '(a mapped network drive is only made on a hosted runner, and it could not be made here: the mapped drive case did not run for real)' $false $true
    }
    $cases
}

# doctor.ps1 -Init (New-HarnessCfgDir) only takes over three kinds of directory: missing, empty, initialised before
# (with the sentinel). One with content but no sentinel is always refused with nothing written: the whole tree is
# compared before and after by name, size, write time and content hash.
function Get-TreeFingerprint([string]$TreeDir) {
    @(Get-ChildItem -LiteralPath $TreeDir -Recurse -Force | Sort-Object FullName | ForEach-Object {
            $rel = $_.FullName.Substring($TreeDir.Length)
            $_.PSIsContainer ? "$rel|dir" : ('{0}|{1}|{2}|{3}' -f $rel, $_.Length, $_.LastWriteTimeUtc.Ticks, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)
        }) -join "`n"
}

function Get-InitCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $sentinel = (Get-HarnessSentinel).Name
    $refusedUntouched = {
        param([string]$TreeDir)
        $before = Get-TreeFingerprint $TreeDir
        $refused = Test-Refused { New-HarnessCfgDir $TreeDir } '*has content but no sentinel*'
        $refused -and (Get-TreeFingerprint $TreeDir) -ceq $before -and -not (Test-Path -LiteralPath (Join-Path $TreeDir $sentinel))
    }
    # What a portable REAPER looks like: a reaper.ini and a plugins directory
    $portable = Join-Path $Tmp 'init-portable'
    $null = New-Item -ItemType Directory -Path (Join-Path $portable 'plugins')
    [IO.File]::WriteAllText((Join-Path $portable 'reaper.ini'), "[REAPER]`nvstpath64=elsewhere`n[audioconfig]`nmode=3`n")
    [IO.File]::WriteAllText((Join-Path $portable 'plugins/user.dll'), 'bits')
    & $add '-Init: a directory with content but no sentinel (for example a portable REAPER) is refused, nothing written (tree unchanged, no sentinel)' $true (& $refusedUntouched $portable)
    $hiddenOnly = Join-Path $Tmp 'init-hidden-only'
    $null = New-Item -ItemType Directory -Path $hiddenOnly
    $hiddenFile = Join-Path $hiddenOnly 'desktop.ini'
    [IO.File]::WriteAllText($hiddenFile, 'x')
    (Get-Item -LiteralPath $hiddenFile -Force).Attributes = 'Hidden'
    & $add '-Init: a directory with only a hidden file counts as content: refused, nothing written' $true (& $refusedUntouched $hiddenOnly)
    $subOnly = Join-Path $Tmp 'init-subdir-only'
    $null = New-Item -ItemType Directory -Path (Join-Path $subOnly 'empty-sub')
    & $add '-Init: a directory with only an empty subdirectory counts as content: refused, nothing written' $true (& $refusedUntouched $subOnly)
    $wrongMagic = Join-Path $Tmp 'init-wrong-sentinel'
    $null = New-Item -ItemType Directory -Path $wrongMagic
    [IO.File]::WriteAllText((Join-Path $wrongMagic $sentinel), "something else`n")
    [IO.File]::WriteAllText((Join-Path $wrongMagic 'reaper.ini'), "[REAPER]`n")
    $before = Get-TreeFingerprint $wrongMagic
    & $add '-Init: a sentinel with the wrong content does not count as initialised before: refused, nothing written' $true ((Test-Refused { New-HarnessCfgDir $wrongMagic } '*has content but no sentinel*') -and (Get-TreeFingerprint $wrongMagic) -ceq $before)
    $aFile = Join-Path $Tmp 'init-a-file'
    [IO.File]::WriteAllText($aFile, 'x')
    & $add '-Init: a -CfgDir that is a file is refused, the file untouched' $true ((Test-Refused { New-HarnessCfgDir $aFile } '*points to a file*') -and [IO.File]::ReadAllText($aFile) -ceq 'x')
    $empty = Join-Path $Tmp 'init-empty'
    $null = New-Item -ItemType Directory -Path $empty
    $made = try { New-HarnessCfgDir $empty } catch { $null }
    & $add '-Init: an empty directory is taken over (plugins, reaper.ini, sentinel)' $false ($made -and (Test-Path -LiteralPath (Join-Path $empty $sentinel)) -and (Test-Path -LiteralPath (Join-Path $empty 'plugins') -PathType Container) -and (Test-Path -LiteralPath (Join-Path $empty 'reaper.ini')))
    $newIni = $made ? [IO.File]::ReadAllText((Join-Path $empty 'reaper.ini')) : ''
    & $add "-Init: the new reaper.ini has the dummy audio device and REAPER's version check off" $false (
        (Get-HarnessIniTextValue -Text $newIni -Section REAPER -Key verchk) -ceq '0' -and (Get-HarnessIniTextValue -Text $newIni -Section audioconfig -Key mode) -ceq '4')
    [IO.File]::WriteAllText((Join-Path $empty 'reaper.ini'), "[REAPER]`nkept=1`n")
    $again = try { New-HarnessCfgDir $empty } catch { $null }
    & $add '-Init: a directory initialised before (with the sentinel) stays usable; its reaper.ini is left alone' $false ($again -and [IO.File]::ReadAllText((Join-Path $empty 'reaper.ini')) -ceq "[REAPER]`nkept=1`n")
    $fresh = Join-Path $Tmp 'init-not-yet'
    & $add '-Init: a directory that does not exist is created' $false ($(try { New-HarnessCfgDir $fresh } catch { $null }) -and (Test-Path -LiteralPath (Join-Path $fresh $sentinel)))
    # Through the real entry point: doctor.ps1 -Init on content without a sentinel exits 64 and writes nothing
    $viaDoctor = Join-Path $Tmp 'init-doctor-portable'
    $null = New-Item -ItemType Directory -Path $viaDoctor
    [IO.File]::WriteAllText((Join-Path $viaDoctor 'reaper.ini'), "[REAPER]`nportable=1`n")
    $before = Get-TreeFingerprint $viaDoctor
    $run = Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot 'doctor.ps1'), '-CfgDir', $viaDoctor, '-Init')
    & $add '-Init entry point: doctor.ps1 -Init on content without a sentinel exits 64 and writes nothing' $true ($run.Exit -eq 64 -and $run.Out -match 'REFUSED:' -and (Get-TreeFingerprint $viaDoctor) -ceq $before)
    $viaDoctorNew = Join-Path $Tmp 'init-doctor-new'
    $run = Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot 'doctor.ps1'), '-CfgDir', $viaDoctorNew, '-Init')
    & $add '-Init entry point: doctor.ps1 -Init creates a new directory and exits 0; doctor.ps1 -CfgDir then reports it ready' $false (
        $run.Exit -eq 0 -and (Test-Path -LiteralPath (Join-Path $viaDoctorNew $sentinel)) -and
        (Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot 'doctor.ps1'), '-CfgDir', $viaDoctorNew)).Exit -eq 0)
    $viaAccent = Join-Path $Tmp "init-doctor-$([char]0xE9)"
    $viaAccentArgs = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot 'doctor.ps1'), '-CfgDir', $viaAccent)
    $run = Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments ($viaAccentArgs + '-Init')
    & $add '-Init entry point: doctor.ps1 -Init refuses a path with other characters than plain ASCII, exits 64 and makes nothing' $true (
        $run.Exit -eq 64 -and $run.Out -match 'REFUSED:.*plain ASCII' -and -not (Test-Path -LiteralPath $viaAccent))
    $null = New-HarnessCfgDir $viaAccent # as an earlier version made it
    $run = Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments $viaAccentArgs
    & $add '-Init entry point: doctor.ps1 does not report such a directory ready either' $true ($run.Exit -eq 64 -and $run.Out -match 'REFUSED:.*plain ASCII' -and $run.Out -notmatch '\[OK\]')
    $cases
}

# The clean-up at the start of the self-test (Clear-HarnessSelftestSubst), with real subst mappings: made, cleaned,
# checked. Often only one of Z..U is free, so one letter is used for all four kinds of mapping in turn; every mapping
# and directory made here is removed here, nothing else is touched.
function Get-SubstResidueCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    # The prefix of the clean-up must be the real scratch naming ($Tmp is this run's scratch directory), otherwise
    # real residue would not be recognised
    $fullPrefix = [IO.Path]::GetFullPath((Get-SelfTestStalePrefix))
    & $add 'subst residue: the clean-up prefix is the scratch naming of the self-test (prefix + 32 hex digits)' $false ([IO.Path]::GetFullPath($Tmp) -imatch ('^' + [regex]::Escape($fullPrefix) + '[0-9a-f]{32}$'))
    $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
    $slot = @($script:SubstLetters | Where-Object { $_ -notin $used }) | Select-Object -First 1
    if (-not $slot) {
        & $add '(no free letter among Z..U: the subst clean-up did not run for real)' $false $true
        return $cases
    }
    $hex = { [guid]::NewGuid().ToString('N') }
    $stalePrefix = Join-Path $Tmp 'stale-'
    $listed = { (& subst.exe 2>&1 | Out-String) }
    # Points $slot at Place (created first), optionally deletes Place (the target gone, the mapping left: what a hard
    # stop leaves behind), cleans up, returns the report and whether the mapping is still there
    $attempt = {
        param([string]$Place, [bool]$Dangling, [string[]]$Scope)
        $null = New-Item -ItemType Directory -Path $Place
        try {
            & subst.exe "${slot}:" $Place 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { return $null }
            if ($Dangling) { Remove-Item -LiteralPath $Place }
            $report = @(Clear-HarnessSelftestSubst -Prefix $stalePrefix -Letters $Scope)
            [pscustomobject]@{ Report = $report; Still = [bool]((& $listed) -match ('(?m)^' + $slot + ':\\: =>')) }
        } finally {
            # Only the mapping made here. Its exit code says nothing when the clean-up under test already removed the
            # mapping, so what counts is checked once at the end: the letter is free again
            & subst.exe "${slot}:" /d 2>&1 | Out-Null
            if (Test-Path -LiteralPath $Place) { Remove-Item -LiteralPath $Place } # empty directory, not recursive
        }
    }
    $r = & $attempt "$stalePrefix$(& $hex)" $true $script:SubstLetters
    & $add 'subst residue: a mapping among Z..U to a scratch directory (prefix + 32 hex) is removed, with letter and target reported' $false ($r -and -not $r.Still -and $r.Report.Count -eq 1 -and $r.Report[0].Letter -ceq $slot -and $r.Report[0].Cleared -and $r.Report[0].Target -like "*$stalePrefix*")
    $r = & $attempt (Join-Path $Tmp "keep-$(& $hex)") $false $script:SubstLetters
    & $add "subst residue: a mapping somewhere else (the user's own) is left alone" $true ($r -and $r.Still -and $r.Report.Count -eq 0)
    $r = & $attempt "${stalePrefix}notes" $false $script:SubstLetters
    & $add 'subst residue: a target where the prefix is not followed by 32 hex digits is left alone' $true ($r -and $r.Still -and $r.Report.Count -eq 0)
    $r = & $attempt "$stalePrefix$(& $hex)" $false @('Q')
    & $add 'subst residue: a letter outside the clean-up range is left alone (even pointing at a scratch directory)' $true ($r -and $r.Still -and $r.Report.Count -eq 0)
    & $add 'subst residue: the clean-up range is Z..U' $false (($script:SubstLetters -join '') -ceq 'ZYXWVU')
    & $add 'subst residue: with nothing left over nothing is done' $false (@(Clear-HarnessSelftestSubst -Prefix $stalePrefix).Count -eq 0)
    & $add 'subst residue: no mapping made for these cases is left on the letter' $false (-not ((& $listed) -match ('(?m)^' + $slot + ':\\: =>')))
    $cases
}

function Get-IniCases {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $crlf = "[REAPER]`r`nvstpath64=x`r`n[audioconfig]`r`nmode=3`r`n[nag]`r`nnag=1`r`n"
    $t = Set-HarnessIniText -Text $crlf -Section audioconfig -Key mode -Value 4
    & $add 'ini: changing a key touches only that line and keeps CRLF' $false ($t -ceq $crlf.Replace('mode=3', 'mode=4'))
    $t = Set-HarnessIniText -Text $crlf -Section audioconfig -Key dummy_srate -Value 44100
    & $add 'ini: a missing key goes to the end of its section, not into the next one' $false ($t -ceq "[REAPER]`r`nvstpath64=x`r`n[audioconfig]`r`nmode=3`r`ndummy_srate=44100`r`n[nag]`r`nnag=1`r`n")
    & $add 'ini: an unchanged value returns the text as it was' $false ((Set-HarnessIniText -Text $crlf -Section audioconfig -Key mode -Value 3) -ceq $crlf)
    $t = Set-HarnessIniText -Text "[REAPER]`nx=1`n" -Section audioconfig -Key mode -Value 4
    & $add 'ini: a missing section is appended, LF style kept' $false ($t -ceq "[REAPER]`nx=1`n[audioconfig]`nmode=4`n")
    & $add 'ini: a mode key in [REAPER] is not taken for the one in [audioconfig]' $false ((Set-HarnessIniText -Text "[REAPER]`nmode=9`n[audioconfig]`n" -Section audioconfig -Key mode -Value 4) -ceq "[REAPER]`nmode=9`n[audioconfig]`nmode=4`n")
    $two = "[REAPER]`r`nworkrender=16`r`n[audioconfig]`r`nworkrender=99`r`n"
    & $add 'ini: a key is read from its own section only' $false (
        (Get-HarnessIniTextValue -Text $two -Section REAPER -Key workrender) -ceq '16' -and (Get-HarnessIniTextValue -Text $two -Section audioconfig -Key workrender) -ceq '99' -and $null -eq (Get-HarnessIniTextValue -Text $two -Section nag -Key workrender))
    & $add 'host: anticipative FX is bit 0 of workrender; without the key REAPER uses 17; the other bits are kept' $false (
        (Get-HarnessWorkrender '' $true) -eq 17 -and (Get-HarnessWorkrender $null $false) -eq 16 -and (Get-HarnessWorkrender '16' $true) -eq 17 -and (Get-HarnessWorkrender '7' $false) -eq 6 -and
        (Get-HarnessWorkrender 'x' $false) -eq 16 -and (Get-HarnessWorkrender '17' $true) -eq 17)
    $dev = @{ dev_bsize = '2048'; dev_srate = '48000'; cfg_workrender = '16' }
    & $add 'host: the device step accepts block, rate and anticipative FX as configured (workrender 16 is off, 17 on)' $false (
        (Test-HarnessHostReadback -Facts $dev -Block 2048 -Sr 48000 -AnticipativeFx $false).Count -eq 0 -and
        (Test-HarnessHostReadback -Facts @{ dev_bsize = '32'; dev_srate = '44100'; cfg_workrender = '17' } -Block 32 -Sr 44100 -AnticipativeFx $true).Count -eq 0)
    & $add 'host: anticipative FX read back other than configured is a problem naming both' $true (
        ((Test-HarnessHostReadback -Facts $dev -Block 2048 -Sr 48000 -AnticipativeFx $true) -join ';') -ceq 'anticipative FX processing reads off, expected on' -and
        ((Test-HarnessHostReadback -Facts @{ dev_bsize = '2048'; dev_srate = '48000'; cfg_workrender = '17' } -Block 2048 -Sr 48000 -AnticipativeFx $false) -join ';') -ceq 'anticipative FX processing reads on, expected off')
    & $add 'host: a workrender the driver could not read, a block size or a rate other than configured are problems' $true (
        ((Test-HarnessHostReadback -Facts @{ dev_bsize = '2048'; dev_srate = '48000'; cfg_workrender = 'unavailable' } -Block 2048 -Sr 48000 -AnticipativeFx $false) -join ';') -ceq "workrender reads 'unavailable'" -and
        ((Test-HarnessHostReadback -Facts $dev -Block 512 -Sr 44100 -AnticipativeFx $false) -join ';') -ceq 'block size reads 2048, expected 512;sample rate reads 48000, expected 44100')
    $cases
}

function Get-SnapshotCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $root = Join-Path $Tmp 'snap'
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'sub')
    Set-Content -LiteralPath (Join-Path $root 'a.ini') -Value 'aaaa'
    Set-Content -LiteralPath (Join-Path $root 'sub\b.ini') -Value 'bbbb'
    $same = { param($s) (Compare-HarnessDefaultCfgSnapshot -Before $s -After (Get-HarnessDefaultCfgSnapshot -Root $root)).Same }
    $s0 = Get-HarnessDefaultCfgSnapshot -Root $root
    & $add 'listing: nothing changed, equal before and after' $false (& $same $s0)
    Add-Content -LiteralPath (Join-Path $root 'a.ini') -Value 'x'
    & $add 'listing: a size change is a change' $true (-not (& $same $s0))
    $s1 = Get-HarnessDefaultCfgSnapshot -Root $root
    (Get-Item -LiteralPath (Join-Path $root 'sub\b.ini')).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-3)
    & $add 'listing: only the write time changed is a change too' $true (-not (& $same $s1))
    $s2 = Get-HarnessDefaultCfgSnapshot -Root $root
    Set-Content -LiteralPath (Join-Path $root 'new.ini') -Value n
    & $add 'listing: a new file is a change' $true (-not (& $same $s2))
    $s3 = Get-HarnessDefaultCfgSnapshot -Root $root
    Remove-Item -LiteralPath (Join-Path $root 'new.ini')
    & $add 'listing: a deleted file is a change' $true (-not (& $same $s3))
    $s4 = Get-HarnessDefaultCfgSnapshot -Root $root
    (Get-Item -LiteralPath (Join-Path $root 'sub')).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-5)
    & $add "listing: a directory's own time stamp is not reported (it lags and would give false alarms; changes show on its files)" $false (& $same $s4)
    & $add 'listing: a missing directory is an empty listing, not an error' $false ((Get-HarnessDefaultCfgSnapshot -Root (Join-Path $Tmp 'nope')).Count -eq 0)
    # Entries named like the members of a dictionary: the listing's own keys and count must still be walked
    $odd = Join-Path $Tmp 'snap-odd'
    $null = New-Item -ItemType Directory -Path $odd
    foreach ($leaf in 'Keys', 'Values', 'Count', 'other.ini') { Set-Content -LiteralPath (Join-Path $odd $leaf) -Value $leaf }
    $o0 = Get-HarnessDefaultCfgSnapshot -Root $odd
    $oc = Compare-HarnessDefaultCfgSnapshot -Before $o0 -After (Get-HarnessDefaultCfgSnapshot -Root $odd)
    & $add 'listing: files named Keys, Values and Count: unchanged is equal, and all four entries are counted' $false ($oc.Same -and $oc.Count -eq 4)
    Add-Content -LiteralPath (Join-Path $odd 'other.ini') -Value 'x'
    $oc = Compare-HarnessDefaultCfgSnapshot -Before $o0 -After (Get-HarnessDefaultCfgSnapshot -Root $odd)
    & $add 'listing: files named Keys, Values and Count: a change to another file is found, and only that one' $true (-not $oc.Same -and $oc.Changed.Count -eq 1 -and $oc.Changed[0] -ceq 'changed:other.ini')
    # What cannot be listed cannot be called unchanged
    $halfOpen = [ordered]@{ 'a.ini' = '1|2'; 'sub' = 'unreadable' }
    $hc = Compare-HarnessDefaultCfgSnapshot -Before $halfOpen -After $halfOpen
    & $add 'listing: an unreadable entry in both listings is not "unchanged", it is named' $true (-not $hc.Same -and $hc.Changed.Count -eq 0 -and $hc.Unreadable.Count -eq 1 -and $hc.Unreadable[0] -ceq 'sub')
    $hc = Compare-HarnessDefaultCfgSnapshot -Before ([ordered]@{ 'a.ini' = '1|2' }) -After $halfOpen
    & $add 'listing: an entry unreadable only afterwards is named too' $true (-not $hc.Same -and $hc.Unreadable.Count -eq 1)
    $hc = Compare-HarnessDefaultCfgSnapshot -Before $halfOpen -After ([ordered]@{ 'a.ini' = '1|2'; 'sub' = 'dir' })
    & $add 'listing: an entry unreadable only before is named too' $true (-not $hc.Same -and $hc.Unreadable.Count -eq 1)
    $hc = Compare-HarnessDefaultCfgSnapshot -Before ([ordered]@{ 'a.ini' = '1|2' }) -After ([ordered]@{ 'a.ini' = '1|2' })
    & $add 'listing: nothing unreadable, the list is there and empty' $false ($hc.Same -and $hc.Unreadable.Count -eq 0)
    # A real subdirectory and a real root that cannot be listed: deny entries on directories of this self-test only
    $aclRoot = Join-Path $Tmp 'snap-acl'
    $aclSub = Join-Path $aclRoot 'locked'
    $null = New-Item -ItemType Directory -Path $aclSub
    Set-Content -LiteralPath (Join-Path $aclRoot 'a.ini') -Value 'a'
    Set-Content -LiteralPath (Join-Path $aclSub 'b.ini') -Value 'b'
    $subRun = Invoke-WithListingDenied $aclSub { Get-HarnessDefaultCfgSnapshot -Root $aclRoot }
    $noDeny = $subRun.Denied ? '' : ' (a deny entry has no effect here; not run for real)'
    & $add "listing: a subdirectory that cannot be listed is recorded as unreadable$noDeny" $true ((-not $subRun.Denied) -or ($subRun.Result['locked'] -ceq 'unreadable' -and -not $subRun.Result.Contains('locked\b.ini') -and $subRun.Result['a.ini'] -cne 'unreadable'))
    & $add "listing: listed twice with that subdirectory closed, the comparison does not say unchanged$noDeny" $true ((-not $subRun.Denied) -or -not (Compare-HarnessDefaultCfgSnapshot -Before $subRun.Result -After $subRun.Result).Same)
    $rootRun = Invoke-WithListingDenied $aclRoot { Get-HarnessDefaultCfgSnapshot -Root $aclRoot }
    & $add "listing: a root that cannot be listed is recorded as unreadable under the name .$noDeny" $true ((-not $rootRun.Denied) -or $rootRun.Result['.'] -ceq 'unreadable')
    $openAgain = Get-HarnessDefaultCfgSnapshot -Root $aclRoot
    & $add 'listing: the deny entries were taken away again' $false ($subRun.Restored -and $rootRun.Restored -and $openAgain.Contains('locked\b.ini') -and -not $openAgain.Contains('.'))
    # A root that Test-Path says no to but whose identity reads as an error is not a missing directory
    $weird = Get-HarnessDefaultCfgSnapshot -Root (Join-Path $Tmp 'bad|name')
    & $add 'listing: a root that cannot even be looked at is unreadable, not an empty listing' $true ($weird.Contains('.') -and $weird['.'] -ceq 'unreadable')
    $cases
}

# ---------------------------------------------------------------- lint
function Get-LintCases([string]$Tmp, [string]$RepoRoot, [string]$CollisionSample) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $word = '-cfg' + 'file'
    $strict = 'Set-StrictMode -Version Latest'
    $lint = {
        param($Files)
        $dir = Join-Path $Tmp ('lint-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $null = New-Item -ItemType Directory -Path $dir
        foreach ($name in $Files.get_Keys()) {
            $at = Join-Path $dir $name
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $at)
            [IO.File]::WriteAllText($at, $Files[$name])
        }
        Test-HarnessScriptLint -Paths $dir -Root $dir # the directory stays until the whole scratch directory goes
    }
    $hostOk = @{ 'src/Host.psm1' = "$strict`n`$a = '$word'`n" }
    & $add 'lint: a clean sample has no problems' $false ((& $lint $hostOk).Count -eq 0)
    & $add 'lint: $c and $C differing only by case is red' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$c = 1`n`$C = 2`n" })) -match 'differ only by case')
    & $add 'lint: "$c" inside a string and a parameter $C collide too' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`nparam(`$C)`n`"`$c\reaper.ini`"`n" })) -match 'differ only by case')
    & $add 'lint: the same names in two different functions of one file collide too (file wide)' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`nfunction a { `$Dir = 1 }`nfunction b { `$dir = 2 }`n" })) -match 'differ only by case')
    & $add 'lint: variables named $keys and $values do not switch the case scan off' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$keys = 1`n`$values = 2`n`$c = 1`n`$C = 2`n" })) -match 'differ only by case')
    & $add 'lint: .Keys or .Values read as a property is red (a dictionary entry of that name would be returned instead)' $true (
        ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$h = @{}`nforeach (`$k in `$h.Keys) { }`n" })) -match '\.Keys read as a property') -and
        ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$h = @{}`n`$v = `$h.Values`n" })) -match '\.Values read as a property'))
    & $add 'lint: .get_Keys(), .get_Values(), .GetEnumerator() and an entry looked up by index are fine' $false ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$h = @{}`n`$a = `$h.get_Keys()`n`$b = `$h.get_Values()`n`$e = `$h.GetEnumerator()`n`$k = `$h['Keys']`n" })).Count -eq 0)
    & $add 'lint: scope prefixes do not hide a collision ($script:Root and $root)' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$script:Root = 1`n`$root = 2`n" })) -match 'differ only by case')
    & $add 'lint: a missing Set-StrictMode is red' $true ((& $lint ($hostOk + @{ 'x.ps1' = "`$a = 1`n" })) -match 'StrictMode')
    & $add 'lint: the configuration file argument literal outside src/Host.psm1 is red' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$b = '$word'`n" })) -match 'may only be built in src/Host')
    # The exemptions go by the path from the repository root: another file of the same name gets none
    & $add 'lint: the literal in a file that is only named like it (tests/Host.psm1) is red' $true (((& $lint ($hostOk + @{ 'tests/Host.psm1' = "$strict`n`$b = '$word'`n" })) -match 'tests/Host\.psm1: .*may only be built in') -and ((& $lint @{ 'tests/Host.psm1' = "$strict`n`$b = '$word'`n" }) -match 'may only be built in'))
    & $add 'lint: APPDATA in files only named like the exempted ones (tests/Guard.psm1, src/SelfTest.psm1) is red' $true (((& $lint ($hostOk + @{ 'tests/Guard.psm1' = "$strict`n`$p = `$env:APPDATA`n" })) -match 'tests/Guard\.psm1: only') -and ((& $lint ($hostOk + @{ 'src/SelfTest.psm1' = "$strict`n`$p = `$env:APPDATA`n" })) -match 'src/SelfTest\.psm1: only'))
    & $add 'lint: APPDATA in src/Guard.psm1 and tests/SelfTest.psm1 is fine' $false ((& $lint ($hostOk + @{ 'src/Guard.psm1' = "$strict`n`$p = `$env:APPDATA`n"; 'tests/SelfTest.psm1' = "$strict`n`$p = `$env:APPDATA`n" })).Count -eq 0)
    & $add 'lint: no configuration file argument literal at all is red' $true ((& $lint @{ 'x.ps1' = "$strict`n" }) -match 'exactly once')
    & $add 'lint: the configuration file argument literal twice is red' $true ((& $lint @{ 'src/Host.psm1' = "$strict`n`$a = '$word'`n`$b = '$word'`n" }) -match 'exactly once')
    & $add 'lint: mentioning it in a comment does not count' $false ((& $lint @{ 'src/Host.psm1' = "$strict`n# $word`n`$a = '$word'`n" }).Count -eq 0)
    & $add 'lint: a file other than src/Guard.psm1 or tests/SelfTest.psm1 mentioning APPDATA is red' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$p = `$env:APPDATA`n" })) -match 'APPDATA')
    & $add 'lint: LOCALAPPDATA (a different directory) is not taken for APPDATA' $false ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$p = `$env:LOCALAPPDATA`n" })).Count -eq 0)
    $cr = [string][char]13; $esc = [string][char]27
    & $add 'lint: a CR not at a line end inside a script is red (invisible in editors; swallowed, it changes a regex)' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$r = '(;|${cr}?`$)'`n" })) -match 'control character')
    & $add 'lint: another C0 control character (ESC) inside a script is red' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`n`$r = 'a${esc}b'`n" })) -match 'control character')
    & $add 'lint: control characters in .lua and .json files are red too' $true (((& $lint ($hostOk + @{ 'x.lua' = "local a = 'b${esc}c'`n" })) -match 'control character') -and ((& $lint ($hostOk + @{ 'x.json' = "{ `"a`": `"b${esc}c`" }`n" })) -match 'control character'))
    & $add 'lint: CRLF line ends and TAB are not control characters' $false ((& $lint @{ 'src/Host.psm1' = "$strict${cr}`n`t`$a = '$word'${cr}`n" }).Count -eq 0)
    $ctl = Find-HarnessControlChars -Text "ab${cr}cd`nx${esc}y`n"
    & $add 'control characters: line, column and code point are reported' $true ($ctl.Count -eq 2 -and $ctl[0] -ceq 'line 1 column 3: U+000D' -and $ctl[1] -ceq 'line 2 column 2: U+001B')
    & $add 'control characters: clean text, empty text and CRLF line ends have none' $false ((Find-HarnessControlChars -Text "a`tb${cr}`nc`n").Count -eq 0 -and (Find-HarnessControlChars -Text '').Count -eq 0)
    & $add 'lint: a script that does not parse is red' $true ((& $lint ($hostOk + @{ 'x.ps1' = "$strict`nif (`n" })) -match 'parse error')
    # The kind of loop that once overwrote a configuration directory: $cfgDir in the loop, $CfgDir the parameter
    $incident = "param([string]`$CfgDir)`nforeach (`$d in `$list) { `$cfgDir = Join-Path `$d 'x' }`n& reaper.exe `$CfgDir`n"
    & $add 'lint: the classic incident (a loop variable that silently overwrites a parameter of the same name) is found' $true ((Find-HarnessVariableCaseCollisions -Text $incident).Count -gt 0)
    if ($CollisionSample -and (Test-Path -LiteralPath $CollisionSample)) {
        $sample = [IO.File]::ReadAllText($CollisionSample)
        & $add 'lint: the given -CollisionSample is found to have a collision' $true ((Find-HarnessVariableCaseCollisions -Text $sample).Count -gt 0)
    }
    $own = @('src', 'tests', 'lua', 'schema', 'run.ps1', 'doctor.ps1', 'report.ps1', 'luna.ps1', 'scripts/pin-luna-tools.ps1') | ForEach-Object { Join-Path $RepoRoot $_ }
    $real = Test-HarnessScriptLint -Paths $own
    & $add "lint: this repository's own scripts are clean ($($real -join '; '))" $false ($real.Count -eq 0)
    $cases
}

# ---------------------------------------------------------------- paths
# Backslashes a script writes into its strings as a separator, one "<line>: <text>" each; what is nested in a string is a
# string of its own. In a pattern (on the right of -match, -replace or -split, the pattern argument of [regex], a text that
# can hardly be anything else) only an escaped backslash can be a separator, and beside a '/' it takes both kinds; in any
# other string, what -replace puts in among them, every backslash counts. \A alone is no sign of a pattern: a name can
# start with an A. Here-strings hold C# that calls Windows and are left out.
function Find-HardSeparators([string]$ScriptText) {
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($ScriptText, [ref]$null, [ref]$null)
    $isString = { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
    foreach ($s in $tree.FindAll($isString, $true)) {
        if ("$($s.StringConstantType)" -clike '*HereString') { continue }
        $literal = $s.Value
        if ($s -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { foreach ($n in $s.NestedExpressions) { $literal = $literal.Replace($n.Extent.Text, '') } }
        $isPattern = $s.Value -cmatch '\A(?:\^|\(\?|\\A(?:[\[(]|.*\\z\z))'
        $up = $s; $over = $s.Parent
        if ($over -is [System.Management.Automation.Language.ArrayLiteralAst] -and [object]::ReferenceEquals($over.Elements[0], $s)) { $up = $over; $over = $over.Parent }
        if ($over -is [System.Management.Automation.Language.BinaryExpressionAst]) { $isPattern = $isPattern -or ("$($over.Operator)" -match 'match|replace|split' -and [object]::ReferenceEquals($over.Right, $up)) }
        elseif ($over -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and "$($over.Expression)" -eq '[regex]' -and $over.Arguments) {
            $isPattern = $isPattern -or ("$($over.Member)" -ne 'Escape' -and $over.Arguments.IndexOf($s) -eq ("$($over.Member)" -eq 'new' ? 0 : 1))
        }
        if ($isPattern ? ($literal -creplace '\\\\/|/\\\\', '').Contains('\\') : $literal.Contains('\')) { "$($s.Extent.StartLineNumber): $literal" }
    }
}

# The strings of the modules and entry scripts that may hold one: file, how the text starts (one or two characters are the
# whole text), why. An entry stands for one string, and one that no longer matches any is a problem too.
$script:SeparatorsAllowed = @(
    , @('Guard.psm1', '\', 'the character that is refused in a path off Windows')
    , @('Guard.psm1', '-CfgDir must be an absolute path on a local drive letter', 'a message that names Windows paths')
    , @('Guard.psm1', '(?:[A-Za-z]:(?!', 'where a Windows path starts in a text that is masked')
    , @('Guard.psm1', '\.{3}[^\r\n]', 'a file name Lua cut short, in such a text')
    , @('Guard.psm1', '(?:(?![])[^\r\n])*', 'the characters of a POSIX path in such a text')
    , @('Scenarios.psm1', '[^"<>|?*:\r\n]|:[\\/]', 'the characters of a Windows path in such a text')
    , @('Locks.psm1', 'Local\ReaperHarness-gui', 'the name of a mutex, no path')
    , @('Locks.psm1', '\ALocal\\', 'what such a name looks like')
    , @('Locks.psm1', 'Local\', 'the start of such a name, which its file does not have')
    , @('Locks.psm1', 'USAGE: -ExtraGuiLock ', 'a message about such names')
    , @('Locks.psm1', 'USAGE: ', 'a message about such names')
    , @('Suite.psm1', 'Local\ReaperHarness-rerun-', 'the name of a mutex, no path')
    , @('Plugins.psm1', ' has no Contents\Resources\moduleinfo.json', 'a message about a Windows bundle')
    , @('Plugins.psm1', ' has no Windows binary (Contents\x86_64-win\', 'a message about a Windows bundle')
    , @('Plugins.psm1', '%COMMONPROGRAMFILES%\VST3', 'a value REAPER for Windows has in its ini')
    , @('Plugins.psm1', '%LOCALAPPDATA%\Programs\Common\VST3', 'a value REAPER for Windows has in its ini')
    , @('Rpp.psm1', '\\', 'an escape of a Lua string: what is replaced')
    , @('Rpp.psm1', '\\', 'an escape of a Lua string: what it becomes')
    , @('Rpp.psm1', '\"', 'an escape of a Lua string')
    , @('Rpp.psm1', '\r', 'an escape of a Lua string')
    , @('Rpp.psm1', '\n', 'an escape of a Lua string')
    , @('Suite.psm1', '\A', 'an anchor put into the pattern of a parameter name in place of ^')
    , @('Suite.psm1', '\z', 'an anchor put into the pattern of a parameter name in place of $')
    , @('Suite.psm1', '\A', 'the same for the pattern of a tag')
    , @('Suite.psm1', '\z', 'the same for the pattern of a tag')
    , @('Summary.psm1', '\A', 'the same for the pattern of a scenario id')
    , @('Summary.psm1', '\z', 'the same for the pattern of a scenario id')
    , @('Summary.psm1', '\x1B\[', 'the end of a terminal escape sequence')
)
function Get-HardSeparatorProblems([string[]]$Files, [object[]]$allowed) {
    $unused = [Collections.Generic.List[object]]::new($allowed)
    foreach ($file in $Files) {
        $leaf = Split-Path -Leaf $file
        foreach ($found in (Find-HardSeparators ([IO.File]::ReadAllText($file)))) {
            $literal = $found.Substring($found.IndexOf(':') + 2)
            $hit = $unused.FindIndex({ param($a) $a[0] -ceq $leaf -and ($a[1].Length -le 2 ? $literal.Equals($a[1]) : $literal.StartsWith($a[1], [StringComparison]::Ordinal)) })
            if ($hit -ge 0) { $unused.RemoveAt($hit) } else { "${leaf}:$found" }
        }
    }
    foreach ($a in $unused) { "$($a[0]): nothing starts with '$($a[1])' any more" }
}

# Defaults in the param() of a script that are worked out and not constant, one "<name> = <default>" each: one that throws
# (a variable another platform does not have) ends the script with 1 before its first line, whatever was asked of it.
function Find-ComputedDefaults([string]$ScriptText) {
    $tree = [System.Management.Automation.Language.Parser]::ParseInput($ScriptText, [ref]$null, [ref]$null)
    $isComputed = {
        param($n)
        $n -is [System.Management.Automation.Language.CommandAst] -or $n -is [System.Management.Automation.Language.MemberExpressionAst] -or
        ($n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -notin 'true', 'false', 'null')
    }
    foreach ($p in @($tree.ParamBlock ? $tree.ParamBlock.Parameters : @())) {
        if ($p.DefaultValue -and $p.DefaultValue.Find($isComputed, $true)) { "$($p.Name.VariablePath.UserPath) = $($p.DefaultValue.Extent.Text)" }
    }
}

# Off Windows (run.ps1 -SelfTest -Portable) some cases are added that show for real what a stand-in shows on Windows, so
# every rule has a case that runs there.
function Get-PathCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $sep = [IO.Path]::DirectorySeparatorChar
    $elsewhere = { param([scriptblock]$Action) $IsWindows ? (Invoke-WithGuardStub 'Test-HarnessWindows' { $false } $Action) : (& $Action) }
    $home1 = Join-Path $Tmp 'paths'
    $null = [IO.Directory]::CreateDirectory((Join-Path $home1 'locked'))
    [IO.File]::WriteAllText((Join-Path $home1 'locked/b.ini'), 'b')

    & $add 'under: the directory itself, a child, a trailing separator and .. that comes back are in it' $false (
        (Test-HarnessUnder $home1 $home1) -and (Test-HarnessUnder "$home1/x/y" $home1) -and (Test-HarnessUnder "$home1/x/" "$home1/") -and (Test-HarnessUnder "$home1/../paths/x" $home1 -Required))
    & $add 'under: a name that only starts like it, its parent and .. that leaves it are not' $true (
        -not (Test-HarnessUnder "${home1}x" $home1) -and -not (Test-HarnessUnder $Tmp $home1) -and -not (Test-HarnessUnder "$home1/x/../../y" $home1) -and -not (Test-HarnessUnder "${home1}x/y" $home1 -Required))
    & $add "under: a backslash separates names on Windows only (here: $IsWindows)" $true ((Test-HarnessUnder "$home1\x" $home1) -eq $IsWindows -and (Test-HarnessUnder "$home1\x" $home1 -Required) -eq $IsWindows)
    $shouted = (Join-Path $Tmp 'PATHS') + "${sep}x"
    & $add 'under: a directory that must not be touched is found in any case, on every platform' $true ((Test-HarnessUnder $shouted $home1) -and (& $elsewhere { Test-HarnessUnder $shouted $home1 }))
    & $add 'under: off Windows a path that has to stay inside does not pass in another case; its own spelling does' $true (
        (& $elsewhere { Test-HarnessUnder $shouted $home1 -Required }) -eq $false -and (& $elsewhere { Test-HarnessUnder "$home1/x" $home1 -Required }) -and (-not $IsWindows -or (Test-HarnessUnder $shouted $home1 -Required)))
    $callSites = @(foreach ($f in Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1') {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            foreach ($call in $tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-HarnessUnder' }, $true)) {
                "$($f.BaseName)=$(@($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'Required' }).Count)"
            }
        }) | Sort-Object -Unique
    & $add "under: every caller that needs a path to stay inside says -Required, and no other ($($callSites -join ' '))" $true (($callSites -join ' ') -ceq 'Extensions=1 Guard=0 LunaSuite=0 LunaSuite=1 Plugins=1 Renders=1 Scenarios=1 Summary=0')

    $listed = Get-HarnessDefaultCfgSnapshot -Root "$home1/"
    & $add 'listing: entries are named relative to the root with the separator of the platform' $false ((@($listed.get_Keys()) -join '|') -ceq "locked|locked${sep}b.ini")
    $seen = { param([string]$Change) @(Get-HarnessCfgChangesSeen -Changed $Change -Unreadable 'locked').Count }
    & $add 'changes seen: what is below an unreadable directory is no change somebody saw' $false ((& $seen "removed:locked${sep}b.ini") -eq 0 -and (& $seen 'changed:locked') -eq 0)
    & $add 'changes seen: a name that only starts like it is one, and off Windows so is another case' $true (
        (& $seen "changed:lockedx${sep}b.ini") -eq 1 -and
        (Invoke-WithModuleStub 'Get-HarnessCfgChangesSeen' 'Test-HarnessWindows' { $false } { (& $seen "changed:Locked${sep}b.ini") + (& $seen 'changed:Locked') }) -eq 2)
    $pluginsModule = (Get-Command Install-HarnessPlugins).Module
    $dropEntry = { param([string]$LeafName) try { & $pluginsModule { param($d, $n) Remove-HarnessPrivateEntry $d $n } $home1 $LeafName } catch { $_.Exception.Message } }
    [IO.File]::WriteAllText((Join-Path $home1 'old.vst3'), 'x')
    & $add 'private entry: an entry of the directory is removed' $false ((& $dropEntry 'old.vst3') -ceq (Join-Path $home1 'old.vst3') -and -not (Test-Path -LiteralPath (Join-Path $home1 'old.vst3')))
    & $add 'private entry: .., a name with either slash and an empty name are refused, nothing is removed' $true (
        @('..', 'locked/b.ini', 'locked\b.ini', '' | Where-Object { (& $dropEntry $_) -notlike 'refusing to replace*' }).Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $home1 'locked/b.ini')))
    & $add 'tree scan: files are listed with / on every platform' $false ((@((Get-HarnessTreeScan $home1).Files.get_Keys()) -join '|') -ceq 'locked/b.ini')

    # Only what is asked for the platform is stood in for; on another one it is the real answer
    $noRun = '*runs REAPER on Windows only*'
    $newCfg = Join-Path $Tmp 'paths-new-cfg'; $newResults = Join-Path $Tmp 'paths-new-results'
    $suiteArgs = @{ CfgDir = $home1; Config = (Join-Path $Tmp 'none.json'); PluginDir = $Tmp; ResultDir = $newResults; ReaperExe = (Join-Path $Tmp 'reaper.exe') }
    $before = Get-TreeFingerprint $home1
    & $add 'platform: off Windows a run is refused before it reads its configuration, and -Init, the check of a directory and the default REAPER are too' $true (
        (& $elsewhere { Test-Refused { Invoke-HarnessSuite @suiteArgs } $noRun }) -and (& $elsewhere { Test-Refused { New-HarnessCfgDir $newCfg } $noRun }) -and
        (& $elsewhere { Test-Refused { Assert-HarnessCfgDir $home1 } $noRun }) -and (& $elsewhere { Test-Refused { Get-HarnessDefaultReaperExe } $noRun }))
    & $add 'platform: so is whatever has to stay out of the default resource directory (a result directory, its listing)' $true (
        (& $elsewhere { Test-Refused { Assert-HarnessResultDir $newResults } $noRun }) -and (& $elsewhere { Test-Refused { Get-HarnessDefaultCfgSnapshot } $noRun }))
    & $add 'platform: the refusals wrote nothing' $true (-not (Test-Path -LiteralPath $newCfg) -and -not (Test-Path -LiteralPath $newResults) -and (Get-TreeFingerprint $home1) -ceq $before)
    # What a run asks of the path of its configuration directory, once that is known to be a private one
    $speltAs = { param([string]$RealDir) Invoke-WithGuardStub 'Assert-HarnessOutsideDefaultDir' { $RealDir }.GetNewClosure() { Test-Refused { Assert-HarnessCfgSpelling 'as given' } '*other characters than plain ASCII*' } }
    $odd = @("D:\cfg $([char]0xE9)", "D:\$([char]0x914D)$([char]0x7F6E)\cfg", "/Users/runner/cf$([char]0xFC)", "D:\a`tb")
    & $add 'cfg path: one with an accent, a Chinese letter or a control character anywhere in it is refused, by what a link in it leads to' $true (@($odd | Where-Object { & $speltAs $_ }).Count -eq $odd.Count)
    $plainOnes = @('D:\cfg', 'D:\My Tests (1)\cfg [x] ~#&+''!', '/Users/runner/reaper cfg')
    & $add 'cfg path: any plain ASCII character is taken, blanks and brackets too' $false (@($plainOnes | Where-Object { & $speltAs $_ }).Count -eq 0)
    $runAt = { param([string]$RealDir)
        $asReal = { $RealDir }.GetNewClosure()
        Invoke-WithModuleStub 'Invoke-HarnessSuite' 'Initialize-HarnessCfg' { } { Invoke-WithModuleStub 'Invoke-HarnessSuite' 'Assert-HarnessResultDir' { throw 'it went on' } {
                Invoke-WithGuardStub 'Assert-HarnessOutsideDefaultDir' $asReal { try { Invoke-HarnessSuite @suiteArgs } catch { $_.Exception.Message } } } } }
    & $add 'cfg path: a run in such a directory is refused before anything else, and one in a plain directory goes on' $true ((& $runAt $odd[0]) -clike 'REFUSED: *plain ASCII*' -and (& $runAt $plainOnes[1]) -ceq 'it went on')
    & $add 'platform: a path with a backslash is refused off Windows, where the system and PowerShell read it as two places' $true (& $elsewhere { Test-Refused { Resolve-HarnessRealPath "$home1\b.ini" } '*backslash*' })
    $nothingLeft = try { Test-HarnessLaunchEnvironment @{ REAPER_HARNESS_JOB = ($IsWindows ? '\\\\' : '/') } $home1 } catch { "threw: $($_.Exception.Message)" }
    & $add "work path: one of separators only is refused like any other outside ($nothingLeft)" $true ($nothingLeft -ceq 'the value of REAPER_HARNESS_JOB is not a path inside the work directory')
    # 'C:' without its separator is the current directory of C, so the root has to keep it: with that directory inside the
    # work directory, C:\ would pass for a path inside, and -CfgDir D:\ would be another directory than the one named
    $wasIn = [Environment]::CurrentDirectory
    $top = [IO.Path]::GetPathRoot($home1)
    try {
        [Environment]::CurrentDirectory = $home1
        $topWhy = Test-HarnessLaunchEnvironment @{ REAPER_HARNESS_JOB = $top } $home1
        $topKept = Remove-HarnessEndSeparator $top
        if ($IsWindows) { [Environment]::CurrentDirectory = (New-HarnessCfgDir (Join-Path $Tmp 'paths-cwd')).Dir }
        $topDir = $IsWindows -and (Test-Refused { Assert-HarnessCfgDir $top })
    } finally { [Environment]::CurrentDirectory = $wasIn }
    & $add "work path: the root of the drive is refused when the current directory is inside the work directory ($topWhy)" $true ($topWhy -ceq 'the value of REAPER_HARNESS_JOB is not a path inside the work directory')
    $cases.Add((Get-WindowsCase '-CfgDir: the root of a drive is refused as itself, also when the current directory there is a configuration directory' $true { $topDir }))
    & $add 'separators at the end: the root of a drive keeps its own, any other directory loses it, and everything is under the root' $false (
        $topKept -ceq $top -and (Remove-HarnessEndSeparator ($home1 + [IO.Path]::DirectorySeparatorChar)) -ceq $home1 -and
        (Test-HarnessUnder $home1 $top -Required) -and -not (Test-HarnessUnder $top $home1 -Required))
    $lent = New-HarnessTempDir -Prefix 'reaper-harness-paths-'
    $lentCase = $lent.Substring(0, $lent.Length - 32) + $lent.Substring($lent.Length - 32).ToUpperInvariant() # the prefix is checked on its own
    $made = -not $IsWindows -and -not (Test-Path -LiteralPath $lentCase) # it exists already where the volume ignores case
    if ($made) { $null = [IO.Directory]::CreateDirectory($lentCase) }
    $lentWhy = if ($IsWindows) { Invoke-WithModuleStub 'Remove-HarnessTempDir' 'Test-HarnessWindows' { $false } { Remove-HarnessTempDir $lentCase } } elseif ($made) { Remove-HarnessTempDir $lentCase } else { '' }
    & $add "temporary directory: off Windows one of another case is not this process's to delete$($IsWindows -or $made ? '' : ' (this volume ignores case; not run for real)')" $true (
        -not ($IsWindows -or $made) -or ($lentWhy -like '*not created by*' -and (Test-Path -LiteralPath $lentCase)))
    if ($made -and (Test-Path -LiteralPath $lentCase)) { [IO.Directory]::Delete($lentCase) }
    $cases.Add((Get-WindowsCase 'temporary directory: on Windows it is the same directory, and deleted' $false { $null -eq (Remove-HarnessTempDir $lentCase) -and -not (Test-Path -LiteralPath $lent) }))
    if (-not $IsWindows) {
        # A name with a backslash in it cannot be made on Windows
        [IO.File]::WriteAllText("$home1/locked\b.ini", 'another')
        & $add 'tree scan: a name with a backslash is not taken for the file in the directory of that name' $true ((@((Get-HarnessTreeScan $home1).Files.get_Keys()) -join '|') -ceq 'locked/b.ini|locked\b.ini')
        & $add 'changes seen: a name with a backslash is not below the unreadable directory' $true ((& $seen 'changed:locked\b.ini') -eq 1)
        [IO.File]::Delete("$home1/locked\b.ini")
        & $add 'temporary directory: its own is deleted' $false ($null -eq (Remove-HarnessTempDir $lent) -and -not (Test-Path -LiteralPath $lent))
    }

    # A temporary directory behind a link, as on macOS
    $behind = Join-Path $Tmp 'paths-temp'; $toBehind = Join-Path $Tmp 'paths-temp-link'
    $null = [IO.Directory]::CreateDirectory($behind)
    New-DirLink $toBehind $behind
    $tempName = $IsWindows ? 'TMP' : 'TMPDIR'; $savedTemp = [Environment]::GetEnvironmentVariable($tempName)
    try {
        [Environment]::SetEnvironmentVariable($tempName, $toBehind)
        $ownScratch = New-SelfTestScratch
        $realPlace = [IO.Path]::GetDirectoryName($ownScratch) -ceq (Resolve-HarnessRealPath $behind) -and $ownScratch.StartsWith((Get-SelfTestStalePrefix), [StringComparison]::Ordinal)
        $ownGone = $null -eq (Remove-HarnessTempDir $ownScratch) -and -not (Test-Path -LiteralPath $ownScratch)
    } finally { [Environment]::SetEnvironmentVariable($tempName, ($null -eq $savedTemp ? [NullString]::Value : $savedTemp)); Remove-DirLink $toBehind }
    & $add 'temporary directory: behind a link the scratch directory of the self-test has its real path, its leftovers are known by it, and it is deleted; the variable is as before' $true (
        $realPlace -and $ownGone -and [Environment]::GetEnvironmentVariable($tempName) -ceq $savedTemp)

    $oddTemp = Join-Path $Tmp "paths-temp-$([char]0xE9)"; $null = [IO.Directory]::CreateDirectory($oddTemp)
    & $add 'temporary directory: the self-test asks for another one when its path has other characters than plain ASCII, and takes this one' $true (
        (Test-Usage { Assert-SelfTestTemp $oddTemp } '*temporary directory with only plain ASCII*') -and -not (Test-Usage { Assert-SelfTestTemp } '*'))
    $longTemp = [IO.Path]::GetPathRoot($Tmp).PadRight(59, 'd'); $under = [IO.Path]::DirectorySeparatorChar
    & $add 'guard: the self-test stops at once in a temporary directory whose path is too long for its own ones, by one character' $true (
        (Test-Usage { Assert-SelfTestTemp "${longTemp}d$under" } '*at most 59 characters in its path, this one has 60*') -and -not (Test-Usage { Assert-SelfTestTemp "$longTemp$under" } '*'))

    # The default of -ReaperExe and the entry scripts, with and without ProgramFiles. Windows gives every new process that
    # variable again, so run.ps1 is called in this process there; elsewhere a new process never has it
    $entry = { param([string]$ScriptLeaf, [string[]]$Options) Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments (@('-NoProfile', '-NonInteractive', '-File', (Join-Path $RepoRoot $ScriptLeaf)) + $Options) }
    & $add '-ReaperExe: a path that is given is taken as it is, and an empty one is a usage error, never the default' $true (
        (Get-HarnessReaperExe @{ ReaperExe = 'D:\R\reaper.exe' }) -ceq 'D:\R\reaper.exe' -and (Test-Usage { Get-HarnessReaperExe @{ ReaperExe = '' } } '*-ReaperExe needs the path*') -and
        (Test-Usage { Get-HarnessReaperExe @{ ReaperExe = ' ' } } '*-ReaperExe needs the path*'))
    $savedFiles = $env:ProgramFiles
    try {
        $env:ProgramFiles = $Tmp
        $cases.Add((Get-WindowsCase '-ReaperExe: the default is REAPER (x64) in ProgramFiles' $false { (Get-HarnessDefaultReaperExe) -ceq "$Tmp\REAPER (x64)\reaper.exe" }))
        $env:ProgramFiles = $null
        $cases.Add((Get-WindowsCase '-ReaperExe: without ProgramFiles there is no default, and the usage error says what is missing' $true { Test-Usage { Get-HarnessDefaultReaperExe } '*-ReaperExe is required*ProgramFiles*' }))
        $wanted = $IsWindows ? 'USAGE: -ReaperExe is required*' : "REFUSED: $noRun"
        $within = {
            param([string]$ScriptLeaf, [hashtable]$Options)
            $printed = try { & (Join-Path $RepoRoot $ScriptLeaf) @Options 6>&1 | Out-String } catch { $global:LASTEXITCODE = 1; $_.Exception.Message }
            [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $printed; Err = '' }
        }
        $viaRun = if ($IsWindows) { & $within 'run.ps1' @{ Config = 'none.json'; CfgDir = $newCfg; PluginDir = $Tmp; ResultDir = $newResults } }
        else { & $entry 'run.ps1' @('-Config', 'none.json', '-CfgDir', $newCfg, '-PluginDir', $Tmp, '-ResultDir', $newResults) }
        & $add "entry point: run.ps1 without ProgramFiles starts and exits 64 with the reason, nothing is made (exit $($viaRun.Exit): $("$($viaRun.Out)$($viaRun.Err)".Trim()))" $true (
            $viaRun.Exit -eq 64 -and $viaRun.Out -clike $wanted -and -not (Test-Path -LiteralPath $newCfg) -and -not (Test-Path -LiteralPath $newResults))
        $viaCheck = & $entry 'doctor.ps1' @('-Config', (Join-Path $RepoRoot 'tests/fixtures/config.json'))
        & $add "entry point: doctor.ps1 checks a configuration and its extensions (exit $($viaCheck.Exit): $("$($viaCheck.Out)$($viaCheck.Err)".Trim()))" $false ($viaCheck.Exit -eq 0 -and $viaCheck.Out -clike '*[[]OK] configuration*')
        $extHome = Join-Path $Tmp 'paths-ext'
        $null = [IO.Directory]::CreateDirectory($extHome)
        [IO.File]::WriteAllText((Join-Path $extHome 'bad.psm1'), 'throw "cannot start in $PSScriptRoot"')
        [IO.File]::WriteAllText((Join-Path $extHome 'c.json'), '{ "schema": 1, "name": "x", "extensions": { "modules": ["bad.psm1"] } }')
        $viaBad = & $within 'doctor.ps1' @{ Config = (Join-Path $extHome 'c.json') }
        & $add "entry point: doctor.ps1 masks the path in what an extension throws, on every platform (exit $($viaBad.Exit): $($viaBad.Out.Trim()))" $true ($viaBad.Exit -eq 64 -and $viaBad.Out.Trim() -clike "USAGE: *'bad.psm1'*cannot start in <path>")
        $viaEmpty = & $within 'run.ps1' @{ Config = 'none.json'; CfgDir = $newCfg; PluginDir = $Tmp; ResultDir = $newResults; ReaperExe = '' }
        & $add "entry point: run.ps1 with an empty -ReaperExe exits 64 and says so, nothing is made (exit $($viaEmpty.Exit): $($viaEmpty.Out.Trim()))" $true (
            $viaEmpty.Exit -eq 64 -and $viaEmpty.Out -clike 'USAGE: -ReaperExe needs the path*' -and -not (Test-Path -LiteralPath $newCfg) -and -not (Test-Path -LiteralPath $newResults))
        $viaAlone = & $entry 'run.ps1' @('-Portable')
        & $add "entry point: run.ps1 -Portable without -SelfTest exits 64 and says so, it does not start a run (exit $($viaAlone.Exit): $($viaAlone.Out.Trim()))" $true ($viaAlone.Exit -eq 64 -and $viaAlone.Out -clike 'USAGE: -Portable goes with -SelfTest*')
        $fixtures = Join-Path $RepoRoot 'tests/fixtures'
        $viaPreflight = $IsWindows ? (& $within 'doctor.ps1' @{ CfgDir = (New-HarnessCfgDir (Join-Path $Tmp 'paths-cfg')).Dir; Config = (Join-Path $fixtures 'config.json'); PluginDir = (Join-Path $fixtures 'plugins') }) : [pscustomobject]@{ Exit = 'none' }
        $cases.Add((Get-WindowsCase "entry point: the preflight of doctor.ps1 without ProgramFiles exits 64 with the same reason (exit $($viaPreflight.Exit))" $true { $viaPreflight.Exit -eq 64 -and $viaPreflight.Out -clike "*`n$wanted" }))
        $viaPreEmpty = $IsWindows ? (& $within 'doctor.ps1' @{ CfgDir = (Join-Path $Tmp 'paths-cfg'); Config = (Join-Path $fixtures 'config.json'); PluginDir = (Join-Path $fixtures 'plugins'); ReaperExe = '' }) : [pscustomobject]@{ Exit = 'none' }
        $cases.Add((Get-WindowsCase "entry point: so does the preflight of doctor.ps1 with an empty -ReaperExe (exit $($viaPreEmpty.Exit))" $true { $viaPreEmpty.Exit -eq 64 -and $viaPreEmpty.Out -clike "*`nUSAGE: -ReaperExe needs the path*" }))
        if (-not $IsWindows) {
            $viaExe = & $entry 'run.ps1' @('-Config', 'none.json', '-CfgDir', $newCfg, '-PluginDir', $Tmp, '-ResultDir', $newResults, '-ReaperExe', '/bin/true')
            $viaInit = & $entry 'doctor.ps1' @('-CfgDir', $newCfg, '-Init')
            $viaTest = & $entry 'run.ps1' @('-SelfTest')
            $viaReport = & $entry 'report.ps1' @('-Result', (Join-Path $newResults 'r.json'))
            & $add 'entry point: a run with -ReaperExe, doctor.ps1 -Init, report.ps1 and the self-test exit 64 off Windows, nothing is made' $true (
                @($viaExe, $viaInit, $viaTest, $viaReport | Where-Object { $_.Exit -ne 64 -or $_.Out -clike "REFUSED: $noRun" -eq $false }).Count -eq 0 -and -not (Test-Path -LiteralPath $newCfg) -and -not (Test-Path -LiteralPath $newResults))
        }
    } finally { $env:ProgramFiles = $savedFiles }

    $scripts = @(Get-ChildItem -LiteralPath $RepoRoot -Filter '*.ps1' -File)
    $worked = @(foreach ($f in $scripts) { foreach ($d in (Find-ComputedDefaults ([IO.File]::ReadAllText($f.FullName)))) { "$($f.Name): $d" } })
    & $add "entry scripts: every default in param() is a constant ($($worked -join '; '))" $false ($worked.Count -eq 0 -and @('doctor.ps1', 'luna.ps1', 'report.ps1', 'run.ps1' | Where-Object { $_ -cnotin $scripts.Name }).Count -eq 0)
    $badDefaults = @(Find-ComputedDefaults 'param([string]$A = (Join-Path $env:ProgramFiles ''x''), [string]$B = $env:HOME, [string]$C = "$HOME/x", [string]$D = [IO.Path]::GetTempPath(), [int]$E = $PID, [string[]]$F = @(Get-Location))')
    & $add 'entry scripts: a default from the environment, a command, a .NET call or another variable is found' $true ($badDefaults.Count -eq 6)
    & $add 'entry scripts: constants, empty lists and no default at all are fine; the param() of a function inside is not meant' $false (
        @(Find-ComputedDefaults 'param([string]$A = '''', [int]$B = -1, [string[]]$C = @(), [bool]$D = $true, $E = $null, $F) function g { param($H = $env:PATH) }').Count -eq 0)

    $own = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1' | ForEach-Object { $_.FullName }) + @($scripts.FullName) + (Join-Path $RepoRoot 'tests/TempDir.psm1')
    $hard = @(Get-HardSeparatorProblems $own $script:SeparatorsAllowed)
    & $add "separators: no module or entry script writes a backslash as one, but for the listed strings ($($hard -join '; '))" $false ($hard.Count -eq 0)
    $faults = @('$p.TrimEnd(''\'')', '$p.TrimEnd(''\'', ''/'') + ''\''', '$p.StartsWith("$q\")', 'Join-Path $p ''Data\x''', '$p -split ''\\''', '$p -replace ''\\'', ''/''', '[regex]::Split($p, ''a\\b'')', '$a = ''^C:\\x''', '"$(Join-Path $p ''b\c'')"', '$p.Replace(''\'', ''/'')')
    & $add 'separators: a backslash in TrimEnd, a prefix, Join-Path, Replace, a split and a pattern is found, nested in a string too' $true (@($faults | Where-Object { -not @(Find-HardSeparators $_).Count }).Count -eq 0)
    $putIn = @('$p -replace ''/'', ''\''', '$p -creplace ''/+'', "\"', '[regex]::Replace($p, ''/'', ''\'')', '[regex]::Escape(''a\b'')')
    & $add 'separators: so is one that -replace or [regex]::Replace puts in, which is no pattern' $true (@($putIn | Where-Object { @(Find-HardSeparators $_).Count -ne 1 }).Count -eq 0)
    $capitals = @('"$dir\Autosave"', '"$dir\A"', 'Join-Path $p ''\Addons''', '''\Audio'' + $n', '$a = ''\A1\b''', '"$dir^\x"')
    & $add 'separators: so is one before a name with a capital A, and what follows a variable is not the start of a pattern' $true (@($capitals | Where-Object { @(Find-HardSeparators $_).Count -ne 1 }).Count -eq 0)
    $fine = @('$p -split ''[\\/]''', '$p -match ''^[A-Z]:[/\\]\d+$''', '"$($e -replace ''\s+'', '' '') x"', '$r = ''\A[a-z]+\z''', '$r = ''\Aruns/\d+\z''', '$p -replace ''\s+'', ''/''', '[regex]::Match($p, ''(\d+)\.x'')', '[regex]::new(''\d+'')', 'Join-Path $p ''Data/x''', '# a\b')
    & $add 'separators: a pattern that takes both slashes, escapes of a pattern, / and a comment are not' $false (@($fine | Where-Object { @(Find-HardSeparators $_).Count }).Count -eq 0)
    $sampleFile = Join-Path $home1 'Sample.psm1'
    [IO.File]::WriteAllText($sampleFile, "`$a = 'Local\x'`n`$b = 'Local\x'`n")
    $one = , @('Sample.psm1', 'Local\', 'why')
    & $add 'separators: an entry of the list stands for one string, and one that matches nothing is a problem' $true (
        (@(Get-HardSeparatorProblems $sampleFile $one) -join '|') -ceq 'Sample.psm1:2: Local\x' -and @(Get-HardSeparatorProblems $sampleFile ($one * 3)).Count -eq 1 -and @(Get-HardSeparatorProblems $sampleFile ($one * 2)).Count -eq 0)
    [IO.File]::WriteAllText($sampleFile, "`$a = '\Autosave'`n")
    & $add 'separators: an entry of one or two characters does not stand for a longer text' $true (@(Get-HardSeparatorProblems $sampleFile (, @('Sample.psm1', '\A', 'why'))).Count -eq 2)
    $cases
}

# ---------------------------------------------------------------- pure functions
function New-Facts([hashtable]$Set = @{}) {
    $f = [HarnessCompareFacts]::new()
    $f.RateA = 48000; $f.RateB = 48000; $f.ChannelsA = 2; $f.ChannelsB = 2; $f.FramesA = 96000; $f.FramesB = 96000; $f.FormatA = 'float32'; $f.FormatB = 'float32'
    $f.Comparable = $true; $f.Identical = $true; $f.BestLag = 0; $f.ExpectLag = 0; $f.MaxDiff = 0; $f.HeadDiff = 0; $f.PeakA = 0.5; $f.PeakB = 0.5
    foreach ($k in $Set.get_Keys()) { $f.$k = $Set[$k] }
    $f
}

# ---------------------------------------------------------------- waiting for a GUI lock
# Both kinds of lock on every platform: the named mutex, which the harness takes on Windows, and the locked file, which it
# takes elsewhere. Another test holds a lock: here this thread does, and a runspace, which has a thread of its own, waits.
function Get-LockCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $module = (Get-Command Enter-HarnessLocks).Module
    $kindNow = { param([object[]]$Set) & $module { param($ByFile, $FileDir) $script:UseFiles; $script:FileFolder; if ($null -ne $ByFile) { $script:UseFiles = $ByFile; $script:FileFolder = $FileDir } } @Set }
    $lockFolder = Join-Path $Tmp 'lock files' # made by the module when it is needed
    $pathOf = { param([string]$LockName) Join-Path $lockFolder ($LockName.Substring('Local\'.Length).ToLowerInvariant() + '.lock') }
    $open = { param([string]$Path) [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
    $were = & $kindNow @()
    try {
    foreach ($fileKind in $false, $true) {
        $null = & $kindNow @($fileKind, $lockFolder)
        $kind = $fileKind ? 'lock files' : 'locks'
        # Free because it was given back. One whose holder ended without doing that is free as well: a mutex says so itself, and
        # a file still has in it what is written there when it is taken
        $givenBack = { param([string]$LockName)
            if ($fileKind) { $f = & $open (& $pathOf $LockName); try { return $f.Length -eq 0 } finally { $f.Dispose() } }
            $free = [Threading.Mutex]::new($false, $LockName); $left = $false
            try { $got = try { $free.WaitOne(0) } catch [Threading.AbandonedMutexException] { $left = $true; $true }; if ($got) { $free.ReleaseMutex() }; $got -and -not $left } finally { $free.Dispose() } }
        $hold = { param([string]$LockName) if ($fileKind) { $null = [IO.Directory]::CreateDirectory($lockFolder); return (& $open (& $pathOf $LockName)) }; $m = [Threading.Mutex]::new($false, $LockName); $null = $m.WaitOne(); $m }
        $letGo = { param($Taken) if (-not $fileKind) { $Taken.ReleaseMutex() }; $Taken.Dispose() }
        $two = 'a', 'b' | ForEach-Object { "Local\ReaperHarness-selftest-$PID-wait-$_" }
        $waiting = { param([double]$AtMost, [string]$Prelude = '')
            $shell = [powershell]::Create()
            $null = $shell.AddScript('param($Path, $Names, $AtMost, $ByFile, $FileDir) ' + $Prelude + 'Import-Module $Path; & (Get-Module Locks) { param($f, $d) $script:UseFiles = $f; $script:FileFolder = $d } $ByFile $FileDir; $l = Enter-HarnessLocks -Names $Names -TimeoutSeconds $AtMost; if ($l) { $l.Held.Count; Exit-HarnessLocks $l } else { "none" }')
            foreach ($argument in (Join-Path $script:Src 'Locks.psm1'), $two, $AtMost, $fileKind, $lockFolder) { $null = $shell.AddArgument($argument) }
            $job = $shell.BeginInvoke()
            $limit = [DateTime]::UtcNow.AddSeconds(60)
            while (-not $shell.Streams.Information.Count -and -not $job.IsCompleted -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 20 }
            [pscustomobject]@{ Shell = $shell; Job = $job; Said = [string]($shell.Streams.Information | Select-Object -First 1) } }
        $holder = & $hold $two[1]
        try {
            $halt = & $waiting 1800
            $stopping = $halt.Shell.BeginStop($null, $null) # not Stop(), which would never return if this could not be stopped
            $atOnce = $stopping.AsyncWaitHandle.WaitOne(5000)
            & $add "${kind}: a run that waits for one says so, and Ctrl+C ends the wait at once and gives back the one it had already" $true ($halt.Said -clike "*another test holds $($two[1]); waiting for it, at most 30 min" -and $atOnce -and (& $givenBack $two[0]))
            $w = & $waiting 0.6
            $none = $w.Shell.EndInvoke($w.Job); $w.Shell.Dispose()
            $w = & $waiting 60
        } finally { & $letGo $holder }
        $halt.Shell.EndStop($stopping); $halt.Shell.Dispose()
        $both = $w.Shell.EndInvoke($w.Job); $w.Shell.Dispose()
        & $add "${kind}: the wait ends without the lock at its time limit, and with it as soon as that is given back" $true ("$none" -ceq 'none' -and "$both" -ceq '2' -and (& $givenBack $two[0]) -and (& $givenBack $two[1]))

        # Both are held, and given back one after the other: the first after three seconds, when the second has less than a minute left
        $holders = @($two | ForEach-Object { & $hold $_ })
        $freed = 0
        try {
            $w = & $waiting 63
            Start-Sleep -Milliseconds 3300
            & $letGo $holders[0]; $freed = 1
            $limit = [DateTime]::UtcNow.AddSeconds(30)
            while ($w.Shell.Streams.Information.Count -lt 2 -and -not $w.Job.IsCompleted -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 20 }
        } finally { foreach ($h in $holders | Select-Object -Skip $freed) { & $letGo $h } }
        $both = $w.Shell.EndInvoke($w.Job); $shownLines = @($w.Shell.Streams.Information | ForEach-Object { [string]$_ }); $w.Shell.Dispose()
        & $add "${kind}: a run that waits for one lock and then for another names each, with the time that is left" $true ("$both" -ceq '2' -and $shownLines.Count -eq 3 -and
            $shownLines[0] -clike "*another test holds $($two[0]); waiting for it, at most 2 min" -and $shownLines[1] -clike "*another test holds $($two[1]); waiting for it, at most 1 min" -and $shownLines[2] -clike "*waited * s for $($two -join ', ')")

        # A run that is stopped in the very moment it gets the last lock: its next line on the screen is an error then
        $holder = & $hold $two[1]
        try { $w = & $waiting 60 'function global:Write-Host { if ("$args" -clike "*waited*") { throw "stopped" }; Write-Information "$args" }; '; Start-Sleep -Milliseconds 1200 }
        finally { & $letGo $holder }
        $why = try { $null = $w.Shell.EndInvoke($w.Job); '' } catch { $_.Exception.Message }
        $back = @($two | ForEach-Object { & $givenBack $_ }); $w.Shell.Dispose()
        & $add "${kind}: a run that is stopped just when it has got the last one gives back all of them" $true ($why -clike '*stopped*' -and $back.Count -eq 2 -and $back -notcontains $false)

        # What Invoke-HarnessHost goes by before it starts REAPER: one real lock, and each thing a lock object says about it wrong once
        $real = Enter-HarnessLocks -Names $two[0] -TimeoutSeconds 5 -Quiet
        $says = { param([hashtable]$Instead) $entry = @{}; foreach ($part in $real.Held[0].PSObject.Properties) { $entry[$part.Name] = $part.Value }; foreach ($part in $Instead.get_Keys()) { $entry[$part] = $Instead[$part] }
            Test-HarnessLockHeld -Lock ([pscustomobject]@{ Held = @([pscustomobject]$entry) }) -Name $two[0] }
        $behind = $fileKind ? 'File' : 'Mutex'; $other = $fileKind ? 'Mutex' : 'File'
        $believed = @(@{ Got = $false }, @{ Got = 'yes' }, @{ Name = $two[1] }, @{ $behind = $null }, @{ $behind = 'x' }, @{ $behind = $null; $other = $real.Held[0].$behind } | ForEach-Object { & $says $_ })
        $asIs = & $says @{}; Exit-HarnessLocks $real; $believed += & $says @{}
        & $add "${kind}: a lock object counts when it was got, for its own name, and with an open lock of this kind behind it, and only then ($($believed -join ' '))" $true ($asIs -and $believed.Count -eq 7 -and $believed -notcontains $true)
    }

    # ---- what only the files have; they are on since the loop above
    $threw = { param([scriptblock]$Action) try { $null = & $Action; '' } catch { $_.Exception.Message } }
    $name = "Local\ReaperHarness-selftest-$PID-File"
    $first = Enter-HarnessLocks -Names $name -TimeoutSeconds 5 -Quiet
    $again = Enter-HarnessLocks -Names $name.ToUpperInvariant().Replace('LOCAL\', 'Local\') -TimeoutSeconds 0 -Quiet
    $busy = Test-HarnessLockFree $name
    $isHeld = Test-HarnessLockHeld -Lock $first -Name $name
    Exit-HarnessLocks $first
    & $add 'lock files: one that is held is held for this process too and in any case, and is free once it is given back' $true ($first -and -not $again -and -not $busy -and $isHeld -and (Test-HarnessLockFree $name) -and -not (Test-HarnessLockHeld -Lock $first -Name $name))
    & $add 'lock files: names that differ only by case are one lock of the set, not two that wait for each other' $true ((Get-HarnessGuiLockSet -Extra 'Local\x-y', 'Local\X-Y').Count -eq 2)

    # Another process has it, and is ended hard
    $child = Start-HarnessLockChild "if (-not (Enter-HarnessLocks -Names '$name' -TimeoutSeconds 5 -Quiet)) { exit 2 }; 'has it'; [Console]::Out.Flush(); Start-Sleep -Seconds 60"
    try { $heard = $child.StandardOutput.ReadLine(); $free = Test-HarnessLockFree $name; $none = Enter-HarnessLocks -Names $name -TimeoutSeconds 0.3 -Quiet }
    finally { $child.Kill(); $child.WaitForExit(); $child.Dispose() }
    $spoken = @(& { $script:next = Enter-HarnessLocks -Names $name -TimeoutSeconds 5 -Quiet } 6>&1 | ForEach-Object { [string]$_ })
    $overtaken = $null -ne $script:next; Exit-HarnessLocks $script:next; $script:next = $null
    $quiet = @(& { Exit-HarnessLocks (Enter-HarnessLocks -Names $name -TimeoutSeconds 5 -Quiet) } 6>&1)
    & $add "lock files: another process keeps this one out; ended hard it leaves the lock to the next one, who is told ($heard)" $true ($heard -ceq 'has it' -and -not $free -and -not $none -and $overtaken -and $spoken.Count -eq 1 -and $spoken[0] -clike "*exited without releasing $name; taken over*" -and $quiet.Count -eq 0)

    # File locks that lock nothing, and a file that cannot be opened at all: neither may pass for a lock, or for one that is busy
    $lockless = Invoke-WithModuleStub 'Enter-HarnessLocks' 'Open-LockFile' { param([string]$Path) [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'ReadWrite') } { (& $threw { Enter-HarnessLocks -Names $name -TimeoutSeconds 5 -Quiet }), (& $threw { Test-HarnessLockFree $name }) }
    & $add 'lock files: where a second open is let in as well there is no lock, and that is refused, when it is only asked about too' $true ($lockless.Count -eq 2 -and -not @($lockless -cnotlike 'REFUSED: *locks nothing*').Count -and (& $givenBack $name))
    # A full disk: the file opens, and cannot be written. The one taken before it has to be given back all the same
    $onlyRead = { param([string]$Path) if (-not $Path.EndsWith('-full.lock')) { return [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }; [IO.File]::WriteAllText($Path, ''); [IO.File]::Open($Path, 'Open', 'Read', 'None') }
    $spoken = @(& { Invoke-WithModuleStub 'Enter-HarnessLocks' 'Open-ProvenLockFile' $onlyRead { & $threw { Enter-HarnessLocks -Names $name, "$name-full" -TimeoutSeconds 5 -Quiet } } } 6>&1 | ForEach-Object { [string]$_ })
    & $add "lock files: one that cannot be written is refused, by a message without its path, and the one before it is given back ($($spoken.Count) line)" $true ($spoken.Count -eq 1 -and $spoken[0] -clike '*cannot be written*' -and -not "$spoken".Contains($Tmp) -and (& $givenBack $name) -and (Test-HarnessLockFree $name))
    $outside = & $threw { Enter-HarnessLocks -Names 'Local\../outside' -TimeoutSeconds 0 -Quiet }
    & $add 'lock files: a name that is none does not lead to a file elsewhere' $true ($outside -clike 'USAGE:*' -and -not [IO.File]::Exists((Join-Path $Tmp 'outside.lock')))
    $null = [IO.Directory]::CreateDirectory((& $pathOf "$name-dir"))
    $unopened = & $threw { Enter-HarnessLocks -Names "$name-dir" -TimeoutSeconds 5 -Quiet }; $untold = & $threw { Test-HarnessLockFree "$name-dir" }
    $flat = Join-Path $Tmp 'flat'; [IO.File]::WriteAllText($flat, '')
    $null = & $kindNow @($true, (Join-Path $flat 'locks'))
    $noPlace = & $threw { Enter-HarnessLocks -Names $name -TimeoutSeconds 5 -Quiet }
    & $add 'lock files: where their directory cannot be made there is no lock, and that is refused' $true ($noPlace -clike 'REFUSED: a lock file cannot be opened (*' -and -not $noPlace.Contains($Tmp))
    & $add 'lock files: one that cannot be opened is refused at once, by a message without its path, and is neither busy nor free' $true ($unopened -clike 'REFUSED: a lock file cannot be opened (*' -and $untold -ceq $unopened -and -not $unopened.Contains($Tmp))
    $null = & $kindNow @($true, '')
    $homeless = @('', 'here' | ForEach-Object { $homeNow = $_; Invoke-WithModuleStub 'Enter-HarnessLocks' 'Get-LockHome' { $homeNow }.GetNewClosure() { & $threw { Enter-HarnessLocks -Names $name -TimeoutSeconds 0 -Quiet } } })
    $home2 = Join-Path $Tmp 'home'
    $null = Invoke-WithModuleStub 'Enter-HarnessLocks' 'Get-LockHome' { $home2 }.GetNewClosure() { Exit-HarnessLocks (Enter-HarnessLocks -Names $name -TimeoutSeconds 5 -Quiet) }
    & $add 'lock files: they are in .reaper-harness/locks of the home directory, stay there, and without a home directory there is no lock' $true (
        @($homeless -clike 'REFUSED: there is no home directory*').Count -eq 2 -and @(Get-ChildItem -LiteralPath (Join-Path $home2 '.reaper-harness/locks') -Force).Name -ceq "reaperharness-selftest-$PID-file.lock")
    } finally { $null = & $kindNow $were } # the groups after this one run in the same process
    & $add 'the harness takes named mutexes on Windows and locked files elsewhere' $false ($were[0] -eq (-not $IsWindows))
    $cases
}

function Get-HostCases {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $v = { param($c, $vis, $t) (Get-HarnessModalVerdict -Class $c -Visible $vis -Title $t) }
    & $add 'dialog: REAPER Query is answered No' $false ((& $v '#32770' $true 'REAPER Query').Action -eq 'PressNo')
    & $add 'dialog: the render progress window is let be' $false ((& $v '#32770' $true 'Rendering to x.wav').Action -eq 'Benign')
    & $add 'dialog: the plugin scan progress window is let be' $false ((& $v '#32770' $true 'Scanning VST plugins...').Action -eq 'Benign')
    & $add 'dialog: the peak building progress window is let be' $false ((& $v '#32770' $true 'Building Peaks...').Action -eq 'Benign')
    foreach ($progress in 'Rendering to file...', 'Render', 'Scanning VST', 'Building peaks') {
        & $add "dialog: '$progress' is a progress window" $false ((& $v '#32770' $true $progress).Action -eq 'Benign')
    }
    # A title that reports trouble is no progress window, whatever it starts with: left alone it would only end at the
    # timeout, and the outcome would not name it
    foreach ($trouble in 'Render failed', 'Render error', 'RENDER FAILED', 'Scanning error', 'Building peaks failed') {
        $r = & $v '#32770' $true $trouble
        & $add "dialog: '$trouble' counts as stuck (unknown-dialog), not as a progress window" $true ($r.Action -eq 'Fatal' -and $r.Name -eq 'unknown-dialog')
    }
    # The first four as REAPER 7.82 titled them (a VST3 and a JSFX floated from one track, the chain windows of a track and of the master)
    foreach ($window in 'VST3: Fixture Gain (Fixture Audio) - Track 1 [1/2]', 'JS: reaper-harness PDC delay - Track 1 [2/2]', 'FX: Track 1', 'FX: Master Track', 'VST3: Fixture Gain (Fixture Audio) - Track 1', 'VST3i: Synth (Vendor) - Track 2', 'VST: Old (Vendor)', 'VSTi: Old Synth (Vendor)', 'CLAP: Gain (Vendor)', 'CLAPi: Synth (Vendor)', 'JS: reaper-harness PDC delay - Track 1', 'FX: Track 1 "Voice"', 'VST3: Render failed (Vendor) - Track 1') {
        $r = & $v '#32770' $true $window
        & $add "dialog: '$window' is the floating window of a plugin or an FX chain, no dialog: left alone" $false ($r.Action -eq 'Benign' -and $r.Name -eq 'plugin-window')
    }
    # The prefix must start the title, in REAPER's case, with the blank after it; a dialog a plugin opens itself has a title of its own
    foreach ($box in 'Fake VST3: x', ' VST3: x', 'vst3: x', 'VST3:x', 'JSFX: x', 'Fixture Gain - Activation', 'FXs: x') {
        $r = & $v '#32770' $true $box
        & $add "dialog: '$box' is no plugin window: stuck (unknown-dialog)" $true ($r.Action -eq 'Fatal' -and $r.Name -eq 'unknown-dialog')
    }
    $fin = & $v '#32770' $true 'Finished in 0:06 (1.0x realtime)'
    & $add 'dialog: the finished render window ("Finished in ...", as REAPER 7.82 titles it) is let be: it stays until REAPER quits' $false ($fin.Action -eq 'Benign' -and $fin.Name -ceq 'render-finished')
    # Anchored, case-sensitive, with the blank after it, and never with trouble in the title
    foreach ($box in 'Finished', 'Finished in', 'Finish in 0:06', 'finished in 0:06', 'FINISHED IN 0:06', ' Finished in 0:06', 'Fake Finished in 0:06', 'Finished in 0:06 (error)', 'Finished in 0:06 - render failed') {
        $r = & $v '#32770' $true $box
        & $add "dialog: '$box' is no finished render window: stuck (unknown-dialog)" $true ($r.Action -eq 'Fatal' -and $r.Name -eq 'unknown-dialog')
    }
    & $add 'dialog: the evaluation licence reminder is never clicked away; stuck, and named' $true (($nag = & $v '#32770' $true 'About REAPER v7.82/win64 rev 1 (Oct') -and $nag.Action -eq 'Fatal' -and $nag.Name -eq 'license-nag')
    foreach ($pair in @(@('Project Load Warning', 'project-load-warning'), @('REAPER Error', 'reaper-error'), @('Select files to save or delete', 'record-save-prompt'), @('REAPER', 'no-audio-device'), @('Brand New Box', 'unknown-dialog'))) {
        $r = & $v '#32770' $true $pair[0]
        & $add "dialog: '$($pair[0])' counts as stuck ($($pair[1]))" $true ($r.Action -eq 'Fatal' -and $r.Name -eq $pair[1])
    }
    & $add 'dialog: an invisible dialog is ignored' $false ((& $v '#32770' $false 'REAPER Error').Action -eq 'Ignore')
    & $add 'dialog: the main window and other non-dialogs are ignored' $false ((& $v 'REAPERwnd' $true 'REAPER v7').Action -eq 'Ignore')
    & $add 'paths in dialog titles are masked' $false ((ConvertTo-HarnessSafeTitle 'Error in D:\scratch\proj.rpp now') -notmatch 'scratch')
    & $add 'drive paths and UNC paths in result text are masked' $false ((Hide-HarnessPaths 'a D:\scratch\y.wav b \\host\share\z c E:/fwd/x') -notmatch 'scratch|host|fwd')
    # Assembled from two parts: the repository's privacy scan flags a complete user directory path, as it should
    $spaced = 'C:\Us' + 'ers\John Smith\a.rpp'
    $hide = { param($text, $want) (Hide-HarnessPaths $text) -ceq $want }
    & $add 'result text: a drive path with spaces is masked to its end, nothing of a user name is left' $true (& $hide "cannot open $spaced" 'cannot open <path>')
    & $add 'result text: a UNC path with spaces is masked to its end' $true (& $hide 'cannot open \\server\my share\a b.rpp' 'cannot open <path>')
    & $add 'result text: forward slashes are masked as well, with a drive letter or without' $true ((& $hide 'in D:/my files/a b.rpp' 'in <path>') -and (& $hide 'in //server/my share/a b.rpp' 'in <path>'))
    & $add 'result text: a double-quoted path is masked up to its closing quote, the rest stays' $true (& $hide "cannot open `"$spaced`" now" 'cannot open "<path>" now')
    & $add 'result text: a single-quoted path, the way .NET writes them, is masked to its closing quote, the sentence stays' $true (& $hide "Access to the path '$spaced' is denied." "Access to the path '<path>' is denied.")
    & $add 'result text: an apostrophe does not end a quoted path' $true (& $hide "the path 'D:\o'brien\my files\a.wav' is denied" "the path '<path>' is denied")
    & $add 'result text: an apostrophe does not end an unquoted path' $true (& $hide "in D:\o'brien\my files\a.wav" 'in <path>')
    & $add 'result text: an opening quote with no closing one: an apostrophe in a name leaves nothing of the path' $true (& $hide "'D:\Jane O'Neil\x y.wav: boom" "'<path>: boom")
    & $add 'result text: an apostrophe further on in the sentence is no closing quote' $true (& $hide "'D:\my files\a.wav' isn't there" "'<path>' isn't there")
    & $add 'result text: an apostrophe and a blank inside a name, the path going on after it: nothing of the name is left' $true (& $hide "'D:\Jane O' Neil\x.wav: boom" "'<path>: boom")
    & $add 'result text: a closing quote with another path later on its line: the line goes with it, nothing of either path is left' $true ((& $hide "'D:\a b' then D:\c d" "'<path>") -and (& $hide "'D:\a b' then //host/c" "'<path>"))
    & $add 'result text: a closing quote with no separator after it keeps the sentence, on this line only' $false (& $hide "'D:\a b' now`nnext D:\c" "'<path>' now`nnext <path>")
    & $add 'result text: a closing quote before punctuation or at the end of the text keeps the sentence' $true ((& $hide "at 'D:\a b'" "at '<path>'") -and (& $hide "'D:\a b': boom" "'<path>': boom") -and (& $hide "'D:\a b', then" "'<path>', then") -and (& $hide "'D:\a b'. Then" "'<path>'. Then") -and (& $hide "('D:\a b')" "('<path>')") -and (& $hide "['D:\a b']" "['<path>']") -and (& $hide "'D:\a b'; then" "'<path>'; then"))
    & $add 'result text: a semicolon and a comma do not end a path' $true (& $hide 'in D:\a;b c,d\e.wav' 'in <path>')
    & $add 'result text: a colon ends a path (a Lua error names the file and the line) and the message stays' $true (& $hide 'D:\my ext\a b.lua:12: attempt to index' '<path>:12: attempt to index')
    & $add 'result text: < > | ? * end a path too: no file name can have them' $true ((& $hide 'D:\a b>c' '<path>>c') -and (& $hide 'D:\a b|c' '<path>|c') -and (& $hide 'D:\a b?c' '<path>?c') -and (& $hide 'D:\a b*c' '<path>*c') -and (& $hide 'D:\a b<c' '<path><c'))
    & $add 'result text: the end of the line ends a path, the next line stays' $true ((& $hide "D:\a b`nnext" "<path>`nnext") -and (& $hide "D:\a b`r`nnext" "<path>`r`nnext"))
    & $add 'result text: device path prefixes and file URLs leave nothing of the path' $true ((Hide-HarnessPaths ('\\.\' + $spaced)) -cnotmatch 'John|Smith' -and (Hide-HarnessPaths ('\\?\' + $spaced)) -cnotmatch 'John|Smith' -and (Hide-HarnessPaths ('file:///' + ($spaced -replace '\\', '/'))) -cnotmatch 'John|Smith')
    & $add 'result text: a text without a path stays as it is' $false (& $hide 'identical=no lag=1 maxdiff=-6.0 head=0 50/50 a: b VST3: Fixture Gain (Vendor)' 'identical=no lag=1 maxdiff=-6.0 head=0 50/50 a: b VST3: Fixture Gain (Vendor)')
    & $add 'result text: masking twice changes nothing, and nothing stays empty text' $false ((& $hide (Hide-HarnessPaths "in '$spaced' now") "in '<path>' now") -and (Hide-HarnessPaths $null) -ceq '')
    # POSIX paths. Where one starts is one rule for both functions, so both are asked (texts of at most 40 characters)
    $both = { param($text, $want) (& $hide $text $want) -and (ConvertTo-HarnessSafeTitle $text) -ceq $want }
    foreach ($top in 'Users', 'Volumes', 'private', 'var', 'tmp', 'Applications', 'Library', 'System', 'opt', 'home', 'root', 'etc', 'usr', 'mnt', 'media', 'run') {
        & $add "POSIX path: /$top/ starts one, in a result text and in a dialog title; the name after it is gone" $true (& $both "in /$top/Jo Ann/x y.wav" 'in <path>')
    }
    & $add 'POSIX path: ~/ starts one too' $true (& $both 'in ~/Jo Ann/x y.wav' 'in <path>')
    & $add 'POSIX path: file:// before it goes with it, with a host name of this machine or without' $true ((& $both 'in file:///Users/runner/x%20y.wav' 'in <path>') -and (& $both 'in file://localhost/tmp/x y.wav' 'in <path>'))
    & $add 'POSIX path: letter case does not count, as on a Mac' $true (& $both 'in /users/Jo Ann/x.wav' 'in <path>')
    foreach ($lead in '', "`t", '(', '[', '{', '=', ',', ';', '|', '>', '"', '`', [string][char]0x6253) {
        & $add "POSIX path: one starts after '$($lead.Trim())' as well (a word of a language written without blanks included)" $true (& $both "$lead/tmp/Jo Ann/x.wav" "$lead<path>")
    }
    foreach ($relText in 'renders/tmp/x.wav', 'RENDERS/tmp/x.wav', 'take1/tmp/x.wav', 'take_/tmp/x.wav', 'take-/tmp/x.wav', './tmp/x.wav', '../var/x.wav', 'old~/x.wav', 'old~/tmp/x.wav',
        'takes (old)/media/x.wav', 'takes [2]/media/x.wav', '{a}/media/x.wav', 'My Samples!/Library/x.wav', 'C++/Library/x.wav', 'in F#/media/x.wav', '50%/media/x.wav', 'dry/run/x', 'dry-run/x', 'take 2/run/x.wav') {
        & $add "POSIX path: '$relText' is a relative path and stays" $false (& $both $relText $relText)
    }
    foreach ($plain in 'renders/x.wav', 'JS:reaper-harness/harness-feed', 'VST3: Gain (Vendor) - Track 1 [1/2]', 'stopped-unarmed: blocks=0/12 (0 of 12)', 'on 2026/12/22', 'and/or', '48000/512', 'var/x', '/tmp', 'a dry /run', '/runs/x', 'renders/x/run1/y.wav', 'in /tmp: full', '/tmpfiles/x', '/x/y') {
        & $add "POSIX path: '$plain' holds none and stays" $false (& $both $plain $plain)
    }
    & $add 'POSIX path: a URL is no such path: without its scheme it stays, with it it is masked from the // on as before' $false (
        (& $both 'see example.com/home/x' 'see example.com/home/x') -and (& $both 'see https://example.com/home/x' 'see http<path>') -and (& $hide 'see https://example.com:80/home/x' 'see http<path>:80/home/x'))
    & $add 'POSIX path: a single-quoted one is masked to its closing quote, the sentence stays' $true (
        (& $hide "Could not find file '/Users/runner/My Music/a.wav'." "Could not find file '<path>'.") -and (& $hide "the path '/Volumes/Jo's Disk/a.wav' is denied" "the path '<path>' is denied") -and
        (& $hide "'/tmp/a b' isn't there" "'<path>' isn't there"))
    & $add 'POSIX path: an apostrophe and a blank inside a name, or another path later on the line: nothing of either is left' $true (
        (& $hide "'/Volumes/Jo' Ann/x.wav: boom" "'<path>: boom") -and (& $hide "'/tmp/a b' then /tmp/c d" "'<path>") -and (& $hide "'/tmp/a b' then D:\c d" "'<path>"))
    & $add 'POSIX path: a double-quoted one is masked up to its closing quote, the rest stays' $true ((& $both 'open "/tmp/Jo Ann/x.rpp" now' 'open "<path>" now') -and (& $hide '("/tmp/a b")' '("<path>")') -and
        (& $hide '["/tmp/a b"]' '["<path>"]') -and (& $hide '"/tmp/a b", then' '"<path>", then') -and (& $hide '"/tmp/a b"; then' '"<path>"; then') -and (& $hide '"/tmp/a b": boom' '"<path>": boom') -and (& $hide '"/tmp/a b".' '"<path>".'))
    & $add 'POSIX path: a colon before a blank, a line number or the end ends it, and the message stays' $true (
        (& $hide '/Users/runner/my ext/a b.lua:12: attempt to index' '<path>:12: attempt to index') -and (& $hide '/tmp/a b.wav: No such file' '<path>: No such file') -and (& $hide 'in /tmp/a b:' 'in <path>:'))
    & $add 'POSIX path: a colon or a double quote inside a name does not end it: nothing of the name is left' $true (
        (& $hide '/Volumes/Take 2: Jo Ann/x.wav: boom' '<path>: boom') -and (& $hide '/tmp/Jo:Ann.wav' '<path>') -and (& $both '/Volumes/Take "2" Jo/x.wav' '<path>') -and (& $both '/tmp/Take "Jo.wav' '<path>'))
    & $add 'POSIX path: a colon does not end one in a dialog title, as it does not end a drive path there' $true ((ConvertTo-HarnessSafeTitle 'Error in /tmp/Take 2: Jo Ann') -ceq 'Error in <path>')
    & $add 'POSIX path: in single quotes a colon or a double quote in the last name does not end it, the closing quote does' $true (
        (& $hide "Could not find file '/tmp/Take 2: Jo Ann.wav'." "Could not find file '<path>'.") -and (& $hide "Could not find file '/tmp/10:30 Jo Ann.wav'." "Could not find file '<path>'.") -and
        (& $hide "Could not find file '/tmp/The `"Jo`" Ann.wav'." "Could not find file '<path>'.") -and (& $hide "Cannot find path '/Volumes/Backup: Jo Ann' because it does not exist." "Cannot find path '<path>' because it does not exist."))
    & $add 'POSIX path: the same when the closing quote is not taken as one (another quote right after it): it goes too, no name stays' $true (& $hide "`"no file '/tmp/Take 2: Jo Ann.wav'`"" "`"no file '<path>`"")
    & $add 'POSIX path: in double quotes a colon or a double quote in the last name does not end it either' $true (
        (& $both 'no "/tmp/Take 2: Jo Ann.wav" there' 'no "<path>" there') -and (& $both 'no "/tmp/The "Jo" Ann.wav" there' 'no "<path>" there'))
    & $add 'POSIX path: an ellipsis before it does not make it a relative one' $true ((& $both 'see .../tmp/Jo Ann/x.wav' 'see ...<path>') -and (& $both '.../Volumes/Jo Ann/x.wav' '...<path>'))
    $escChar = [string][char]27
    & $add 'POSIX path: a colour code before it does not hide it, the way PowerShell writes a script error' $true (
        (& $hide "$escChar[31;1mException: $escChar[0m/tmp/jo ann/ext.ps1:2$escChar[0m" "$escChar[31;1mException: $escChar[0m<path>:2$escChar[0m") -and (& $both "$escChar[K/tmp/Jo Ann/x" "$escChar[K<path>"))
    & $add 'POSIX path: a word and a colon glued to it are no drive letter: its whole name goes, the word stays' $true (
        (& $both 'error:/Volumes/What? Jo Ann/x.wav' 'error:<path>') -and (& $both 'error:/tmp/The "JJ" Jo Ann/x.wav' 'error:<path>'))
    & $add 'POSIX path: file: with one slash goes with it, and a doubled or tripled slash is part of it' $true (
        (& $both 'file:/tmp/The "JJ" Jo Ann/x.wav' '<path>') -and (& $hide '//Volumes/Take 2: Jo Ann/x.wav' '<path>') -and (& $hide '///Volumes/Take 2: Jo Ann/x.wav' '<path>') -and (& $hide 'a//tmp/Take 2: Jo Ann/x.wav' 'a<path>'))
    & $add 'POSIX path: a drive with a directory of such a name stays a Windows path, which a colon or a question mark ends' $true ((& $hide 'in D:/tmp/a b: at 48000/512' 'in <path>: at 48000/512') -and (& $hide 'D:/media/a b?c/d' '<path>?c/d'))
    # Lua keeps '...' and the last 56 bytes of a long file name: no drive letter and no directory from the list is left of it
    & $add 'Lua error: a file name Lua cut short is masked from its ... on, whatever is left of the path, and the message stays' $true (
        (& $hide 'the driver: ...Doe/Library/Caches/harness/reaper-harness/lua/driver.lua:1: no such step: x' 'the driver: <path>:1: no such step: x') -and
        (& $hide '.../Jo Ann/ci/reaper-harness-main/some/checkout/lua/driver.lua:1: boom' '<path>:1: boom') -and (& $hide '...ne Doe\src\tools\more\reaper-harness-main\lua\driver.lua:12: boom' '<path>:12: boom') -and
        (& $hide 'in function <...ne Doe\src\tools\more\reaper-harness-main\lua\driver.lua:10>' 'in function <<path>:10>'))
    foreach ($plain in 'driver.lua:9: boom', '...driver.lua:9: boom', 'wait... renders/x.wav: 1/2', 'loading ... lua/driver.lua', "wait...`nlua/driver.lua:9: boom", "... $('x' * 60) lua/driver.lua:9: boom") {
        & $add "Lua error: '$($plain -replace '\s+', ' ')' holds no file name cut short and stays" $false (& $hide $plain $plain)
    }
    & $add 'POSIX path: < > | ? * are ordinary characters of a name' $true (& $hide '/tmp/a<b>c|d?e*Jo.wav' '<path>')
    & $add 'POSIX path: a / later on the line takes the message with it (a sentence cut short, not a name left)' $true (& $hide '/tmp/a.wav: at 48000/512' '<path>')
    & $add 'POSIX path: the end of the line ends it, the next line stays' $true ((& $hide "/tmp/a b`nand/or" "<path>`nand/or") -and (& $hide "/tmp/a b`r`nand/or" "<path>`r`nand/or"))
    & $add 'POSIX path: one of each kind on a line are both masked' $true ((& $hide 'D:\a b: /tmp/c d' '<path>: <path>') -and (& $hide '/tmp/a b: D:\c d' '<path>: <path>'))
    & $add 'POSIX path: masking twice changes nothing' $false (& $hide (Hide-HarnessPaths "'/tmp/a b' or `"/tmp/a b`": boom") (Hide-HarnessPaths "'/tmp/a b' or `"/tmp/a b`": boom"))
    # What an extension puts into the facts of an outcome goes into the result file
    $factsIn = [ordered]@{ n = 3; ok = $true; none = $null; text = "at $spaced"; deep = [ordered]@{ list = @('a', 'D:\my files\b', [ordered]@{ x = '\\host\my share\c' }) }; obj = [pscustomobject]@{ p = 'E:/my files/d' }; 'D:\key with space\k' = 1; one = @('D:\my files\e'); empty = @() }
    $factsOut = Hide-HarnessFacts $factsIn
    & $add 'facts: strings are masked at any depth, in lists, dictionaries and objects' $true ($factsOut.text -ceq 'at <path>' -and $factsOut.deep.list[1] -ceq '<path>' -and $factsOut.deep.list[2].x -ceq '<path>' -and $factsOut.obj.p -ceq '<path>')
    & $add 'facts: keys are masked too' $true ($factsOut.Contains('<path>') -and -not $factsOut.Contains('D:\key with space\k'))
    & $add 'facts: numbers, booleans and nothing stay what they are, and lists stay lists' $false ($factsOut.n -eq 3 -and $factsOut.n -is [int] -and $factsOut.ok -is [bool] -and $factsOut.ok -and $null -eq $factsOut.none -and (ConvertTo-HarnessJsonText $factsOut.one) -ceq '["<path>"]' -and (ConvertTo-HarnessJsonText $factsOut.empty) -ceq '[]' -and $factsOut.deep.list[0] -ceq 'a')
    $deepFacts = 'D:\my files\bottom'
    foreach ($level in 1..40) { $deepFacts = [ordered]@{ down = $deepFacts } }
    $twoStrings = [Collections.Generic.KeyValuePair[string, string]]::new('file', 'D:\my files\f')
    $kept = Hide-HarnessFacts ([ordered]@{ pair = $twoStrings; when = [DateTime]::new(2026, 11, 2, 0, 0, 0, [DateTimeKind]::Utc); day = [DayOfWeek]::Monday; c = [char]'x'; big = [uint64]::MaxValue; half = 0.5 })
    & $add 'facts: a value type whose text can hold a path (a pair of strings) is masked as text; dates, enums, characters and numbers stay what they are' $true (
        $kept.pair -ceq '[file, <path>' -and $kept.when -is [DateTime] -and $kept.day -is [DayOfWeek] -and $kept.c -is [char] -and $kept.big -is [uint64] -and $kept.half -is [double])
    & $add 'facts: nesting deeper than any real result is cut off, without a path' $true (($deepText = ConvertTo-HarnessJsonText (Hide-HarnessFacts $deepFacts)) -and $deepText -clike '*<too deep>*' -and $deepText -cnotlike '*my files*')
    & $add 'dialog title: a drive path with spaces is masked to its end, nothing of a user name is left' $true ((ConvertTo-HarnessSafeTitle "Error in $spaced") -ceq 'Error in <path>')
    & $add 'dialog title: a UNC path with spaces is masked to its end' $true ((ConvertTo-HarnessSafeTitle 'Error in \\server\my share\a b.rpp') -ceq 'Error in <path>')
    & $add 'dialog title: forward slashes are masked as well, with a drive letter or without' $true ((ConvertTo-HarnessSafeTitle 'Error in D:/my files/a b.rpp') -ceq 'Error in <path>' -and (ConvertTo-HarnessSafeTitle 'Error in //server/my share/a b.rpp') -ceq 'Error in <path>')
    & $add 'dialog title: a quoted path is masked up to its closing quote, the rest stays' $true ((ConvertTo-HarnessSafeTitle "Cannot open `"$spaced`" now") -ceq 'Cannot open "<path>" now')
    & $add 'dialog title: a title without a path is left as it is' $false ((ConvertTo-HarnessSafeTitle 'Brand New Box 50/50') -ceq 'Brand New Box 50/50')
    & $add 'dialog title: still cut to 40 characters' $false ((ConvertTo-HarnessSafeTitle ('x' * 60)).Length -eq 40)
    # The module proof (which file of the tested binary's name was loaded), with an injected "same file" test
    $same = { param($a, $b) [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase) }
    $exp = @{ 'A.vst3' = 'P:\plugins\A.vst3\Contents\x86_64-win\A.vst3'; 'B.vst3' = 'P:\plugins\B.vst3\Contents\x86_64-win\B.vst3' }
    $mv = { param($seen) Get-HarnessModuleVerdict -Expected $exp -Seen $seen -SameFile $same }
    $both = @{ 'A.vst3' = @($exp['A.vst3']); 'B.vst3' = @($exp['B.vst3'].ToUpperInvariant()) }
    & $add 'module proof: every tested binary seen only from its private file is Proven' $false ((& $mv $both).Verdict -eq 'Proven')
    $mixed = @{ 'A.vst3' = @($exp['A.vst3'], 'S:\VST3\A.vst3\Contents\x86_64-win\A.vst3'); 'B.vst3' = @($exp['B.vst3']) }
    $r = & $mv $mixed
    & $add 'module proof: a file of the same name from elsewhere is Foreign, even when the private one was loaded too' $true ($r.Verdict -eq 'Foreign' -and $r.Binaries['A.vst3'] -eq 'Foreign' -and $r.Binaries['B.vst3'] -eq 'Private')
    $r = & $mv @{ 'A.vst3' = @($exp['A.vst3']) }
    & $add 'module proof: a tested binary never seen is Unseen (not proven), never Proven' $true ($r.Verdict -eq 'Unseen' -and $r.Binaries['B.vst3'] -eq 'Unseen')
    & $add 'module proof: nothing seen at all is Unseen' $true ((& $mv @{}).Verdict -eq 'Unseen')
    & $add 'module proof: nothing expected proves nothing: Unseen, not Proven' $true ((Get-HarnessModuleVerdict -Expected @{} -Seen @{ 'A.vst3' = @($exp['A.vst3']) } -SameFile $same).Verdict -eq 'Unseen')
    # The module check of a round: every launch that had a tested binary to load must have had its module list read
    $installedRows = @{ a = [pscustomobject]@{ BinaryLeaf = 'A.vst3'; Binary = $exp['A.vst3'] }; b = [pscustomobject]@{ BinaryLeaf = 'B.vst3'; Binary = $exp['B.vst3'] } }
    $launchRow = {
        param([string]$OfScenario, [string]$Label, $PluginIds, [int]$Scans, [string[]]$FilesSeen = @(), [string]$Status = 'Exited')
        $lists = @{}
        foreach ($leaf in $exp.get_Keys()) { $lists[$leaf] = @($FilesSeen | Where-Object { $_ -clike "*\$leaf" }) }
        [pscustomobject]@{ Scenario = $OfScenario; Label = $Label; Status = $Status; Plugins = $PluginIds; ModuleScans = $Scans; Modules = $lists; PluginModules = $FilesSeen }
    }
    $check = { param([object[]]$LogRows, [hashtable]$Rows = $installedRows) Get-HarnessModuleCheck -Ctx @{ Installed = $Rows; Jsfx = @{ js = 'a row' }; LaunchLog = $LogRows } -SameFile $same }
    $learned = & $launchRow '' 'learn' @('a', 'b', 'js') 9 @($exp['A.vst3'], $exp['B.vst3'])
    $rendered = & $launchRow 'one' 'render' @('a') 4 @($exp['A.vst3'])
    $r = & $check @($learned, (& $launchRow 'one' 'reference' @() 0), $rendered, (& $launchRow 'two' 'render' @('js') 0), (& $launchRow 'neg-killed' 'hang' @() 0 @() 'Killed'))
    & $add "module check: launches with no tested binary to load (a dry reference, only JSFX, the hang step) need no module list, and a launch needs to show only its own binaries: PASS ($($r.Detail))" $false (
        $r.Status -ceq 'PASS' -and $r.Detail -ceq 'no tested binary was loaded from anywhere but the private copy in 5 launches' -and $r.Facts.launches -eq 5 -and $r.Facts.scanned -eq 2 -and @($r.Facts.unscanned).Count -eq 0 -and @($r.Facts.unseen).Count -eq 0)
    $r = & $check @($learned, $rendered, (& $launchRow 'two' 'render' @('js', 'b') 0), (& $launchRow 'three' 'device' @('a') 0))
    & $add "module check: a launch with a tested binary whose module list was never read is INCOMPLETE and named, whatever the others showed ($($r.Detail))" $true (
        $r.Status -ceq 'INCOMPLETE' -and $r.Detail -clike '2 of 4 launches *never read*: two render, three device' -and $r.Facts.launches -eq 4 -and $r.Facts.scanned -eq 2 -and ($r.Facts.unscanned -join '|') -ceq 'two render|three device')
    $stuckRows = @(foreach ($endedAs in 'Modal', 'Timeout', 'Killed') { & $check @($learned, (& $launchRow 'stuck' 'render' @('a') 0 @() $endedAs)) })
    & $add "module check: how the launch ended makes no difference to that: one that a dialog or the watchdog ended had to be looked into too ($(@($stuckRows | ForEach-Object { $_.Status }) -join ', '))" $true (
        @($stuckRows | Where-Object { $_.Status -ceq 'INCOMPLETE' -and ($_.Facts.unscanned -join '|') -ceq 'stuck render' }).Count -eq 3)
    $r = & $check @($learned, (& $launchRow 'mine' 'my-step' $null 0))
    & $add 'module check: a step that did not say which plugins it loads counts as one that had them all: never read is INCOMPLETE' $true ($r.Status -ceq 'INCOMPLETE' -and ($r.Facts.unscanned -join '|') -ceq 'mine my-step')
    # An extension can misspell an id, or give a REAPER name or an empty text for one: that must not read as "no tested binary"
    $strayRows = @(foreach ($strayIds in @('aa'), @('VST3: Comp (Vendor)'), @(''), @('js', 'aa')) { & $check @($learned, (& $launchRow 'mine' 'my-step' $strayIds 0)) })
    & $add "module check: an id that is no plugin of the round makes it not known what the step loads: never read is INCOMPLETE ($(@($strayRows | ForEach-Object { $_.Status }) -join ', '))" $true (
        $strayRows.Count -eq 4 -and @($strayRows | Where-Object { $_.Status -cne 'INCOMPLETE' -or ($_.Facts.unscanned -join '|') -cne 'mine my-step' }).Count -eq 0)
    $r = & $check @($learned, (& $launchRow 'mine' 'my-step' $null 3), (& $launchRow 'mine' 'other-step' @('a', 'bb') 3))
    & $add 'module check: when its list was read, nothing is missing from it: which plugins it loads is not known' $false ($r.Status -ceq 'PASS' -and @($r.Facts.unseen).Count -eq 0)
    $r = & $check @((& $launchRow '' 'learn' @('js') 0), (& $launchRow 'mine' 'my-step' $null 0)) @{}
    & $add 'module check: with no plugin binary at all (only JSFX) no module list is asked for: PASS' $false ($r.Status -ceq 'PASS' -and $r.Detail -ceq 'no plugin binary to check (only JSFX) in 2 launches' -and $r.Facts.scanned -eq 0 -and @($r.Facts.unscanned).Count -eq 0)
    $r = & $check @()
    & $add 'module check: a round that started nothing (guard cases, a busy lock) has no launch to answer for: PASS' $false ($r.Status -ceq 'PASS' -and $r.Facts.launches -eq 0)
    $r = & $check @($learned, $rendered, (& $launchRow 'short' 'render' @('a', 'b') 1 @($exp['A.vst3'])), (& $launchRow 'brief' 'render' @('a', 'b') 1))
    & $add "module check: a binary its launch never showed, with nothing in its place, is not judged (a plugin can come and go between two polls), but the detail opens with it and claims no more than was seen ($($r.Detail))" $false (
        $r.Status -ceq 'PASS' -and ($r.Facts.unseen -join '|') -ceq 'B.vst3 (short render)|A.vst3 (brief render)|B.vst3 (brief render)' -and
        $r.Detail -ceq '2 of 4 launches never showed a tested binary they had to load, though their module lists were read: B.vst3 (short render), A.vst3 (brief render), B.vst3 (brief render); none was seen loaded from anywhere but the private copy')
    $r = & $check @($learned, (& $launchRow 'short' 'render' @('a') 1), (& $launchRow 'two' 'render' @('b') 0))
    & $add 'module check: with a reason to be INCOMPLETE that comes first, and what was never shown after it' $true ($r.Status -ceq 'INCOMPLETE' -and $r.Detail -clike '1 of 3 launches *never read*: two render; the module list was read and never showed A.vst3 (short render)')
    $r = & $check @($learned, (& $launchRow 'stuck' 'render' @('a') 3 @() 'Modal'))
    & $add 'module check: a launch that was ended may not have got as far as loading its plugins: nothing is missing' $false ($r.Status -ceq 'PASS' -and @($r.Facts.unseen).Count -eq 0)
    $twin = 'P:\plugins\A Twin.vst3\Contents\x86_64-win\A Twin.vst3'
    $r = & $check @($learned, (& $launchRow 'swapped' 'render' @('a') 5 @($twin)))
    & $add "module check: a binary never shown while another plugin binary was loaded in that launch is INCOMPLETE: the other may have taken its place ($($r.Detail))" $true (
        $r.Status -ceq 'INCOMPLETE' -and $r.Detail -clike '*another plugin binary*: A.vst3 (swapped render); 1 other plugin binaries were loaded' -and ($r.Facts.unseen -join '|') -ceq 'A.vst3 (swapped render)' -and $r.Facts.otherPlugins -eq 1)
    $r = & $check @($learned, (& $launchRow 'again' 'render' @('a') 5 @($twin)), (& $launchRow 'again' 'render' @('a') 5))
    & $add "module check: of two launches with the same name, one with another binary in its place and one with none, both are told ($($r.Detail))" $true (
        $r.Status -ceq 'INCOMPLETE' -and $r.Detail -clike '*another plugin binary*: A.vst3 (again render); the module list was read and never showed A.vst3 (again render); 1 other*' -and @($r.Facts.unseen).Count -eq 2)
    $r = & $check @($learned, (& $launchRow 'beside' 'render' @('a') 5 @($exp['A.vst3'], $twin)))
    & $add 'module check: another plugin binary beside the private copy is counted, not judged' $false ($r.Status -ceq 'PASS' -and $r.Facts.otherPlugins -eq 1)
    $r = & $check @((& $launchRow 'one' 'render' @('a') 5 @('S:\VST3\A.vst3')), (& $launchRow 'two' 'render' @('b') 0))
    & $add 'module check: a file of the same name from elsewhere is INCOMPLETE as before, and a list never read is named next to it' $true (
        $r.Status -ceq 'INCOMPLETE' -and $r.Detail -clike 'a tested binary was loaded from outside the private plugins directory: A.vst3 (render); *never read*: two render*' -and ($r.Facts.foreign -join '|') -ceq 'A.vst3 (render)')
    $r = & $check @(& $launchRow 'mine' 'load D:\my files\x' @('a') 5 @('S:\VST3\A.vst3'))
    & $add "module check: a path in the name an extension gave its launch is masked in the list of files from elsewhere ($($r.Facts.foreign -join '|'))" $true (($r.Facts.foreign -join '|') -ceq 'A.vst3 (load <path>)' -and $r.Detail -cnotlike '*my files*')
    $r = & $check @(foreach ($n in 1..11) { & $launchRow "s$n" 'render' @('a') 0 })
    & $add 'module check: the detail names the first eight launches and says how many more, the facts have them all' $true ($r.Detail -clike '*: s1 render, *, s8 render and 3 more' -and @($r.Facts.unscanned).Count -eq 11)
    # A read that was refused (another user's process, one that is starting or exiting)
    if (-not ('HarnessRefusedModules' -as [type])) {
        Add-Type -TypeDefinition 'public class HarnessRefusedModules { public bool HasExited { get { return false; } } public void Refresh() { } public object Modules { get { throw new System.InvalidOperationException("access denied"); } } }'
    }
    & $add 'module list: a refused read is no list ($null), not an empty one' $true ($null -eq (Get-HarnessProcessModulePaths ([HarnessRefusedModules]::new())))
    $ownList = Get-HarnessProcessModulePaths ([Diagnostics.Process]::GetCurrentProcess())
    $cases.Add((Get-WindowsCase 'module list: the list of a running process has its executable' $false { @($ownList | Where-Object { Test-HarnessSameFile $_ ([Environment]::ProcessPath) }).Count -eq 1 }))
    $cases.Add((Get-WindowsCase 'same file: an identity that cannot be read is never the same file' $true { -not (Test-HarnessSameFile 'Q:\does\not\exist.vst3' 'Q:\does\not\exist-either.vst3') }))
    $badA = Join-Path ([IO.Path]::GetTempPath()) 'bad|one.vst3'; $badB = Join-Path ([IO.Path]::GetTempPath()) 'bad|two.vst3'
    $cases.Add((Get-WindowsCase 'same file: two paths whose identities both fail to read (the same error) are not the same file' $true { (Get-HarnessFileIdentity $badA) -like 'ERROR:*' -and (Get-HarnessFileIdentity $badA) -ceq (Get-HarnessFileIdentity $badB) -and -not (Test-HarnessSameFile $badA $badB) }))
    $cases
}

function Get-WavCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    # Verdicts on facts
    $good = Get-HarnessCompareVerdict -Facts (New-Facts)
    & $add 'compare verdict: identical, lag 0: PASS, and the line starts with the fixed facts' $false ($good.Status -eq 'PASS' -and $good.Detail -cmatch '^identical=yes lag=0 maxdiff=-inf head=-inf frames=96000/96000 channels=2/2 rate=48000/48000 format=float32/float32 nonfinite=0/0 peak=')
    & $add 'compare verdict: not bit-identical without a tolerance is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; MaxDiff = 1e-9 })).Detail -like '*failed: not bit-identical*')
    & $add 'compare verdict: lag 1 when 0 is expected is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; BestLag = 1 })).Detail -like '*lag is 1, expected 0*')
    & $add 'compare verdict: lag 1 when 1 is expected, within the tolerance, is PASS' $false ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; BestLag = 1; ExpectLag = 1; MaxDiff = 1e-8 }) -Lag 1 -MaxDiffDb -120).Status -eq 'PASS')
    & $add 'compare verdict: a residual of -140 dBFS within -120 is PASS' $false ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; MaxDiff = 1e-7 }) -MaxDiffDb -120).Status -eq 'PASS')
    & $add 'compare verdict: a residual of -100 dBFS above -120 is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; MaxDiff = 1e-5 }) -MaxDiffDb -120).Detail -like '*residual -100.00 dBFS above -120.00*')
    & $add 'compare verdict: with a tolerance, different frame counts are FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; FramesB = 95999 }) -MaxDiffDb -120).Detail -like '*frame counts differ*')
    & $add 'compare verdict: NaN or Inf in a file is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; NonFiniteB = 3 }) -MaxDiffDb 0).Detail -like '*NaN or Inf*')
    $nc = Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; Comparable = $false; RateB = 44100 })
    & $add 'compare verdict: different rates cannot be compared: FAIL, and the lag is shown as ?' $true ($nc.Status -eq 'FAIL' -and $nc.Detail -like 'identical=no lag=? *cannot be compared*')
    & $add 'compare verdict: a peak above peakMaxDb is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ PeakB = 1.5 }) -PeakMaxDb 0).Detail -like '*peak 3.52 dBFS above 0.00*')
    & $add 'compare verdict: notSilent with a silent render is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ PeakB = 0 }) -NotSilent).Detail -like '*silent*')
    # Channel criteria: key -> @{ Key; Channels; Min; Max }, as the configuration gives them
    $cc = { param([string]$Key, [double]$Min, [double]$Max) [ordered]@{ $Key = [pscustomobject]@{ Key = $Key; Channels = @($Key -split '/' | ForEach-Object { ConvertTo-ChannelNumber $_ }); Min = $Min; Max = $Max } } }
    $lv = New-Facts @{ Identical = $false; MaxDiff = 0.05; RmsA = [double[]](0.1, 0.1); RmsB = [double[]](0.05, 0.1) } # A: -20 / -20 dBFS; B: -26.02 / -20
    $v = Get-HarnessCompareVerdict -Facts $lv -MaxDiffDb 0 -RmsDb (& $cc 'L' -27 -25)
    & $add 'channel criteria: an RMS within its range is PASS; the RMS of every channel of both files follows the fixed facts' $false ($v.Status -eq 'PASS' -and $v.Detail -cmatch '^identical=no lag=0 .* peak=\S+ rms=-20\.00,-20\.00/-26\.02,-20\.00$')
    & $add 'channel criteria: an RMS outside its range is FAIL naming the channel' $true ((Get-HarnessCompareVerdict -Facts $lv -MaxDiffDb 0 -RmsDb (& $cc 'R' -27 -25)).Detail -like '*failed: rms R -20.00 dB outside `[-27.00, -25.00`]')
    & $add 'channel criteria: a ratio of two channels of the render within its range is PASS' $false ((Get-HarnessCompareVerdict -Facts $lv -MaxDiffDb 0 -EnergyRatioDb (& $cc 'L/R' -6.1 -5.9)).Status -eq 'PASS')
    & $add 'channel criteria: the ratio the other way round is FAIL' $true ((Get-HarnessCompareVerdict -Facts $lv -MaxDiffDb 0 -EnergyRatioDb (& $cc 'R/L' -6.1 -5.9)).Detail -like '*failed: ratio R/L 6.02 dB outside*')
    & $add 'channel criteria: a change against the reference within its range is PASS' $false ((Get-HarnessCompareVerdict -Facts $lv -MaxDiffDb 0 -RmsChangeDb (& $cc 'L' -6.1 -5.9)).Status -eq 'PASS')
    & $add 'channel criteria: no change where one is expected is FAIL' $true ((Get-HarnessCompareVerdict -Facts $lv -MaxDiffDb 0 -RmsChangeDb (& $cc 'R' -6.1 -5.9)).Detail -like '*failed: rms change R 0.00 dB outside*')
    $quiet = New-Facts @{ RmsA = [double[]](0, 0); RmsB = [double[]](0, 0.1); PeakB = 0.1 }
    & $add 'channel criteria: digital silence counts as -400 dB, so [-400, -400] accepts a silent channel and a level does not' $true (
        (Get-HarnessCompareVerdict -Facts $quiet -RmsDb (& $cc 'L' -400 -400)).Status -eq 'PASS' -and (Get-HarnessCompareVerdict -Facts $quiet -RmsDb (& $cc 'R' -400 -400)).Status -eq 'FAIL')
    $silentBoth = New-Facts @{ RmsA = [double[]](0, 0); RmsB = [double[]](0, 0); PeakB = 0 }
    & $add 'channel criteria: the ratio of two silent channels is undefined: FAIL whatever the range' $true ((Get-HarnessCompareVerdict -Facts $silentBoth -EnergyRatioDb (& $cc 'L/R' -400 24)).Detail -like '*ratio L/R is undefined (both channels are silent)*')
    & $add 'channel criteria: a channel without finite samples has no RMS: FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ RmsB = [double[]]([double]::NaN, 0.1) }) -RmsDb (& $cc 'L' -400 24)).Detail -like '*rms L is undefined*')
    & $add 'channel criteria: a channel the render does not have is FAIL' $true ((Get-HarnessCompareVerdict -Facts (New-Facts @{ ChannelsB = 1; RmsB = [double[]](0.1) }) -RmsDb (& $cc 'R' -400 24)).Detail -like '*the render has no channel 2*')
    $nf = Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; NanB = 2; InfB = 1; NonFiniteB = 3 }) -MaxDiffDb 0
    & $add 'compare verdict: NaN and Inf are counted apart after the fixed facts' $true ($nf.Status -eq 'FAIL' -and $nf.Detail -like '* nan=0/2 inf=0/1; failed: *NaN or Inf*')
    $one = Get-HarnessRenderVerdict -Facts (New-Facts @{ RmsB = [double[]](0.05, 0.1) }) -EnergyRatioDb (& $cc 'L/R' -6.1 -5.9) -PeakMaxDb 0 -NotSilent
    & $add 'render verdict: one render judged on its own starts with its own facts; criteria within range are PASS' $false ($one.Status -eq 'PASS' -and $one.Detail -cmatch '^frames=96000 channels=2 rate=48000 format=float32 nonfinite=0 peak=-6\.02 rms=-26\.02,-20\.00$')
    & $add 'render verdict: Inf in a render judged on its own is FAIL and counted' $true ((Get-HarnessRenderVerdict -Facts (New-Facts @{ InfB = 1; NonFiniteB = 1 })).Detail -like '* inf=1; failed: NaN or Inf*')
    $noFrames = { param([hashtable]$Set, [hashtable]$Criteria = @{}) (Get-HarnessCompareVerdict -Facts (New-Facts $Set) @Criteria).Status }
    & $add 'compare verdict: no frames on both sides is INCOMPLETE, with or without criteria' $true ((& $noFrames @{ FramesA = 0; FramesB = 0 }) -eq 'INCOMPLETE' -and (& $noFrames @{ FramesA = 0; FramesB = 0 } @{ MaxDiffDb = -120 }) -eq 'INCOMPLETE' -and (& $noFrames @{ FramesA = 0; FramesB = 0 } @{ NotSilent = $true }) -eq 'INCOMPLETE')
    & $add 'compare verdict: no frames on either one side is INCOMPLETE' $true ((& $noFrames @{ FramesA = 0; Identical = $false }) -eq 'INCOMPLETE' -and (& $noFrames @{ FramesB = 0; Identical = $false }) -eq 'INCOMPLETE')
    & $add 'compare verdict: no frames goes before every other criterion (different rates are not FAIL then)' $true ((& $noFrames @{ FramesA = 0; FramesB = 0; Comparable = $false; RateB = 44100; Identical = $false }) -eq 'INCOMPLETE')
    & $add 'render verdict: a render with no frames judged on its own is INCOMPLETE, with or without criteria' $true ((Get-HarnessRenderVerdict -Facts (New-Facts @{ FramesA = 0; FramesB = 0 })).Status -eq 'INCOMPLETE' -and (Get-HarnessRenderVerdict -Facts (New-Facts @{ FramesA = 0; FramesB = 0; PeakB = 0 }) -NotSilent).Status -eq 'INCOMPLETE')
    # Hand-made files through the C# reader and comparer
    $n = 4800
    $base = [double[]]::new($n * 2)
    $rng = [Random]::new(5)
    for ($i = 0; $i -lt $base.Length; $i++) { $base[$i] = ($rng.NextDouble() - 0.5) * 0.2 }
    $base[200] = 1.0; $base[201] = -1.0 # an impulse, so -6 dB shows as exactly -6.02 dBFS
    $file = { param($name, [double[]]$s, $format = 'float32', $rate = 48000, $ch = 2, [switch]$Ext) $p = Join-Path $Tmp $name; Write-HarnessWav -Path $p -Rate $rate -Channels $ch -Format $format -Samples $s -Extensible:$Ext; $p }
    $a = & $file 'a.wav' $base
    $same = & $file 'same.wav' $base
    $shift = [double[]]::new($base.Length); [Array]::Copy($base, 0, $shift, 2, $base.Length - 2)
    $half = [double[]]($base | ForEach-Object { $_ * 0.5 })
    $nan = [double[]]$base.Clone(); $nan[1000] = [double]::NaN
    $short = [double[]]::new($base.Length - 2); [Array]::Copy($base, $short, $short.Length)
    $cmp = { param($b, [hashtable]$opt = @{}) Compare-HarnessWavFiles -A $a -B $b @opt }
    & $add 'WAV: two identical files are bit-identical: PASS' $false ((& $cmp $same).Detail -cmatch '^identical=yes lag=0 ')
    $o1 = & $cmp (& $file 'offset.wav' $shift)
    & $add 'WAV: B one sample later is FAIL with lag=1 (what the built-in negative case matches)' $true ($o1.Status -eq 'FAIL' -and $o1.Detail -cmatch (Get-HarnessBuiltinNegatives | Where-Object id -eq 'neg-offset-1-sample').expectDetail)
    $m6 = & $cmp (& $file 'half.wav' $half)
    & $add 'WAV: B at -6 dB is FAIL with lag=0 maxdiff=-6.02 (what the built-in negative case matches)' $true ($m6.Status -eq 'FAIL' -and $m6.Detail -cmatch (Get-HarnessBuiltinNegatives | Where-Object id -eq 'neg-track-minus-6db').expectDetail -and $m6.Detail -like '*maxdiff=-6.02 *')
    & $add 'WAV: a NaN sample in B is FAIL even with a generous tolerance, and is counted' $true (((& $cmp (& $file 'nan.wav' $nan) @{ MaxDiffDb = 0 }).Detail) -like '*nonfinite=0/1*NaN or Inf*')
    & $add 'WAV: B one frame shorter is not bit-identical: FAIL' $true ((& $cmp (& $file 'short.wav' $short)).Detail -like '*frames=4800/4799*not bit-identical*')
    $p24 = & $cmp (& $file 'pcm24.wav' $base 'pcm24')
    & $add 'WAV: the same signal as PCM 24 is not identical (the format differs) but passes a -120 dBFS tolerance (24-bit rounding is far below it)' $false ($p24.Detail -like 'identical=no *format=float32/pcm24*' -and (& $cmp (& $file 'pcm24b.wav' $base 'pcm24') @{ MaxDiffDb = -120 }).Status -eq 'PASS')
    # values that PCM 16 holds exactly decode to the same doubles from both files: only the format tells them apart
    # (+ 0.0 turns -0.0 into 0.0: PCM has no negative zero, and -0.0 alone would already make the two differ)
    $q16 = [double[]]($base | ForEach-Object { [Math]::Round($_ * 32767) / 32768 + 0.0 })
    $q = Compare-HarnessWavFiles -A (& $file 'q16-float.wav' $q16) -B (& $file 'q16-pcm16.wav' $q16 'pcm16')
    & $add 'WAV: the same sample values as float 32 and PCM 16 are not bit-identical (the format is part of identity)' $true ($q.Status -eq 'FAIL' -and $q.Detail -like 'identical=no lag=0 maxdiff=-inf *format=float32/pcm16*not bit-identical*')
    & $add 'WAV: a different sample rate cannot be compared: FAIL' $true ((& $cmp (& $file 'r44.wav' $base 'float32' 44100)).Detail -like '*rate=48000/44100*cannot be compared*')
    & $add 'WAV: WAVE_FORMAT_EXTENSIBLE float32 reads back the same samples' $false ((& $cmp (& $file 'ext.wav' $base 'float32' 48000 2 -Ext)).Detail -cmatch '^identical=yes ')
    $rt = $true
    foreach ($fmt in 'pcm16', 'pcm32', 'float64') {
        $w = Read-HarnessWav (& $file "rt-$fmt.wav" $base $fmt)
        $rt = $rt -and $w.Frames -eq $n -and $w.Channels -eq 2 -and $w.Format -eq $fmt
    }
    & $add 'WAV: PCM 16, PCM 32 and float 64 are read with the right format, channels and frames' $false $rt
    $badWav = Join-Path $Tmp 'bad-header.wav'; [IO.File]::WriteAllBytes($badWav, [Text.Encoding]::ASCII.GetBytes('RIFX....WAVEjunk'))
    $bh = & $cmp $badWav
    & $add 'WAV: a damaged header gives INCOMPLETE with a WAV: reason (never a crash, never PASS)' $true ($bh.Status -eq 'INCOMPLETE' -and $bh.Detail -like '*WAV:*')
    # a.wav is plain float32 stereo: RIFF header (12 bytes), fmt chunk (8 + 16), data chunk header at 36, size at 40
    $bytes = [IO.File]::ReadAllBytes($a)
    $cutHead = Join-Path $Tmp 'cut-header.wav'; [IO.File]::WriteAllBytes($cutHead, $bytes[0..29])
    $ch = & $cmp $cutHead
    & $add 'WAV: a file cut off inside its fmt chunk is INCOMPLETE with a WAV: reason' $true ($ch.Status -eq 'INCOMPLETE' -and $ch.Detail -like '*WAV: *fmt*')
    # The fmt chunk declares a length that int addition cannot hold: the check must not overflow into "fine"
    $hugeFmt = [byte[]]$bytes.Clone(); [BitConverter]::GetBytes([uint32]::MaxValue).CopyTo($hugeFmt, 16)
    $hf = Join-Path $Tmp 'huge-fmt.wav'; [IO.File]::WriteAllBytes($hf, $hugeFmt)
    $hr = & $cmp $hf
    & $add 'WAV: a fmt chunk declaring an enormous length is INCOMPLETE and names the fmt chunk' $true ($hr.Status -eq 'INCOMPLETE' -and $hr.Detail -like '*WAV: fmt chunk is too short or truncated*')
    # A render with no frames: the header of a.wav with data length 0
    $emptyBytes = [byte[]]$bytes[0..43]; [BitConverter]::GetBytes([uint32]0).CopyTo($emptyBytes, 40)
    $emptyA = Join-Path $Tmp 'empty-a.wav'; [IO.File]::WriteAllBytes($emptyA, $emptyBytes)
    $emptyB = Join-Path $Tmp 'empty-b.wav'; [IO.File]::WriteAllBytes($emptyB, $emptyBytes)
    $e2 = Compare-HarnessWavFiles -A $emptyA -B $emptyB
    & $add 'WAV: two empty renders are INCOMPLETE, not a bit-identical PASS; the fixed facts still start the line' $true ($e2.Status -eq 'INCOMPLETE' -and $e2.Detail -cmatch '^identical=yes lag=0 maxdiff=n/a head=n/a frames=0/0 .*; incomplete: a render has no frames')
    & $add 'WAV: one empty render on its own is INCOMPLETE, with notSilent as well (not FAIL)' $true ((Test-HarnessWavFile -Path $emptyA).Status -eq 'INCOMPLETE' -and (Test-HarnessWavFile -Path $emptyA -NotSilent).Status -eq 'INCOMPLETE')
    & $add 'WAV: an empty render against a real one is INCOMPLETE, either way round' $true ((Compare-HarnessWavFiles -A $emptyA -B $a).Status -eq 'INCOMPLETE' -and (Compare-HarnessWavFiles -A $a -B $emptyA).Status -eq 'INCOMPLETE')
    & $add 'WAV: two empty renders with a tolerance or notSilent are INCOMPLETE too' $true ((Compare-HarnessWavFiles -A $emptyA -B $emptyB -MaxDiffDb -120).Status -eq 'INCOMPLETE' -and (Compare-HarnessWavFiles -A $emptyA -B $emptyB -NotSilent).Status -eq 'INCOMPLETE')
    $cutData = Join-Path $Tmp 'cut-data.wav'; [IO.File]::WriteAllBytes($cutData, $bytes[0..(44 + 8 * 100 - 1)])
    $cd = & $cmp $cutData
    & $add 'WAV: a file cut off inside its data (100 whole frames left) is INCOMPLETE, not a shorter render' $true ($cd.Status -eq 'INCOMPLETE' -and $cd.Detail -like '*WAV: data chunk is truncated*')
    $partial = [byte[]]$bytes.Clone(); [BitConverter]::GetBytes([uint32](8 * $n - 4)).CopyTo($partial, 40)
    $pf = Join-Path $Tmp 'partial-frame.wav'; [IO.File]::WriteAllBytes($pf, $partial)
    $pr = & $cmp $pf
    & $add 'WAV: a data chunk that ends inside a frame is INCOMPLETE' $true ($pr.Status -eq 'INCOMPLETE' -and $pr.Detail -like '*WAV: data chunk does not hold whole frames*')
    # The placeholder length 0xFFFFFFFF: the writer never filled in the length, so the file is not finished. This one holds
    # every frame of a.wav and nothing else, so reading it to its end would find nothing wrong and compare as identical
    $open = [byte[]]$bytes.Clone(); [BitConverter]::GetBytes([uint32]::MaxValue).CopyTo($open, 40)
    $of = Join-Path $Tmp 'open-length.wav'; [IO.File]::WriteAllBytes($of, $open)
    $ofp = Join-Path $Tmp 'open-length-partial.wav'; [IO.File]::WriteAllBytes($ofp, [byte[]]($open + [byte[]](1, 2, 3)))
    $neverWritten = 'WAV: the data length was never written*'
    $readError = { param($p) try { $null = Read-HarnessWav $p; '' } catch { $_.Exception.Message } }
    & $add 'WAV: a data length of 0xFFFFFFFF does not read, with a reason of its own, also when the file ends inside a frame' $true ((& $readError $of) -like $neverWritten -and (& $readError $ofp) -like $neverWritten)
    $openB = & $cmp $of
    $openA = Compare-HarnessWavFiles -A $of -B $a
    & $add 'WAV: a data length of 0xFFFFFFFF compared on either side is INCOMPLETE, not bit-identical' $true ($openB.Status -eq 'INCOMPLETE' -and $openB.Detail -like "cannot read render B: $neverWritten" -and $openA.Status -eq 'INCOMPLETE' -and $openA.Detail -like "cannot read render A: $neverWritten")
    $openAlone = Test-HarnessWavFile -Path $of
    $openLoud = Test-HarnessWavFile -Path $of -NotSilent -PeakMaxDb 6
    & $add 'WAV: a data length of 0xFFFFFFFF on its own is INCOMPLETE, with or without criteria the frames would meet (never PASS)' $true ($openAlone.Status -eq 'INCOMPLETE' -and $openAlone.Detail -like "cannot read the render: $neverWritten" -and $openLoud.Status -eq 'INCOMPLETE')
    & $add 'WAV: a missing render is INCOMPLETE' $true ((& $cmp (Join-Path $Tmp 'none.wav')).Status -eq 'INCOMPLETE')
    $silent = & $file 'silent.wav' ([double[]]::new(200))
    & $add 'WAV: one render on its own: silent with notSilent is FAIL; the signal passes' $true ((Test-HarnessWavFile -Path $silent -NotSilent).Status -eq 'FAIL' -and (Test-HarnessWavFile -Path $a -NotSilent).Status -eq 'PASS')
    # Right channel at half the left one: RMS per channel from the file
    $lr = [double[]]$base.Clone(); for ($i = 1; $i -lt $lr.Length; $i += 2) { $lr[$i] = 0.5 * $lr[$i - 1] }
    $lrFile = & $file 'left-right.wav' $lr
    & $add 'WAV: the RMS of each channel comes from the file: right at half the left is a ratio of 6.02 dB' $true (
        (Test-HarnessWavFile -Path $lrFile -EnergyRatioDb (& $cc 'L/R' 6.0 6.05)).Status -eq 'PASS' -and (Test-HarnessWavFile -Path $lrFile -EnergyRatioDb (& $cc 'L/R' -0.5 0.5)).Status -eq 'FAIL')
    & $add 'WAV: a change of level against the reference is measured per channel (B at half A: -6.02 dB)' $true (
        (& $cmp (& $file 'half2.wav' $half) @{ MaxDiffDb = 0; RmsChangeDb = (& $cc 'L' -6.05 -6.0) }).Status -eq 'PASS' -and (& $cmp (& $file 'half3.wav' $half) @{ MaxDiffDb = 0; RmsChangeDb = (& $cc 'L' -0.5 0.5) }).Status -eq 'FAIL')
    $inf = [double[]]$base.Clone(); $inf[10] = [double]::PositiveInfinity; $inf[11] = [double]::NaN
    $inff = Test-HarnessWavFile -Path (& $file 'inf.wav' $inf)
    & $add 'WAV: a render on its own with Inf and NaN is FAIL, both counted' $true ($inff.Status -eq 'FAIL' -and $inff.Detail -like '*nonfinite=2 * nan=1 inf=1; failed: NaN or Inf*')
    $infRms = Test-HarnessWavFile -Path (& $file 'inf-rms.wav' $inf) -RmsDb (& $cc 'L' -400 24)
    & $add 'WAV: the RMS of a channel leaves out its NaN and Inf samples (they only fail the render for being there)' $false (
        $infRms.Detail -cmatch ' rms=-?\d+\.\d\d,-?\d+\.\d\d nan=1 inf=1; failed: NaN or Inf samples present$')
    # The test signal is deterministic: the same seed gives the same bytes
    $s1 = Join-Path $Tmp 'sig1.wav'; $s2 = Join-Path $Tmp 'sig2.wav'; $s3 = Join-Path $Tmp 'sig3.wav'
    New-HarnessSignalFile -Path $s1 -Seconds 0.2 -Seed 7; New-HarnessSignalFile -Path $s2 -Seconds 0.2 -Seed 7; New-HarnessSignalFile -Path $s3 -Seconds 0.2 -Seed 8
    & $add 'signal: the same seed gives the same file, another seed another one' $false ((Get-FileHash $s1).Hash -ceq (Get-FileHash $s2).Hash -and (Get-FileHash $s1).Hash -cne (Get-FileHash $s3).Hash)
    # A residual that is only reported (maxDiffDb "report"): measured and written down, never judged
    $rep = { param([hashtable]$Set, [hashtable]$Criteria = @{}) Get-HarnessCompareVerdict -Facts (New-Facts $Set) -ReportResidual @Criteria }
    $v1 = & $rep @{}
    & $add 'report verdict: bit-identical renders are PASS: the fixed facts, then "reported: bit-identical"' $false ($v1.Status -ceq 'PASS' -and $v1.Detail -cmatch '^identical=yes lag=0 maxdiff=-inf head=-inf frames=96000/96000 .*; reported: bit-identical$')
    $drifted = @{ Identical = $false; MaxDiff = [Math]::Pow(2, -10); HeadDiff = [Math]::Pow(2, -10); FirstDiff = 100; MaxDiffFrame = 100; PairCount = 192000; ResidualSumSq = 1e-6; SignalSumSq = 1.0 }
    $v2 = & $rep $drifted
    & $add "report verdict: renders that differ are PASS; the residual, its RMS against the reference, the lags, where it is largest and where it starts are reported ($($v2.Detail))" $false (
        $v2.Status -ceq 'PASS' -and $v2.Detail -cmatch '^identical=no lag=0 maxdiff=-60\.21 head=-60\.21 ' -and
        $v2.Detail.EndsWith('; reported: not bit-identical, residual -60.21 dBFS (rms -60.00 dB against the reference) measured at lag 0 (expected), best lag 0, largest at 0.002083 s, first difference at frame 100'))
    $v3 = & $rep @{ Identical = $false; BestLag = 5; MaxDiff = 0.01 }
    $r3 = Get-HarnessResidualFacts -Facts (New-Facts @{ Identical = $false; BestLag = 5; MaxDiff = 0.01 }) -Reported
    & $add 'report verdict: a best lag other than the expected one is reported, not judged; lag= of the line is the best lag, the lag of the residual facts the one it was measured at' $false (
        $v3.Status -ceq 'PASS' -and $v3.Detail -cmatch '^identical=no lag=5 ' -and $v3.Detail -clike '*measured at lag 0 (expected), best lag 5*' -and $v3.Detail -cnotlike '*lag is 5*' -and $r3['lag'] -eq 0 -and $r3['bestLag'] -eq 5)
    $v4 = & $rep @{ Identical = $false; MaxDiff = 0.01; NanB = 1; NonFiniteB = 1 }
    & $add 'report verdict: NaN or Inf is FAIL' $true ($v4.Status -ceq 'FAIL' -and $v4.Detail -clike '*; reported: not bit-identical, *; failed: NaN or Inf samples present')
    $v5 = & $rep @{ Identical = $false; Comparable = $false; RateB = 44100; MaxDiff = [double]::NaN; HeadDiff = [double]::NaN }
    & $add 'report verdict: renders that cannot be compared are FAIL' $true ($v5.Status -ceq 'FAIL' -and $v5.Detail -clike '*; failed: sample rate or channel count differ, the renders cannot be compared')
    $v6 = & $rep @{ Identical = $false; FramesB = 95999 }
    & $add "report verdict: frame counts that differ are FAIL (one of the two renders is broken) ($($v6.Detail))" $true (
        $v6.Status -ceq 'FAIL' -and $v6.Detail.EndsWith('; reported: not bit-identical, residual -inf dBFS measured at lag 0 (expected), best lag 0; failed: frame counts differ'))
    $v7 = & $rep @{ FramesA = 0; FramesB = 0 }
    & $add 'report verdict: a render without frames is INCOMPLETE first, with the text of a judged comparison' $true ($v7.Status -ceq 'INCOMPLETE' -and $v7.Detail -ceq (Get-HarnessCompareVerdict -Facts (New-Facts @{ FramesA = 0; FramesB = 0 })).Detail)
    $v8 = & $rep @{ Identical = $false; MaxDiff = [double]::NaN; HeadDiff = [double]::NaN }
    $v8n = & $rep @{ Identical = $false; MaxDiff = [double]::NaN; HeadDiff = [double]::NaN; NanB = 4; NonFiniteB = 4 }
    & $add "report verdict: no residual measured (no overlapping finite samples) is INCOMPLETE; with NaN as well FAIL wins ($($v8.Detail))" $true (
        $v8.Status -ceq 'INCOMPLETE' -and $v8.Detail.EndsWith('; reported: not bit-identical, best lag 0; incomplete: no residual was measured (no overlapping finite samples)') -and $v8n.Status -ceq 'FAIL')
    & $add 'report verdict: a peak above peakMaxDb and a level change outside rmsChangeDb are still FAIL' $true (
        (& $rep @{ PeakB = 1.5 } @{ PeakMaxDb = 0 }).Status -ceq 'FAIL' -and (Get-HarnessCompareVerdict -Facts $lv -ReportResidual -RmsChangeDb (& $cc 'R' -6.1 -5.9)).Detail -clike '*; reported: *; failed: rms change R 0.00 dB outside*')
    & $add 'report verdict: to report and to judge a limit at once is a programming error: it throws' $true ($(try { $null = Get-HarnessCompareVerdict -Facts (New-Facts) -ReportResidual -MaxDiffDb -120; $false } catch { $_.Exception.Message -clike '*exclude each other*' }))
    $rf = Get-HarnessResidualFacts -Facts (New-Facts) -Reported
    & $add "residual facts: identical renders: maxDiff 0 and every value that cannot be given an explicit null, in the documented order ($(@($rf.get_Keys()) -join ','))" $true (
        (@($rf.get_Keys()) -join ',') -ceq 'reported,identical,lag,bestLag,maxDiff,residualDb,residualRmsDb,maxDiffFrame,maxDiffSeconds,firstDiffFrame,frames,referenceFrames' -and
        $rf['reported'] -eq $true -and $rf['identical'] -eq $true -and $rf['lag'] -eq 0 -and $rf['bestLag'] -eq 0 -and $rf['maxDiff'] -eq 0 -and $null -eq $rf['residualDb'] -and $null -eq $rf['residualRmsDb'] -and
        $null -eq $rf['maxDiffFrame'] -and $null -eq $rf['maxDiffSeconds'] -and $null -eq $rf['firstDiffFrame'] -and $rf['frames'] -eq 96000 -and $rf['referenceFrames'] -eq 96000)
    $rd = Get-HarnessResidualFacts -Facts (New-Facts $drifted)
    & $add 'residual facts: renders that differ: the residual in dBFS and against the reference to 6 decimals, where it is largest (frame and seconds), where it starts' $false (
        $rd['reported'] -eq $false -and $rd['maxDiff'] -eq [Math]::Pow(2, -10) -and $rd['residualDb'] -eq -60.205999 -and $rd['residualRmsDb'] -eq -60.0 -and $rd['maxDiffFrame'] -eq 100 -and
        $rd['maxDiffSeconds'] -eq 0.002083 -and $rd['firstDiffFrame'] -eq 100)
    $rn = Get-HarnessResidualFacts -Facts (New-Facts @{ Identical = $false; MaxDiff = [double]::NaN })
    $rc = Get-HarnessResidualFacts -Facts (New-Facts @{ Identical = $false; Comparable = $false; RateB = 44100; MaxDiff = [double]::NaN })
    $nanFree = @(@($rf, $rd, $rn, $rc) | Where-Object { (ConvertTo-HarnessJsonText -Value $_) -clike '*NaN*' }).Count -eq 0
    & $add 'residual facts: nothing measured gives maxDiff null, renders that cannot be compared bestLag null; their JSON has null, never "NaN"' $true (
        $rn.Contains('maxDiff') -and $null -eq $rn['maxDiff'] -and $null -eq $rn['residualDb'] -and $rc.Contains('bestLag') -and $null -eq $rc['bestLag'] -and $null -eq $rc['maxDiff'] -and $nanFree -and
        (ConvertTo-HarnessJsonText -Value $rn) -clike '*"maxDiff":null*' -and (ConvertTo-HarnessJsonText -Value $rc) -clike '*"bestLag":null*')
    # The C# comparer on samples in memory: the first and the largest difference are frames of the reference
    $mem = { param([double[]]$SampleList) $w = [HarnessWavData]::new(); $w.Rate = 48000; $w.Channels = 1; $w.Frames = $SampleList.Length; $w.Format = 'float32'; $w.Samples = $SampleList; $w }
    $va = [double[]](1..20 | ForEach-Object { $_ / 32.0 })
    $vb = [double[]]$va.Clone(); $vb[7] += 0.5
    $vl = [double[]]::new(20); [Array]::Copy($va, 0, $vl, 1, 19); $vl[8] += 0.5
    $f0 = [HarnessWav]::Compare((& $mem $va), (& $mem $vb), 0, 2, 0)
    $f1 = [HarnessWav]::Compare((& $mem $va), (& $mem $vl), 1, 2, 0)
    $fi = [HarnessWav]::Compare((& $mem $va), (& $mem $va), 0, 2, 0)
    $sumSq = 0.0; foreach ($x in $va) { $sumSq += $x * $x }
    & $add "comparer: the first and the largest difference are frames of the reference at the expected lag, over the finite pairs; identical renders have none ($($f0.FirstDiff), $($f1.FirstDiff), $($fi.FirstDiff))" $true (
        $f0.FirstDiff -eq 7 -and $f0.MaxDiffFrame -eq 7 -and $f0.PairCount -eq 20 -and $f0.ResidualSumSq -eq 0.25 -and $f0.SignalSumSq -eq $sumSq -and
        $f1.FirstDiff -eq 7 -and $f1.MaxDiffFrame -eq 7 -and $f1.PairCount -eq 19 -and $f1.ResidualSumSq -eq 0.25 -and
        $fi.FirstDiff -eq -1 -and $fi.MaxDiffFrame -eq -1 -and $fi.ResidualSumSq -eq 0 -and $fi.PairCount -eq 20)
    # The level at the end of a render: only the last frames are read
    $endSamples = [double[]]::new(9600); $endSamples[10] = 0.75; $endSamples[9000] = -0.25; $endSamples[9599] = 0.125
    $endFile = & $file 'end-peak.wav' $endSamples 'float32' 48000 1
    $quietEnd = [double[]]::new(9600); $quietEnd[10] = 0.5
    & $add 'end level: the peak of the last 100 ms in dBFS, 6 decimals; the whole file when it is shorter; null when that end is silent or the file cannot be read' $true (
        (Get-HarnessEndPeakDb $endFile) -eq [Math]::Round(20 * [Math]::Log10(0.25), 6) -and (Get-HarnessEndPeakDb $endFile 1) -eq [Math]::Round(20 * [Math]::Log10(0.75), 6) -and
        $null -eq (Get-HarnessEndPeakDb (& $file 'quiet-end.wav' $quietEnd 'float32' 48000 1)) -and $null -eq (Get-HarnessEndPeakDb (Join-Path $Tmp 'none.wav')) -and $null -eq (Get-HarnessEndPeakDb $badWav))
    # The residual a comparison returns, and the comparison facts of a row built from it
    $missingB = Compare-HarnessWavFiles -A $a -B (Join-Path $Tmp 'none.wav') -ReportResidual
    $onItsOwn = Test-HarnessWavFile -Path $a
    $judgedSame = & $cmp $same
    $earlyFacts = New-HarnessComparisonFacts 'repeat' $missingB @()
    & $add 'comparison: a file that is missing gives Residual null and the comparison facts master null; a render judged on its own has Residual null; a judged comparison has its residual, not reported' $true (
        $missingB.Status -ceq 'INCOMPLETE' -and $missingB.PSObject.Properties['Residual'] -and $null -eq $missingB.Residual -and $earlyFacts.Contains('master') -and $null -eq $earlyFacts['master'] -and
        @($earlyFacts['stems']).Count -eq 0 -and $onItsOwn.PSObject.Properties['Residual'] -and $null -eq $onItsOwn.Residual -and $judgedSame.Residual['reported'] -eq $false -and $judgedSame.Residual['identical'] -eq $true)
    $stemList = @([pscustomobject]@{ Track = 'A'; Compare = 'none'; Result = $onItsOwn }, [pscustomobject]@{ Track = 'B'; Compare = 'reference'; Result = $judgedSame }, [pscustomobject]@{ Track = 'C'; Compare = 'reference'; Result = $missingB })
    $withStems = New-HarnessComparisonFacts 'dry' $judgedSame $stemList
    & $add 'comparison: only stems compared with the reference are listed, each with its track first; a stem whose comparison returned early has its track only' $true (
        $withStems['against'] -ceq 'dry' -and $withStems['master']['identical'] -eq $true -and (@($withStems['stems'] | ForEach-Object { $_['track'] }) -join ',') -ceq 'B,C' -and
        (@(@($withStems['stems'][0].get_Keys())[0..1]) -join ',') -ceq 'track,reported' -and @($withStems['stems'][1].get_Keys()).Count -eq 1)
    # Only the exact word: criteria built by hand (an extension's Judge) are not validated
    $wordCtx = [pscustomobject]@{ Limits = [pscustomobject]@{ lagSearch = 64; headSeconds = 2 } }
    $later = & $file 'later.wav' $shift
    $judgeWord = {
        param($MaxDiffWord)
        $wordCriteria = [pscustomobject]@{ maxDiffDb = $MaxDiffWord; lag = 0; peakMaxDb = $null; notSilent = $false; rmsDb = $null; energyRatioDb = $null; rmsChangeDb = $null }
        try { (Invoke-HarnessCompare $wordCtx $wordCriteria $a $later).Status } catch { 'INCOMPLETE' } # a scenario that throws is INCOMPLETE
    }
    $words = @(@('report', 'Report', 'reported', '12') | ForEach-Object { & $judgeWord $_ })
    & $add "comparison: only the exact word report means a residual that is only reported: Report, reported and 12 on renders a sample apart are never PASS ($($words -join ', '))" $true (($words -join ',') -ceq 'PASS,INCOMPLETE,INCOMPLETE,FAIL')
    $cases
}

function Get-VerdictCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $suiteModule = Get-Module Suite
    $readEntries = { param($Data) & $suiteModule { param($InputOutcome) Get-HarnessRerunEntries $InputOutcome } $Data }
    $simRound = @{
        index = 1; moduleCheck = @{ status = 'PASS' }; defaultCfgDir = @{ changed = @(); unreadable = @() }
        UnreportedProcesses = 0; stillRunning = $false
        scenarios = @(
            @{ id = 'a'; kind = 'render'; status = 'FAIL' }, @{ id = 'b'; kind = 'device'; status = 'PASS' },
            @{ id = 'neg-timeout'; kind = 'hang'; status = 'PASS' }, @{ id = 'learn-2'; kind = 'learn'; status = 'FAIL' },
            @{ id = 'round-error'; kind = 'internal'; status = 'INCOMPLETE' },
            @{ id = 'params'; kind = 'params'; status = 'PASS' }, @{ id = 'classes'; kind = 'classes'; status = 'PASS' }
        )
    }
    foreach ($auxiliary in $simRound.scenarios[3..6]) { $auxiliary | Add-Member -NotePropertyName AuxiliaryRow -NotePropertyValue $true }
    $simOutcome = @{ startedUtc = '2026-01-01T00:00:00Z'; selection = @{ scenarios = @('a', 'b', 'neg-timeout'); repeat = 1 }; runs = @($simRound) }
    $reduced = @(& $readEntries $simOutcome)
    & $add 'rerun status: a failed row leaves its green neighbour PASS' $false ($reduced[0].status -ceq 'FAIL' -and $reduced[1].status -ceq 'PASS')
    & $add 'rerun status: built-in negatives are recorded and auxiliary rows are omitted' $false (($reduced.id -join ',') -ceq 'a,b,neg-timeout')
    $simOutcome.selection.scenarios += 'missing', 'learn-2'
    & $add 'rerun status: a numbered learn row cannot stand in for a configured scenario of the same id' $true (
        @(& $readEntries $simOutcome)[4].status -ceq 'INCOMPLETE')
    & $add 'rerun status: a missing row is INCOMPLETE' $true (@(& $readEntries $simOutcome)[3].status -ceq 'INCOMPLETE')
    $simOutcome.selection.repeat = 2
    $reduced = @(& $readEntries $simOutcome)
    & $add 'rerun status: a missing requested round is INCOMPLETE' $true ($reduced[1].status -ceq 'INCOMPLETE')
    $secondRound = $simRound.Clone()
    $secondRound.index = 2
    $secondRound.scenarios = @(@{ id = 'a'; kind = 'render'; status = 'PASS' }, @{ id = 'b'; kind = 'device'; status = 'FAIL' })
    $simOutcome.runs += $secondRound
    $reduced = @(& $readEntries $simOutcome)
    & $add 'rerun status: the worst result from either round wins' $true ($reduced[0].status -ceq 'FAIL' -and $reduced[1].status -ceq 'FAIL')
    $simOutcome.runs = @($simRound); $simOutcome.selection.repeat = 1
    $simRound.moduleCheck.status = 'INCOMPLETE'
    & $add 'rerun status: an incomplete module check taints a passing row' $true (@(& $readEntries $simOutcome)[1].status -ceq 'INCOMPLETE')
    $simRound.moduleCheck.status = 'PASS'
    foreach ($fact in @(
        @{ Name = 'a changed default directory'; Key = 'changed'; Value = @('change'); Expected = 'FAIL' },
        @{ Name = 'an unreadable default directory'; Key = 'unreadable'; Value = @('.'); Expected = 'INCOMPLETE' },
        @{ Name = 'a residual process'; Key = 'UnreportedProcesses'; Value = 1; Expected = 'FAIL' },
        @{ Name = 'stillRunning'; Key = 'stillRunning'; Value = $true; Expected = 'INCOMPLETE' }
    )) {
        $target = ($fact.Key -cin 'changed', 'unreadable') ? $simRound.defaultCfgDir : $simRound
        $oldFact = $target[$fact.Key]; $target[$fact.Key] = $fact.Value
        & $add "rerun status: $($fact.Name) taints a passing row" $true (@(& $readEntries $simOutcome)[1].status -ceq $fact.Expected)
        $target[$fact.Key] = $oldFact
    }
    # Exercise the record on the test's own scratch directory with an already-pinned directory supplied by a stand-in.
    $recordRoot = Join-Path $Tmp 'rerun-record'
    $null = New-Item -ItemType Directory -Path $recordRoot
    $pretendPinned = { $recordRoot }.GetNewClosure()
    $recordConfig = Join-Path $Tmp 'record-config.json'
    $simOutcome.config = 'fixture'; $simOutcome.listing = $null; $simOutcome.verdict = 'FAIL'
    $simOutcome.selection.scenarios = @('a', 'b', 'neg-timeout')
    Invoke-WithModuleStub Save-HarnessRerunState Get-HarnessPinnedCfgDir $pretendPinned {
        Invoke-WithModuleStub Install-HarnessPlugins Get-HarnessPinnedCfgDir $pretendPinned {
            $recordKey = & $suiteModule { param($Candidate) Get-HarnessRerunKey $Candidate } $recordConfig
            $savedLocation = Get-Location
            $relativeRecordKey = try {
                Set-Location -LiteralPath (Split-Path -Parent $recordConfig)
                & $suiteModule { param($Candidate) Get-HarnessRerunKey $Candidate } (Split-Path -Leaf $recordConfig)
            } finally { Set-Location -LiteralPath $savedLocation.Path }
            & $add 'rerun state fixture: Get-HarnessRerunKey resolves a relative name against PowerShell location' $false (
                $relativeRecordKey -ceq $recordKey)
            $recordFile = Join-Path $recordRoot "Data\reaper-harness\rerun\$recordKey.json"
            $recordConf = [pscustomobject]@{ Scenarios = @([pscustomobject]@{ id = 'a'; kind = 'render' }); Negative = @() }
            & $add 'rerun state fixture: no record is a usage error' $true (Test-Usage {
                & $suiteModule { param($ForConfig, $Candidate) Get-HarnessRerunPick $ForConfig $Candidate } $recordConf $recordConfig
            } '*no earlier run*')
            Save-HarnessRerunState -Outcome $simOutcome -ConfigPath $recordConfig
            $recordBefore = [IO.File]::ReadAllText($recordFile)
            $recordInitial = ConvertFrom-HarnessJson $recordBefore
            & $add 'rerun state fixture: builds the expected path, writes sorted path-free JSON and leaves no temporary file' $false (
                ($recordInitial.scenarios.id -join ',') -ceq 'a,b,neg-timeout' -and
                ($recordInitial.scenarios.status -join ',') -ceq 'FAIL,PASS,PASS' -and $recordBefore -notmatch '[a-z]:[\\/]' -and
                @(Get-ChildItem -LiteralPath (Split-Path -Parent $recordFile) -Filter '*.tmp').Count -eq 0 -and
                [IO.File]::ReadAllBytes($recordFile)[0] -eq 123)
            $usableIds = @(& $suiteModule { param($ForConfig, $Candidate) Get-HarnessRerunPick $ForConfig $Candidate } $recordConf $recordConfig)
            & $add 'rerun state fixture: a written record can be read and yields the failed id' $false (($usableIds -join ',') -ceq 'a')
            $simOutcome.verdict = 'SKIPPED'
            Save-HarnessRerunState -Outcome $simOutcome -ConfigPath $recordConfig
            & $add 'rerun state fixture: SKIPPED preserves the file byte for byte' $false ([IO.File]::ReadAllText($recordFile) -ceq $recordBefore)
            $simOutcome.verdict = 'PASS'; $simOutcome.listing = @{ kind = 'classes' }
            Save-HarnessRerunState -Outcome $simOutcome -ConfigPath $recordConfig
            & $add 'rerun state fixture: a completed listing leaves the record untouched' $false ([IO.File]::ReadAllText($recordFile) -ceq $recordBefore)
            $earlyListing = @{ listing = $null; selection = $null; verdict = 'INCOMPLETE'; config = 'fixture'; runs = @() }
            [IO.File]::AppendAllText($recordFile, "`n")
            $recordBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($recordFile))
            Save-HarnessRerunState -Outcome $earlyListing -ConfigPath $recordConfig
            & $add 'rerun state fixture: an early listing preserves a valid record byte for byte' $false (
                $(try { [string]::Equals($recordBytes, [Convert]::ToBase64String([IO.File]::ReadAllBytes($recordFile)), [StringComparison]::Ordinal) } catch { $false }))
            $simOutcome.listing = $null; $simOutcome.selection.scenarios = @('a'); $simRound.scenarios[0].status = 'PASS'
            Save-HarnessRerunState -Outcome $simOutcome -ConfigPath $recordConfig
            $recordAfter = ConvertFrom-HarnessJson ([IO.File]::ReadAllText($recordFile))
            & $add 'rerun state fixture: updating one id keeps untouched ids and makes a fixed failure pass' $false (
                ($recordAfter.scenarios.id -join ',') -ceq 'a,b,neg-timeout' -and ($recordAfter.scenarios.status -join ',') -ceq 'PASS,PASS,PASS')
            $recordDiagnostic = @(Invoke-WithModuleStub Save-HarnessRerunState Get-HarnessPrivateSubdir { throw 'simulated write failure' } {
                Save-HarnessRerunState -Outcome $simOutcome -ConfigPath $recordConfig
            } 6>&1)
            & $add 'rerun state fixture: a failed write removes the stale record and returns only a console diagnostic' $true (
                -not (Test-Path -LiteralPath $recordFile) -and $recordDiagnostic.Count -eq 1 -and
                "$($recordDiagnostic[0])" -clike '*statuses could not be recorded*old record was removed*')
            $softHyphenMark = [char]0xAD
            [IO.File]::WriteAllText($recordFile, "{`"schema`":1,`"config`":`"fixture`",`"updatedUtc`":`"2026-01-01T00:00:00Z`",`"scenarios`":[{`"id`":`"a`",`"status`":`"FA${softHyphenMark}IL`",`"startedUtc`":`"2026-01-01T00:00:00Z`"}]}")
            & $add 'rerun state fixture: a status containing a soft hyphen is rejected as a corrupt record' $true (
                Test-Usage { & $suiteModule { param($ForConfig, $Candidate) Get-HarnessRerunPick $ForConfig $Candidate } $recordConf $recordConfig } '*run once without -Rerun*')
            $recordBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($recordFile))
            Save-HarnessRerunState -Outcome $earlyListing -ConfigPath $recordConfig
            & $add 'rerun state fixture: an early listing preserves a corrupt record byte for byte' $false (
                $(try { [string]::Equals($recordBytes, [Convert]::ToBase64String([IO.File]::ReadAllBytes($recordFile)), [StringComparison]::Ordinal) } catch { $false }))
        }
    }
    & $add 'summary: INCOMPLETE is not PASS' $true ((Get-HarnessWorstStatus @('PASS', 'INCOMPLETE')) -eq 'INCOMPLETE')
    & $add 'summary: FAIL beats INCOMPLETE' $true ((Get-HarnessWorstStatus @('INCOMPLETE', 'FAIL', 'PASS')) -eq 'FAIL')
    & $add 'summary: only all SKIPPED is SKIPPED; mixed with PASS it is INCOMPLETE' $false ((Get-HarnessWorstStatus @('SKIPPED', 'SKIPPED')) -eq 'SKIPPED' -and (Get-HarnessWorstStatus @('PASS', 'SKIPPED')) -eq 'INCOMPLETE')
    & $add 'summary: an empty list (nothing ran) is never PASS' $true ((Get-HarnessWorstStatus @()) -eq 'INCOMPLETE' -and (Get-HarnessWorstStatus $null) -eq 'INCOMPLETE')
    & $add 'round: a round without any rows is not PASS' $true ((Get-HarnessRunVerdict -RowStatuses @() -CfgChanged $false -Residual 0) -eq 'INCOMPLETE')
    & $add 'round: all rows green but the default resource directory changed is FAIL' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS', 'PASS') -CfgChanged $true -Residual 0) -eq 'FAIL')
    & $add 'round: all rows green but a process of this round left after it is FAIL' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS') -CfgChanged $false -Residual 1) -eq 'FAIL')
    & $add 'round: all green, directory unchanged, nothing left: PASS' $false ((Get-HarnessRunVerdict -RowStatuses @('PASS', 'PASS') -CfgChanged $false -Residual 0) -eq 'PASS')
    & $add 'round: all rows green but the directory could not be listed in full: INCOMPLETE, neither PASS nor FAIL' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS') -CfgUnreadable $true) -ceq 'INCOMPLETE')
    & $add 'round: a change that was seen stays FAIL when something else could not be listed too' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS') -CfgChanged $true -CfgUnreadable $true) -ceq 'FAIL')
    & $add 'round: a FAIL row stays FAIL when the directory could not be listed' $true ((Get-HarnessRunVerdict -RowStatuses @('FAIL') -CfgUnreadable $true) -ceq 'FAIL')
    & $add 'round: all rows green but a process that could not be ended: INCOMPLETE, neither PASS nor FAIL' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS') -StillRunning $true) -ceq 'INCOMPLETE')
    & $add 'round: a FAIL row stays FAIL when a process could not be ended' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS', 'FAIL') -StillRunning $true) -ceq 'FAIL')
    & $add 'round: a process nobody reported stays FAIL next to one that was reported' $true ((Get-HarnessRunVerdict -RowStatuses @('PASS') -Residual 1 -StillRunning $true) -ceq 'FAIL')
    & $add 'rounds: a changed default resource directory stops all further rounds' $true ((Get-HarnessRoundStop -CfgChanged $true) -like '*changed*')
    & $add 'rounds: a default resource directory that could not be listed stops all further rounds' $true ((Get-HarnessRoundStop -CfgUnreadable $true) -like '*could not be listed*')
    & $add 'rounds: a process that could not be ended stops all further rounds' $true ((Get-HarnessRoundStop -StillRunning $true) -like '*could not be ended*')
    & $add 'rounds: a round that broke on an unexpected error stops all further rounds' $true ((Get-HarnessRoundStop -RoundBroke $true) -like '*unexpected error*')
    & $add 'rounds: with none of those the next round runs' $false ((Get-HarnessRoundStop) -ceq '')
    # What was seen to change, next to what could not be read
    $seen = { param([string[]]$Changed, [string[]]$Unreadable) @(Get-HarnessCfgChangesSeen -Changed $Changed -Unreadable $Unreadable) -join '|' }
    & $add 'directory changes: with nothing unreadable every change counts' $true ((& $seen @('changed:a.ini', 'added:b\c', 'removed:d') @()) -ceq 'changed:a.ini|added:b\c|removed:d')
    $cases.Add((Get-WindowsCase 'directory changes: an entry that could not be read and all below it are no change that was seen, in any case of letters' $false { (& $seen @('changed:DATA', 'removed:data\x.ini') @('Data')) -ceq '' }))
    & $add 'directory changes: a change next to an unreadable entry counts, also when its name only starts the same' $true ((& $seen @('changed:Data2\x.ini', 'changed:a.ini') @('Data')) -ceq 'changed:Data2\x.ini|changed:a.ini')
    & $add 'directory changes: when the directory itself could not be read nothing was seen' $false ((& $seen @('removed:a.ini') @('.')) -ceq '')
    # Negative rows need both the outcome and the reason. The outcome alone can be reached without the case running:
    # with the GUI lock busy REAPER is not started, and a watchdog case is INCOMPLETE then too, without any watchdog
    $negs = @{}
    foreach ($neg in (Get-HarnessBuiltinNegatives)) { $negs[$neg.id] = $neg }
    $verdict = { param($id, $observed, $detail) Get-HarnessNegativeVerdict -Expect $negs[$id].expect -ExpectDetail $negs[$id].expectDetail -Observed $observed -Detail $detail }
    $hang = { param($state, $exitCode = 0) $w = Get-HarnessHostFailure ([pscustomobject]@{ Status = $state; Seconds = 8.2; ExitCode = $exitCode; Modal = 'license-nag'; Windows = @('license-nag') }); "$w; the process has ended and the GUI locks are free" } # the shape the hang kind builds
    # A process that could not be ended cannot verify the watchdog cases, even with the "free" text glued on
    $stuckText = Get-HarnessHostFailure ([pscustomobject]@{ Status = 'Timeout'; Seconds = 8.2; ExitCode = $null; Modal = $null; Windows = @(); Pid = 77; StillRunning = $true })
    & $add 'negative verdict: a process the watchdog could not end has its own text and verifies neither watchdog case' $true ($stuckText -like 'the watchdog could not end process 77*' -and (& $verdict 'neg-timeout' 'INCOMPLETE' "$stuckText; the process has ended and the GUI locks are free").Status -ceq 'INCOMPLETE' -and (& $verdict 'neg-killed' 'INCOMPLETE' "$stuckText; the process has ended and the GUI locks are free").Status -ceq 'INCOMPLETE')
    & $add 'negative verdict (built-in): the timeout case is PASS only when ended at the timeout' $false ((& $verdict 'neg-timeout' 'INCOMPLETE' (& $hang 'Timeout')).Status -eq 'PASS')
    & $add 'negative verdict (built-in): the kill case is PASS only when ended at the kill point' $false ((& $verdict 'neg-killed' 'INCOMPLETE' (& $hang 'Killed')).Status -eq 'PASS')
    $busy = & $verdict 'neg-timeout' 'INCOMPLETE' 'the GUI locks were not available in time; REAPER was not started; the watchdog could not be checked'
    & $add 'negative verdict: a busy GUI lock (REAPER never started) is INCOMPLETE too, but cannot make the watchdog case PASS; the row says it was not verified' $true ($busy.Status -eq 'INCOMPLETE' -and $busy.Detail -match 'not verified')
    & $add 'negative verdict: the kill case cannot pass on a busy lock either' $true ((& $verdict 'neg-killed' 'INCOMPLETE' (& $hang 'LockBusy')).Status -eq 'INCOMPLETE')
    & $add 'negative verdict: a watchdog case stuck on a dialog, or REAPER exiting by itself, is INCOMPLETE but not verified' $true (((& $verdict 'neg-timeout' 'INCOMPLETE' (& $hang 'Modal')).Status -eq 'INCOMPLETE') -and ((& $verdict 'neg-timeout' 'INCOMPLETE' (& $hang 'Exited' 3)).Status -eq 'INCOMPLETE') -and ((& $verdict 'neg-killed' 'INCOMPLETE' (& $hang 'Modal')).Status -eq 'INCOMPLETE'))
    & $add 'negative verdict: timeout and kill cannot stand in for each other' $true (((& $verdict 'neg-timeout' 'INCOMPLETE' (& $hang 'Killed')).Status -eq 'INCOMPLETE') -and ((& $verdict 'neg-killed' 'INCOMPLETE' (& $hang 'Timeout')).Status -eq 'INCOMPLETE'))
    & $add 'negative verdict: the 1-sample offset case needs lag=1' $false ((& $verdict 'neg-offset-1-sample' 'FAIL' (Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; BestLag = 1 })).Detail).Status -eq 'PASS')
    & $add 'negative verdict: the 1-sample offset case with a FAIL that has no lag (renders not comparable) is not verified' $true ((& $verdict 'neg-offset-1-sample' 'FAIL' (Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; Comparable = $false })).Detail).Status -eq 'INCOMPLETE')
    & $add 'negative verdict: the -6 dB case needs lag=0 and maxdiff -6.0x' $false ((& $verdict 'neg-track-minus-6db' 'FAIL' (Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; MaxDiff = 0.5 })).Detail).Status -eq 'PASS')
    & $add 'negative verdict: the -6 dB case cannot pass on a lag=1 FAIL' $true ((& $verdict 'neg-track-minus-6db' 'FAIL' (Get-HarnessCompareVerdict -Facts (New-Facts @{ Identical = $false; BestLag = 1 })).Detail).Status -eq 'INCOMPLETE')
    & $add 'negative verdict: observed INCOMPLETE (the case could not run) when FAIL is expected is INCOMPLETE, not FAIL' $true ((& $verdict 'neg-offset-1-sample' 'INCOMPLETE' 'cannot read render A: WAV: no RIFF header').Status -eq 'INCOMPLETE')
    & $add 'negative verdict: what should have turned red did not (observed PASS, expected FAIL) is FAIL' $true ((& $verdict 'neg-offset-1-sample' 'PASS' 'identical=yes lag=0 ').Status -eq 'FAIL')
    # A render with no frames says nothing, so a comparer case cannot pass on one: not PASS, and not FAIL either
    $noFrames = Get-HarnessCompareVerdict -Facts (New-Facts @{ FramesA = 0; FramesB = 0; Identical = $false; BestLag = 1 })
    & $add 'negative verdict: an empty render when the comparer cases expect FAIL is INCOMPLETE, whatever else its facts say' $true ($noFrames.Status -ceq 'INCOMPLETE' -and (& $verdict 'neg-offset-1-sample' $noFrames.Status $noFrames.Detail).Status -ceq 'INCOMPLETE' -and (& $verdict 'neg-track-minus-6db' $noFrames.Status $noFrames.Detail).Status -ceq 'INCOMPLETE')
    $refusal = { param($block) try { $null = & $block; 'NOTHROW' } catch { $_.Exception.Message -replace '\s+', ' ' } } # the shape Invoke-HarnessGuardNegative records
    $msgDefault = & $refusal { Assert-HarnessCfgDir (Get-HarnessDefaultCfgDir) }
    $bareDir = Join-Path $Tmp 'neg-bare'
    $null = New-Item -ItemType Directory -Path $bareDir
    Set-Content -LiteralPath (Join-Path $bareDir 'reaper.ini') -Value '[REAPER]'
    $msgBare = & $refusal { Assert-HarnessCfgDir $bareDir }
    $cases.Add((Get-WindowsCase 'negative verdict (built-in): the missing-sentinel case is PASS only for the sentinel reason; the default-directory reason cannot stand in' $true { ((& $verdict 'neg-sentinel-missing' 'REFUSED' $msgBare).Status -eq 'PASS') -and ((& $verdict 'neg-sentinel-missing' 'REFUSED' $msgDefault).Status -eq 'INCOMPLETE') }))
    $cases.Add((Get-WindowsCase 'negative verdict (built-in): the default-directory case is PASS only for "never touched"; the sentinel reason cannot stand in' $true { ((& $verdict 'neg-default-dir' 'REFUSED' $msgDefault).Status -eq 'PASS') -and ((& $verdict 'neg-default-dir' 'REFUSED' $msgBare).Status -eq 'INCOMPLETE') }))
    & $add 'negative verdict (built-in): the skip-marker case needs the marker reason; a SKIPPED made of other reasons (no reaper.exe) does not count' $true (
        ((& $verdict 'neg-skip-marker' 'SKIPPED' 'launches=0; skip marker present: SKIP (someone is using this machine; REAPER is not started)').Status -eq 'PASS') -and
        ((& $verdict 'neg-skip-marker' 'SKIPPED' 'launches=0; reaper.exe not found').Status -eq 'INCOMPLETE'))
    & $add 'built-in negative cases: all seven are there, each with an expected outcome and a reason regex' $false (@($negs.get_Keys()).Count -eq 7 -and @($negs.get_Values() | Where-Object { -not $_.expect -or -not $_.expectDetail -or -not $_.builtin }).Count -eq 0)
    # Default build label
    $labels = @(1, 2, 3, 4, 5, 6, 9) | ForEach-Object {
        $shas = [ordered]@{}
        for ($k = 1; $k -le $_; $k++) { $shas["p$k"] = ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([byte[]]@($k)))).ToLowerInvariant() }
        Get-HarnessDefaultLabel $shas
    }
    & $add 'build label: up to three plugins, 12 hex digits each joined by -; more plugins fewer digits; above five one hash; always within the label pattern' $false (
        $labels[0] -cmatch '^[0-9a-f]{12}$' -and $labels[1] -cmatch '^[0-9a-f]{12}-[0-9a-f]{12}$' -and $labels[3] -cmatch '^([0-9a-f]{9}-){3}[0-9a-f]{9}$' -and $labels[5] -cmatch '^[0-9a-f]{12}$' -and
        $labels[5] -cne $labels[6] -and @($labels | Where-Object { $_ -cnotmatch '^[0-9A-Za-z._-]{1,40}$' }).Count -eq 0 -and (Get-HarnessDefaultLabel ([ordered]@{})) -ceq 'unknown')
    # What a round counts as left over: a process it started itself, by PID and start time
    $t0 = [DateTime]::new(2026, 11, 2, 1, 0, 0, [DateTimeKind]::Utc)
    $startedRows = @(
        [pscustomobject]@{ Pid = 11; StartUtc = $t0 }, [pscustomobject]@{ Pid = 22; StartUtc = $t0 }, [pscustomobject]@{ Pid = 33; StartUtc = $t0 }, [pscustomobject]@{ Pid = 44; StartUtc = $null }, [pscustomobject]@{ Pid = 55; StartUtc = $null }
    )
    $startOf = { param($id) switch ($id) { 11 { $t0 } 22 { $t0.AddSeconds(30) } 33 { $null } 44 { $t0 } 55 { $null } } }.GetNewClosure()
    $leftIds = @((Get-HarnessOwnProcessesLeft -Started $startedRows -StartOf $startOf) | ForEach-Object { $_.Pid })
    & $add 'left over: a process of this round still alive, same PID and same start time, counts' $true (11 -in $leftIds)
    & $add 'left over: the same PID with another start time is a later process that got the number: it does not count' $false (22 -notin $leftIds)
    & $add 'left over: a PID that is gone does not count, with or without a start time' $false (33 -notin $leftIds -and 55 -notin $leftIds)
    & $add 'left over: a start time that was never read cannot tell it apart, so a live PID counts' $true (44 -in $leftIds)
    & $add 'left over: nothing started, nothing left' $false (@(Get-HarnessOwnProcessesLeft -Started @() -StartOf $startOf).Count -eq 0)
    & $add 'left over: this very process found through the real lookup, with its real start time' $true (@(Get-HarnessOwnProcessesLeft -Started @([pscustomobject]@{ Pid = $PID; StartUtc = (Get-HarnessProcessStartUtc (Get-Process -Id $PID)) })).Count -eq 1)
    $cases
}

# ---------------------------------------------------------------- configuration and schema
function Get-ConfigCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $configFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $extensions = Import-HarnessExtensions (Read-HarnessConfigExtensions $configFile)
    $conf = Read-HarnessConfig -Path $configFile -Kinds $extensions.Kinds
    & $add 'configuration: the fixture configuration is valid; the matrix expands to four scenarios' $false ($conf.Name -eq 'fixture' -and @($conf.Scenarios).Count -eq 23 -and @($conf.Scenarios | Where-Object { $_.id -like 'chain-*-4*' }).Count -eq 4)
    $text = [IO.File]::ReadAllText($configFile)
    $problems = {
        param([scriptblock]$Edit)
        $raw = ConvertFrom-HarnessJson $text
        & $Edit $raw
        @((Test-HarnessConfigData -Raw $raw -Kinds $extensions.Kinds).Problems)
    }
    $scenario = { param($raw, $id) @($raw['scenarios'] | Where-Object { $_['id'] -eq $id })[0] }
    $vary = { param($raw, [object[]]$VariantList) (& $scenario $raw 'chain-repeat')['variants'] = $VariantList }
    $gainVariant = { param([string]$VariantId, $GainFx) [ordered]@{ id = $VariantId; fx = [ordered]@{ gain = $GainFx } } }
    # Probe variables on the VST3 plugin bus (used once in the layouts chain and bus); Value replaces one of them
    $probeOn = { param($c) $c['plugins']['bus']['probe'] = [ordered]@{ EXAMPLE_PROBE_SCRIPT = [ordered]@{ file = 'probe/take1.json' }; EXAMPLE_PROBE_OUT = [ordered]@{ dir = $true } } }
    $probeVar = { param($c, [string]$VarName, $Value) & $probeOn $c; $c['plugins']['bus']['probe'][$VarName] = $Value }
    $probeFile = [ordered]@{ file = 'probe/take1.json' }
    $deniedProbe = { param([string]$VarName, [string]$Reason) "config.plugins.bus.probe.${VarName}: '$VarName' $Reason; a probe variable may not set it" }
    $byPrefix = 'which REAPER, what it loads, WebView2, a runtime or the harness reads'
    $tagMutations = @(
        @{ Name = 'a string'; Value = 'quick' }
        @{ Name = 'an empty array'; Value = @() }
        @{ Name = 'duplicates'; Value = @('quick', 'quick') }
        @{ Name = 'uppercase'; Value = @('Quick') }
        @{ Name = 'a space'; Value = @('quick test') }
        @{ Name = '33 characters'; Value = @('x' * 33) }
        @{ Name = '17 tags'; Value = @(1..17 | ForEach-Object { "tag$_" }) }
    )
    $mutations = @(
        @{ L = 'an unknown key at the top'; E = { param($c) $c['surprise'] = 1 }; M = "unknown key 'surprise'" }
        @{ L = 'an unknown key in a scenario'; E = { param($c) (& $scenario $c 'bus')['speed'] = 2 }; M = "unknown key 'speed'" }
        @{ L = 'a configuration without any plugin (a run would have no binary to prove)'; E = { param($c) $c['plugins'] = [ordered]@{} }; M = 'config.plugins: needs at least 1 entry' }
        @{ L = 'schema 2'; E = { param($c) $c['schema'] = 2 }; M = 'schema' }
        @{ L = 'a string where a number belongs'; E = { param($c) $c['signal']['seconds'] = 'long' }; M = 'seconds' }
        @{ L = 'a sample rate out of range'; E = { param($c) (& $scenario $c 'bus')['sr'] = 100 }; M = 'sr' }
        @{ L = 'a scenario id that breaks the pattern'; E = { param($c) (& $scenario $c 'bus')['id'] = 'Bus Two' }; M = 'id' }
        @{ L = 'two scenarios with the same id'; E = { param($c) (& $scenario $c 'bus-device')['id'] = 'bus' }; M = 'used twice' }
        @{ L = 'a scenario naming a layout that does not exist'; E = { param($c) (& $scenario $c 'bus')['layout'] = 'nowhere' }; M = 'nowhere' }
        @{ L = 'a layout naming a plugin that does not exist'; E = { param($c) $c['layouts']['chain']['tracks'][0]['fx'][0]['plugin'] = 'ghost' }; M = 'ghost' }
        @{ L = 'a track whose parent is not a folder track'; E = { param($c) $c['layouts']['bus']['tracks'][2]['parent'] = 'Vox 1' }; M = 'folder' }
        @{ L = 'an unknown kind'; E = { param($c) (& $scenario $c 'bus')['kind'] = 'nope' }; M = 'nope' }
        @{ L = 'the internal kind hang in a configuration'; E = { param($c) $c['negative'][0]['kind'] = 'hang' }; M = 'hang' }
        @{ L = 'a negative case without expectDetail'; E = { param($c) $c['negative'][0].Remove('expectDetail') }; M = 'expectDetail' }
        @{ L = 'a negative case whose expectDetail is not a valid regex'; E = { param($c) $c['negative'][0]['expectDetail'] = '(' }; M = 'expectDetail' }
        @{ L = 'a negative case with an empty expectDetail (it would match any reason)'; E = { param($c) $c['negative'][0]['expectDetail'] = '' }; M = 'expectDetail' }
        @{ L = 'a negative case whose expectDetail is .* (it matches the empty text, so any reason)'; E = { param($c) $c['negative'][0]['expectDetail'] = '.*' }; M = 'empty text' }
        @{ L = 'a negative case whose expectDetail is ^ (it matches the empty text, so any reason)'; E = { param($c) $c['negative'][0]['expectDetail'] = '^' }; M = 'empty text' }
        @{ L = 'an unknown expected outcome'; E = { param($c) $c['negative'][0]['expect'] = 'MAYBE' }; M = 'expect' }
        @{ L = 'a matrix in a negative case'; E = { param($c) $c['negative'][0]['matrix'] = [ordered]@{ sr = @(48000) } }; M = 'matrix' }
        @{ L = 'an axis both in the matrix and given directly'; E = { param($c) (& $scenario $c 'chain')['sr'] = 48000 }; M = 'both directly and in matrix' }
        @{ L = 'a negative id that clashes with a built-in one'; E = { param($c) $c['negative'][0]['id'] = 'neg-timeout' }; M = 'neg-timeout' }
        @{ L = 'an extension kind with a bad field (its own Validate)'; E = { param($c) (& $scenario $c 'ext-count')['count'] = 99 }; M = 'count' }
        @{ L = 'a state with both a template and a state file'; E = { param($c) $c['plugins']['gain']['states']['loud']['template'] = 'states/template.rpp' }; M = 'must be { template, track, fx } or { stateFile }' }
        @{ L = 'a template state without the FX number'; E = { param($c) $c['plugins']['gain']['states']['quiet'].Remove('fx') }; M = "states.quiet: missing 'fx'" }
        @{ L = 'an FX naming a state its plugin does not have'; E = { param($c) $c['layouts']['states']['tracks'][0]['fx'][0]['state'] = 'nope' }; M = "has no state 'nope'" }
        @{ L = 'states on a JSFX'; E = { param($c) $c['plugins']['delay']['states'] = [ordered]@{ x = [ordered]@{ stateFile = 'states/loud.RfxChain' } } }; M = 'states are only for VST3 plugins' }
        @{ L = 'a plugin with both a bundle and a JSFX'; E = { param($c) $c['plugins']['delay']['bundle'] = 'Other.vst3' }; M = 'needs exactly one of bundle' }
        @{ L = 'a plugin with neither a bundle nor a JSFX'; E = { param($c) $c['plugins']['bus'].Remove('bundle') }; M = 'needs exactly one of bundle' }
        @{ L = 'an unknown JSFX'; E = { param($c) $c['plugins']['delay']['jsfx'] = 'other-delay' }; M = 'plugins.delay.jsfx' }
        @{ L = 'a class without its cid'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = 'Fixture Bus'; vendor = 'Fixture Audio' } }; M = "config.plugins.bus.class: missing 'cid'" }
        @{ L = 'a class without its name'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = "config.plugins.bus.class: missing 'name'" }
        @{ L = 'a class without its vendor'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = 'Fixture Bus'; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = "config.plugins.bus.class: missing 'vendor'" }
        @{ L = 'a class ID of 31 hex digits'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = 'Fixture Bus'; vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDE' } }; M = 'config.plugins.bus.class.cid:' }
        @{ L = 'a class ID with a character that is not hex'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = 'Fixture Bus'; vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDEG' } }; M = 'config.plugins.bus.class.cid:' }
        @{ L = 'a class name with a control character'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = "Fixture`tBus"; vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = 'config.plugins.bus.class.name:' }
        @{ L = 'a class vendor with a C1 control character'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = 'Fixture Bus'; vendor = "Fixture$([char]0x85)Audio"; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = 'config.plugins.bus.class.vendor:' }
        @{ L = 'an empty class name'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = ''; vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = 'config.plugins.bus.class.name:' }
        @{ L = 'a class name of 121 characters'; E = { param($c) $c['plugins']['bus']['class'] = [ordered]@{ name = ('n' * 121); vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = 'config.plugins.bus.class.name:' }
        @{ L = 'a class on a JSFX'; E = { param($c) $c['plugins']['delay']['class'] = [ordered]@{ name = 'Delay'; vendor = 'Fixture Audio'; cid = '0123456789ABCDEF0123456789ABCDEF' } }; M = 'config.plugins.delay: class and resources are only for VST3 plugins' }
        @{ L = 'resources on a JSFX'; E = { param($c) $c['plugins']['delay']['resources'] = @('skin') }; M = 'config.plugins.delay: class and resources are only for VST3 plugins' }
        @{ L = 'a resource name with a backslash'; E = { param($c) $c['plugins']['bus']['resources'] = @('skin\dark') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'a resource name with a slash'; E = { param($c) $c['plugins']['bus']['resources'] = @('ok', 'skin/dark') }; M = 'config.plugins.bus.resources[1]:' }
        @{ L = 'the resource name ..'; E = { param($c) $c['plugins']['bus']['resources'] = @('..') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'the resource name .'; E = { param($c) $c['plugins']['bus']['resources'] = @('.') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'an empty resource name'; E = { param($c) $c['plugins']['bus']['resources'] = @('') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'a resource name of 121 characters'; E = { param($c) $c['plugins']['bus']['resources'] = @('r' * 121) }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'a resource name ending in a dot (Windows reads Helper.dll. as Helper.dll)'; E = { param($c) $c['plugins']['bus']['resources'] = @('skin', 'Helper.dll.') }; M = 'config.plugins.bus.resources[1]:' }
        @{ L = 'a resource name ending in a space'; E = { param($c) $c['plugins']['bus']['resources'] = @('Helper.dll ') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'a resource name of dots only (Windows reads ... as the directory itself)'; E = { param($c) $c['plugins']['bus']['resources'] = @('...') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'a resource name of a dot and a space'; E = { param($c) $c['plugins']['bus']['resources'] = @('. ') }; M = 'config.plugins.bus.resources[0]:' }
        @{ L = 'a resource that is the bundle of a plugin (case aside)'; E = { param($c) $c['plugins']['bus']['resources'] = @('fixture gain.VST3') }; M = "config.plugins.bus.resources: 'fixture gain.VST3' is the bundle of a plugin" }
        @{ L = 'a resource that is its own bundle'; E = { param($c) $c['plugins']['bus']['resources'] = @('Fixture Bus.vst3') }; M = "config.plugins.bus.resources: 'Fixture Bus.vst3' is the bundle of a plugin" }
        @{ L = 'a resource given twice'; E = { param($c) $c['plugins']['bus']['resources'] = @('skin', 'skin') }; M = 'config.plugins.bus.resources: items must be unique' }
        @{ L = 'a resource given twice in another case'; E = { param($c) $c['plugins']['bus']['resources'] = @('skin', 'Skin') }; M = "config.plugins.bus.resources: 'Skin' is given twice (names are compared without regard to case)" }
        @{ L = 'nine resources'; E = { param($c) $c['plugins']['bus']['resources'] = @(1..9 | ForEach-Object { "r$_" }) }; M = 'config.plugins.bus.resources: has more than 8 items' }
        @{ L = 'an empty list of resources'; E = { param($c) $c['plugins']['bus']['resources'] = @() }; M = 'config.plugins.bus.resources: needs at least 1 item' }
        @{ L = 'a send to a track that is not in the layout'; E = { param($c) $c['layouts']['routing']['tracks'][0]['sends'][0]['to'] = 'Nowhere' }; M = "sends to 'Nowhere'" }
        @{ L = 'a track sending to itself'; E = { param($c) $c['layouts']['routing']['tracks'][0]['sends'][0]['to'] = 'Drums' }; M = 'sends to itself' }
        @{ L = 'a loop of sends'; E = { param($c) $c['layouts']['routing']['tracks'][2]['sends'] = @([ordered]@{ to = 'Drums' }) }; M = 'the routing has a loop: Drums -> Verb -> Drums' }
        @{ L = 'a loop through a folder (the folder sends to its child, the child feeds the folder)'; E = { param($c) $c['layouts']['bus']['tracks'][0]['sends'] = @([ordered]@{ to = 'Vox 1' }) }; M = 'the routing has a loop: Bus -> Vox 1 -> Bus' }
        @{ L = 'an unknown send mode'; E = { param($c) $c['layouts']['routing']['tracks'][0]['sends'][0]['mode'] = 'side' }; M = 'sends[0].mode' }
        @{ L = 'a pan out of range'; E = { param($c) $c['layouts']['routing']['tracks'][0]['pan'] = 2 }; M = 'tracks[0].pan' }
        @{ L = 'a signal on a track that carries none'; E = { param($c) $c['layouts']['routing']['tracks'][2]['signal'] = [ordered]@{ seed = 3 } }; M = 'source is false' }
        @{ L = 'a stem that is not a track of the layout'; E = { param($c) (& $scenario $c 'states')['stems'][0]['track'] = 'Ghost' }; M = "'Ghost' is not a track of layout 'states'" }
        @{ L = 'a stem whose track name cannot name a file (not ASCII)'; E = { param($c) (& $scenario $c 'states')['stems'][0]['track'] = 'V' + [char]0xF6 + 'x' }; M = 'cannot name a stem file' }
        @{ L = 'a stem whose track name ends in a dot'; E = { param($c) (& $scenario $c 'states')['stems'][0]['track'] = 'Quiet.' }; M = 'cannot name a stem file' }
        @{ L = 'a stem whose track name is one dot (it ends in a dot too)'; E = { param($c) (& $scenario $c 'states')['stems'][0]['track'] = '.' }; M = 'cannot name a stem file' }
        @{ L = 'a stem named Master (the name of the master file)'; E = { param($c) (& $scenario $c 'states')['stems'][0]['track'] = 'master' }; M = 'a track named Master cannot be a stem' }
        @{ L = 'a stem listed twice, differing only by case'; E = { param($c) (& $scenario $c 'routing')['stems'] += 'drums' }; M = "'drums' is listed twice" }
        @{ L = 'a stem compared with the reference when the scenario compares with none'; E = { param($c) (& $scenario $c 'routing-alone')['stems'] = @([ordered]@{ track = 'Cue'; compare = 'reference' }) }; M = 'compare reference needs a reference' }
        @{ L = 'a stem the compared layout does not have'; E = { param($c) (& $scenario $c 'states')['compare'] = [ordered]@{ layout = 'chain' } }; M = "the layout compared with ('chain') has no track 'Quiet'" }
        @{ L = 'maxDiffDb when the render is compared with none'; E = { param($c) (& $scenario $c 'routing-alone')['maxDiffDb'] = -120 }; M = 'maxDiffDb needs a reference' }
        @{ L = 'rmsChangeDb when the render is compared with none'; E = { param($c) (& $scenario $c 'routing-alone')['rmsChangeDb'] = [ordered]@{ L = @(0, 1) } }; M = 'rmsChangeDb needs a reference' }
        @{ L = 'a channel criterion on R of a mono render'; E = { param($c) (& $scenario $c 'states')['mono'] = $true }; M = 'rmsChangeDb.R: the render has 1 channel' }
        @{ L = 'a channel criterion on channel 3 of a stereo render'; E = { param($c) (& $scenario $c 'states')['rmsChangeDb']['3'] = @(0, 1) }; M = 'rmsChangeDb.3: the render has 2 channels' }
        @{ L = 'a ratio of a channel with itself'; E = { param($c) (& $scenario $c 'routing')['energyRatioDb'] = [ordered]@{ 'L/1' = @(0, 1) } }; M = 'a ratio needs two different channels' }
        @{ L = 'a range whose min is above its max'; E = { param($c) (& $scenario $c 'routing')['energyRatioDb']['L/R'] = @(7, 5) }; M = 'min 7 is above max 5' }
        @{ L = 'a range of one number'; E = { param($c) (& $scenario $c 'routing')['energyRatioDb']['L/R'] = @(5) }; M = 'needs at least 2 items' }
        @{ L = 'a range of three numbers'; E = { param($c) (& $scenario $c 'routing')['energyRatioDb']['L/R'] = @(1, 2, 3) }; M = 'has more than 2 items' }
        @{ L = 'savereopen with 0 cycles'; E = { param($c) (& $scenario $c 'states-reopen')['cycles'] = 0 }; M = 'cycles' }
        @{ L = 'an unknown host setting'; E = { param($c) (& $scenario $c 'pdc')['host']['lowLatency'] = $true }; M = "unknown key 'lowLatency'" }
        @{ L = 'a render mode axis in the matrix of a device scenario (the device step renders nothing)'; E = { param($c) (& $scenario $c 'bus-device')['matrix'] = [ordered]@{ mode = @('offline', '1x') } }; M = "matrix: unknown key 'mode'" }
        @{ L = 'a transport state with an unknown transport (recording is no state the harness can be asked for)'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['transport'] = 'record' }; M = 'states[0].transport' }
        @{ L = 'a transport state with an unknown monitoring mode'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['monitor'] = 'always' }; M = 'states[0].monitor' }
        @{ L = 'a transport state without arm'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0].Remove('arm') }; M = "missing 'arm'" }
        @{ L = 'a transport state whose arm is not a boolean'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['arm'] = 1 }; M = 'states[0].arm' }
        @{ L = 'an unknown key in a transport state'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['record'] = $true }; M = "unknown key 'record'" }
        @{ L = 'an unknown key in the expectation of a state'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['expect']['latency'] = 0 }; M = "unknown key 'latency'" }
        @{ L = 'an unknown input expectation'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['expect']['input'] = 'loud' }; M = 'expect.input' }
        @{ L = 'an unknown channel layout of a feed'; E = { param($c) (& $scenario $c 'monitor-states')['feed']['channels'] = 'both' }; M = 'feed.channels' }
        @{ L = 'a state window shorter than 64 samples'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['samples'] = 32 }; M = 'states[0].samples' }
        @{ L = 'a negative settle time'; E = { param($c) (& $scenario $c 'monitor-states')['settleSamples'] = -1 }; M = 'settleSamples' }
        @{ L = 'a transport scenario without states'; E = { param($c) (& $scenario $c 'monitor-states')['states'] = @() }; M = 'states: needs at least 1' }
        @{ L = 'a transport scenario of 65 states'; E = { param($c) $t = & $scenario $c 'monitor-states'; $firstState = $t['states'][0]; $t['states'] = @(foreach ($i in 1..65) { $n = ConvertFrom-HarnessJson (ConvertTo-HarnessJsonText -Value $firstState); $n['name'] = "s$i"; $n }) }; M = 'has more than 64 items' }
        @{ L = 'a render mode axis in the matrix of a transport scenario (nothing is rendered)'; E = { param($c) (& $scenario $c 'monitor-states')['matrix'] = [ordered]@{ mode = @('offline', '1x') } }; M = "matrix: unknown key 'mode'" }
        @{ L = 'Run FX when stopped that is not a boolean'; E = { param($c) (& $scenario $c 'monitor-states')['host'] = [ordered]@{ runFxWhenStopped = 'yes' } }; M = 'runFxWhenStopped' }
        @{ L = 'a state name that breaks the pattern'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['name'] = 'a b' }; M = 'states[0].name' }
        @{ L = 'a tool JSFX of the transport kind configured as a plugin'; E = { param($c) $c['plugins']['delay']['jsfx'] = 'harness-feed' }; M = 'plugins.delay.jsfx' }
        @{ L = 'a state name used twice'; E = { param($c) (& $scenario $c 'monitor-states')['states'][1]['name'] = 'stopped-unarmed' }; M = "state name 'stopped-unarmed' is used twice" }
        @{ L = 'no state with an expectation (the scenario would judge nothing)'; E = { param($c) foreach ($st in (& $scenario $c 'monitor-states')['states']) { $st.Remove('expect') } }; M = 'no state has an expect' }
        @{ L = 'an empty expectation'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['expect'] = [ordered]@{} }; M = 'needs at least one of called, input, channels, monitoring' }
        @{ L = 'called false together with an input'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['expect'] = [ordered]@{ called = $false; input = 'silent' } }; M = 'called false leaves no input to judge' }
        @{ L = 'input silent together with channels'; E = { param($c) (& $scenario $c 'monitor-states')['states'][0]['expect'] = [ordered]@{ input = 'silent'; channels = 'left' } }; M = 'channels describe a signal' }
        @{ L = 'a state window of fewer than 4 device blocks'; E = { param($c) $t = & $scenario $c 'monitor-states'; $t['block'] = 512; $t['states'][0]['samples'] = 1024 }; M = '1024 samples are less than 4 blocks of 512' }
        @{ L = 'a tested track that is not in the layout'; E = { param($c) (& $scenario $c 'monitor-states')['track'] = 'Ghost' }; M = "track: 'Ghost' is not a track of layout 'chain'" }
        @{ L = 'a layout of several tracks without naming the tested one'; E = { param($c) (& $scenario $c 'monitor-states')['layout'] = 'bus' }; M = "layout 'bus' has 3 tracks: name the tested one in 'track'" }
        @{ L = 'a negative id that clashes with the built-in transport one'; E = { param($c) $c['negative'][0]['id'] = 'neg-transport-probe' }; M = 'neg-transport-probe' }
        @{ L = 'a file on a track that carries no signal'; E = { param($c) $c['layouts']['bus']['tracks'][0]['file'] = 'a.wav' }; M = 'tracks[0]: file is given but the track carries no signal' }
        @{ L = 'a file and a signal on one track'; E = { param($c) $c['layouts']['routing']['tracks'][0]['file'] = 'a.wav' }; M = 'tracks[0]: file and signal are both given' }
        @{ L = 'a file that is not a string'; E = { param($c) $c['layouts']['chain']['tracks'][0]['file'] = 5 }; M = 'tracks[0].file' }
        @{ L = 'keep on a device scenario (only renders are kept)'; E = { param($c) (& $scenario $c 'bus-device')['keep'] = $true }; M = "unknown key 'keep'" }
        @{ L = 'keep in a negative case'; E = { param($c) $c['negative'][0]['keep'] = $true }; M = "unknown key 'keep'" }
        @{ L = 'keep that is not a boolean'; E = { param($c) (& $scenario $c 'bus')['keep'] = 'yes' }; M = 'keep' }
        @{ L = 'two variants with one id'; E = { param($c) & $vary $c @([ordered]@{ id = 'a' }, [ordered]@{ id = 'a'; bypass = $true }) }; M = "variants[1]: variant id 'a' is used twice" }
        @{ L = 'a variant of a plugin that is not defined'; E = { param($c) & $vary $c @([ordered]@{ id = 'a'; fx = [ordered]@{ nope = [ordered]@{ params = [ordered]@{ Gain = 0.5 } } } }) }; M = "fx.nope: plugin 'nope' is not defined in plugins" }
        @{ L = 'a variant of a plugin its layout does not use'; E = { param($c) & $vary $c @([ordered]@{ id = 'a'; fx = [ordered]@{ delay = [ordered]@{ params = [ordered]@{ 'Delay (samples)' = 0.5 } } } }) }; M = "fx.delay: plugin 'delay' is not used in layout 'chain'" }
        @{ L = 'a variant state the plugin does not have'; E = { param($c) & $vary $c @((& $gainVariant 'a' ([ordered]@{ state = 'nowhere' }))) }; M = "fx.gain: plugin 'gain' has no state 'nowhere'" }
        @{ L = 'the FX of a variant with empty parameters and no state'; E = { param($c) & $vary $c @((& $gainVariant 'a' ([ordered]@{ params = [ordered]@{} }))) }; M = 'fx.gain: needs state or params' }
        @{ L = 'the FX of a variant with nothing in it'; E = { param($c) & $vary $c @((& $gainVariant 'a' ([ordered]@{}))) }; M = 'fx.gain: needs state or params' }
        @{ L = 'a variant that bypasses a plugin its layout does not use'; E = { param($c) & $vary $c @([ordered]@{ id = 'a'; bypass = @('delay') }) }; M = "variants[0].bypass: plugin 'delay' is not used in that layout" }
        @{ L = 'variants without compare (a render of a variant compares with something or says "none")'; E = { param($c) (& $scenario $c 'chain-bypass')['variants'] = @([ordered]@{ id = 'a' }) }; M = 'a scenario with variants needs compare' }
        @{ L = 'a variant id that makes the scenario id longer than 80 characters'; E = { param($c) $s = & $scenario $c 'chain-repeat'; $s['id'] = 'chain-repeat-' + ('x' * 30); $s['variants'] = @([ordered]@{ id = 'v' + ('w' * 39) }) }; M = 'is longer than 80 characters after matrix and variant expansion' }
        @{ L = 'a variant whose scenario id is that of another scenario'; E = { param($c) $s = & $scenario $c 'bus'; $s['compare'] = [ordered]@{ block = 256 }; $s['variants'] = @([ordered]@{ id = 'device' }) }; M = "scenario id 'bus-device' is used twice" }
        @{ L = 'a scenario with the id of the learn row'; E = { param($c) (& $scenario $c 'bus')['id'] = 'learn' }; M = "scenario id 'learn' is the id of a row the tool writes" }
        @{ L = 'a scenario with the id of the round-error row'; E = { param($c) (& $scenario $c 'bus')['id'] = 'round-error' }; M = "scenario id 'round-error' is the id of a row the tool writes" }
        @{ L = 'a scenario with the id of the crash-report row'; E = { param($c) (& $scenario $c 'bus')['id'] = 'crash-report' }; M = "scenario id 'crash-report' is the id of a row the tool writes" }
        @{ L = 'two display texts for one learned setting'; E = { param($c) $c['layouts']['chain']['tracks'][0]['fx'][0]['params']['Gain'] = [ordered]@{ normalized = 0.25; display = '0.3' } }; M = "plugin 'gain' parameter 'Gain' at 0.25 is asked to show both '0.3' and '0.25'" }
        @{ L = 'variants on a device scenario (only renders have variants)'; E = { param($c) (& $scenario $c 'bus-device')['variants'] = @([ordered]@{ id = 'a' }) }; M = "unknown key 'variants'" }
        @{ L = 'variants in a negative case'; E = { param($c) $c['negative'][0]['variants'] = @([ordered]@{ id = 'a' }) }; M = "unknown key 'variants'" }
        @{ L = 'a variant without an id'; E = { param($c) & $vary $c @([ordered]@{ bypass = $true }) }; M = "variants[0]: missing 'id'" }
        @{ L = 'a variant id that breaks the pattern'; E = { param($c) & $vary $c @([ordered]@{ id = 'Dry Run' }) }; M = "'Dry Run' does not match" }
        @{ L = 'an empty list of variants'; E = { param($c) & $vary $c @() }; M = 'variants: needs at least 1 item' }
        @{ L = 'more than 1000 variants'; E = { param($c) & $vary $c @(1..1001 | ForEach-Object { [ordered]@{ id = "v$_" } }) }; M = 'variants: has more than 1000 items' }
        @{ L = 'an unknown key in a variant'; E = { param($c) & $vary $c @([ordered]@{ id = 'a'; params = [ordered]@{ Gain = 0.5 } }) }; M = "variants[0]: unknown key 'params'" }
        @{ L = 'an unknown key in the FX of a variant'; E = { param($c) & $vary $c @((& $gainVariant 'a' ([ordered]@{ bypass = $true }))) }; M = "fx.gain: unknown key 'bypass'" }
        @{ L = 'a variant with an empty fx'; E = { param($c) & $vary $c @([ordered]@{ id = 'a'; fx = [ordered]@{} }) }; M = 'fx: needs at least 1 entry' }
        @{ L = 'an expectPdc word other than report'; E = { param($c) $c['plugins']['delay']['expectPdc'] = 'reported' }; M = 'plugins.delay.expectPdc' }
        @{ L = 'a learn batch size of 0'; E = { param($c) $c['limits']['learnBatchSize'] = 0 }; M = 'learnBatchSize: must be between 1 and 256' }
        @{ L = 'a learn batch size of 257'; E = { param($c) $c['limits']['learnBatchSize'] = 257 }; M = 'learnBatchSize: must be between 1 and 256' }
        @{ L = 'a maxDiffDb word other than report (Report: the word is case sensitive)'; E = { param($c) (& $scenario $c 'chain-repeat')['maxDiffDb'] = 'Report' }; M = 'maxDiffDb: must be one of report' }
        @{ L = 'a maxDiffDb word other than report (reported)'; E = { param($c) (& $scenario $c 'chain-repeat')['maxDiffDb'] = 'reported' }; M = 'maxDiffDb: must be one of report' }
        @{ L = 'a maxDiffDb of true'; E = { param($c) (& $scenario $c 'chain-repeat')['maxDiffDb'] = $true }; M = 'maxDiffDb: must be a number -400..24, or "report"' }
        @{ L = 'a maxDiffDb of 25'; E = { param($c) (& $scenario $c 'chain-repeat')['maxDiffDb'] = 25 }; M = 'maxDiffDb: must be at least -400 and at most 24' }
        @{ L = 'a reported residual without a reference'; E = { param($c) (& $scenario $c 'routing-alone')['maxDiffDb'] = 'report' }; M = 'maxDiffDb needs a reference, but this render is compared with none' }
        @{ L = 'a reported residual on a stem judged on its own'; E = { param($c) (& $scenario $c 'routing')['stems'] = @([ordered]@{ track = 'Keys'; compare = 'none'; maxDiffDb = 'report' }) }; M = 'stems[0]: maxDiffDb needs a reference' }
        @{ L = 'a tail of -1 s'; E = { param($c) (& $scenario $c 'chain-repeat')['tailSeconds'] = -1 }; M = 'tailSeconds: must be at least 0 and at most 60' }
        @{ L = 'a tail of 60.5 s'; E = { param($c) (& $scenario $c 'chain-repeat')['tailSeconds'] = 60.5 }; M = 'tailSeconds: must be at least 0 and at most 60' }
        @{ L = 'a tail given as a string'; E = { param($c) (& $scenario $c 'chain-repeat')['tailSeconds'] = '1' }; M = 'tailSeconds: must be a number' }
        @{ L = 'a tail shorter than one frame'; E = { param($c) (& $scenario $c 'chain-repeat')['tailSeconds'] = 0.00001 }; M = 'tailSeconds: 1E-05 s is less than one frame at 48000 Hz' }
        @{ L = 'a tail on a savereopen scenario (only renders have one)'; E = { param($c) (& $scenario $c 'bus-reopen')['tailSeconds'] = 1 }; M = "unknown key 'tailSeconds'" }
        @{ L = 'a tail on a device scenario'; E = { param($c) (& $scenario $c 'bus-device')['tailSeconds'] = 1 }; M = "unknown key 'tailSeconds'" }
        @{ L = 'a tail on a transport scenario'; E = { param($c) (& $scenario $c 'monitor-states')['tailSeconds'] = 1 }; M = "unknown key 'tailSeconds'" }
        @{ L = 'a tail on a layout without a source track (no layout may lack one)'; E = { param($c) $c['layouts']['chain']['tracks'][0]['source'] = $false; (& $scenario $c 'chain-repeat')['tailSeconds'] = 0.5 }; M = 'layouts.chain: no track has source: true' }
        @{ L = 'keepFirst without keep'; E = { param($c) $s = & $scenario $c 'chain-repeat'; $s['maxDiffDb'] = 'report'; $s['keepFirst'] = $true }; M = 'keepFirst: needs keep true, compare "repeat" and maxDiffDb "report"' }
        @{ L = 'keepFirst on a render compared with dry'; E = { param($c) $s = & $scenario $c 'bus'; $s['maxDiffDb'] = 'report'; $s['keep'] = $true; $s['keepFirst'] = $true }; M = 'keepFirst: needs keep true, compare "repeat"' }
        @{ L = 'keepFirst on a repeat that judges its residual'; E = { param($c) $s = & $scenario $c 'chain-repeat'; $s['keep'] = $true; $s['keepFirst'] = $true }; M = 'keepFirst: needs keep true' }
        @{ L = 'keepFirst false where it cannot act (the key itself needs a kept repeat that reports)'; E = { param($c) (& $scenario $c 'bus')['keepFirst'] = $false }; M = 'keepFirst: needs keep true' }
        @{ L = 'keepFirst that is not a boolean'; E = { param($c) (& $scenario $c 'chain-repeat')['keepFirst'] = 'yes' }; M = 'keepFirst: must be true or false' }
        @{ L = 'keepFirst in a negative case'; E = { param($c) $c['negative'][0]['keepFirst'] = $true }; M = "unknown key 'keepFirst'" }
        @{ L = 'keepFirst on a device scenario'; E = { param($c) (& $scenario $c 'bus-device')['keepFirst'] = $true }; M = "unknown key 'keepFirst'" }
        @{ L = 'a probe variable named APPDATA'; E = { param($c) & $probeVar $c 'APPDATA' $probeFile }; M = (& $deniedProbe 'APPDATA' 'is a variable Windows or a runtime reads') }
        @{ L = 'a probe variable named PATH'; E = { param($c) & $probeVar $c 'PATH' $probeFile }; M = (& $deniedProbe 'PATH' 'is a variable Windows or a runtime reads') }
        @{ L = 'a probe variable named REAPER_X'; E = { param($c) & $probeVar $c 'REAPER_X' $probeFile }; M = (& $deniedProbe 'REAPER_X' "starts with REAPER_, $byPrefix") }
        @{ L = 'a probe variable named PYTHONPATH'; E = { param($c) & $probeVar $c 'PYTHONPATH' $probeFile }; M = (& $deniedProbe 'PYTHONPATH' "starts with PYTHON, $byPrefix") }
        @{ L = 'a probe variable named WEBVIEW2_X'; E = { param($c) & $probeVar $c 'WEBVIEW2_X' $probeFile }; M = (& $deniedProbe 'WEBVIEW2_X' "starts with WEBVIEW2_, $byPrefix") }
        @{ L = 'a probe variable named NODE_OPTIONS (the runtime families)'; E = { param($c) & $probeVar $c 'NODE_OPTIONS' $probeFile }; M = (& $deniedProbe 'NODE_OPTIONS' "starts with NODE_, $byPrefix") }
        @{ L = 'a probe variable named SSLKEYLOGFILE'; E = { param($c) & $probeVar $c 'SSLKEYLOGFILE' $probeFile }; M = (& $deniedProbe 'SSLKEYLOGFILE' 'is a variable Windows or a runtime reads') }
        @{ L = 'a probe variable whose name ends in _PROXY'; E = { param($c) & $probeVar $c 'MY_PROXY' $probeFile }; M = (& $deniedProbe 'MY_PROXY' 'ends with _PROXY, which network libraries read') }
        @{ L = 'a probe variable named NODE_REPORT (a name a report variable may have)'; E = { param($c) & $probeVar $c 'NODE_REPORT' $probeFile }; M = (& $deniedProbe 'NODE_REPORT' "starts with NODE_, $byPrefix") }
        @{ L = 'a probe variable named HTTP_REPORT_PATH (a name a report variable may have)'; E = { param($c) & $probeVar $c 'HTTP_REPORT_PATH' $probeFile }; M = (& $deniedProbe 'HTTP_REPORT_PATH' "starts with HTTP, $byPrefix") }
        @{ L = 'a probe variable name in lower case'; E = { param($c) & $probeVar $c 'probe_x' $probeFile }; M = "probe: key 'probe_x' does not match" }
        @{ L = 'a probe variable name of two characters'; E = { param($c) & $probeVar $c 'AB' $probeFile }; M = "probe: key 'AB' does not match" }
        @{ L = 'a probe variable named as the report variable of its own plugin'; E = { param($c) & $probeOn $c; $c['plugins']['bus']['report'] = [ordered]@{ env = 'EXAMPLE_PROBE_OUT'; fields = @('x') } }; M = "config.plugins.bus.probe.EXAMPLE_PROBE_OUT: 'EXAMPLE_PROBE_OUT' is the report variable of bus too" }
        @{ L = 'a probe variable named as a probe variable of another plugin'; E = { param($c) & $probeOn $c; $c['plugins']['gain']['probe'] = [ordered]@{ EXAMPLE_PROBE_SCRIPT = $probeFile } }; M = "config.plugins.bus.probe.EXAMPLE_PROBE_SCRIPT: 'EXAMPLE_PROBE_SCRIPT' is a probe variable of gain too" }
        @{ L = 'a report variable named as a probe variable of another plugin'; E = { param($c) $c['plugins']['gain']['probe'] = [ordered]@{ EXAMPLE_PROBE_JSON = $probeFile }; $c['plugins']['bus']['report'] = [ordered]@{ env = 'EXAMPLE_PROBE_JSON'; fields = @('x') } }; M = "config.plugins.bus.report.env: 'EXAMPLE_PROBE_JSON' is a probe variable of gain too" }
        @{ L = 'a probe value that is a path (a string)'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' 'C:\x' }; M = 'probe.EXAMPLE_PROBE_OUT: must be { file } or { dir, min }' }
        @{ L = 'an empty probe value'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' ([ordered]@{}) }; M = 'probe.EXAMPLE_PROBE_OUT: must be { file } or { dir, min }' }
        @{ L = 'a probe value with both file and dir'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' ([ordered]@{ file = 'a.json'; dir = $true }) }; M = 'probe.EXAMPLE_PROBE_OUT: must be { file } or { dir, min }' }
        @{ L = 'a probe dir that is not a boolean'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' ([ordered]@{ dir = 'yes' }) }; M = 'probe.EXAMPLE_PROBE_OUT.dir: must be true or false' }
        @{ L = 'a probe min without dir'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' ([ordered]@{ min = 1 }) }; M = "probe.EXAMPLE_PROBE_OUT: missing 'dir'" }
        @{ L = 'a probe dir of false (a rule of the validator, not of the schema)'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' ([ordered]@{ dir = $false }) }; M = 'config.plugins.bus.probe.EXAMPLE_PROBE_OUT.dir: only true (a new empty directory for each render)' }
        @{ L = 'a probe min of 33'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_OUT' ([ordered]@{ dir = $true; min = 33 }) }; M = 'probe.EXAMPLE_PROBE_OUT.min: must be between 0 and 32' }
        @{ L = 'a probe file with a min'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_SCRIPT' ([ordered]@{ file = 'a.json'; min = 1 }) }; M = 'probe.EXAMPLE_PROBE_SCRIPT: must be { file } or { dir, min }' }
        @{ L = 'two probe dir variables on one plugin'; E = { param($c) & $probeVar $c 'EXAMPLE_PROBE_TWO' ([ordered]@{ dir = $true }) }; M = 'config.plugins.bus.probe: at most one dir variable' }
        @{ L = 'probe variables on a JSFX'; E = { param($c) $c['plugins']['delay']['probe'] = [ordered]@{ EXAMPLE_PROBE_OUT = [ordered]@{ dir = $true } } }; M = 'config.plugins.delay.probe: probe variables are for VST3 plugins (a JSFX reads no environment)' }
        @{ L = 'probe on a render whose layout has no plugin with probe variables'; E = { param($c) & $probeOn $c; (& $scenario $c 'states')['probe'] = $true }; M = "probe: layout 'states' uses no plugin that declares probe variables" }
        @{ L = 'probe on a render whose layout uses the probe plugin twice'; E = { param($c) $c['plugins']['gain']['probe'] = [ordered]@{ EXAMPLE_PROBE_OUT = [ordered]@{ dir = $true } }; (& $scenario $c 'states')['probe'] = $true }; M = "probe: the layout uses 'gain' 2 times; a plugin told its paths needs exactly one instance" }
        @{ L = 'probe on a render whose layout has two plugins with a dir variable each'; E = { param($c) & $probeOn $c; $c['plugins']['gain']['probe'] = [ordered]@{ EXAMPLE_GAIN_OUT = [ordered]@{ dir = $true } }; (& $scenario $c 'chain')['probe'] = $true }; M = 'probe: the plugins of the layout declare 2 dir variables; a render collects one directory' }
        @{ L = 'probe on a render compared with a repeat'; E = { param($c) & $probeOn $c; (& $scenario $c 'chain-repeat')['probe'] = $true }; M = 'probe: a render that sets probe variables compares with "dry" or "none": a repeat or a compare variant would load the plugin again without them' }
        @{ L = 'probe on a render compared with a variant'; E = { param($c) & $probeOn $c; (& $scenario $c 'chain-block')['probe'] = $true }; M = 'probe: a render that sets probe variables compares with "dry" or "none"' }
        @{ L = 'probe on a device scenario'; E = { param($c) & $probeOn $c; (& $scenario $c 'bus-device')['probe'] = $true }; M = "unknown key 'probe'" }
        @{ L = 'probe on a savereopen scenario'; E = { param($c) & $probeOn $c; (& $scenario $c 'bus-reopen')['probe'] = $true }; M = "unknown key 'probe'" }
        @{ L = 'probe on a transport scenario'; E = { param($c) & $probeOn $c; (& $scenario $c 'monitor-states')['probe'] = $true }; M = "unknown key 'probe'" }
        @{ L = 'probe in a negative render case'; E = { param($c) & $probeOn $c; $c['negative'][0]['probe'] = $true }; M = "unknown key 'probe'" }
        @{ L = 'a probe override naming no probe variable of the layout'; E = { param($c) & $probeOn $c; (& $scenario $c 'bus')['probe'] = [ordered]@{ EXAMPLE_NOPE = $probeFile } }; M = "probe.EXAMPLE_NOPE: not a probe variable of a plugin in layout 'bus'" }
        @{ L = 'a probe override giving a file for a dir variable'; E = { param($c) & $probeOn $c; (& $scenario $c 'bus')['probe'] = [ordered]@{ EXAMPLE_PROBE_OUT = $probeFile } }; M = 'probe.EXAMPLE_PROBE_OUT: EXAMPLE_PROBE_OUT is a dir variable' }
        @{ L = 'a probe override giving a dir for a file variable'; E = { param($c) & $probeOn $c; (& $scenario $c 'bus')['probe'] = [ordered]@{ EXAMPLE_PROBE_SCRIPT = [ordered]@{ dir = $true } } }; M = 'probe.EXAMPLE_PROBE_SCRIPT: EXAMPLE_PROBE_SCRIPT is a file variable' }
        @{ L = 'a probe override with dir false'; E = { param($c) & $probeOn $c; (& $scenario $c 'bus')['probe'] = [ordered]@{ EXAMPLE_PROBE_OUT = [ordered]@{ dir = $false } } }; M = 'probe.EXAMPLE_PROBE_OUT.dir: only true (a new empty directory for each render)' }
        @{ L = 'a variant probe on a scenario without probe'; E = { param($c) & $probeOn $c; & $vary $c @([ordered]@{ id = 'a'; probe = [ordered]@{ EXAMPLE_PROBE_SCRIPT = $probeFile } }) }; M = 'variants[0].probe: needs probe on the scenario' }
        @{ L = 'a variant probe on a scenario with probe false'; E = { param($c) & $probeOn $c; $s = & $scenario $c 'bus'; $s['probe'] = $false; $s['variants'] = @([ordered]@{ id = 'a'; probe = [ordered]@{ EXAMPLE_PROBE_SCRIPT = $probeFile } }) }; M = 'variants[0].probe: needs probe on the scenario' }
        @{ L = 'a variant probe override naming no probe variable'; E = { param($c) & $probeOn $c; $s = & $scenario $c 'bus'; $s['probe'] = $true; $s['variants'] = @([ordered]@{ id = 'a'; probe = [ordered]@{ EXAMPLE_NOPE = $probeFile } }) }; M = "variants[0].probe.EXAMPLE_NOPE: not a probe variable of a plugin in layout 'bus'" }
    )
    foreach ($mu in $mutations) {
        $found = & $problems $mu.E
        & $add "configuration: $($mu.L) is a problem ($($found -join ' | '))" $true (@($found | Where-Object { $_ -match [regex]::Escape($mu.M) }).Count -gt 0)
    }
    $soft = [char]0xAD
    $ordinalFile = Join-Path $Tmp 'ordinal-config.json'
    $ordinalCases = @(
        @{ Label = 'matrix mode must match an allowed value exactly'; Edit = { param($c) (& $scenario $c 'chain')['matrix']['mode'][0] = "off${soft}line" }; Message = '*matrix.mode[[]0]: must be one of*' }
        @{ Label = 'compare variant mode must match an allowed value exactly'; Edit = { param($c) (& $scenario $c 'chain-block')['compare']['mode'] = "off${soft}line" }; Message = '*.compare.mode: must be one of*' }
        @{ Label = 'a built-in scenario key with a soft hyphen is unknown'; Edit = { param($c) (& $scenario $c 'chain')["ta${soft}gs"] = @('quick') }; Message = '*unknown key*' }
        @{ Label = 'a built-in kind with a soft hyphen is unknown'; Edit = { param($c) (& $scenario $c 'chain')['kind'] = "ren${soft}der" }; Message = '*: unknown kind*' }
        @{ Label = 'an extension negative must use an exact expected outcome'; Edit = {
                param($c)
                $c['negative'] += [ordered]@{ id = 'neg-count'; kind = 'fixture-count'; count = 0; expect = "FA${soft}IL"; expectDetail = '^counted' }
            }; Message = "*'expect' must be one of*" }
        @{ Label = 'a transport track reference must match the track name exactly'; Edit = { param($c) (& $scenario $c 'monitor-states')['track'] = "Voi${soft}ce" }; Message = '*.track: * is not a track*' }
        @{ Label = 'a stem reference must match the track name exactly'; Edit = { param($c) $c['layouts']['chain']['tracks'][0]['name'] = "Voi${soft}ce"; (& $scenario $c 'chain')['stems'] = @('Voice') }; Message = '*.stems[[]0]: * is not a track*' }
        @{ Label = 'display texts for one learned setting must match exactly'; Edit = {
                param($c)
                $c['layouts']['chain']['tracks'][0]['fx'][0]['params']['Gain'] = [ordered]@{ normalized = 0.25; display = "0.${soft}25" }
            }; Message = '*is asked to show both*' }
    )
    foreach ($case in $ordinalCases) {
        $ordinalRaw = ConvertFrom-HarnessJson $text
        & $case.Edit $ordinalRaw
        [IO.File]::WriteAllText($ordinalFile, (ConvertTo-HarnessJsonText -Value $ordinalRaw))
        & $add "configuration ordinal: $($case.Label)" $true (Test-Usage {
                Read-HarnessConfig -Path $ordinalFile -Kinds $extensions.Kinds
            } $case.Message)
    }
    $ordinalRaw = ConvertFrom-HarnessJson $text
    $ordinalRaw['layouts']['chain']['tracks'][0]['name'] = "Mas${soft}ter"
    (& $scenario $ordinalRaw 'chain')['stems'] = @("Mas${soft}ter")
    [IO.File]::WriteAllText($ordinalFile, (ConvertTo-HarnessJsonText -Value $ordinalRaw))
    & $add 'configuration ordinal: a soft hyphen in Master fails the stem filename rule without matching the reserved name' $true (
        Test-Usage {
            try { Read-HarnessConfig -Path $ordinalFile -Kinds $extensions.Kinds }
            catch { if ($_.Exception.Message -notlike '*a track named Master cannot be a stem*') { throw } }
        } '*cannot name a stem file*')
    $ordinalRaw = ConvertFrom-HarnessJson $text
    $ordinalRaw['plugins']['bus']['bundle'] = "Fixture Ga${soft}in.vst3"
    $ordinalRaw['plugins']['bus']['resources'] = @('Fixture Aux.vst3', "Fixture A${soft}ux.vst3", "Fi${soft}xture Gain.vst3")
    $ordinalTrack = [ordered]@{ name = "Voi${soft}ce"; source = $false }
    $ordinalRaw['layouts']['chain']['tracks'] += $ordinalTrack
    $ordinalRaw['layouts']['chain']['tracks'][0]['sends'] = @([ordered]@{ to = $ordinalTrack.name })
    (& $scenario $ordinalRaw 'monitor-states')['track'] = 'Voice'
    (& $scenario $ordinalRaw 'monitor-stopped-off')['track'] = 'Voice'
    @($ordinalRaw['negative'] | Where-Object { $_['id'] -ceq 'neg-feed-is-not-same' })[0]['track'] = 'Voice'
    [IO.File]::WriteAllText($ordinalFile, (ConvertTo-HarnessJsonText -Value $ordinalRaw))
    & $add 'configuration ordinal: distinct bundle, resource and track names are accepted together' $false $(try {
            $ordinalConfig = Read-HarnessConfig -Path $ordinalFile -Kinds $extensions.Kinds
            $ordinalConfig.Plugins['bus'].Resources.Count -eq 3 -and $ordinalConfig.Layouts['chain'].Tracks.Count -eq 2
        } catch { $false })
    $ordinalRaw = ConvertFrom-HarnessJson $text
    $ordinalRaw['plugins']['gain']['params'] = [ordered]@{ Gain = 0.4 }
    $ordinalRaw['layouts']['chain']['tracks'][0]['fx'][0]['params'] = [ordered]@{ "Ga${soft}in" = 0.5 }
    [IO.File]::WriteAllText($ordinalFile, (ConvertTo-HarnessJsonText -Value $ordinalRaw))
    & $add 'configuration ordinal: a send to a track name in another case must match that name exactly (the project matches names exactly)' $true (
        @(& $problems { param($c) $c['layouts']['routing']['tracks'][1]['sends'][0]['to'] = 'verb' } | Where-Object { $_ -like "*sends to 'verb', which must match the track name 'Verb' exactly (case included)" }).Count -eq 1)
    & $add 'configuration ordinal: a parent named in another case must match the folder track name exactly' $true (
        @(& $problems { param($c) $c['layouts']['bus']['tracks'][1]['parent'] = 'bus' } | Where-Object { $_ -like "*parent 'bus' must match the track name 'Bus' exactly (case included)" }).Count -eq 1)
    & $add 'configuration ordinal: merging parameter maps keeps both distinct names' $false $(try {
            $ordinalConfig = Read-HarnessConfig -Path $ordinalFile -Kinds $extensions.Kinds
            $mergedParams = $ordinalConfig.Layouts['chain'].Tracks[0].Fx[0].Params
            $mergedParams['Gain'].Normalized -eq 0.4 -and $mergedParams["Ga${soft}in"].Normalized -eq 0.5
        } catch { $false })
    # A class and resources: accepted on a VST3 plugin, the class ID kept upper-case; a vendor of 120 characters and eight
    # resources (one of 120 characters) are fine
    $rawCls = ConvertFrom-HarnessJson $text
    $rawCls['plugins']['bus']['class'] = [ordered]@{ name = 'Fixture Bus (Stereo)'; vendor = ('v' * 120); cid = '0123456789abcdef0123456789ABCDEF' }
    $rawCls['plugins']['bus']['resources'] = @('skin', 'presets.txt', 'r3', 'r4', 'r5', 'r6', 'r7', ('r' * 120))
    $okCls = Test-HarnessConfigData -Raw $rawCls -Kinds $extensions.Kinds
    # (a configuration refused has no Config: the case is red then, never an error of the whole group)
    & $add "configuration: a class and resources on a VST3 plugin are accepted (a vendor and a resource name of 120 characters too); the class ID is kept upper-case; a plugin without them has none ($($okCls.Problems -join ' | '))" $false $(try {
            $busCls = $okCls.Config.Plugins['bus']
            $okCls.Problems.Count -eq 0 -and $busCls.Class.Cid -ceq '0123456789ABCDEF0123456789ABCDEF' -and $busCls.Class.Name -ceq 'Fixture Bus (Stereo)' -and $busCls.Class.Vendor -ceq ('v' * 120) -and
            @($busCls.Resources).Count -eq 8 -and $busCls.Resources[1] -ceq 'presets.txt' -and $null -eq $okCls.Config.Plugins['gain'].Class -and @($okCls.Config.Plugins['gain'].Resources).Count -eq 0
        } catch { $false })
    # A report variable keeps the deny list of the released version: a name of the families a probe variable may not use
    # is accepted there, so a configuration valid before stays valid; -OnlyReports lists the report name alone
    $familyOk = @(foreach ($familyEnv in 'NODE_REPORT', 'HTTP_REPORT_PATH', 'MY_PROXY', 'SSLKEYLOGFILE') {
            $familyRaw = ConvertFrom-HarnessJson $text
            & $probeOn $familyRaw
            $familyRaw['plugins']['bus']['report'] = [ordered]@{ env = $familyEnv; fields = @('x') }
            $familyConf = Test-HarnessConfigData -Raw $familyRaw -Kinds $extensions.Kinds
            if (@($familyConf.Problems).Count -or -not $familyConf.Config -or (@(Get-HarnessPluginEnvNames $familyConf.Config -OnlyReports) -join ',') -cne $familyEnv -or
                @(Get-HarnessPluginEnvNames $familyConf.Config).Count -ne 3) { "${familyEnv}: $(@($familyConf.Problems) -join ' | ')" }
        })
    & $add "configuration: a report variable named NODE_REPORT, HTTP_REPORT_PATH, MY_PROXY or SSLKEYLOGFILE (families a probe variable may not use) is accepted, as before, next to probe variables; -OnlyReports lists it alone ($($familyOk -join '; '))" $false ($familyOk.Count -eq 0)
    & $add 'configuration: a device scenario still takes a matrix of rates and block sizes' $false (@(& $problems { param($c) $d = & $scenario $c 'bus-device'; $d.Remove('block'); $d['matrix'] = [ordered]@{ sr = @(44100, 48000); block = @(64, 1024) } }).Count -eq 0)
    & $add 'configuration: every problem is listed at once, not just the first' $true (@(& $problems { param($c) $c['surprise'] = 1; $c['signal']['seconds'] = 'long' }).Count -ge 2)
    $badFile = Join-Path $Tmp 'config-bad.json'
    [IO.File]::WriteAllText($badFile, $text.Replace('"schema": 1,', '"schema": 1, "surprise": true,').Replace('"ext/', '"../fixtures/ext/'))
    & $add 'configuration: Read-HarnessConfig throws USAGE: with the problems' $true (Test-Usage { Read-HarnessConfig -Path $badFile -Kinds $extensions.Kinds } "*unknown key 'surprise'*")
    [IO.File]::WriteAllText($badFile, '{ "schema": 1, ')
    & $add 'configuration: a file that is not JSON is a usage error' $true (Test-Usage { Read-HarnessConfig -Path $badFile })
    & $add 'configuration: a missing file is a usage error' $true (Test-Usage { Read-HarnessConfig -Path (Join-Path $Tmp 'none.json') } '*not found*')
    # The hash a manifest names the configuration by is the hash of the bytes that were parsed (one read; a byte order
    # mark is read past as before, and is part of the hash)
    $bomFile = Join-Path $Tmp 'config-bom.json'
    [IO.File]::WriteAllText($bomFile, $text.Replace('"ext/', '"../fixtures/ext/'), [Text.UTF8Encoding]::new($true))
    $bomConf = try { Read-HarnessConfig -Path $bomFile -Kinds $extensions.Kinds } catch { $null }
    & $add 'configuration: Read-HarnessConfig gives the SHA-256 of the bytes it parsed, a byte order mark included' $false (
        $conf.FileSha256 -ceq (Get-FileHash -LiteralPath $configFile -Algorithm SHA256).Hash.ToLowerInvariant() -and $null -ne $bomConf -and $bomConf.Name -ceq 'fixture' -and
        $bomConf.FileSha256 -ceq (Get-FileHash -LiteralPath $bomFile -Algorithm SHA256).Hash.ToLowerInvariant() -and [IO.File]::ReadAllBytes($bomFile)[0] -eq 0xEF)
    # Ids and names that are also member names of a dictionary (Keys, Values, Count) are entries like any other
    $named = ConvertFrom-HarnessJson $text
    $named['plugins']['values'] = $named['plugins']['gain']; $named['plugins']['keys'] = $named['plugins']['bus']
    $found = @((Test-HarnessConfigData -Raw $named -Kinds $extensions.Kinds).Problems)
    & $add "configuration: plugins with the ids values and keys: two plugins using one bundle is still found ($($found -join ' | '))" $true (@($found -match 'same bundle').Count -gt 0)
    $named = ConvertFrom-HarnessJson $text
    $named['layouts']['chain']['tracks'][0]['fx'][0]['params'] = ConvertFrom-HarnessJson '{ "Keys": 0.25, "Values": 0.5, "Count": 0.75, "count": 1 }'
    $r = Test-HarnessConfigData -Raw $named -Kinds $extensions.Kinds
    $fx0 = $r.Config ? $r.Config.Layouts['chain'].Tracks[0].Fx[0] : $null
    & $add "configuration: parameters named Keys, Values, Count and count are four parameters ($(@($r.Problems) -join ' | '))" $false (
        @($r.Problems).Count -eq 0 -and $null -ne $fx0 -and (@($fx0.Params.get_Keys()) -join ',') -ceq 'count,Count,Keys,Values' -and $fx0.Variant -ceq 'gain|count=1;Count=0.75;Keys=0.25;Values=0.5')
    $jsonText = '{"Count":0,"Keys":{"Values":[1]},"Values":"v"}'
    $unusual = [ordered]@{ nan = [double]::NaN; up = [double]::PositiveInfinity; down = [double]::NegativeInfinity; f = [single]::NaN; list = @(1, [double]::NaN)
        when = [DateTime]::new(2026, 11, 2, 3, 4, 5, [DateTimeKind]::Utc); off = [DateTimeOffset]::new(2026, 11, 2, 3, 4, 5, [TimeSpan]::FromHours(1)); day = [DayOfWeek]::Monday
        c = [char]'x'; big = [uint64]::MaxValue; small = [byte]7; id = [guid]'00000000-0000-0000-0000-000000000001'; span = [TimeSpan]::FromSeconds(90); half = 0.5; n = 3 }
    $unusualText = try { ConvertTo-HarnessJsonText -Value $unusual } catch { "threw: $($_.Exception.Message)" }
    $want = '{"nan":"NaN","up":"Infinity","down":"-Infinity","f":"NaN","list":[1, "NaN"],"when":"2026-11-02T03:04:05.0000000Z","off":"2026-11-02T03:04:05.0000000+01:00","day":"Monday","c":"x","big":18446744073709551615,"small":7,"id":"00000000-0000-0000-0000-000000000001","span":"00:01:30","half":0.5,"n":3}'
    & $add "JSON: NaN and infinities and dates are written as strings, enums by name, other value types as their text, numbers as numbers ($unusualText)" $true ($unusualText -ceq $want)
    & $add 'JSON: what is written for them reads back as JSON' $false $(try { $null = ConvertFrom-HarnessJson $unusualText; $true } catch { $false })
    & $add 'JSON: keys named Count, Keys and Values are written back as they were read' $false ((ConvertTo-HarnessJsonText -Value (ConvertFrom-HarnessJson $jsonText)) -ceq $jsonText)
    # Selection
    $picked = Select-HarnessScenarios -Config $conf
    & $add 'selection: without -Only every scenario and negative case (own and built-in, the transport one too) is picked' $false ($picked.Positive.Count -eq 23 -and $picked.Negative.Count -eq 13 -and @($picked.Negative)[-1].id -ceq 'neg-transport-probe')
    # Defaults and the parts of the extended layouts
    $rt = @($conf.Layouts['routing'].Tracks)
    & $add 'configuration: a send is post-fader at volume 1 unless given; master send is on unless turned off; pan and mute as given' $false (
        $rt[0].Sends[0].Mode -ceq 'post' -and $rt[0].Sends[0].Volume -eq 0.5 -and $rt[0].Sends[1].Mode -ceq 'pre' -and $rt[0].Sends[1].Volume -eq 1 -and $rt[0].Pan -eq -0.5 -and
        $rt[1].Mute -and $rt[1].MasterSend -and -not $rt[3].MasterSend -and $rt[2].Pan -eq 0 -and -not $rt[2].Mute)
    & $add 'configuration: a track signal takes the top-level fields it does not give; a track without one has none of its own' $false (
        $rt[0].Signal.Seed -eq 11 -and $rt[0].Signal.NoiseDb -eq -24 -and $rt[0].Signal.SineHz -eq 440 -and $rt[1].Signal.SineHz -eq 1000 -and $rt[1].Signal.SineDb -eq -20 -and $null -eq $rt[2].Signal)
    $routing = @($conf.Scenarios | Where-Object id -eq 'routing')[0]
    $alone = @($conf.Scenarios | Where-Object id -eq 'routing-alone')[0]
    & $add 'configuration: a stem takes maxDiffDb, lag, peakMaxDb and notSilent of its scenario, never its channel criteria' $false (
        $routing.stems[0].Criteria.maxDiffDb -eq 0 -and $null -eq $routing.stems[0].Criteria.rmsChangeDb -and $null -eq $routing.stems[0].Criteria.energyRatioDb -and
        $null -ne $routing.stems[2].Criteria.energyRatioDb -and $null -eq $routing.stems[2].Criteria.rmsChangeDb -and $routing.stems[0].Compare -ceq 'reference' -and $routing.stems[3].Compare -ceq 'none' -and
        $alone.stems[0].Compare -ceq 'none' -and $alone.stems[0].Criteria.notSilent)
    $pdcDev = @($conf.Scenarios | Where-Object id -eq 'pdc-device')[0]
    & $add 'configuration: anticipative FX is on unless a scenario turns it off; savereopen cycles default to 1' $false (
        $routing.host.AnticipativeFx -and -not $pdcDev.host.AnticipativeFx -and (@($conf.Scenarios | Where-Object id -eq 'bus-reopen')[0]).cycles -eq 1 -and (@($conf.Scenarios | Where-Object id -eq 'states-reopen')[0]).cycles -eq 3)
    $pl = $conf.Plugins
    & $add 'configuration: a JSFX plugin has its kind and parameters; states keep their source' $false (
        $pl['delay'].Kind -ceq 'jsfx' -and $pl['delay'].Jsfx -ceq 'harness-pdc-delay' -and $pl['gain'].Kind -ceq 'vst3' -and $pl['gain'].States['quiet'].Template -ceq 'states/template.rpp' -and
        $pl['gain'].States['quiet'].Track -ceq 'Lead' -and $pl['gain'].States['quiet'].Fx -eq 1 -and $pl['gain'].States['loud'].StateFile -ceq 'states/loud.RfxChain')
    $loopTracks = @([pscustomobject]@{ Name = 'A'; Sends = @([pscustomobject]@{ To = 'B' }); Parent = ''; MasterSend = $true }, [pscustomobject]@{ Name = 'B'; Sends = @(); Parent = ''; MasterSend = $true })
    & $add 'routing: a send without a way back is no loop; a parent that the child does not feed (master send off) is no loop either' $false (
        (Find-RoutingCycle $loopTracks) -ceq '' -and (Find-RoutingCycle @([pscustomobject]@{ Name = 'F'; Sends = @([pscustomobject]@{ To = 'C' }); Parent = ''; MasterSend = $true }, [pscustomobject]@{ Name = 'C'; Sends = @(); Parent = 'F'; MasterSend = $false })) -ceq '')
    $one = Select-HarnessScenarios -Config $conf -Only '^chain-offline-48000$' -NoNegative
    & $add 'selection: -Only picks one scenario; -NoNegative leaves the negative cases out' $false ($one.Positive.Count -eq 1 -and $one.Negative.Count -eq 0)
    & $add 'selection: -Only picking nothing is a usage error' $true (Test-Usage { Select-HarnessScenarios -Config $conf -Only '^no-such-scenario$' } '*picked no scenario*')
    & $add 'selection: -Only picking only a negative case together with -NoNegative is a usage error' $true (Test-Usage { Select-HarnessScenarios -Config $conf -Only '^neg-timeout$' -NoNegative } '*-NoNegative*')
    & $add 'selection: an -Only that is not a valid regex is a usage error' $true (Test-Usage { Select-HarnessScenarios -Config $conf -Only '(' } '*not a valid regex*')
    & $add 'learning: needed by every scenario with a configured layout, by instances and by extension kinds; never by built-in negative cases' $false (
        (Test-HarnessNeedsLearn @($conf.Scenarios)[0]) -and (Test-HarnessNeedsLearn (@($conf.Scenarios) | Where-Object id -eq 'instances')) -and (Test-HarnessNeedsLearn (@($conf.Scenarios) | Where-Object id -eq 'ext-count')) -and
        @(Get-HarnessBuiltinNegatives -Transport | Where-Object { Test-HarnessNeedsLearn $_ }).Count -eq 0)
    # The schema file is generated from the validator: it must be current, and Test-Json must agree with the validator
    $schemaFile = Join-Path $RepoRoot 'schema/config.schema.json'
    $schemaText = [IO.File]::ReadAllText($schemaFile)
    & $add 'schema: schema/config.schema.json is what run.ps1 -WriteSchema generates now (regenerate it after changing Config.psm1)' $false ($schemaText -ceq (ConvertTo-HarnessJsonSchema))
    $agree = { param([string]$Json, [bool]$Accepted) $schemaOk = try { Test-Json -Json $Json -Schema $schemaText -ErrorAction Stop } catch { $false }; $schemaOk -eq $Accepted }
    & $add 'schema: Test-Json accepts the fixture configuration, like the validator' $false (& $agree $text $true)
    & $add 'schema: Test-Json accepts a class and resources on a VST3 plugin, like the validator' $false (& $agree (ConvertTo-HarnessJsonText -Value $rawCls) $true)
    # Every character Windows does not allow in a file name is refused in a resource name, by the validator and the schema
    $forbidden = @(foreach ($badChar in ':', '*', '?', '"', '<', '>', '|') {
            $rawBad = ConvertFrom-HarnessJson $text
            $rawBad['plugins']['bus']['resources'] = @("skin${badChar}dark")
            $badFound = @((Test-HarnessConfigData -Raw $rawBad -Kinds $extensions.Kinds).Problems)
            if (-not @($badFound -match '^config\.plugins\.bus\.resources\[0\]:').Count -or -not (& $agree (ConvertTo-HarnessJsonText -Value $rawBad) $false)) { $badChar }
        })
    & $add "configuration: a resource name with any of : * ? `" < > | is refused, by the schema too ($($forbidden -join ' '))" $true ($forbidden.Count -eq 0)
    $withFile = ConvertFrom-HarnessJson $text
    $withFile['layouts']['chain']['tracks'][0]['file'] = 'sources/voice.wav'
    (& $scenario $withFile 'chain')['keep'] = $true
    $fileConf = Test-HarnessConfigData -Raw $withFile -Kinds $extensions.Kinds
    $kept = @($fileConf.Config ? @($fileConf.Config.Scenarios | Where-Object { $_.id -cmatch '^chain-(offline|1x)-' }) : @())
    & $add "configuration: a source track may play a file; keep on a render holds for every scenario of its matrix, each knowing the id it was written with ($(@($fileConf.Problems) -join ' | '))" $false (
        @($fileConf.Problems).Count -eq 0 -and $fileConf.Config.Layouts['chain'].Tracks[0].File -ceq 'sources/voice.wav' -and $kept.Count -eq 4 -and @($kept | Where-Object { $_.keep -ne $true -or $_.baseId -cne 'chain' }).Count -eq 0 -and
        @($fileConf.Config.Scenarios | Where-Object { $_.id -ceq 'chain-repeat' })[0].keep -eq $false -and (Get-HarnessDryLayout).Tracks[0].File -ceq '' -and @(Get-HarnessBuiltinNegatives | Where-Object { $_.kind -ceq 'render' -and $_.keep -ne $false }).Count -eq 0)
    & $add 'schema: Test-Json accepts a source file on a track and keep on a render, like the validator' $false (& $agree (ConvertTo-HarnessJsonText -Value $withFile) $true)
    $withVariants = ConvertFrom-HarnessJson $text
    & $vary $withVariants @([ordered]@{ id = 'dry'; bypass = $true }, (& $gainVariant 'loud-up' ([ordered]@{ state = 'loud'; params = [ordered]@{ Trim = [ordered]@{ normalized = 0.75; display = '0.75' } } })), [ordered]@{ id = 'no-bus'; fx = [ordered]@{ gain = [ordered]@{ params = [ordered]@{ Gain = 0.125 } } }; bypass = @('bus') })
    $withVariants['plugins']['delay']['expectPdc'] = 'report'
    $withVariants['limits']['learnBatchSize'] = 8
    $variantConf = Test-HarnessConfigData -Raw $withVariants -Kinds $extensions.Kinds
    & $add "schema: Test-Json accepts variants, expectPdc `"report`" and learnBatchSize, like the validator ($(@($variantConf.Problems) -join ' | '))" $false (
        @($variantConf.Problems).Count -eq 0 -and $variantConf.Config.Limits.learnBatchSize -eq 8 -and @($variantConf.Config.Scenarios | Where-Object { $_.baseId -ceq 'chain-repeat' }).Count -eq 3 -and (& $agree (ConvertTo-HarnessJsonText -Value $withVariants) $true))
    & $add 'configuration: learnBatchSize is 32 unless given' $false ($conf.Limits.learnBatchSize -eq 32)
    # maxDiffDb "report", a tail, keepFirst: accepted where they belong, normalised per leg of a matrix
    $withReport = ConvertFrom-HarnessJson $text
    $rs = & $scenario $withReport 'chain-repeat'; $rs['maxDiffDb'] = 'report'; $rs['keep'] = $true; $rs['keepFirst'] = $true; $rs['tailSeconds'] = 0.5
    $rr = & $scenario $withReport 'routing'; $rr['maxDiffDb'] = 'report'; $rr['stems'][1]['maxDiffDb'] = -90
    (& $scenario $withReport 'chain')['tailSeconds'] = 0.5
    $withReport['negative'][0]['tailSeconds'] = 0.1; $withReport['negative'][0]['maxDiffDb'] = 'report'
    $reportConf = Test-HarnessConfigData -Raw $withReport -Kinds $extensions.Kinds
    $scOf = { param([string]$ScId) @($reportConf.Config ? @($reportConf.Config.Scenarios | Where-Object { $_.id -ceq $ScId }) : @())[0] }
    $repeatSc = & $scOf 'chain-repeat'
    $routingSc = & $scOf 'routing'
    & $add "configuration: maxDiffDb `"report`" is kept as the word; a stem without its own takes it, a stem with its own number keeps that ($(@($reportConf.Problems) -join ' | '))" $false (
        @($reportConf.Problems).Count -eq 0 -and $repeatSc.maxDiffDb -is [string] -and $repeatSc.maxDiffDb -ceq 'report' -and $routingSc.stems[0].Criteria.maxDiffDb -ceq 'report' -and
        $routingSc.stems[1].Criteria.maxDiffDb -eq -90 -and $routingSc.stems[1].Criteria.maxDiffDb -isnot [string] -and $repeatSc.keepFirst -eq $true -and (Test-HarnessScenarioReports $routingSc) -and
        -not (Test-HarnessScenarioReports (& $scOf 'bus')))
    & $add 'configuration: the frames of a tail are counted at the rate of each leg of a matrix (0.5 s: 22050 at 44100 Hz, 24000 at 48000 Hz)' $true (
        (& $scOf 'chain-offline-44100').tailFrames -eq 22050 -and (& $scOf 'chain-offline-48000').tailFrames -eq 24000 -and (& $scOf 'chain-1x-44100').tailSeconds -eq 0.5 -and $repeatSc.tailFrames -eq 24000)
    $negTail = @($reportConf.Config ? @($reportConf.Config.Negative) : @())[0]
    $builtinRenders = @(Get-HarnessBuiltinNegatives | Where-Object { $_.kind -ceq 'render' })
    & $add 'configuration: a negative render case may report its residual and have a tail; the built-in negatives have no tail and keep nothing first' $true (
        $negTail.maxDiffDb -ceq 'report' -and $negTail.tailFrames -eq 4800 -and $builtinRenders.Count -ge 2 -and
        @($builtinRenders | Where-Object { -not $_.PSObject.Properties['tailSeconds'] -or -not $_.PSObject.Properties['tailFrames'] -or -not $_.PSObject.Properties['keepFirst'] -or
                $_.tailSeconds -ne 0 -or $_.tailFrames -ne 0 -or $_.keepFirst -ne $false }).Count -eq 0)
    & $add 'configuration: a render without a tail has tailSeconds 0 and tailFrames 0, without keepFirst false' $false ((& $scOf 'bus').tailSeconds -eq 0 -and (& $scOf 'bus').tailFrames -eq 0 -and (& $scOf 'bus').keepFirst -eq $false)
    $withReportVariants = ConvertFrom-HarnessJson (ConvertTo-HarnessJsonText -Value $withReport)
    & $vary $withReportVariants @([ordered]@{ id = 'dry'; bypass = $true }, [ordered]@{ id = 'as-is' })
    $reportVariants = Test-HarnessConfigData -Raw $withReportVariants -Kinds $extensions.Kinds
    $rv = @($reportVariants.Config ? @($reportVariants.Config.Scenarios | Where-Object { $_.baseId -ceq 'chain-repeat' }) : @())
    & $add "configuration: each variant takes the tail and the reported residual of its scenario ($(@($reportVariants.Problems) -join ' | '))" $false (
        $rv.Count -eq 2 -and @($rv | Where-Object { $_.tailFrames -ne 24000 -or $_.tailSeconds -ne 0.5 -or $_.maxDiffDb -cne 'report' -or $_.keepFirst -ne $true }).Count -eq 0)
    & $add 'schema: Test-Json accepts maxDiffDb "report", a tail and keepFirst where the validator does' $false (& $agree (ConvertTo-HarnessJsonText -Value $withReport) $true)
    # Probe variables: the plugin's, a scenario's overrides, a variant's on top of those (a new map: the other variant and
    # every leg of the matrix keep the scenario's)
    $withProbe = ConvertFrom-HarnessJson $text
    & $probeOn $withProbe
    $withProbe['plugins']['bus']['probe']['EXAMPLE_PROBE_OUT']['min'] = 0
    $pChain = & $scenario $withProbe 'chain'
    $pChain['compare'] = 'none'; $pChain['probe'] = $true
    $pChain['variants'] = @([ordered]@{ id = 'shifted'; probe = [ordered]@{ EXAMPLE_PROBE_SCRIPT = [ordered]@{ file = 'probe/take1-shifted.json' }; EXAMPLE_PROBE_OUT = [ordered]@{ dir = $true; min = 2 } } }, [ordered]@{ id = 'plain' })
    (& $scenario $withProbe 'bus')['probe'] = [ordered]@{ EXAMPLE_PROBE_SCRIPT = [ordered]@{ file = 'probe/bus.json' }; EXAMPLE_PROBE_OUT = [ordered]@{ dir = $true } }
    (& $scenario $withProbe 'routing-alone')['probe'] = $false
    $probeConf = Test-HarnessConfigData -Raw $withProbe -Kinds $extensions.Kinds
    $pScOf = { param([string]$ScId) @($probeConf.Config ? @($probeConf.Config.Scenarios | Where-Object { $_.id -ceq $ScId }) : @())[0] }
    $probeText = { param($sc) ($sc -and $sc.probe) ? (@($sc.probe.get_Values() | ForEach-Object { '{0}={1}:{2}:{3}' -f $_.Name, $_.Kind, $_.File, $_.Min }) -join ',') : '' }
    $pb = $probeConf.Config ? $probeConf.Config.Plugins['bus'].Probe : $null
    & $add "configuration: a plugin declares a file and a dir probe variable; the dir's min is 1 unless given ($(@($probeConf.Problems) -join ' | '))" $false (
        @($probeConf.Problems).Count -eq 0 -and $pb.get_Count() -eq 2 -and $pb['EXAMPLE_PROBE_SCRIPT'].Kind -ceq 'file' -and $pb['EXAMPLE_PROBE_SCRIPT'].File -ceq 'probe/take1.json' -and
        $pb['EXAMPLE_PROBE_OUT'].Kind -ceq 'dir' -and $pb['EXAMPLE_PROBE_OUT'].Min -eq 0 -and @(Get-HarnessPluginEnvNames $probeConf.Config) -join ',' -ceq 'EXAMPLE_PROBE_OUT,EXAMPLE_PROBE_SCRIPT' -and
        (@($conf.Plugins['bus'].Probe.get_Keys()).Count -eq 0) -and @(Get-HarnessPluginEnvNames $conf).Count -eq 0 -and @(Get-HarnessPluginEnvNames ([pscustomobject]@{ Name = 'hand' })).Count -eq 0)
    $minOne = ConvertFrom-HarnessJson $text
    & $probeOn $minOne
    $minOneConf = Test-HarnessConfigData -Raw $minOne -Kinds $extensions.Kinds
    & $add 'configuration: a dir probe variable without min has min 1' $false ($minOneConf.Config -and $minOneConf.Config.Plugins['bus'].Probe['EXAMPLE_PROBE_OUT'].Min -eq 1)
    $legs = @('chain-offline-44100', 'chain-offline-48000', 'chain-1x-44100', 'chain-1x-48000')
    & $add 'configuration: a variant''s probe override applies to that variant only, the other variant and every leg of the matrix keep the scenario''s (the shared map is not changed)' $false (
        @($legs | Where-Object { (& $probeText (& $pScOf "$_-shifted")) -cne 'EXAMPLE_PROBE_SCRIPT=file:probe/take1-shifted.json:0,EXAMPLE_PROBE_OUT=dir::2' }).Count -eq 0 -and
        @($legs | Where-Object { (& $probeText (& $pScOf "$_-plain")) -cne 'EXAMPLE_PROBE_SCRIPT=file:probe/take1.json:0,EXAMPLE_PROBE_OUT=dir::0' }).Count -eq 0)
    & $add 'configuration: a scenario''s probe overrides replace the file and keep the plugin''s min when they give none (plugin min 0, { "dir": true }: 0)' $false (
        (& $probeText (& $pScOf 'bus')) -ceq 'EXAMPLE_PROBE_SCRIPT=file:probe/bus.json:0,EXAMPLE_PROBE_OUT=dir::0' -and $pb['EXAMPLE_PROBE_SCRIPT'].File -ceq 'probe/take1.json')
    & $add 'configuration: probe false is no probe; renders without probe of a layout with the probe plugin are accepted with every compare (dry, repeat, a variant); built-in negatives have probe null' $false (
        $null -eq (& $pScOf 'routing-alone').probe -and $null -eq (& $pScOf 'chain-repeat').probe -and $null -eq (& $pScOf 'chain-block').probe -and $null -eq (& $pScOf 'chain-bypass').probe -and
        $null -ne (& $pScOf 'bus').probe -and @(Get-HarnessBuiltinNegatives | Where-Object { $_.kind -ceq 'render' -and (-not $_.PSObject.Properties['probe'] -or $null -ne $_.probe) }).Count -eq 0 -and
        @($probeConf.Config.Negative | Where-Object { $_.kind -ceq 'render' -and $null -ne $_.probe }).Count -eq 0)
    & $add 'schema: Test-Json accepts probe on a plugin, probe true and an object on a render, and probe on a variant, like the validator' $false (& $agree (ConvertTo-HarnessJsonText -Value $withProbe) $true)
    $taggedRaw = ConvertFrom-HarnessJson $text
    foreach ($item in @($taggedRaw['scenarios']) + @($taggedRaw['negative'])) { $item['tags'] = @('quick', 'group.2-a_b') }
    (& $scenario $taggedRaw 'chain')['compare'] = 'none'
    (& $scenario $taggedRaw 'chain')['variants'] = @([ordered]@{ id = 'dry'; bypass = $true })
    $checkedTags = Test-HarnessConfigData -Raw $taggedRaw -Kinds $extensions.Kinds
    & $add 'tags: all five built-in kinds and configuration negatives accept tags in the validator and schema' $false (
        -not $checkedTags.Problems.Count -and (& $agree (ConvertTo-HarnessJsonText -Value $taggedRaw) $true) -and
        @($checkedTags.Config.Scenarios.kind | Where-Object { $_ -cne 'fixture-count' } | Sort-Object -Unique).Count -eq 5 -and
        @($checkedTags.Config.Negative | Where-Object { ($_.tags -join ',') -cne 'quick,group.2-a_b' }).Count -eq 0)
    $taggedLegs = @($checkedTags.Config.Scenarios | Where-Object { $_.id -clike 'chain-*-dry' })
    & $add 'tags: all four matrix and variant legs keep both tags' $false (
        $taggedLegs.Count -eq 4 -and @($taggedLegs | Where-Object { ($_.tags -join ',') -cne 'quick,group.2-a_b' }).Count -eq 0)
    & $add 'tags: the extension validator receives no tags and its scenario still carries them' $false (
        -not $checkedTags.Problems.Count -and (@($checkedTags.Config.Scenarios | Where-Object id -CEQ 'ext-count')[0].tags -join ',') -ceq 'quick,group.2-a_b')
    & $add 'tags: absent tags become an empty array' $false ($conf.Scenarios[0].tags -is [array] -and -not $conf.Scenarios[0].tags.Count)
    foreach ($tagMutation in $tagMutations) {
        $editTag = { param($c) (& $scenario $c 'bus')['tags'] = $tagMutation.Value }.GetNewClosure()
        $mutations += @{ L = "tags: $($tagMutation.Name)"; E = $editTag; M = 'tags' }
        & $add "tags: the validator rejects $($tagMutation.Name)" $true (
            @((& $problems $editTag) -like 'config.scenarios*.tags*').Count -gt 0)
    }
    $invalidExtensionTag = { param($c) (& $scenario $c 'ext-count')['tags'] = @('Bad') }
    & $add 'tags: the extension tag is validated by the harness' $true (@((& $problems $invalidExtensionTag) -like 'config.scenarios*.tags*').Count -gt 0)
    $selectionRaw = ConvertFrom-HarnessJson $text
    (& $scenario $selectionRaw 'chain')['tags'] = @('quick')
    (& $scenario $selectionRaw 'bus')['tags'] = @('other')
    $selectionRaw['negative'][0]['tags'] = @('quick')
    $selectionConf = (Test-HarnessConfigData -Raw $selectionRaw -Kinds $extensions.Kinds).Config
    $chosen = Select-HarnessScenarios -Config $selectionConf -TagFilter quick
    & $add 'tags: selection picks tagged expanded scenarios and configured negatives, excluding built-ins' $false (
        $chosen.Positive.Count -eq 4 -and $chosen.Negative.Count -eq 1 -and $chosen.Negative[0].id -ceq $selectionRaw['negative'][0]['id'])
    $chosen = Select-HarnessScenarios -Config $selectionConf -TagFilter quick, other -Only '^bus$' -NoNegative
    & $add 'tags: -Only intersects the union of tags' $false (($chosen.Positive.id -join ',') -ceq 'bus' -and -not $chosen.Negative.Count)
    $onlyAndTagsConf = [pscustomobject]@{
        Scenarios = @(
            [pscustomobject]@{ id = 'a'; kind = 'render'; builtin = $false; tags = @('quick') }
            [pscustomobject]@{ id = 'b'; kind = 'render'; builtin = $false; tags = @() }
        )
        Negative  = @()
    }
    $chosen = Select-HarnessScenarios -Config $onlyAndTagsConf -Only '^(?:a|b)$' -TagFilter quick
    & $add 'tags: -Only matching a tagged and an untagged scenario with -Tags picks only the tagged one' $false (
        ($chosen.Positive.id -join ',') -ceq 'a' -and -not $chosen.Negative.Count)
    & $add 'tags: -Only matching only untagged scenarios with -Tags is a usage error' $true (
        Test-Usage { Select-HarnessScenarios -Config $onlyAndTagsConf -Only '^b$' -TagFilter quick } '*-Tags and the other selection options picked no scenario*')
    $onlyBothConf = [pscustomobject]@{
        Scenarios = @([pscustomobject]@{ id = 'gain-a'; kind = 'render'; builtin = $false; tags = @() })
        Negative  = @([pscustomobject]@{ id = 'neg-gain-b'; kind = 'render'; builtin = $false; tags = @() })
    }
    $bothPicked = Select-HarnessScenarios -Config $onlyBothConf -Only 'gain'
    & $add 'selection: -Only picks both matching positive scenarios and configuration negatives' $false (
        ($bothPicked.Positive.id -join ',') -ceq 'gain-a' -and ($bothPicked.Negative.id -join ',') -ceq 'neg-gain-b')
    & $add 'tags: -NoNegative removes even tagged configuration negatives' $false (
        -not (Select-HarnessScenarios -Config $selectionConf -TagFilter quick -NoNegative).Negative.Count)
    & $add 'tags: unknown tags are usage errors even beside a known tag' $true (
        Test-Usage { Select-HarnessScenarios -Config $selectionConf -TagFilter quick, typo } "*no scenario tagged 'typo'*")
    $suiteModule = Get-Module Suite
    & $add 'tags: the option splits on commas and blanks and drops repeated tags' $false (
        (@(& $suiteModule { Get-HarnessTagFilter 'quick, other quick' }) -join ',') -ceq 'quick,other')
    & $add 'tags: bad syntax is a usage error' $true (Test-Usage { & $suiteModule { Get-HarnessTagFilter 'Quick' } } '*must match*')
    $softHyphenTag = "qu$([char]0xAD)ick"
    & $add 'tags: a -Tags value with a soft hyphen is a usage error' $true (
        (Test-Usage { & $suiteModule { param($TagText) Get-HarnessTagFilter $TagText } $softHyphenTag } '*must match*') -and
        (Test-Usage { Select-HarnessScenarios -Config $selectionConf -TagFilter $softHyphenTag } '*no scenario tagged*'))
    & $add 'tags: an explicitly empty option is a usage error' $true (Test-Usage { & $suiteModule { Get-HarnessTagFilter '' } } '*must match*')
    foreach ($selector in 'Tags', 'Rerun') {
        $boundOptions = @{ List = 'params' }; $boundOptions[$selector] = ''
        & $add "selection: -$selector with -List is a usage error" $true (
            Test-Usage { Test-HarnessListRequest -Bound $boundOptions } "*-$selector does not go with -List*")
    }
    $chosen = Select-HarnessScenarios -Config $selectionConf -Pick 'BUS','chain' -NoNegative
    & $add 'rerun selection: Pick matches whole ids case-sensitively' $false (-not $chosen.Positive.Count)
    $cfgNegId = $selectionRaw['negative'][0]['id']
    $pickedNeg = Select-HarnessScenarios -Config $selectionConf -Pick $cfgNegId, 'neg-timeout'
    & $add 'rerun selection: Pick includes matching configuration and built-in negatives' $false (
        -not $pickedNeg.Positive.Count -and ($pickedNeg.Negative.id -join ',') -ceq "$cfgNegId,neg-timeout")
    $droppedNeg = Select-HarnessScenarios -Config $selectionConf -Pick $cfgNegId, 'neg-timeout' -NoNegative
    & $add 'rerun selection: -NoNegative still drops negatives named in Pick' $false (
        -not $droppedNeg.Positive.Count -and -not $droppedNeg.Negative.Count)
    $structural = @($mutations | Where-Object { $_.L -clike 'tags: *' -or $_.L -in 'an unknown key at the top', 'an unknown key in a scenario', 'schema 2', 'a string where a number belongs', 'a sample rate out of range', 'a scenario id that breaks the pattern', 'an unknown expected outcome', 'a negative case without expectDetail',
            'a state with both a template and a state file', 'a template state without the FX number', 'an unknown JSFX', 'an unknown send mode', 'a pan out of range', 'a range of one number', 'a range of three numbers', 'savereopen with 0 cycles', 'an unknown host setting', 'a render mode axis in the matrix of a device scenario (the device step renders nothing)',
            'a transport state with an unknown transport (recording is no state the harness can be asked for)', 'a transport state with an unknown monitoring mode', 'a transport state without arm', 'a transport state whose arm is not a boolean',
            'an unknown key in a transport state', 'an unknown key in the expectation of a state', 'an unknown input expectation', 'an unknown channel layout of a feed', 'a state window shorter than 64 samples', 'a negative settle time',
            'a transport scenario without states', 'a transport scenario of 65 states', 'a render mode axis in the matrix of a transport scenario (nothing is rendered)', 'Run FX when stopped that is not a boolean', 'a state name that breaks the pattern',
            'a tool JSFX of the transport kind configured as a plugin', 'a file that is not a string', 'keep on a device scenario (only renders are kept)', 'keep in a negative case', 'keep that is not a boolean',
            'variants on a device scenario (only renders have variants)', 'variants in a negative case', 'a variant without an id', 'a variant id that breaks the pattern', 'an empty list of variants', 'more than 1000 variants',
            'an unknown key in a variant', 'an unknown key in the FX of a variant', 'the FX of a variant with nothing in it', 'a variant with an empty fx', 'an expectPdc word other than report', 'a learn batch size of 0', 'a learn batch size of 257',
            'a maxDiffDb word other than report (Report: the word is case sensitive)', 'a maxDiffDb word other than report (reported)', 'a maxDiffDb of true', 'a maxDiffDb of 25', 'a tail of -1 s', 'a tail of 60.5 s', 'a tail given as a string',
            'a tail on a savereopen scenario (only renders have one)', 'a tail on a device scenario', 'a tail on a transport scenario', 'keepFirst that is not a boolean', 'keepFirst in a negative case', 'keepFirst on a device scenario',
            'a probe variable name in lower case', 'a probe variable name of two characters', 'a probe value that is a path (a string)', 'an empty probe value', 'a probe value with both file and dir', 'a probe dir that is not a boolean',
            'a probe min without dir', 'a probe min of 33', 'a probe file with a min', 'probe on a device scenario', 'probe on a savereopen scenario', 'probe on a transport scenario', 'probe in a negative render case',
            'a class without its cid', 'a class without its name', 'a class without its vendor', 'a class ID of 31 hex digits', 'a class ID with a character that is not hex', 'a class name with a control character',
            'a class vendor with a C1 control character', 'an empty class name', 'a class name of 121 characters', 'a resource name with a backslash', 'a resource name with a slash', 'the resource name ..',
            'the resource name .', 'an empty resource name', 'a resource name of 121 characters', 'a resource given twice', 'nine resources', 'an empty list of resources',
            'a resource name ending in a dot (Windows reads Helper.dll. as Helper.dll)', 'a resource name ending in a space', 'a resource name of dots only (Windows reads ... as the directory itself)', 'a resource name of a dot and a space' })
    $disagree = @(foreach ($mu in $structural) {
            $raw = ConvertFrom-HarnessJson $text
            & $mu.E $raw
            if (-not (& $agree (ConvertTo-HarnessJsonText -Value $raw) $false)) { $mu.L }
        })
    & $add "schema: Test-Json rejects the structural mutations the validator rejects ($($disagree -join ', '))" $true ($structural.Count -eq 106 -and $disagree.Count -eq 0)
    $cases
}

# ---------------------------------------------------------------- projects, Lua jobs, plugins, learning
function Get-ProjectCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $configFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $conf = Read-HarnessConfig -Path $configFile -Kinds (Import-HarnessExtensions (Read-HarnessConfigExtensions $configFile)).Kinds
    $bus = $conf.Layouts['bus']
    $blocks = @{}
    foreach ($t in $conf.Layouts.get_Values()) { foreach ($t2 in $t.Tracks) { foreach ($fx in $t2.Fx) { $blocks[$fx.Variant] = @("<VST `"VST3: $($fx.Plugin)`" x.vst3 0 `"`" 1{0123456789ABCDEF0123456789ABCDEF} `"`"", 'STATE', '>') } } }
    $text = New-HarnessProjectText -Layout $bus -Blocks $blocks -SourceWav 'S.wav' -RenderDir 'D' -RenderName 'N' -SampleRate 44100 -Channels 2 -Mode '1x' -Bypass @('bus') -VolumeScale 0.5
    & $add 'project: folder flags open the folder on the bus track and close it on the last child' $false (@([regex]::Matches($text, 'ISBUS (\S+ \S+)') | ForEach-Object { $_.Groups[1].Value }) -join ',' -ceq '1 1,0 0,2 -1')
    & $add 'project: the source signal is an item on the source tracks only; the folder track has none' $false ([regex]::Matches($text, 'FILE "S.wav"').Count -eq 2)
    # Two plugin ids that differ only by a soft hyphen (ids from a configuration cannot, the id pattern refuses it): -Bypass of one
    # writes BYPASS 1 for that one only
    $softId = 'e' + [char]0xAD + 'q'
    $bypassLayout = [pscustomobject]@{ Tracks = @(
            [pscustomobject]@{ Name = 'A'; Source = $true; Folder = $false; Depth = 0; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @(); Fx = @(
                    [pscustomobject]@{ Plugin = 'eq'; Bypass = $false; Variant = 'v-plain' }
                    [pscustomobject]@{ Plugin = $softId; Bypass = $false; Variant = 'v-soft' }) }) }
    $bypassText = New-HarnessProjectText -Layout $bypassLayout -Blocks @{ 'v-plain' = @('<VST "plain"', '>'); 'v-soft' = @('<VST "soft"', '>') } -SourceWav 'S' -RenderDir 'D' -RenderName 'N' -Bypass @($softId)
    & $add 'project: -Bypass of a plugin id reaches only the id that matches ordinally, not one that differs by an ignorable character' $false (
        [regex]::Matches($bypassText, 'BYPASS 1 0 0').Count -eq 1 -and $bypassText.IndexOf('BYPASS 1 0 0', [StringComparison]::Ordinal) -gt $bypassText.IndexOf('<VST "plain"', [StringComparison]::Ordinal))
    & $add 'project: -Bypass of a plugin id writes BYPASS 1 before that FX only' $false ([regex]::Matches($text, 'BYPASS 1 0 0').Count -eq 1 -and $text.IndexOf('BYPASS 1 0 0') -lt $text.IndexOf('NAME "Vox 1"'))
    & $add 'project: the volume scale applies to source tracks only (Vox 2: 0.5 x 0.5; the bus keeps 1)' $false ($text -match 'VOLPAN 0.25 ' -and $text -match 'NAME "Bus"\n    VOLPAN 1 ')
    & $add 'project: rate, channels, 1x speed and the float WAV render format are written' $false ($text -match 'RENDER_FMT 0 2 44100' -and $text -match 'RENDER_1X 1' -and $text -match 'SAMPLERATE 44100 ' -and $text -match 'ZXZhdyAAAQ==')
    & $add 'project: the learned block lines are written as they are' $false ([regex]::Matches($text, '(?m)^      STATE$').Count -eq 3)
    & $add 'project: -NoFx writes no FXCHAIN (the dry reference)' $false ((New-HarnessProjectText -Layout $bus -SourceWav 'S' -RenderDir 'D' -RenderName 'N' -NoFx) -notmatch 'FXCHAIN')
    & $add 'project: a plugin without a learned block is an error, never a hand-written block' $true ($(try { $null = New-HarnessProjectText -Layout $bus -Blocks @{} -SourceWav 'S' -RenderDir 'D' -RenderName 'N'; $false } catch { $_.Exception.Message -like '*no learned block*' }))
    $rl = $conf.Layouts['routing']
    $rb = @{}
    foreach ($t2 in $rl.Tracks) { foreach ($fx in $t2.Fx) { $rb[$fx.Variant] = @('<VST "x"', 'S', '>') } }
    $rt = New-HarnessProjectText -Layout $rl -Blocks $rb -SourceWav 'S.wav' -Sources @{ Drums = 'D.wav' } -RenderDir 'D' -RenderName 'N' -Stems @('Drums', 'Cue')
    $part = { param($name) [regex]::Match($rt, "(?s)  <TRACK\n    NAME `"$name`"\n.*?\n  >\n").Value }
    & $add 'project: pan, mute and the master send are written per track' $false (
        (& $part 'Drums') -match 'VOLPAN 1 -0.5 -1 -1 1' -and (& $part 'Keys') -match 'MUTESOLO 1 0 0' -and (& $part 'Drums') -match 'MUTESOLO 0 0 0' -and (& $part 'Cue') -match 'MAINSEND 0 0' -and (& $part 'Verb') -match 'MAINSEND 1 0')
    & $add 'project: a send is a receive of the receiving track: source track index, mode (0 post-fader, 3 pre-fader) and volume' $false (
        (& $part 'Verb') -match "AUXRECV 0 0 0.5 0 0 0 0 0 0 -1:U 0 -1 ''" -and (& $part 'Verb') -match 'AUXRECV 1 0 1 0 ' -and (& $part 'Cue') -match 'AUXRECV 0 3 1 0 ' -and (& $part 'Drums') -notmatch 'AUXRECV' -and [regex]::Matches($rt, 'AUXRECV').Count -eq 3)
    $pfx = [pscustomobject]@{ Tracks = @(
            [pscustomobject]@{ Name = 'A'; Source = $true; Folder = $false; Depth = 0; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @([pscustomobject]@{ To = 'B'; Mode = 'prefx'; Volume = 0.25 }); Fx = @() }
            [pscustomobject]@{ Name = 'B'; Source = $false; Folder = $false; Depth = 0; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @(); Fx = @() }) }
    & $add 'project: a pre-FX send is mode 1' $false ((New-HarnessProjectText -Layout $pfx -SourceWav 'S' -RenderDir 'D' -RenderName 'N') -match 'AUXRECV 0 1 0.25 0 ')
    # Two tracks whose names differ only by a soft hyphen: the send and the stem reach the one named exactly
    $softName = 'Voi' + [char]0xAD + 'ce'
    $ordinalLayout = [pscustomobject]@{ Tracks = @(
            [pscustomobject]@{ Name = 'Voice'; Source = $true; Folder = $false; Depth = 0; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @([pscustomobject]@{ To = $softName; Mode = 'post'; Volume = 1.0 }); Fx = @() }
            [pscustomobject]@{ Name = $softName; Source = $false; Folder = $false; Depth = 0; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @(); Fx = @() }) }
    $ordinalText = New-HarnessProjectText -Layout $ordinalLayout -SourceWav 'S' -RenderDir 'D' -RenderName 'N' -Stems @($softName)
    $softAt = $ordinalText.IndexOf("NAME `"$softName`"", [StringComparison]::Ordinal)
    & $add 'project: a send and a stem reach only the track named exactly, not one that differs by an ignorable character' $false (
        $softAt -gt 0 -and [regex]::Matches($ordinalText, 'AUXRECV').Count -eq 1 -and $ordinalText.IndexOf('AUXRECV', [StringComparison]::Ordinal) -gt $softAt -and
        [regex]::Matches($ordinalText, '(?m)^    SEL 1$').Count -eq 1 -and $ordinalText.IndexOf('    SEL 1', [StringComparison]::Ordinal) -gt $softAt)
    & $add 'project: a track with a signal of its own gets that file; the other source tracks the shared one' $false ((& $part 'Drums') -match 'FILE "D.wav"' -and (& $part 'Keys') -match 'FILE "S.wav"' -and (& $part 'Verb') -notmatch 'FILE')
    $lt = New-HarnessProjectText -Layout $rl -Blocks $rb -SourceWav 'S.wav' -Sources @{ Drums = 'F.wav' } -Lengths @{ Drums = 0.29478458049886624 } -RenderDir 'D' -RenderName 'N' -Seconds 0.5
    $lpart = { param($name) [regex]::Match($lt, "(?s)  <TRACK
    NAME `"$name`"
.*?
  >
").Value }
    & $add 'project: the item of a track that plays a file is as long as the file (every digit of the length written); the other items as long as the test signal; all at position 0' $false (
        (& $lpart 'Drums') -match '(?m)^      POSITION 0
      LENGTH 0\.29478458049886624
' -and (& $lpart 'Keys') -match '(?m)^      LENGTH 0\.5
' -and [regex]::Matches($lt, 'LENGTH ').Count -eq 2)
    $ltHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.UTF8Encoding]::new($false).GetBytes($lt))).ToLowerInvariant()
    $looped = New-HarnessProjectText -Layout $rl -Blocks $rb -SourceWav 'S.wav' -Sources @{ Drums = 'F.wav' } -Lengths @{ Drums = 0.29478458049886624 } -RenderDir 'D' -RenderName 'N' -Seconds 0.5 -NoLoop
    & $add "project: without -NoLoop the text is the one of before, byte for byte; with it every item plays its source once (LOOP 0 right after its LENGTH), nothing else changes ($ltHash)" $true (
        $ltHash -ceq 'ab00bbf3588784f5a57a1846324f66ec7832554f95b50d7606330509127c769b' -and $lt -cnotmatch 'LOOP' -and [regex]::Matches($looped, '(?m)^      LOOP 0$').Count -eq 2 -and
        $looped -ceq ($lt -replace '(?m)^(      LENGTH [^\n]*\n)', "`${1}      LOOP 0`n"))
    # The stand-in plays an item longer than its file as REAPER does with "loop source" on, unless the item has LOOP 0
    $loopSrc = Join-Path $Tmp 'loop-src.wav'
    [HarnessWav]::Write($loopSrc, 48000, 1, 'float32', $false, [double[]](0.5, 0.25, 0.125, 0.0625))
    $loopLayout = [pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'A'; Source = $true; Folder = $false; Depth = 0; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @(); Fx = @() }) }
    $fakeOf = { param([switch]$NoLoop) @((Get-FakeMix (New-HarnessProjectText -Layout $loopLayout -SourceWav $loopSrc -Lengths @{ A = (Get-HarnessItemLength 10 48000) } -RenderDir 'D' -RenderName 'N' -Channels 1 -NoLoop:$NoLoop)).Master) -join ',' }
    & $add "stand-in: an item longer than its file plays the file again, unless it has LOOP 0: then the rest is silent ($(& $fakeOf) / $(& $fakeOf -NoLoop))" $true (
        (& $fakeOf) -ceq '0.5,0.25,0.125,0.0625,0.5,0.25,0.125,0.0625,0.5,0.25' -and (& $fakeOf -NoLoop) -ceq '0.5,0.25,0.125,0.0625,0,0,0,0,0,0')
    & $add 'project: with stems each file is named <name>-stem-<track>, REAPER renders master and stems, only the stem tracks are selected' $false (
        $rt -match 'RENDER_PATTERN "N-stem-\$track"' -and $rt -match 'RENDER_STEMS 1' -and (@([regex]::Matches($rt, 'SEL (\d)') | ForEach-Object { $_.Groups[1].Value }) -join '') -ceq '1001')
    # The files a render expects are the ones its render pattern makes REAPER write ($track is Master for the master)
    $wf = Get-HarnessRunFiles 'W' 'N' @('Drums', 'Cue')
    $pat = [regex]::Match($rt, 'RENDER_PATTERN "([^"]*)"').Groups[1].Value
    & $add "work files: the project, the master and each stem are where the render pattern puts them ($(Split-Path -Leaf $wf.Wav), $(Split-Path -Leaf $wf.Stems['Cue']))" $false (
        (Split-Path -Leaf $wf.Project) -ceq 'N.rpp' -and (Split-Path -Leaf $wf.Wav) -ceq "$($pat.Replace('$track', 'Master')).wav" -and
        (Split-Path -Leaf $wf.Stems['Drums']) -ceq "$($pat.Replace('$track', 'Drums')).wav" -and (Split-Path -Leaf $wf.Stems['Cue']) -ceq "$($pat.Replace('$track', 'Cue')).wav" -and
        (Split-Path -Leaf (Get-HarnessRunFiles 'W' 'N').Wav) -ceq 'N.wav')
    # No stem of the test render of scenario x takes a file of its first or variant render (with or without stems of
    # their own): not a stem named first (the first render's master without stems), first-Master or variant-a
    $tf = Get-HarnessRunFiles 'W' 'x' @('first', 'first-Master', 'variant', 'variant-a', 'Master2')
    $testFiles = @($tf.Project, $tf.Wav) + @($tf.Stems.get_Values())
    $clash = @(foreach ($rf in @((Get-HarnessRunFiles 'W' 'x-first'), (Get-HarnessRunFiles 'W' 'x-first' @('a')), (Get-HarnessRunFiles 'W' 'x-variant'), (Get-HarnessRunFiles 'W' 'x-variant' @('a')))) {
            foreach ($f in @($rf.Project, $rf.Wav) + @($rf.Stems.get_Values())) { if ($f -in $testFiles) { Split-Path -Leaf $f } }
        })
    & $add "work files: no stem takes the name of a file of the scenario's first or variant render (file names ignore case)$($clash.Count ? ": $($clash -join ', ')" : '')" $true ($clash.Count -eq 0)
    # The files the scenarios of a round share start with _, which no scenario id does: a scenario named like one
    # renders into a file of its own
    $sigCtx = [pscustomobject]@{ Work = $Tmp; Signals = @{}; Files = [Collections.Generic.List[string]]::new(); Signal = [pscustomobject]@{ Seconds = 0.5; Seed = 1; NoiseDb = -20.0; SineHz = 0.0; SineDb = -20.0 } }
    $sig = Get-HarnessSignal $sigCtx 48000 2
    $dryName = Get-HarnessReferenceName 'l' 48000 512 'offline' 2
    & $add "work files: a scenario named like a dry reference or a signal renders into a file of its own ($dryName, $(Split-Path -Leaf $sig))" $true (
        $dryName -ceq '_dry-l-48000-512-offline-2' -and (Get-HarnessReferenceName 'l' 48000 512 'offline' 2 @('A') $false) -clike '_dry-l-48000-512-offline-2-noaf-stems-*' -and
        (Split-Path -Leaf $sig) -ceq '_signal-48000-2-0.wav' -and (Test-Path -LiteralPath $sig) -and
        (Get-HarnessRunFiles $Tmp 'dry-l-48000-512-offline-2').Wav -notin @((Get-HarnessRunFiles $Tmp $dryName).Wav, $sig) -and (Get-HarnessRunFiles $Tmp 'signal-48000-2-0').Wav -notin @($sig))
    & $add 'work files: a dry reference with a tail is another render, its name ends in -tail<frames>; without a tail the name is as before' $true (
        (Get-HarnessReferenceName 'l' 48000 512 'offline' 2 @() $true $true 480) -ceq '_dry-l-48000-512-offline-2-tail480' -and (Get-HarnessReferenceName 'l' 48000 512 'offline' 2 @() $true $true 0) -ceq $dryName -and
        (Get-HarnessReferenceName 'l' 48000 512 'offline' 2 @('A') $false $true 480) -clike '_dry-l-48000-512-offline-2-noaf-stems-*-tail480')
    & $add 'project: without stems one file named as asked, no stem render, no track selected' $false ($text -match 'RENDER_PATTERN "N"' -and $text -notmatch 'RENDER_STEMS' -and $text -notmatch 'SEL 1')
    $lp = New-HarnessLearnProjectText -Variants @([pscustomobject]@{ Key = 'gain|'; State = '' }, [pscustomobject]@{ Key = 'gain@quiet|'; State = 'quiet' }) -States @{ 'gain@quiet|' = @('<VST "q"', 'Q', '>') }
    & $add 'learn project: an empty track per variant, the state block already on the track of a named state' $false ($lp -match '(?s)NAME "learn-1"\n    NCHAN 2\n  >\n  <TRACK\n    NAME "learn-2"\n    NCHAN 2\n    <FXCHAIN\n      BYPASS 0 0 0\n      <VST "q"\n      Q\n      >\n    >')
    & $add 'learn project: a named state without its block is an error' $true ($(try { $null = New-HarnessLearnProjectText -Variants @([pscustomobject]@{ Key = 'k'; State = 's' }); $false } catch { $true }))
    $lpn = New-HarnessLearnProjectText -Variants @([pscustomobject]@{ Key = 'gain|'; State = '' }, [pscustomobject]@{ Key = 'gain@quiet|'; State = 'quiet' }) -States @{ 'gain@quiet|' = @('<VST "q"', 'Q', '>') } -TrackNames @('learn-1', 'Vox 1')
    & $add 'learn project: a track gets the name it is given (the template track of its state) and keeps its block' $false (
        $lpn -match '(?s)NAME "learn-1"\n    NCHAN 2\n  >\n  <TRACK\n    NAME "Vox 1"\n    NCHAN 2\n    <FXCHAIN\n      BYPASS 0 0 0\n      <VST "q"' -and
        (New-HarnessLearnProjectText -Variants @([pscustomobject]@{ Key = 'gain|'; State = '' }) -TrackNames @('')) -match 'NAME "learn-1"')
    $jsb = Get-HarnessFxBlocks "<REAPER_PROJECT`n  <TRACK`n    NAME t`n    <FXCHAIN`n      BYPASS 1 0 0`n      <JS `"reaper-harness/a b.jsfx`" `"`"`n        0 -`n      >`n    >`n  >`n>`n"
    & $add 'saved project: a JS block is found with its path under Effects (quoted when it holds a space); an unquoted track name is read too' $false (
        @($jsb['t']).Count -eq 1 -and @($jsb['t'])[0].Kind -ceq 'JS' -and @($jsb['t'])[0].File -ceq 'reaper-harness/a b.jsfx' -and @($jsb['t'])[0].Bypass)
    & $add 'tokens: REAPER quotes a string with ", '' or ` (one the text does not hold)' $false (((ConvertFrom-HarnessRppTokens "VST 'a `"b`"' ``c'd`` `"`" e") -join '|') -ceq 'VST|a "b"|c''d||e')
    & $add 'project: a double quote in a name or path is refused' $true ($(try { $null = New-HarnessProjectText -Layout $bus -SourceWav 'a"b' -RenderDir 'D' -RenderName 'N' -NoFx; $false } catch { $true }))
    $saved = "<REAPER_PROJECT 0.1`n  <TRACK`n    NAME `"learn-1`"`n    <FXCHAIN`n      BYPASS 1 0 0`n      <VST `"VST3: Fixture Gain (Fixture Audio)`" `"Fixture Gain.vst3`" 0 `"`" 1234567890{5a1b2c3d4e5f60718293a4b5c6d7e8f9} `"`"`n        AAAA`n        <NESTED`n          x`n        >`n      >`n    >`n  >`n  <TRACK`n    NAME `"learn-2`"`n  >`n>`n"
    $fb = Get-HarnessFxBlocks $saved
    $b1 = @($fb['learn-1'])
    & $add 'saved project: the block is found per track, with name, uid, upper-case class ID, bypass state and nested sub-blocks kept' $false (
        $b1.Count -eq 1 -and $b1[0].Name -ceq 'VST3: Fixture Gain (Fixture Audio)' -and $b1[0].Uid -ceq '1234567890' -and $b1[0].Cid -ceq '5A1B2C3D4E5F60718293A4B5C6D7E8F9' -and $b1[0].Bypass -and
        $b1[0].Lines.Count -eq 6 -and $b1[0].Lines[-1] -ceq '>' -and @($fb['learn-2']).Count -eq 0)
    & $add 'saved project: a block that is not closed is an error' $true ($(try { $null = Get-HarnessFxBlocks "<TRACK`n NAME x`n <VST `"a`" b 0 `"`" 1{0123456789ABCDEF0123456789ABCDEF} `"`"`n AAAA`n"; $false } catch { $true }))
    # What a render is given to load, for the module check: the installed plugins whose class ID is in its project
    $heldCtx = @{ Installed = @{ gain = @{ Info = @{ Cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9' } }; bus = @{ Info = @{ Cid = '0123456789ABCDEF0123456789ABCDEF' } } } }
    $heldFile = Join-Path $Tmp 'held.rpp'
    $heldIn = { param([string]$ProjectText) [IO.File]::WriteAllText($heldFile, $ProjectText); $idsHeld = & (Get-Command Invoke-HarnessRender).Module { param($c, $f) Get-HarnessProjectPlugins $c $f } $heldCtx $heldFile; ($null -eq $idsHeld) ? 'not known' : "[$($idsHeld -join ',')]" }
    & $add 'project: the plugins it holds are the installed ones whose class ID is in it, in any case; a project without FX or with a JSFX only holds none' $false (
        (& $heldIn $text) -ceq '[bus]' -and (& $heldIn '<VST "x" x.vst3 0 "" 7{5a1b2c3d4e5f60718293a4b5c6d7e8f9} ""') -ceq '[gain]' -and (& $heldIn '<JS "x/y.jsfx" ""') -ceq '[]')
    [IO.File]::Delete($heldFile)
    & $add 'project: which plugins a project holds is not known when it cannot be read, which is not the same as none' $true ($null -eq (& (Get-Command Invoke-HarnessRender).Module { param($c, $f) Get-HarnessProjectPlugins $c $f } $heldCtx $heldFile))
    $luaText = ConvertTo-HarnessLuaTable ([ordered]@{ p = "a\b`"c`nd"; n = 0.5; list = @(1, 'x'); flag = $true; none = $null })
    & $add 'Lua job: backslashes, quotes and line breaks are escaped; keys sorted; numbers invariant' $false ($luaText -ceq "return {[`"flag`"]=true,[`"list`"]={1,`"x`"},[`"n`"]=0.5,[`"none`"]=nil,[`"p`"]=`"a\\b\`"c\nd`"}`n")
    $back = ConvertFrom-FakeLua $luaText
    & $add "Lua job: the stand-in's reader gets back what was written" $false ($back['p'] -ceq "a\b`"c`nd" -and $back['n'] -eq 0.5 -and $back['list'][1] -ceq 'x' -and $back['flag'] -eq $true)
    $sigDir = Join-Path $Tmp 'signals'
    $null = New-Item -ItemType Directory -Force -Path $sigDir
    $sigCtx = [pscustomobject]@{ Signal = [pscustomobject]@{ Seconds = 0.1; Seed = [uint32]1; NoiseDb = -20.0; SineHz = 0.0; SineDb = -20.0 }; Signals = @{}; Work = $sigDir; Files = [Collections.Generic.List[string]]::new() }
    $spec = { param([uint32]$Seed, [double]$Hz) [pscustomobject]@{ Seed = $Seed; NoiseDb = -20.0; SineHz = $Hz; SineDb = -20.0 } }
    $top = Get-HarnessSignal $sigCtx 48000 2
    $own = Get-HarnessSignal $sigCtx 48000 2 -Spec (& $spec 11 0)
    $sine = Get-HarnessSignal $sigCtx 48000 2 -Spec (& $spec 11 1000)
    $again = Get-HarnessSignal $sigCtx 48000 2 -Spec (& $spec 11 0)
    $sha = { param($f) (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash }
    & $add 'signals: a track signal of its own gets a file of its own; the same settings give the same file, whichever track asks' $false (
        $again -ceq $own -and @($top, $own, $sine | Select-Object -Unique).Count -eq 3 -and @($top, $own, $sine | ForEach-Object { & $sha $_ } | Select-Object -Unique).Count -eq 3)
    $cases
}

function Get-PluginCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $fixtures = Join-Path $RepoRoot 'tests/fixtures/plugins'
    $gainClasses = Read-HarnessModuleInfo (Join-Path $fixtures 'Fixture Gain.vst3')
    $gain = $gainClasses[0]
    $js = Get-HarnessJsfxInfo 'harness-pdc-delay'
    & $add 'JSFX: the shipped PDC delay is shown as JS: <desc>, added as JS:reaper-harness/<file>, hashed' $false (
        $js.Name -ceq 'JS: reaper-harness PDC delay' -and $js.AddName -ceq 'JS:reaper-harness/harness-pdc-delay.jsfx' -and $js.Ident -ceq 'reaper-harness/harness-pdc-delay.jsfx' -and $js.Sha256 -cmatch '^[0-9a-f]{64}$')
    & $add 'JSFX: one that is not shipped is a plugin error' $true ($(try { $null = Get-HarnessJsfxInfo 'nope'; $false } catch { $_.Exception.Message -like 'PLUGIN:*nope.jsfx*' }))
    $jsText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'jsfx/harness-pdc-delay.jsfx'))
    & $add 'JSFX: the delay reports itself as PDC on both channels only while "Report delay as PDC" is on' $false (
        $jsText -match '(?m)^slider1:0<0,8192,1>Delay \(samples\)$' -and $jsText -match '(?m)^slider2:1<0,1,1\{Off,On\}>Report delay as PDC$' -and $jsText -match 'pdc_delay = slider2 >= 0\.5 \? delay : 0;' -and
        $jsText -match 'pdc_bot_ch = 0;' -and $jsText -match 'pdc_top_ch = 2;')
    & $add 'moduleinfo: the Audio Module Class gives name, vendor and class ID (JSON with trailing commas, as the SDK writes it)' $false ($gainClasses.Count -eq 1 -and $gain.Name -ceq 'Fixture Gain' -and $gain.Vendor -ceq 'Fixture Audio' -and $gain.Cid -ceq '5A1B2C3D4E5F60718293A4B5C6D7E8F9')
    & $add 'REAPER name: "VST3: <Name> (<Vendor>)"' $false ((Get-HarnessReaperName $gain) -ceq 'VST3: Fixture Gain (Fixture Audio)')
    $plugins = Join-Path $Tmp 'pre-plugins'
    Copy-Item -LiteralPath $fixtures -Destination $plugins -Recurse
    $mi = Join-Path $plugins 'Fixture Bus.vst3\Contents\Resources\moduleinfo.json'
    $miText = [IO.File]::ReadAllText($mi)
    [IO.File]::WriteAllText($mi, $miText.Replace('"Category": "Audio Module Class"', '"Category": "Something Else"'))
    $noAudio = Read-HarnessModuleInfo (Split-Path (Split-Path (Split-Path $mi)))
    & $add 'moduleinfo: a file without an Audio Module Class reads as no class (an empty list, not $null: it is there)' $true ($null -ne $noAudio -and $noAudio.Count -eq 0)
    [IO.File]::WriteAllText($mi, $miText)
    # Preflight
    $configFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $conf = Read-HarnessConfig -Path $configFile -Kinds (Import-HarnessExtensions (Read-HarnessConfigExtensions $configFile)).Kinds
    $pwshExe = $IsWindows ? (Get-Process -Id $PID).Path : (Join-Path $PSHOME 'pwsh.dll') # a file with a version: a program has none off Windows
    $pre = { param([string]$Exe = $pwshExe, [string]$InDir = $plugins, [string[]]$Markers = @(), [object[]]$Ext = @()) Get-HarnessPreflight -ReaperExe $Exe -PluginDir $InDir -Config $conf -SkipMarkers $Markers -ExtensionPreflight $Ext }
    $mine = { param($p) @($p.Reasons | Where-Object { $_ -notmatch 'a reaper.exe not started by this tool' }) }
    $ok = & $pre
    & $add "preflight: with everything in place there is nothing missing ($((& $mine $ok) -join '; '))" $false (@(& $mine $ok).Count -eq 0 -and $ok.Plugins.Count -eq 2 -and $ok.Plugins['gain'].Sha256 -cmatch '^[0-9a-f]{64}$' -and $ok.ReaperVersion)
    & $add 'preflight: no reaper.exe is a reason' $true ((& $pre (Join-Path $Tmp 'no.exe')).Reasons -match 'reaper.exe not found')
    & $add 'preflight: no plugin directory is a reason' $true ((& $pre $pwshExe (Join-Path $Tmp 'none')).Reasons -match 'plugin directory')
    Remove-Item -LiteralPath $mi
    & $add 'preflight: a bundle without moduleinfo.json is a reason, naming the plugin' $true ((& $pre).Reasons -match '^plugin bus: .*moduleinfo.json')
    [IO.File]::WriteAllText($mi, $miText.Replace('"Name": "Fixture Bus"', '"Name": "Fixture Gain"'))
    & $add 'preflight: two plugins with the same REAPER name are a reason (they cannot be told apart)' $true ((& $pre).Reasons -match 'same name in REAPER')
    [IO.File]::WriteAllText($mi, $miText)
    $bin = Join-Path $plugins 'Fixture Bus.vst3\Contents\x86_64-win\Fixture Bus.vst3'
    Move-Item -LiteralPath $bin -Destination "$bin.away"
    & $add 'preflight: a bundle without a Windows binary is a reason' $true ((& $pre).Reasons -match 'no Windows binary')
    Move-Item -LiteralPath "$bin.away" -Destination $bin
    Rename-Item -LiteralPath (Join-Path $plugins 'Fixture Bus.vst3') -NewName 'Other.vst3'
    & $add 'preflight: a configured bundle missing from the plugin directory is a reason' $true ((& $pre).Reasons -match 'bundle Fixture Bus.vst3 not found')
    # A listing checks only the plugins it lists (-PluginIds): a bundle it was not asked about does not skip it
    $preFor = { param([string[]]$Ids) Get-HarnessPreflight -ReaperExe $pwshExe -PluginDir $plugins -Config $conf -PluginIds $Ids }
    $gainOnly = & $preFor @('gain', 'delay')
    & $add "preflight: -PluginIds checks those plugins only: another plugin's missing bundle is no reason then, and is one when that plugin is asked for ($((& $mine $gainOnly) -join '; '))" $true (
        @(& $mine $gainOnly).Count -eq 0 -and (@($gainOnly.Plugins.get_Keys()) -join ',') -ceq 'gain' -and @((& $preFor @('bus')).Reasons -match '^plugin bus: bundle Fixture Bus\.vst3 not found').Count -eq 1)
    Rename-Item -LiteralPath (Join-Path $plugins 'Other.vst3') -NewName 'Fixture Bus.vst3'
    $marker = Join-Path $Tmp 'MARKER'
    Set-Content -LiteralPath $marker -Value x
    $withMarker = & $pre (Join-Path $Tmp 'no.exe') (Join-Path $Tmp 'none') @((Join-Path $Tmp 'absent'), $marker)
    & $add 'preflight: with a skip marker present that is the only reason (nothing else is even looked at)' $true ($withMarker.Reasons.Count -eq 1 -and $withMarker.Reasons[0] -like 'skip marker present: MARKER *')
    Remove-Item -LiteralPath $marker
    $extPre = @([pscustomobject]@{ Extension = 'demo'; Run = { param($c) 'not today' } }, [pscustomobject]@{ Extension = 'boom'; Run = { throw 'kaput' } })
    $r = (& $pre $pwshExe $plugins @() $extPre).Reasons
    & $add 'preflight: extension checks add reasons with their name; one that throws is a reason too' $true (@($r -match '^extension demo: not today$').Count -eq 1 -and @($r -match '^extension boom: the preflight check threw: kaput$').Count -eq 1)
    # ---- classes: moduleinfo.json with one class, several or none, or no moduleinfo.json; a single .vst3 file ----
    $clsDir = Join-Path $Tmp 'class-plugins'
    $null = New-Item -ItemType Directory -Path $clsDir
    $cidOne = '0123456789ABCDEF0123456789ABCDEF'; $cidTwo = 'FEDCBA9876543210FEDCBA9876543210'
    $mkClassBundle = {
        param([string]$BundleName, [System.Collections.Specialized.OrderedDictionary]$ClassList = $null)
        $binDir = Join-Path $clsDir "$BundleName\Contents\x86_64-win"
        $null = New-Item -ItemType Directory -Force -Path $binDir
        [IO.File]::WriteAllText((Join-Path $binDir $BundleName), "binary of $BundleName")
        if ($null -ne $ClassList) {
            $resDir = Join-Path $clsDir "$BundleName\Contents\Resources"
            $null = New-Item -ItemType Directory -Force -Path $resDir
            $classEntries = @([ordered]@{ CID = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'; Category = 'Component Controller Class'; Name = 'Editor' }) +
                @(foreach ($kv in $ClassList.GetEnumerator()) { [ordered]@{ CID = $kv.Value; Category = 'Audio Module Class'; Name = $kv.Key; Vendor = 'Fixture Audio' } })
            [IO.File]::WriteAllText((Join-Path $resDir 'moduleinfo.json'), (ConvertTo-HarnessJsonText -Value ([ordered]@{ Name = $BundleName; Version = '2.0.1'; 'Factory Info' = [ordered]@{ Vendor = 'Fixture Audio' }; Classes = $classEntries }) -Indent 2))
        }
    }
    & $mkClassBundle 'One.vst3' ([ordered]@{ One = $cidOne })
    & $mkClassBundle 'Two.vst3' ([ordered]@{ 'Two A' = $cidOne; 'Two B' = $cidTwo })
    & $mkClassBundle 'None.vst3' ([ordered]@{})
    & $mkClassBundle 'Bare.vst3'
    $singleFile = Join-Path $clsDir 'Single (x64).vst3'
    [IO.File]::WriteAllText($singleFile, 'binary of a single file')
    $classOf = { param([string]$ClassName, [string]$ClassVendor = 'Fixture Audio', [string]$ClassId = $cidOne) [pscustomobject]@{ Name = $ClassName; Vendor = $ClassVendor; Cid = $ClassId } }
    $pluginOf = { param([string]$Bundle, $ClassGiven = $null, [string[]]$ResourceNames = @()) [pscustomobject]@{ Id = 'p'; Kind = 'vst3'; Bundle = $Bundle; Class = $ClassGiven; Resources = $ResourceNames } }
    $entryOf = { param([string]$Bundle, $ClassGiven = $null) Get-HarnessPluginEntry $clsDir (& $pluginOf $Bundle $ClassGiven) }
    $preOf = {
        param($PluginRow, [switch]$AnyClass)
        $got = try { Get-HarnessPreflight -ReaperExe $pwshExe -PluginDir $clsDir -Config ([pscustomobject]@{ Plugins = [ordered]@{ p = $PluginRow } }) -AnyClass:$AnyClass }
        catch { [pscustomobject]@{ Reasons = @("the preflight threw: $($_.Exception.Message)"); Plugins = [ordered]@{} } }
        [pscustomobject]@{ Why = @($got.Reasons | Where-Object { $_ -notmatch 'a reaper.exe not started by this tool' }); Plugins = $got.Plugins }
    }
    $twoRead = Read-HarnessModuleInfo (Join-Path $clsDir 'Two.vst3')
    $noneRead = Read-HarnessModuleInfo (Join-Path $clsDir 'None.vst3')
    & $add 'moduleinfo: every Audio Module Class is read in order, other categories left out; without moduleinfo.json there is no list at all ($null)' $false (
        $twoRead.Count -eq 2 -and $twoRead[0].Name -ceq 'Two A' -and $twoRead[1].Cid -ceq $cidTwo -and $twoRead[1].Version -ceq '2.0.1' -and $twoRead[0].From -ceq 'moduleinfo' -and
        $null -ne $noneRead -and $noneRead.Count -eq 0 -and $null -eq (Read-HarnessModuleInfo (Join-Path $clsDir 'Bare.vst3')))
    $single = & $entryOf 'Single (x64).vst3' (& $classOf 'Single')
    $singlePre = & $preOf (& $pluginOf 'Single (x64).vst3' (& $classOf 'Single'))
    & $add "class: a single .vst3 file with a configured class is accepted: layout file, the file is its binary, the class from the configuration, no version ($($singlePre.Why -join '; '))" $false (
        $single.Why -eq '' -and $single.Layout -ceq 'file' -and $single.Binary -ceq $singleFile -and $single.Info.From -ceq 'config' -and $null -eq $single.Info.Version -and $single.Info.Cid -ceq $cidOne -and
        $single.Info.Name -ceq 'Single' -and $singlePre.Why.Count -eq 0 -and $singlePre.Plugins['p'].Sha256 -ceq (Get-HarnessSha256 $singleFile) -and $singlePre.Plugins['p'].Info.From -ceq 'config')
    & $add 'class: a single .vst3 file without a configured class is a reason before REAPER starts, pointing at run.ps1 -List classes' $true (
        ((& $preOf (& $pluginOf 'Single (x64).vst3')).Why -join '|') -ceq 'plugin p: Single (x64).vst3 has no Contents\Resources\moduleinfo.json, so its class must be configured (run.ps1 -List classes lists the classes REAPER shows)')
    $bare = & $entryOf 'Bare.vst3' (& $classOf 'Bare')
    & $add 'class: a bundle without moduleinfo.json is accepted with a configured class: layout bundle, its binary inside it' $false (
        $bare.Why -eq '' -and $bare.Layout -ceq 'bundle' -and $bare.Binary -ceq (Join-Path $clsDir 'Bare.vst3\Contents\x86_64-win\Bare.vst3') -and $bare.Info.From -ceq 'config' -and (& $preOf (& $pluginOf 'Bare.vst3' (& $classOf 'Bare'))).Why.Count -eq 0)
    $bareNo = & $entryOf 'Bare.vst3'
    & $add 'class: a bundle without moduleinfo.json and without a configured class is refused, pointing at run.ps1 -List classes' $true (
        $bareNo.NoClass -and $bareNo.Why -clike 'Bare.vst3 has no Contents\Resources\moduleinfo.json, so its class must be configured (run.ps1 -List classes*' -and @((& $preOf (& $pluginOf 'Bare.vst3')).Why -clike 'plugin p: Bare.vst3 has no*').Count -eq 1)
    $anyBare = & $preOf (& $pluginOf 'Bare.vst3') -AnyClass
    & $add "class: for run.ps1 -List classes (AnyClass) a plugin refused only for want of a class is checked with no class; any other reason stays one ($($anyBare.Why -join '; '))" $true (
        $anyBare.Why.Count -eq 0 -and $anyBare.Plugins.Contains('p') -and $null -eq $anyBare.Plugins['p'].Info -and $anyBare.Plugins['p'].Sha256 -cmatch '^[0-9a-f]{64}$' -and
        @((& $preOf (& $pluginOf 'Gone.vst3') -AnyClass).Why -clike '*bundle Gone.vst3 not found*').Count -eq 1 -and @((& $preOf (& $pluginOf 'One.vst3' (& $classOf 'Other')) -AnyClass).Why -clike '*differs*').Count -eq 1 -and
        $(try { $null -eq (& $preOf (& $pluginOf 'Two.vst3') -AnyClass).Plugins['p'].Info -and (& $preOf (& $pluginOf 'Two.vst3') -AnyClass).Plugins.Contains('p') } catch { $false }))
    $oneOnly = & $entryOf 'One.vst3'
    $oneSame = & $entryOf 'One.vst3' (& $classOf 'One')
    & $add 'class: moduleinfo.json with one class needs no configured class; a configured class equal to it is accepted; either way the class is from moduleinfo.json' $false (
        $oneOnly.Why -eq '' -and $oneOnly.Info.Name -ceq 'One' -and $oneOnly.Info.From -ceq 'moduleinfo' -and $oneOnly.Info.Version -ceq '2.0.1' -and $oneSame.Why -eq '' -and $oneSame.Info.From -ceq 'moduleinfo' -and $oneSame.Info.Cid -ceq $cidOne)
    & $add 'class: a configured class.name that differs from moduleinfo.json (case too) is refused, naming the field' $true ((& $entryOf 'One.vst3' (& $classOf 'one')).Why -ceq "One.vst3 class.name 'one' differs from moduleinfo.json's 'One' (it lists $cidOne)")
    & $add 'class: a configured class.vendor that differs from moduleinfo.json (case too) is refused, naming the field' $true (
        (& $entryOf 'One.vst3' (& $classOf 'One' 'Other Audio')).Why -ceq "One.vst3 class.vendor 'Other Audio' differs from moduleinfo.json's 'Fixture Audio' (it lists $cidOne)" -and
        (& $entryOf 'One.vst3' (& $classOf 'One' 'fixture audio')).Why -ceq "One.vst3 class.vendor 'fixture audio' differs from moduleinfo.json's 'Fixture Audio' (it lists $cidOne)")
    & $add 'class: a configured class.cid that moduleinfo.json does not have is refused, naming the field and the cids it has' $true ((& $entryOf 'One.vst3' (& $classOf 'One' 'Fixture Audio' $cidTwo)).Why -ceq "One.vst3 class.cid $cidTwo is not an Audio Module Class of moduleinfo.json (it lists $cidOne)")
    $twoB = & $entryOf 'Two.vst3' (& $classOf 'Two B' 'Fixture Audio' $cidTwo)
    & $add 'class: with several Audio Module Classes the configured cid selects one' $false ($twoB.Why -eq '' -and $twoB.Info.Name -ceq 'Two B' -and $twoB.Info.Cid -ceq $cidTwo -and $twoB.Info.From -ceq 'moduleinfo')
    $twoNo = & $entryOf 'Two.vst3'
    & $add 'class: with several Audio Module Classes and no configured class it is refused, listing the cids' $true ($twoNo.NoClass -and $twoNo.Why -ceq "Two.vst3 moduleinfo.json lists 2 Audio Module Classes ($cidOne, $cidTwo): configure the class to test")
    & $add 'class: with several Audio Module Classes an unknown cid is refused, listing the cids' $true ((& $entryOf 'Two.vst3' (& $classOf 'Two C' 'Fixture Audio' 'ABABABABABABABABABABABABABABABAB')).Why -ceq "Two.vst3 class.cid ABABABABABABABABABABABABABABABAB is not an Audio Module Class of moduleinfo.json (it lists $cidOne, $cidTwo)")
    # An Audio Module Class of moduleinfo.json without a valid CID, or with no name or vendor (its own or the file's)
    foreach ($badInfo in @(@{ B = 'BadCid.vst3'; J = '{"Name":"BadCid","Classes":[{"CID":"0123456789ABCDEF0123456789ABCDEZ","Category":"Audio Module Class","Name":"BadCid","Vendor":"Fixture Audio"}]}' },
            @{ B = 'NoVendor.vst3'; J = '{"Name":"NoVendor","Classes":[{"CID":"0123456789ABCDEF0123456789ABCDEF","Category":"Audio Module Class","Name":"NoVendor"}]}' })) {
        & $mkClassBundle $badInfo.B
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $clsDir "$($badInfo.B)\Contents\Resources")
        [IO.File]::WriteAllText((Join-Path $clsDir "$($badInfo.B)\Contents\Resources\moduleinfo.json"), $badInfo.J)
    }
    & $add 'moduleinfo: an Audio Module Class without a valid CID, or with no name or vendor, is a reason before REAPER starts, naming the bundle' $true (
        (& $entryOf 'BadCid.vst3').Why -ceq 'BadCid.vst3 moduleinfo.json has no valid CID for an Audio Module Class' -and (& $entryOf 'NoVendor.vst3' (& $classOf 'NoVendor')).Why -ceq 'NoVendor.vst3 moduleinfo.json has no Name or Vendor for an Audio Module Class' -and
        ((& $preOf (& $pluginOf 'BadCid.vst3')).Why -join '|') -ceq 'plugin p: BadCid.vst3 moduleinfo.json has no valid CID for an Audio Module Class')
    & $add 'class: a moduleinfo.json without an Audio Module Class needs a configured class, and has none to match' $true (
        (& $entryOf 'None.vst3').Why -ceq 'None.vst3 moduleinfo.json lists 0 Audio Module Classes (none): configure the class to test' -and (& $entryOf 'None.vst3' (& $classOf 'None')).Why -clike '*is not an Audio Module Class of moduleinfo.json (it lists none)')
    # Links: the entry itself, anything in it, and a resource
    New-DirLink (Join-Path $clsDir 'Linked.vst3') (Join-Path $clsDir 'One.vst3')
    & $mkClassBundle 'Holds.vst3'
    New-DirLink (Join-Path $clsDir 'Holds.vst3\Contents\Resources') (Join-Path $clsDir 'One.vst3\Contents\Resources')
    & $add 'link: a bundle that is a junction is refused, as any input' $true ((& $entryOf 'Linked.vst3').Why -ceq 'Linked.vst3 is or holds a link or junction (Linked.vst3); copy the files themselves')
    & $add 'link: a bundle that holds a junction is refused, naming it' $true ((& $entryOf 'Holds.vst3' (& $classOf 'Holds')).Why -ceq 'Holds.vst3 is or holds a link or junction (Holds.vst3/Contents/Resources); copy the files themselves')
    $symMade = try { $null = New-Item -ItemType SymbolicLink -Path (Join-Path $clsDir 'Sym.vst3') -Target $singleFile -ErrorAction Stop; $true } catch { $false }
    $noSym = $symMade ? '' : ' (symbolic links cannot be made in this session; not run for real)'
    & $add "link: a single .vst3 file that is a symbolic link is refused$noSym" $true ((-not $symMade) -or (& $entryOf 'Sym.vst3' (& $classOf 'Sym')).Why -ceq 'Sym.vst3 is or holds a link or junction (Sym.vst3); copy the files themselves')
    # Resources: what may go beside the private copies
    $skin = Join-Path $clsDir 'skin'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $skin 'a')
    [IO.File]::WriteAllText((Join-Path $skin 'B.txt'), 'b'); [IO.File]::WriteAllText((Join-Path $skin 'a\c.txt'), 'c')
    [IO.File]::WriteAllText((Join-Path $clsDir 'presets.txt'), 'presets')
    $resCheck = { param([string]$ResName) (Get-HarnessResourceCheck (Join-Path $clsDir $ResName)).Why }
    & $add 'resource: a directory or a file that is there and holds no plugin is fine' $false ((& $resCheck 'skin') -eq '' -and (& $resCheck 'presets.txt') -eq '')
    & $add 'resource: one that is not in the plugin directory is refused' $true ((& $resCheck 'nope') -ceq 'resource nope not found in the plugin directory')
    New-DirLink (Join-Path $clsDir 'skin-link') $skin
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $clsDir 'skin-inner')
    New-DirLink (Join-Path $clsDir 'skin-inner\to') $skin
    & $add 'resource: one that is or holds a junction is refused, naming it' $true ((& $resCheck 'skin-link') -ceq 'resource skin-link is or holds a link or junction (skin-link)' -and (& $resCheck 'skin-inner') -ceq 'resource skin-inner is or holds a link or junction (skin-inner/to)')
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $clsDir 'skin-dll\lib'), (Join-Path $clsDir 'skin-vst3\Inner.VST3'), (Join-Path $clsDir 'skin-clap')
    [IO.File]::WriteAllText((Join-Path $clsDir 'skin-dll\lib\Helper.DLL'), 'x'); [IO.File]::WriteAllText((Join-Path $clsDir 'skin-clap\tool.clap'), 'x'); [IO.File]::WriteAllText((Join-Path $clsDir 'tool.clap'), 'x')
    & $add 'resource: one that holds a *.dll, *.vst3 or *.clap (any case), or is one, is refused: REAPER would load it from the private plugins directory' $true (
        (& $resCheck 'skin-dll') -ceq 'resource skin-dll holds skin-dll/lib/Helper.DLL, which REAPER would load as a plugin from the private plugins directory' -and
        (& $resCheck 'skin-vst3') -clike 'resource skin-vst3 holds skin-vst3/Inner.VST3, which REAPER would load*' -and (& $resCheck 'skin-clap') -clike '*holds skin-clap/tool.clap, which*' -and (& $resCheck 'tool.clap') -clike '*holds tool.clap, which*')
    # Names Windows reads as other names: Helper.dll. and 'Helper.dll ' as Helper.dll, a file name with a dot after it as
    # that file, ... as the plugin directory itself. The exact entry must be there, whatever the name leads to.
    [IO.File]::WriteAllText((Join-Path $clsDir 'Helper.dll'), 'x')
    $cases.Add((Get-WindowsCase 'resource: a name Windows reads as another entry (a dot or a space after it, dots only) is refused, saying so; Helper.dll itself is refused for what it is' $true { try {
            (& $resCheck 'Helper.dll.') -ceq "resource 'Helper.dll.' is no entry of that exact name in the plugin directory (Windows reads the name as another)" -and (& $resCheck 'Helper.dll ') -clike "resource 'Helper.dll ' is no entry of that exact name*" -and
            (& $resCheck 'Single (x64).vst3.') -clike "resource 'Single (x64).vst3.' is no entry of that exact name*" -and (& $resCheck '...') -clike "resource '...' is no entry of that exact name*" -and
            (& $resCheck 'presets.txt.') -clike "resource 'presets.txt.' is no entry*" -and (& $resCheck 'PRESETS.TXT') -eq '' -and (& $resCheck 'Helper.dll') -clike 'resource Helper.dll holds Helper.dll, which REAPER would load*'
        } catch { $false } }))
    $many = Join-Path $clsDir 'many'
    $null = New-Item -ItemType Directory -Force -Path $many
    for ($i = 1; $i -le 2000; $i++) { [IO.File]::WriteAllBytes((Join-Path $many "f$i.txt"), [byte[]]@()) }
    $manyOk = & $resCheck 'many'
    [IO.File]::WriteAllBytes((Join-Path $many 'f2001.txt'), [byte[]]@())
    & $add "resource: 2000 files are fine, 2001 are refused ($manyOk)" $true ($manyOk -eq '' -and (& $resCheck 'many') -ceq 'resource many holds more than 2000 files')
    # Directories are counted too (empty or nested ones; the resource itself is not one of them)
    $dirs = Join-Path $clsDir 'dirs'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dirs 'd1\inner')
    for ($i = 2; $i -le 1999; $i++) { $null = [IO.Directory]::CreateDirectory((Join-Path $dirs "d$i")) }
    $dirsOk = & $resCheck 'dirs'
    $null = [IO.Directory]::CreateDirectory((Join-Path $dirs 'd1\inner\deeper'))
    & $add "resource: 2000 directories are fine, nested ones counted too, 2001 are refused ($dirsOk)" $true ($dirsOk -eq '' -and (& $resCheck 'dirs') -ceq 'resource dirs holds more than 2000 directories')
    $dirsCut = Get-HarnessTreeScan $dirs -MaxDirs 100
    $manyCut = Get-HarnessTreeScan $many -MaxFiles 100
    $dirsAll = Get-HarnessTreeScan $dirs -LinkOnly
    & $add "tree scan: the walk stops at the first directory or file past its limit, in the middle of a listing, not at the end of the tree; a plugin entry's walk has no limit (directories $($dirsCut.DirCount) of $($dirsAll.DirCount), files $($manyCut.FileCount) with $($manyCut.Files.Count) kept)" $false (
        $dirsCut.DirCount -eq 101 -and $manyCut.FileCount -eq 101 -and $manyCut.Files.Count -eq 0 -and $dirsAll.DirCount -eq 2001)
    $bigDir = Join-Path $clsDir 'big'
    $null = New-Item -ItemType Directory -Force -Path $bigDir
    $sized = { param([string]$SizedLeaf, [long]$Length) $fs = [IO.File]::Create((Join-Path $bigDir $SizedLeaf)); try { $fs.SetLength($Length) } finally { $fs.Dispose() } }
    & $sized 'a.bin' (128MB); & $sized 'b.bin' (128MB)
    $bigOk = & $resCheck 'big'
    & $sized 'c.bin' 1
    & $add "resource: 256 MiB in all are fine, one byte more is refused ($bigOk)" $true ($bigOk -eq '' -and (& $resCheck 'big') -ceq 'resource big holds more than 256 MiB')
    Remove-Item -LiteralPath $bigDir -Recurse -Force
    # A directory that cannot be listed, in a bundle or a resource, is a reason of the preflight naming it, not an error
    & $mkClassBundle 'Locked.vst3'
    $lockDirs = @((Join-Path $clsDir 'Locked.vst3\Contents\Resources\private'), (Join-Path $clsDir 'skin-locked\inner'))
    $null = New-Item -ItemType Directory -Force -Path $lockDirs
    $denyRule = -not $IsWindows ? $null : [Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.WindowsIdentity]::GetCurrent().User, [Security.AccessControl.FileSystemRights]::ListDirectory, [Security.AccessControl.AccessControlType]::Deny)
    $setDeny = {
        param([bool]$DenyOn)
        foreach ($lockDir in ($IsWindows ? $lockDirs : @())) {
            $lockInfo = [IO.DirectoryInfo]::new($lockDir); $lockAcl = [IO.FileSystemAclExtensions]::GetAccessControl($lockInfo)
            if ($DenyOn) { $lockAcl.AddAccessRule($denyRule) } else { $null = $lockAcl.RemoveAccessRule($denyRule) }
            [IO.FileSystemAclExtensions]::SetAccessControl($lockInfo, $lockAcl)
        }
    }
    try {
        & $setDeny $true
        $lockedEntry = (& $entryOf 'Locked.vst3' (& $classOf 'Locked')).Why
        $lockedRes = & $resCheck 'skin-locked'
        $lockedPre = & $preOf (& $pluginOf 'Bare.vst3' (& $classOf 'Bare') @('skin-locked'))
    } catch { $lockedEntry = "threw: $($_.Exception.Message)"; $lockedRes = ''; $lockedPre = [pscustomobject]@{ Why = @() } } finally { & $setDeny $false }
    $cases.Add((Get-WindowsCase "unreadable: a bundle or a resource holding a directory that cannot be listed is a reason of the preflight naming it ($lockedEntry | $($lockedPre.Why -join '; '))" $true {
        $lockedEntry -ceq 'Locked.vst3 holds Locked.vst3/Contents/Resources/private, which cannot be listed' -and $lockedRes -ceq 'resource skin-locked holds skin-locked/inner, which cannot be listed' -and
        ($lockedPre.Why -join '|') -ceq 'plugin p: resource skin-locked holds skin-locked/inner, which cannot be listed' }))
    & $add 'resource: in the preflight a resource that cannot go beside the plugin is a reason naming the plugin, each one' $true (
        ((& $preOf (& $pluginOf 'One.vst3' $null @('nope', 'skin', 'skin-dll'))).Why -join '|') -ceq 'plugin p: resource nope not found in the plugin directory|plugin p: resource skin-dll holds skin-dll/lib/Helper.DLL, which REAPER would load as a plugin from the private plugins directory')
    # The evidence of a resource: its files in ordinal order with '/', each with its own sha256
    $skinScan = Get-HarnessTreeScan $skin
    $hexOf = { param([byte[]]$Data) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Data)).ToLowerInvariant() }
    $utf = [Text.UTF8Encoding]::new($false)
    $wantSkin = & $hexOf $utf.GetBytes("B.txt`t$(& $hexOf $utf.GetBytes('b'))`na/c.txt`t$(& $hexOf $utf.GetBytes('c'))`n")
    $wantFile = & $hexOf $utf.GetBytes("presets.txt`t$(& $hexOf $utf.GetBytes('presets'))`n")
    & $add "resource hash: SHA-256 of the lines <path>\t<sha256> in ordinal order, '/' between directories; a single file is one line with its name ($(@($skinScan.Files.get_Keys()) -join ','))" $false (
        (@($skinScan.Files.get_Keys()) -join ',') -ceq 'B.txt,a/c.txt' -and $skinScan.Bytes -eq 2 -and (Get-HarnessResourceHash $skinScan) -ceq $wantSkin -and
        (Get-HarnessResourceHash (Get-HarnessTreeScan (Join-Path $clsDir 'presets.txt'))) -ceq $wantFile)
    $linkWalk = Get-HarnessTreeScan (Join-Path $clsDir 'skin-inner') -LinkOnly
    & $add 'tree scan: a plugin entry is walked for links only (-LinkOnly keeps no file), and finds the link all the same' $false ($linkWalk.Link -ceq 'skin-inner/to' -and $linkWalk.Files.Count -eq 0 -and (Get-HarnessTreeScan $skin -LinkOnly).Files.Count -eq 0)
    # The private plugins directory: an entry is replaced only by a name Windows reads as an entry of it
    $guardInto = Join-Path $Tmp 'guard-plugins'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $guardInto 'Keep.vst3')
    [IO.File]::WriteAllText((Join-Path $guardInto 'Helper.dll'), 'x')
    $pluginsMod = (Get-Command Install-HarnessPlugins).Module
    $removeRefused = @(foreach ($guardName in '...', '.', '..', '. ', 'Helper.dll.', 'Helper.dll ', '', 'Keep.vst3\..\..', 'Keep.vst3/..') {
            try { $null = & $pluginsMod { param($IntoDir, $EntryLeaf) Remove-HarnessPrivateEntry $IntoDir $EntryLeaf } $guardInto $guardName; "'$guardName' was not refused" }
            catch { if ($_.Exception.Message -cnotlike 'refusing to replace*') { "'$guardName': $($_.Exception.Message)" } }
        })
    $removedOk = try { $null = & $pluginsMod { param($IntoDir, $EntryLeaf) Remove-HarnessPrivateEntry $IntoDir $EntryLeaf } $guardInto 'Keep.vst3'; -not (Test-Path -LiteralPath (Join-Path $guardInto 'Keep.vst3')) } catch { $false }
    $cases.Add((Get-WindowsCase "private copy: a name Windows reads as the private plugins directory itself, above it or as another entry is refused and nothing is removed; an entry's own name is removed ($($removeRefused -join '; '))" $true {
        $removeRefused.Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $guardInto 'Helper.dll')) -and (Test-Path -LiteralPath $guardInto) -and $removedOk }))
    # Scan shield, pure part
    & $add 'shield: the cache key keeps letters, digits and dots, everything else becomes _; non-ASCII has no known key' $false ((Get-HarnessCacheKey 'My Plug-in (x64).vst3') -ceq 'My_Plug_in__x64_.vst3' -and $null -eq (Get-HarnessCacheKey 'Plüg.vst3'))
    & $add 'shield: the stamp is the FILETIME as 16 hex digits, little-endian' $false ((ConvertTo-HarnessCacheStamp ([DateTime]::FromFileTimeUtc(0x0102030405060708))) -ceq '0807060504030201')
    $cache = "[vstcache]`r`nOld.vst3=0807060504030201,{x},Old`r`nShell.dll=1111111111111111`r`nShell.dll<1=x`r`nShell.dll<2=y`r`nMine.vst3=AAAA`r`nGone.dll=2222`r`n[other]`r`nOld.vst3=keep`r`n"
    $items = @([pscustomobject]@{ Key = 'Old.vst3'; Stamp = '0807060504030201' }, [pscustomobject]@{ Key = 'Shell.dll'; Stamp = '3333333333333333' }, [pscustomobject]@{ Key = 'New.dll'; Stamp = '4444444444444444' }, [pscustomobject]@{ Key = 'Mine.vst3'; Stamp = '5555555555555555' })
    $u = Update-HarnessScanCacheText -Text $cache -Items $items -Keep @('Mine.vst3')
    & $add 'shield: current entries stay byte for byte; a stale one (with its shell sub-entries) is replaced; a new file gets an empty entry; kept bundles lose theirs; other sections untouched' $false (
        $u.Added -eq 1 -and $u.Replaced -eq 1 -and $u.Removed -eq 1 -and $u.Text -ceq "[vstcache]`r`nShell.dll=3333333333333333`r`nNew.dll=4444444444444444`r`nOld.vst3=0807060504030201,{x},Old`r`nGone.dll=2222`r`n[other]`r`nOld.vst3=keep`r`n")
    & $add 'shield: a second pass over its own output changes nothing' $false ((Update-HarnessScanCacheText -Text $u.Text -Items $items -Keep @('Mine.vst3')).Text -ceq $u.Text)
    & $add 'shield: a cache without a [vstcache] section gets one' $false ((Update-HarnessScanCacheText -Text '' -Items @($items[2])).Text -ceq "[vstcache]`nNew.dll=4444444444444444`n")
    # The current directory is below the root the ini lists: taking the one for the other would leave plugins without a shield
    $scanCfg = Join-Path $Tmp 'scan-root'
    $null = [IO.Directory]::CreateDirectory($scanCfg)
    $scanRoot = [IO.Path]::GetPathRoot($scanCfg)
    $scanOther = Join-Path $scanRoot 'reaper-harness-other'
    $scanSep = [IO.Path]::DirectorySeparatorChar
    [IO.File]::WriteAllText((Join-Path $scanCfg 'reaper.ini'), "[REAPER]`nvstpath64=$scanRoot;$($scanRoot.TrimEnd($scanSep));$scanOther$scanSep$scanSep;$scanOther`n")
    $cameFrom = [Environment]::CurrentDirectory
    try {
        [Environment]::CurrentDirectory = $scanCfg
        $rootDirs = Invoke-WithModuleStub 'Get-HarnessForeignScanDirs' 'Get-HarnessPinnedCfgDir' { $scanCfg }.GetNewClosure() { Get-HarnessForeignScanDirs }
    } finally { [Environment]::CurrentDirectory = $cameFrom }
    & $add 'scan directories: the root of a drive in vstpath64 is that root, with or without its separator, and never the current directory there' $true (
        @($rootDirs | Where-Object { $_ -ceq $scanRoot }).Count -eq 1 -and @($rootDirs | Where-Object { $_ -ieq $scanCfg }).Count -eq 0)
    & $add 'scan directories: any other directory is listed once, without the separators at its end' $false (@($rootDirs | Where-Object { $_ -like "$scanOther*" }).Count -eq 1 -and $scanOther -cin $rootDirs)
    # The ini in bytes: REAPER has UTF-8 in it
    $iniMod = (Get-Command Set-HarnessPluginPath).Module; $keyHere = & $iniMod { (Get-ScanPlaces).PathKey }
    $pinnedHere = { $scanCfg }.GetNewClosure() # made here: a closure only takes the variables of the scope it is made in
    $inScanCfg = { param([scriptblock]$Doing) Invoke-WithModuleStub 'Get-HarnessForeignScanDirs' 'Get-HarnessPinnedCfgDir' $pinnedHere $Doing }
    $farDir = Join-Path $scanRoot "Pl$([char]0xFC)gins $([char]0x97F3) l$([char]0xE0)" # its last byte is a space (A0) to whoever reads byte by byte
    [IO.File]::WriteAllText((Join-Path $scanCfg 'reaper.ini'), "[REAPER]`n$keyHere=$farDir`n", [Text.UTF8Encoding]::new($false))
    $farDirs = & $inScanCfg { Get-HarnessForeignScanDirs }
    [IO.File]::WriteAllText((Join-Path $scanCfg 'reaper.ini'), "[REAPER]`n$keyHere=$farDir`n", [Text.UTF8Encoding]::new($true))
    $farMarked = & $inScanCfg { Get-HarnessForeignScanDirs }
    & $add 'scan directories: one with other letters than ASCII in its name is looked into, also when the ini begins with a byte order mark' $true ($farDir -cin $farDirs -and $farDir -cin $farMarked)
    $iniPuts = [Collections.Generic.List[string]]::new()
    $notePut = { param($Section, $Key, $Value) $iniPuts.Add($Value) }.GetNewClosure()
    $null = & $inScanCfg { Invoke-WithModuleStub 'Set-HarnessPluginPath' 'Set-HarnessIniValue' $notePut { Set-HarnessPluginPath } }
    & $add 'plugin path: such a directory is written back byte for byte as it was' $true ($iniPuts.Count -eq 1 -and [Text.Encoding]::UTF8.GetString([Text.Encoding]::Latin1.GetBytes($iniPuts[0])).StartsWith("$farDir;", [StringComparison]::Ordinal))
    $farCfg = Join-Path $Tmp "cfg $([char]0x97F3) $([char]0xE9)"; $null = [IO.Directory]::CreateDirectory($farCfg); [IO.File]::WriteAllText((Join-Path $farCfg 'reaper.ini'), "[REAPER]`n")
    $iniPuts.Clear(); $pinnedFar = { $farCfg }.GetNewClosure()
    $null = Invoke-WithModuleStub 'Set-HarnessPluginPath' 'Get-HarnessPinnedCfgDir' $pinnedFar { Invoke-WithModuleStub 'Set-HarnessPluginPath' 'Set-HarnessIniValue' $notePut { Set-HarnessPluginPath } }
    & $add 'plugin path: the private plugins directory is written as UTF-8 too' $true ($iniPuts.Count -eq 1 -and [Text.Encoding]::UTF8.GetString([Text.Encoding]::Latin1.GetBytes($iniPuts[0])).EndsWith((Join-Path $farCfg 'plugins'), [StringComparison]::Ordinal))
    [IO.File]::WriteAllBytes((Join-Path $scanCfg 'reaper.ini'), [Text.Encoding]::Latin1.GetBytes("[REAPER]`n$keyHere=$($scanRoot)Pl$([char]0xFC)gins`n"))
    $otherBytes = try { $null = & $inScanCfg { Get-HarnessForeignScanDirs }; 'nothing' } catch { $_.Exception.Message }
    & $add 'plugin path: one that is not UTF-8 stops the run and says which line it is' $true ($otherBytes -clike "PLUGIN: $keyHere in the private reaper.ini is not UTF-8*")
    # Plugin path order
    $pv = { param($cur) Get-HarnessPluginPathValue -Current $cur -Private 'P:\cfg\plugins' }
    & $add 'plugin path: the private plugins directory is last, after both system VST3 directories (written even when missing)' $false ((& $pv '') -ceq '%COMMONPROGRAMFILES%\VST3;%LOCALAPPDATA%\Programs\Common\VST3;P:\cfg\plugins')
    $cases.Add((Get-WindowsCase 'plugin path: a private directory listed earlier is moved to the end; other entries keep their order; duplicates go' $false { (& $pv 'P:\cfg\plugins\;D:\mine;%COMMONPROGRAMFILES%\VST3;d:\MINE') -ceq 'D:\mine;%COMMONPROGRAMFILES%\VST3;%LOCALAPPDATA%\Programs\Common\VST3;P:\cfg\plugins' }))
    & $add 'plugin path: applying it twice changes nothing' $false ((& $pv (& $pv 'D:\mine')) -ceq (& $pv 'D:\mine'))
    $cases
}

function Get-LearnCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $configFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $conf = Read-HarnessConfig -Path $configFile -Kinds (Import-HarnessExtensions (Read-HarnessConfigExtensions $configFile)).Kinds
    $variants = Get-HarnessLearnVariants -Config $conf -Scenarios @($conf.Scenarios)
    $keys = @($variants | ForEach-Object { $_.Key })
    & $add "learning: one default variant per plugin first, then each distinct parameter set and named state once ($($keys -join ', '))" $false (
        ($keys[0..2] -join ',') -ceq 'gain|,bus|,delay|' -and $keys.Count -eq 10 -and @($keys | Select-Object -Unique).Count -eq 10 -and 'gain@quiet|' -cin $keys -and 'gain@loud|' -cin $keys -and
        @($variants | Where-Object { $_.Key -ceq 'gain@loud|' })[0].State -ceq 'loud' -and 'delay|Delay (samples)=0.0078125' -cin $keys)
    # A state with parameters on top (its own or the plugin's) is learned alone too, before the first variant using it
    $stateFx = { param($p) [pscustomobject]@{ Variant = "gain@quiet|Gain=$p"; Plugin = 'gain'; State = 'quiet'; Params = [ordered]@{ Gain = [pscustomobject]@{ Normalized = $p; Display = $null } } } }
    $pConf = [pscustomobject]@{ Plugins = [ordered]@{ gain = $null }; Layouts = @{ L = [pscustomobject]@{ Tracks = @([pscustomobject]@{ Fx = @((& $stateFx 0.5), (& $stateFx 0.25)) }) } } }
    $pVariants = Get-HarnessLearnVariants -Config $pConf -Scenarios @([pscustomobject]@{ layout = 'L' })
    $pKeys = @($pVariants | ForEach-Object { "$($_.Key)/$($_.Params.get_Count())" })
    & $add "learning: a state used with parameters on top is learned alone once, before its first such variant ($($pKeys -join ', '))" $false (
        ($pKeys -join ',') -ceq 'gain|/0,gain@quiet|/0,gain@quiet|Gain=0.5/1,gain@quiet|Gain=0.25/1' -and $pVariants[1].State -ceq 'quiet')
    $fi = Split-HarnessFxIdent 'C:\x\plugins\A.vst3\Contents\x86_64-win\A.vst3<1234567890{5a1b2c3d4e5f60718293a4b5c6d7e8f9'
    & $add 'fx_ident: path and upper-case class ID (REAPER writes no closing brace); a closing brace or negative uid is fine too; anything else gives nothing' $false (
        $fi.Path -ceq 'C:\x\plugins\A.vst3\Contents\x86_64-win\A.vst3' -and $fi.Cid -ceq '5A1B2C3D4E5F60718293A4B5C6D7E8F9' -and (Split-HarnessFxIdent 'p<-5{5A1B2C3D4E5F60718293A4B5C6D7E8F9}').Path -ceq 'p' -and
        (Split-HarnessFxIdent 'some.dll').Path -eq '' -and (Split-HarnessFxIdent '').Cid -eq '')
    & $add 'parameters: a normalized value within 1e-6 is the same; further off is not; with a display text the text decides' $false (
        $null -eq (Test-HarnessParamValue '0.500000400' '' @{ Normalized = 0.5; Display = $null }) -and (Test-HarnessParamValue '0.500002' '' @{ Normalized = 0.5; Display = $null }) -like 'reads*' -and
        $null -eq (Test-HarnessParamValue '0.3' '0.25' @{ Normalized = 0.25; Display = '0.25' }) -and (Test-HarnessParamValue '0.25' '0.3' @{ Normalized = 0.25; Display = '0.25' }) -like 'shows*' -and
        (Test-HarnessParamValue 'missing' '' @{ Normalized = 0.5; Display = $null }) -eq 'no such parameter')
    $reopen = @{ before_t0_fx0_param1 = '0.5'; after1_t0_fx0_param1 = '0.5'; after2_t0_fx0_param1 = '0.5'; after3_t0_fx0_param1 = '0.5'; before_tracks = '1'; after1_tracks = '1'; after2_tracks = '1'; after3_tracks = '1' }
    & $add 'savereopen: the same values after each of 3 reopens are no problem' $false ((Test-HarnessReopenFacts -Facts $reopen -Cycles 3).Count -eq 0)
    $drifted = $reopen.Clone(); $drifted['after2_t0_fx0_param1'] = '0.6'
    $missing = $reopen.Clone(); $missing.Remove('after3_tracks')
    & $add 'savereopen: a value changed on the second of 3 reopens, or missing after the third, is a problem naming the reopen' $true (
        ((Test-HarnessReopenFacts -Facts $drifted -Cycles 3) -join ';') -ceq "t0_fx0_param1 changed on reopen 2 of 3: '0.5' -> '0.6'" -and
        ((Test-HarnessReopenFacts -Facts $missing -Cycles 3) -join ';') -ceq "tracks changed on reopen 3 of 3: '1' -> ''" -and (Test-HarnessReopenFacts -Facts $drifted -Cycles 1).Count -eq 0)
    # A report as the driver writes it, and a saved project, for two variants
    $installed = @{
        gain = [pscustomobject]@{ Binary = 'P:\plugins\Fixture Gain.vst3\Contents\x86_64-win\Fixture Gain.vst3'; Info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9' } }
        bus  = [pscustomobject]@{ Binary = 'P:\plugins\Fixture Bus.vst3\Contents\x86_64-win\Fixture Bus.vst3'; Info = [pscustomobject]@{ Name = 'Fixture Bus'; Vendor = 'Fixture Audio'; Cid = '0123456789ABCDEF0123456789ABCDEF' } }
    }
    $vs = @([pscustomobject]@{ Key = 'gain|g'; Plugin = 'gain'; State = ''; Params = [ordered]@{ Gain = [pscustomobject]@{ Normalized = 0.5; Display = $null } } }, [pscustomobject]@{ Key = 'bus|'; Plugin = 'bus'; State = ''; Params = [ordered]@{} })
    $report = {
        @{
            fx1_idx = '0'; fx1_name = 'VST3: Fixture Gain (Fixture Audio)'; fx1_offline = 'false'; fx1_ident = "$($installed.gain.Binary)<1{5A1B2C3D4E5F60718293A4B5C6D7E8F9"; fx1_p1 = '0.500000000'; fx1_p1_display = '0.50'
            fx2_idx = '0'; fx2_name = 'VST3: Fixture Bus (Fixture Audio)'; fx2_offline = 'false'; fx2_ident = "$($installed.bus.Binary)<1{0123456789ABCDEF0123456789ABCDEF"
        }
    }
    # The saved learn project: track learn-1 with the gain block (Count copies of it), track learn-2 with the bus block
    $savedOf = {
        param($CidA = '5A1B2C3D4E5F60718293A4B5C6D7E8F9', $Count = 1)
        $vst = { param($name, $c) "      BYPASS 0 0 0`n      <VST `"$name`" x 0 `"`" 1{$c} `"`"`n        S`n      >`n" }
        $track = { param($n, $body) "  <TRACK`n    NAME `"learn-$n`"`n    <FXCHAIN`n$body    >`n  >`n" }
        $gainBlocks = (& $vst 'VST3: Fixture Gain (Fixture Audio)' $CidA) * $Count
        Get-HarnessFxBlocks ("<REAPER_PROJECT`n" + (& $track 1 $gainBlocks) + (& $track 2 (& $vst 'VST3: Fixture Bus (Fixture Audio)' '0123456789ABCDEF0123456789ABCDEF')) + ">`n")
    }
    $same = { param($a, $b) [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase) }
    $check = { param($rep, $saved) Test-HarnessLearnReport -Variants $vs -Installed $installed -Report $rep -Saved $saved -SameFile $same }
    $ok = & $check (& $report) (& $savedOf)
    & $add 'learn report: everything as asked: no failure, nothing foreign, one block per variant' $false ($ok.Fail.Count -eq 0 -and $ok.Foreign.Count -eq 0 -and $ok.Blocks.Count -eq 2 -and $ok.Blocks['gain|g'][0] -like '<VST "VST3: Fixture Gain*')
    $mut = { param([scriptblock]$Edit) $rep = & $report; & $Edit $rep; & $check $rep (& $savedOf) }
    $read = (& $mut { param($r) $r.fx1_pdc = '32'; $r.fx2_pdc = '0' }).Reads
    $gr = $read['gain|g']
    & $add 'learn report: what REAPER read back is kept per variant: its name, latency, each parameter as read and as shown, and the rate and block it was read at' $false (
        $read.Count -eq 2 -and $gr.Name -ceq 'VST3: Fixture Gain (Fixture Audio)' -and $gr.Pdc -ceq '32' -and $gr.Params['Gain'].Read -ceq '0.500000000' -and $gr.Params['Gain'].Display -ceq '0.50' -and
        $gr.Sr -eq 48000 -and $gr.Block -eq 512 -and $read['bus|'].Pdc -ceq '0' -and $read['bus|'].Params.Count -eq 0)
    # The driver reads the latency of each learned plugin once its parameters are set and it had time to settle
    $learnStep = [regex]::Match([IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua')), '(?s)
function steps\.learn\(\).*?
end
').Value
    $settle = $learnStep.LastIndexOf('wait(1.0)')
    & $add 'driver: the learn step reads each latency after every parameter is set and the plugins had time to settle' $false (
        $settle -gt $learnStep.IndexOf('"_display"') -and $learnStep.IndexOf('"_pdc"') -gt $settle -and $learnStep.IndexOf('"_pdc"') -lt $learnStep.IndexOf('Main_SaveProjectEx') -and -not $learnStep.Contains('key .. "pdc"'))
    # A parameter listing reads after the save (the saved blocks stay those of a plain learn), an error in it is that
    # entry's and not the step's, and a sweep works on a fresh instance of its own that it removes again
    $driverAll = [IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua'))
    $saveAt = $learnStep.IndexOf('Main_SaveProjectEx')
    & $add 'driver: the learn step lists and sweeps only after the save, each call through pcall, an error reported as the entry''s lerror (listing) or serror (sweep)' $true (
        $saveAt -gt 0 -and $learnStep.IndexOf('pcall(listParams, ') -gt $saveAt -and $learnStep.IndexOf('pcall(sweepParams, ') -gt $saveAt -and
        @([regex]::Matches($driverAll, '(?<!function )\b(listParams|sweepParams)\(')).Count -eq 0 -and @([regex]::Matches($learnStep, 'pcall\(listParams, [^\n]*\n\s*if not ok then put\("fx" \.\. n \.\. "_lerror", err\) end')).Count -eq 1 -and
        @([regex]::Matches($learnStep, 'pcall\(sweepParams, [^\n]*\n\s*if not ok then put\("fx" \.\. n \.\. "_serror", err\) end')).Count -eq 1)
    $listBody = [regex]::Match($driverAll, '(?s)\nlocal function listParams\(key, track, idx\)\r?\n.*?\r?\nend\r?\n').Value
    & $add 'driver: a listing only reads (it sets nothing), and reads the count once more after the last parameter' $true (
        $listBody -and $listBody -cnotmatch 'Set\w*\(' -and $listBody -cmatch '(?s)for p = 0, count - 1 do.*\n    end\r?\n    put\(key \.\. "lcount_end", reaper\.TrackFX_GetNumParams\(track, idx\)\)')
    $sweepBody = [regex]::Match($driverAll, '(?s)\nlocal function sweepParams\(key, e, shown\)\r?\n.*?\r?\nend\r?\n').Value
    & $add 'driver: a sweep adds a fresh instance per name (TrackFX_AddByName with -1), reports its name and fx_ident, and deletes its track again' $true (
        $sweepBody -cmatch '(?s)for s, name in ipairs\(e\.sweep\.names\) do.*?InsertTrackAtIndex.*?TrackFX_AddByName\(track, e\.name, false, -1\).*?put\(q \.\. "name", fxName\).*?put\(q \.\. "ident", named\(track, idx, "fx_ident"\)\).*reaper\.DeleteTrack\(track\)\r?\n    end\r?\nend')
    & $add 'learn report: a plugin that could not be added (index -1) is a failure naming it' $true (@((& $mut { param($r) $r.fx2_idx = '-1' }).Fail -match '^bus could not be added').Count -eq 1)
    & $add 'learn report: another plugin matched the name (TrackFX_AddByName is loose) is a failure' $true (@((& $mut { param($r) $r.fx1_name = 'VST3: Fixture Gain Pro (Fixture Audio)' }).Fail -match 'another plugin matched').Count -eq 1)
    & $add 'learn report: an offline FX is a failure' $true (@((& $mut { param($r) $r.fx2_offline = 'true' }).Fail -match 'offline').Count -eq 1)
    $offlineOne = & $mut { param($r) $r.fx2_offline = 'true' }
    $outsideOne = & $mut { param($r) $r.fx1_ident = 'S:\VST3\Fixture Gain.vst3\Contents\x86_64-win\Fixture Gain.vst3<1{5A1B2C3D4E5F60718293A4B5C6D7E8F9' }
    & $add 'learn report: only an entry that failed nothing is taken: not an offline one, nor one loaded from outside the private copy; the clean one next to it is' $true (
        $offlineOne.Blocks.ContainsKey('gain|g') -and -not $offlineOne.Blocks.ContainsKey('bus|') -and -not $offlineOne.Reads.ContainsKey('bus|') -and
        -not $outsideOne.Blocks.ContainsKey('gain|g') -and $outsideOne.Blocks.ContainsKey('bus|'))
    & $add 'learn report: fx_ident naming a binary outside the private directory is foreign (the private copy is not what was tested)' $true (@((& $mut { param($r) $r.fx1_ident = 'S:\VST3\Fixture Gain.vst3\Contents\x86_64-win\Fixture Gain.vst3<1{5A1B2C3D4E5F60718293A4B5C6D7E8F9' }).Foreign).Count -eq 1)
    & $add 'learn report: a class ID in fx_ident other than the one in moduleinfo.json is a failure' $true (@((& $mut { param($r) $r.fx2_ident = "$($installed.bus.Binary)<1{FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" }).Fail -match 'class ID in fx_ident').Count -eq 1)
    # The class from the configuration (a plugin without moduleinfo.json): the messages say where the class came from
    $cfgInstalled = @{ bus = $installed.bus; gain = [pscustomobject]@{ Binary = $installed.gain.Binary; Info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Version = $null; Cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9'; From = 'config' } } }
    $cfgCheck = { param($rep, $saved) (Test-HarnessLearnReport -Variants $vs -Installed $cfgInstalled -Report $rep -Saved $saved -SameFile $same).Fail }
    $cfgRep = & $report; $cfgRep.fx1_ident = "$($installed.gain.Binary)<1{FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF"
    $miRep = & $report; $miRep.fx1_ident = $cfgRep.fx1_ident
    & $add 'learn report: with a configured class the class ID checks say "the configured class says", with moduleinfo.json "moduleinfo.json says"' $true (
        @(& $cfgCheck $cfgRep (& $savedOf)) -join '|' -cmatch '^gain \(variant 1\) class ID in fx_ident is F{32}, the configured class says 5A1B2C3D4E5F60718293A4B5C6D7E8F9$' -and
        @(& $cfgCheck (& $report) (& $savedOf 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA')) -join '|' -cmatch 'saved block has class ID A{32}, the configured class says 5A1B' -and
        @((& $check $miRep (& $savedOf)).Fail) -join '|' -cmatch 'class ID in fx_ident is F{32}, moduleinfo\.json says 5A1B' -and @((& $check (& $report) (& $savedOf 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA')).Fail) -join '|' -cmatch 'moduleinfo\.json says 5A1B')
    & $add 'learn report: a configured class is learned like any: no failure when REAPER shows it as configured' $false (@(& $cfgCheck (& $report) (& $savedOf)).Count -eq 0)
    & $add 'learn report: a parameter that reads back differently is a failure' $true (@((& $mut { param($r) $r.fx1_p1 = '0.25' }).Fail -match "parameter 'Gain'").Count -eq 1)
    & $add 'learn report: a saved block with another class ID is a failure' $true (@((& $check (& $report) (& $savedOf 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA')).Fail -match 'saved block has class ID').Count -eq 1)
    & $add 'learn report: two blocks on a learn track is a failure (which one would be the plugin?)' $true (@((& $check (& $report) (& $savedOf '5A1B2C3D4E5F60718293A4B5C6D7E8F9' 2)).Fail -match 'has 2 plugin blocks').Count -eq 1)
    & $add 'learn report: no saved project at all is a failure for every variant' $true ((& $check (& $report) $null).Fail.Count -eq 2)
    # An entry the driver did not add because REAPER shows its name for another installed effect too (fx<n>_shared)
    $sharedLearnWhy = "gain (variant 1) : REAPER shows the name 'VST3: Fixture Gain (Fixture Audio)' for another installed effect too, so it was not added (REAPER could load that one)"
    $sharedOnly = & $mut { param($r) foreach ($k in @($r.get_Keys() | Where-Object { $_ -like 'fx1_*' })) { $r.Remove($k) }; $r.fx1_shared = '1'; $r.fx1_idx = '-1' }
    $sharedWithKeys = & $mut { param($r) $r.fx1_shared = '1' }
    $sharedNextToFail = & $mut { param($r) $r.fx1_shared = '1'; $r.fx2_offline = 'true' }
    & $add "learn report: an entry the driver did not add because REAPER shows its name for another installed effect too (shared) is INCOMPLETE with the reason, not a failure, also when the report has other keys of it; nothing of it is taken ($(@($sharedOnly.Incomplete) -join ' | '))" $true (
        (@($sharedOnly.Incomplete) -join '|') -ceq $sharedLearnWhy -and $sharedOnly.Fail.Count -eq 0 -and -not $sharedOnly.Blocks.ContainsKey('gain|g') -and -not $sharedOnly.Reads.ContainsKey('gain|g') -and
        (@($sharedWithKeys.Incomplete) -join '|') -ceq $sharedLearnWhy -and $sharedWithKeys.Fail.Count -eq 0 -and -not $sharedWithKeys.Blocks.ContainsKey('gain|g') -and -not $sharedWithKeys.Reads.ContainsKey('gain|g'))
    & $add "learn report: next to an entry not added for its name the other entries are judged as before: taken when clean, a failure when offline ($(@($sharedNextToFail.Fail) -join ' | '))" $true (
        $sharedWithKeys.Blocks.ContainsKey('bus|') -and $sharedWithKeys.Foreign.Count -eq 0 -and (@($sharedNextToFail.Fail) -join '|') -clike 'bus is offline*' -and @($sharedNextToFail.Incomplete).Count -eq 1 -and
        -not $sharedNextToFail.Blocks.ContainsKey('bus|') -and $ok.Incomplete.Count -eq 0)
    # A named state: REAPER loads it from the block on its track; with nothing set on top it must come back as given
    $stBlock = @('<VST "VST3: Fixture Gain (Fixture Audio)" "Fixture Gain.vst3" 0 "" 1234567890{5A1B2C3D4E5F60718293A4B5C6D7E8F9} ""', 'FAKESTATE QUlFRA==', '>')
    $stTable = [ordered]@{ 'gain@quiet' = [pscustomobject]@{ Plugin = 'gain'; State = 'quiet'; Lines = $stBlock; Sha = '0123456789ab' } }
    $sv = @([pscustomobject]@{ Key = 'gain@quiet|'; Plugin = 'gain'; State = 'quiet'; Params = [ordered]@{} })
    $sReport = @{ fx1_idx = '0'; fx1_name = 'VST3: Fixture Gain (Fixture Audio)'; fx1_offline = 'false'; fx1_ident = "$($installed.gain.Binary)<1{5A1B2C3D4E5F60718293A4B5C6D7E8F9" }
    $sSaved = { param([string]$body) Get-HarnessFxBlocks ("<REAPER_PROJECT`n  <TRACK`n    NAME `"learn-1`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      $($stBlock[0])`n        $body`n      >`n    >`n  >`n>`n") }
    $sc = { param($rep, $saved) Test-HarnessLearnReport -Variants $sv -Installed $installed -States $stTable -Report $rep -Saved $saved -SameFile $same }
    $okS = & $sc $sReport (& $sSaved 'FAKESTATE QUlFRA==')
    & $add 'learn report: a named state that comes back as given is learned as a variant of its own' $false ($okS.Fail.Count -eq 0 -and $okS.Blocks.ContainsKey('gain@quiet|'))
    & $add 'learn report: a named state the plugin saves back changed is a failure (it does not hold the state as given)' $true (@((& $sc $sReport (& $sSaved 'FAKESTATE b3RoZXI=')).Fail -match 'saved its state back changed').Count -eq 1)
    $r2 = $sReport.Clone(); $r2.fx1_idx = '-1'
    & $add 'learn report: a named state whose block did not load is a failure saying so' $true (@((& $sc $r2 (& $sSaved 'FAKESTATE QUlFRA==')).Fail -match 'state quiet did not load from its state block').Count -eq 1)
    # The learn project names a template state's track after its template track: the block is looked up there
    $nSaved = Get-HarnessFxBlocks ("<REAPER_PROJECT`n  <TRACK`n    NAME `"Vox 1`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      $($stBlock[0])`n        FAKESTATE QUlFRA==`n      >`n    >`n  >`n>`n")
    $okN = Test-HarnessLearnReport -Variants $sv -Installed $installed -States $stTable -Report $sReport -Saved $nSaved -TrackNames @('Vox 1') -SameFile $same
    & $add 'learn report: the block is taken from the track the learn project named (a template track name)' $false ($okN.Fail.Count -eq 0 -and $okN.Blocks.ContainsKey('gain@quiet|'))
    & $add 'learn report: a block on a track of another name is not taken for the variant' $true (
        @((Test-HarnessLearnReport -Variants $sv -Installed $installed -States $stTable -Report $sReport -Saved $nSaved -SameFile $same).Fail -match 'has 0 plugin blocks on its track').Count -eq 1)
    $tnStates = [ordered]@{
        'input@ch1' = [pscustomobject]@{ Track = 'Vox 1' }; 'input@ch2' = [pscustomobject]@{ Track = 'VOX 1' }; 'input@file' = [pscustomobject]@{ Track = '' }
        'input@q' = [pscustomobject]@{ Track = 'say "hi"' }; 'input@gen' = [pscustomobject]@{ Track = 'Learn-2' }; 'bus@b' = [pscustomobject]@{ Track = 'Bus' }
    }
    $tnV = { param($p, $s) [pscustomobject]@{ Plugin = $p; State = $s } }
    $tn = Get-HarnessLearnTrackNames -Variants @((& $tnV 'input' ''), (& $tnV 'input' 'ch1'), (& $tnV 'input' 'ch2'), (& $tnV 'input' 'file'), (& $tnV 'input' 'q'), (& $tnV 'input' 'gen'), (& $tnV 'bus' 'b'), (& $tnV 'input' 'ch1')) -States $tnStates
    & $add "learn track names: a template state's track is named after its template track, the others learn-<n> ($($tn -join ', '))" $false (
        $tn.Count -eq 8 -and $tn[0] -ceq 'learn-1' -and $tn[1] -ceq 'Vox 1' -and $tn[6] -ceq 'Bus')
    & $add 'learn track names: a name taken already (in any case), a state file, a name with a double quote, one like a generated name and a second variant of the same state get learn-<n>' $true (
        ($tn[2..5] + $tn[7]) -join ',' -ceq 'learn-3,learn-4,learn-5,learn-6,learn-8')
    # The same state alone and with a parameter on top (the variants above): a plugin that ignores the state is caught
    # on the track that has it alone, although the parameter reads back fine
    $pReport = $sReport.Clone()
    foreach ($k in 'idx', 'name', 'offline', 'ident') { $pReport["fx2_$k"] = $sReport["fx1_$k"] }
    $pReport.fx2_p1 = '0.500000000'; $pReport.fx2_p1_display = '0.50'
    $pSaved = {
        param([string]$body)
        $t = { param($n) "  <TRACK`n    NAME `"learn-$n`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      $($stBlock[0])`n        $body`n      >`n    >`n  >`n" }
        Get-HarnessFxBlocks ("<REAPER_PROJECT`n" + (& $t 1) + (& $t 2) + ">`n")
    }
    $pc = { param($saved) Test-HarnessLearnReport -Variants $pVariants[1..2] -Installed $installed -States $stTable -Report $pReport -Saved $saved -SameFile $same }
    $okP = & $pc (& $pSaved 'FAKESTATE QUlFRA==')
    & $add 'learn report: a state the plugin holds is learned alone and with the parameter on top' $false ($okP.Fail.Count -eq 0 -and $okP.Blocks.ContainsKey('gain@quiet|') -and $okP.Blocks.ContainsKey('gain@quiet|Gain=0.5'))
    & $add 'learn report: a plugin that ignores a state used with parameters on top fails on the state learned alone' $true (
        ((& $pc (& $pSaved 'FAKESTATE b3RoZXI=')).Fail -join ';') -ceq 'gain state quiet : the plugin saved its state back changed, so it does not hold the state as given')
    # The JSFX shipped with the tool: checked by the name REAPER shows and its path under Effects
    $jsfx = @{ delay = [pscustomobject]@{ Name = 'JS: reaper-harness PDC delay'; AddName = 'JS:reaper-harness/harness-pdc-delay.jsfx'; Ident = 'reaper-harness/harness-pdc-delay.jsfx' } }
    $jv = @([pscustomobject]@{ Key = 'delay|'; Plugin = 'delay'; State = ''; Params = [ordered]@{} })
    $jReport = @{ fx1_idx = '0'; fx1_name = 'JS: reaper-harness PDC delay'; fx1_offline = 'false'; fx1_ident = 'reaper-harness/harness-pdc-delay.jsfx' }
    $jSaved = { param([string]$Header = '<JS reaper-harness/harness-pdc-delay.jsfx ""') Get-HarnessFxBlocks ("<REAPER_PROJECT`n  <TRACK`n    NAME `"learn-1`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      $Header`n        0 1 - -`n      >`n    >`n  >`n>`n") }
    $jc = { param($rep, $saved) Test-HarnessLearnReport -Variants $jv -Installed $installed -Jsfx $jsfx -Report $rep -Saved $saved -SameFile $same }
    $okJ = & $jc $jReport (& $jSaved)
    & $add 'learn report: the JSFX is learned by the name REAPER shows and its path; it is added as JS:<path>' $false (
        $okJ.Fail.Count -eq 0 -and $okJ.Blocks['delay|'][0] -like '<JS reaper-harness/*' -and $okJ.AddNames['delay'] -ceq 'JS:reaper-harness/harness-pdc-delay.jsfx' -and $okJ.Names['delay'] -ceq 'JS: reaper-harness PDC delay')
    $r3 = $jReport.Clone(); $r3.fx1_ident = 'other/harness-pdc-delay.jsfx'
    & $add 'learn report: a JSFX of that name from another path is a failure' $true (@((& $jc $r3 (& $jSaved)).Fail -match "has fx_ident 'other/").Count -eq 1)
    & $add 'learn report: a saved JS block of another effect is a failure' $true (@((& $jc $jReport (& $jSaved '<JS other/harness-pdc-delay.jsfx ""')).Fail -match 'not the JS block').Count -eq 1)
    # The state proof: what REAPER saves back with the project open, against the blocks it was given
    $spLayout = $conf.Layouts['states']
    $spBlocks = @{ 'gain@quiet|' = @('<VST "q"', 'Q', '>'); 'gain@loud|' = @('<VST "l"', 'L', '>') }
    $spStates = [ordered]@{ 'gain@quiet' = [pscustomobject]@{ Sha = 'aaaaaaaaaaaa' }; 'gain@loud' = [pscustomobject]@{ Sha = 'bbbbbbbbbbbb' } }
    $spSaved = {
        param($q = 'Q', $l = 'L')
        $one = { param($name, $rename, $body) "  <TRACK`n    NAME `"$name`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      <VST `"VST3: x`" x 0 `"$rename`" 1{0123456789ABCDEF0123456789ABCDEF} `"`"`n        $body`n      >`n    >`n  >`n" }
        Get-HarnessFxBlocks ("<REAPER_PROJECT`n" + (& $one 'Quiet' 'renamed' $q) + (& $one 'Loud' '' $l) + ">`n")
    }
    $sp = Test-HarnessStateProof -Layout $spLayout -Blocks $spBlocks -States $spStates -Saved (& $spSaved)
    & $add 'state proof: blocks saved back as loaded (the header line aside) prove both states, named with their hashes' $false ($sp.Problems.Count -eq 0 -and ($sp.Proven -join ',') -ceq 'gain quiet aaaaaaaaaaaa,gain loud bbbbbbbbbbbb')
    & $add 'state proof: a block saved back changed is a problem naming the track' $true (@((Test-HarnessStateProof -Layout $spLayout -Blocks $spBlocks -States $spStates -Saved (& $spSaved 'Q' 'X')).Problems -match "^track 'Loud' FX 1 .*differs").Count -eq 1)
    # The same through the extension API, from the text of the saved project
    $api = Get-HarnessApi
    $one = { param($name, $body) "  <TRACK`n    NAME `"$name`"`n    <FXCHAIN`n      BYPASS 0 0 0`n      <VST `"VST3: x`" x 0 `"`" 1{0123456789ABCDEF0123456789ABCDEF} `"`"`n        $body`n      >`n    >`n  >`n" }
    $apiProof = & $api.StateProof -Layout $spLayout -Blocks $spBlocks -States $spStates -Saved (& $api.FxBlocks ("<REAPER_PROJECT`n" + (& $one 'Quiet' 'Q') + (& $one 'Loud' 'L') + ">`n"))
    & $add 'extension API: StateProof over FxBlocks of a saved project text proves the states as device does' $false ($apiProof.Problems.Count -eq 0 -and ($apiProof.Proven -join ',') -ceq 'gain quiet aaaaaaaaaaaa,gain loud bbbbbbbbbbbb')
    & $add 'state proof: state FX missing from the saved project are problems' $true (@((Test-HarnessStateProof -Layout $spLayout -Blocks $spBlocks -States $spStates -Saved (Get-HarnessFxBlocks "<REAPER_PROJECT`n>`n")).Problems -match 'not in the saved project').Count -eq 2)
    $cases
}

# ---------------------------------------------------------------- parameter variants and learning in batches
function Get-VariantCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $configFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $kinds = (Import-HarnessExtensions (Read-HarnessConfigExtensions $configFile)).Kinds
    $text = [IO.File]::ReadAllText($configFile)
    $scenario = { param($raw, $id) @($raw['scenarios'] | Where-Object { $_['id'] -eq $id })[0] }
    # The fixture with a change: the result of Test-HarnessConfigData (Problems, Config)
    $with = { param([scriptblock]$Edit) $raw = ConvertFrom-HarnessJson $text; & $Edit $raw; Test-HarnessConfigData -Raw $raw -Kinds $kinds }
    $v = { param([string]$VariantId, $FxSet = $null, $Bypass = $null) $o = [ordered]@{ id = $VariantId }; if ($null -ne $FxSet) { $o['fx'] = $FxSet }; if ($null -ne $Bypass) { $o['bypass'] = $Bypass }; $o }
    $gainP = { param($p) [ordered]@{ gain = [ordered]@{ params = $p } } }
    $renderOnly = { param($s) foreach ($k in 'maxDiffDb', 'notSilent', 'peakMaxDb') { $s.Remove($k) }; $s['compare'] = 'none' }
    $byId = { param($r, [string]$ScenarioId) $r.Config ? ($r.Config.Scenarios | Where-Object { $_.id -ceq $ScenarioId } | Select-Object -First 1) : $null }
    # The keys a scenario needs, joined (the function returns its list as one object)
    $needs = { param($OfConfig, $OfScenario) $k = Get-HarnessScenarioLearnKeys -Config $OfConfig -Scenario $OfScenario; @($k | ForEach-Object { $_.Key }) -join ',' }
    $keysOf = { param($l) @($l.Tracks | ForEach-Object { $_.Fx } | ForEach-Object { $_.Variant }) -join ' ; ' }
    # The learn entries of scenarios; a throw is an entry naming it, so the cases below fail by name, not the whole group
    $learnOf = {
        param($OfConfig, [object[]]$ScenarioList)
        try { Get-HarnessLearnVariants -Config $OfConfig -Scenarios $ScenarioList }
        catch { , @([pscustomobject]@{ Key = "threw: $($_.Exception.Message)"; Plugin = ''; State = ''; Params = [ordered]@{}; For = '' }) }
    }
    # [For] of each entry with that key ('' when there is none)
    $forOf = { param([object[]]$Entries, [string]$WantKey) @($Entries | Where-Object { $_.Key -ceq $WantKey } | ForEach-Object { "[$($_.For)]" }) -join ',' }

    # Expansion: <id>[-<matrix suffix>]-<variant id>, legs of the matrix outside, the variants inside, in the order written
    $m = & $with { param($c) $s = & $scenario $c 'chain'; $s['compare'] = 'none'; $s['variants'] = @((& $v 'dry' $null $true), (& $v 'as-written'), (& $v 't025' (& $gainP ([ordered]@{ Trim = 0.25 })))) }
    $chainIds = @($m.Config ? @($m.Config.Scenarios | Where-Object { $_.baseId -ceq 'chain' } | ForEach-Object { $_.id }) : @())
    & $add "variants: a matrix of four legs and three variants give twelve scenarios, the legs outside, the variants inside, each knowing its variant and the id as written ($($chainIds -join ', '))" $false (
        @($m.Problems).Count -eq 0 -and $chainIds.Count -eq 12 -and ($chainIds[0..3] -join ',') -ceq 'chain-offline-44100-dry,chain-offline-44100-as-written,chain-offline-44100-t025,chain-offline-48000-dry' -and
        $chainIds[11] -ceq 'chain-1x-48000-t025' -and @($m.Config.Scenarios | Where-Object { $_.baseId -ceq 'chain' -and ($_.layout -cne 'chain' -or -not $_.variant) }).Count -eq 0 -and
        (& $byId $m 'chain-1x-44100-t025').variant -ceq 't025' -and (& $byId $m 'chain-1x-44100-t025').mode -ceq '1x' -and (& $byId $m 'chain-1x-44100-t025').sr -eq 44100)
    $one = & $with { param($c) $s = & $scenario $c 'bus'; & $renderOnly $s; $s['variants'] = @((& $v 'a'), (& $v 'b' $null @('bus'))) }
    & $add 'variants: without a matrix the ids are <id>-<variant id>; a scenario without variants has none and keeps its id' $false (
        @($one.Problems).Count -eq 0 -and (& $byId $one 'bus-a').baseId -ceq 'bus' -and (& $byId $one 'bus-b').variant -ceq 'b' -and $null -eq (& $byId $one 'bus') -and
        $null -eq (& $byId $one 'routing').variant -and $null -eq (& $byId $one 'routing').variantLayout -and $null -ne (& $byId $one 'bus-a').variantLayout)
    # The overlay: plugin < layout FX < variant, a state replaces the FX's, every instance of the plugin, nothing else
    $o = & $with {
        param($c)
        $s = & $scenario $c 'bus'; & $renderOnly $s
        $s['variants'] = @((& $v 'trim' (& $gainP ([ordered]@{ Trim = 0.75 }))), (& $v 'gain' (& $gainP ([ordered]@{ Gain = 0.125 }))), (& $v 'loud' ([ordered]@{ gain = [ordered]@{ state = 'loud' } })), (& $v 'trim-again' (& $gainP ([ordered]@{ Trim = 0.75 }))))
        $c['scenarios'] += [ordered]@{ id = 'pdc-vary'; kind = 'render'; layout = 'pdc'; compare = 'none'; variants = @((& $v 'report-off' ([ordered]@{ delay = [ordered]@{ params = [ordered]@{ 'Report delay as PDC' = 0 } } })), (& $v 'longer' ([ordered]@{ delay = [ordered]@{ params = [ordered]@{ 'Delay (samples)' = 0.015625 } } }))) }
    }
    $busLayout = $o.Config ? $o.Config.Layouts['bus'] : $null
    $trim = (& $byId $o 'bus-trim').variantLayout
    & $add "variants: a variant's parameters go on top of the FX's own, on every FX of that plugin; the other plugins and the layout itself are left as they were ($(& $keysOf $trim))" $false (
        @($o.Problems).Count -eq 0 -and (& $keysOf $trim) -ceq 'bus| ; gain|Trim=0.75 ; gain|Gain=0.25;Trim=0.75' -and $trim.Tracks[1].Fx[0].Params['Trim'].Normalized -eq 0.75 -and
        $trim.Tracks[2].Fx[0].Params['Gain'].Display -ceq '0.25' -and [object]::ReferenceEquals($trim.Tracks[0].Fx[0], $busLayout.Tracks[0].Fx[0]) -and
        (& $keysOf $busLayout) -ceq 'bus| ; gain| ; gain|Gain=0.25' -and -not $busLayout.Tracks[1].Fx[0].Params.Contains('Trim'))
    & $add 'variants: a parameter the FX has is replaced by the variant, its state by the variant state; the key is that of the new setting' $false (
        (& $keysOf (& $byId $o 'bus-gain').variantLayout) -ceq 'bus| ; gain|Gain=0.125 ; gain|Gain=0.125' -and (& $keysOf (& $byId $o 'bus-loud').variantLayout) -ceq 'bus| ; gain@loud| ; gain@loud|Gain=0.25' -and
        (& $byId $o 'bus-loud').variantLayout.Tracks[1].Fx[0].State -ceq 'loud')
    $pdcVary = & $byId $o 'pdc-vary-longer'
    $offVary = & $byId $o 'pdc-vary-report-off'
    & $add 'variants: the plugin''s own parameters stay under the FX''s and the variant''s (a JSFX with a parameter set by its plugin)' $false (
        $pdcVary.variantLayout.Tracks[0].Fx[0].Params['Delay (samples)'].Normalized -eq 0.015625 -and $offVary.variantLayout.Tracks[0].Fx[0].Params['Delay (samples)'].Normalized -eq 0.0078125 -and
        $offVary.variantLayout.Tracks[0].Fx[0].Params['Report delay as PDC'].Normalized -eq 0 -and $offVary.variantLayout.Tracks[0].Fx[1].Variant -ceq 'gain|')
    $differ = @(for ($t = 0; $t -lt $busLayout.Tracks.Count; $t++) {
            foreach ($pn in @($busLayout.Tracks[$t].PSObject.Properties.Name | Where-Object { $_ -cne 'Fx' })) { if (-not [object]::Equals($busLayout.Tracks[$t].$pn, $trim.Tracks[$t].$pn)) { "$t.$pn" } }
        })
    & $add "variants: every property of a track but its FX is that of the layout ($($differ -join ', '))" $false ($differ.Count -eq 0 -and $trim.Tracks.Count -eq 3 -and $trim.Id -ceq 'bus')
    $learned = & $learnOf $o.Config @($o.Config.Scenarios | Where-Object { $_.baseId -ceq 'bus' })
    & $add 'variants: two variants asking the same setting share one learned entry, first used by the first' $false (
        (& $forOf $learned 'gain|Trim=0.75') -ceq '[bus-trim]' -and (& $forOf $learned 'gain@loud|') -ceq '[bus-loud]' -and (& $forOf $learned 'gain|') -ceq '[]')
    # A file source and an FX of its own bypass flag stay as they are under a variant
    $fb = & $with {
        param($c)
        $c['layouts']['chain']['tracks'][0]['file'] = 'sources/voice.wav'; $c['layouts']['chain']['tracks'][0]['fx'][1]['bypass'] = $true
        $s = & $scenario $c 'chain-repeat'; $s['compare'] = 'none'; $s['bypass'] = @('gain'); $s['variants'] = @((& $v 'b' ([ordered]@{ bus = [ordered]@{ params = [ordered]@{ Trim = 0.5 } } }) @('bus', 'gain')), (& $v 'all' $null $true))
    }
    $fbV = (& $byId $fb 'chain-repeat-b')
    & $add 'variants: a file source keeps its file and an FX bypassed in the layout stays bypassed when a variant sets it' $false (
        @($fb.Problems).Count -eq 0 -and $fbV.variantLayout.Tracks[0].File -ceq 'sources/voice.wav' -and $fbV.variantLayout.Tracks[0].Fx[1].Bypass -eq $true -and $fbV.variantLayout.Tracks[0].Fx[1].Variant -ceq 'bus|Trim=0.5')
    & $add "variants: the bypass of a variant adds to the scenario's, each plugin once (also one in both lists); true (every FX) wins ($($fbV.bypass -join ','))" $false (
        ($fbV.bypass -join ',') -ceq 'gain,bus' -and ((& $byId $fb 'chain-repeat-all').bypass -join ',') -ceq '*')
    $blocks = @{ 'gain|Gain=0.5' = @('<VST "g"', 'G', '>'); 'bus|Trim=0.5' = @('<VST "b"', 'B', '>'); 'bus|' = @('<VST "b0"', 'B0', '>') }
    $rppB = New-HarnessProjectText -Layout $fbV.variantLayout -Blocks $blocks -SourceWav 'S.wav' -Sources @{ Voice = 'V.wav' } -RenderDir 'D' -RenderName 'N' -Bypass @()
    $fbFacts = @((Get-HarnessFxFacts @{ Installed = @{}; Jsfx = @{}; LearnReads = @{}; States = @{}; Blocks = @{} } $fbV.variantLayout @()) | Where-Object { $_.track -ceq $fbV.variantLayout.Tracks[0].Name } | ForEach-Object { "$($_.plugin)=$($_.bypass)" }) -join ','
    & $add "variants: an FX bypassed in the layout and set by a variant is written BYPASS 1 with the block of the variant, and its manifest line says bypass true ($fbFacts)" $false (
        $rppB -cmatch '(?s)BYPASS 0 0 0\n      <VST "g".*BYPASS 1 0 0\n      <VST "b"\n' -and $fbFacts -ceq 'gain=False,bus=True')
    # A compare variant without a layout of its own renders the same variant layout and, without its own bypass, the
    # scenario's after expansion; with its own of either it keeps that
    $cv = & $with {
        param($c)
        $s = & $scenario $c 'chain-block'; $s['variants'] = @((& $v 'dry' $null $true), (& $v 't' (& $gainP ([ordered]@{ Trim = 0.25 }))))
        $c['scenarios'] += [ordered]@{ id = 'cmp-own'; kind = 'render'; layout = 'chain'; compare = [ordered]@{ block = 256; bypass = @('bus') }; variants = @((& $v 'dry' $null $true)) }
        $c['scenarios'] += [ordered]@{ id = 'cmp-other'; kind = 'render'; layout = 'chain'; compare = [ordered]@{ layout = 'bus' }; variants = @((& $v 't' (& $gainP ([ordered]@{ Trim = 0.25 }))), (& $v 'dry' $null $true)) }
    }
    $cDry = & $byId $cv 'chain-block-dry'; $cT = & $byId $cv 'chain-block-t'
    & $add 'variants: a compare variant without layout and bypass of its own compares the variant layout with the bypass of the variant' $false (
        @($cv.Problems).Count -eq 0 -and $cDry.compare.SameLayout -and ($cDry.compare.Bypass -join ',') -ceq '*' -and $cDry.compare.Block -eq 1024 -and ($cT.compare.Bypass -join ',') -ceq '' -and
        (& $needs $cv.Config $cT) -ceq 'gain|Gain=0.5;Trim=0.25,bus|')
    & $add 'variants: a compare variant with a bypass or a layout of its own keeps it, and its layout is learned as written' $false (
        ((& $byId $cv 'cmp-own-dry').compare.Bypass -join ',') -ceq 'bus' -and (& $byId $cv 'cmp-own-dry').compare.OwnBypass -and -not (& $byId $cv 'cmp-other-t').compare.SameLayout -and
        (& $needs $cv.Config (& $byId $cv 'cmp-other-t')) -ceq 'gain|Gain=0.5;Trim=0.25,bus|,gain|,gain|Gain=0.25')
    $otherDry = & $byId $cv 'cmp-other-dry'
    & $add "variants: a compare variant with a layout of its own keeps the scenario's bypass as written, also under a variant that bypasses every FX ($($otherDry ? ($otherDry.compare.Bypass -join ',') : 'none'))" $true (
        $null -ne $otherDry -and ($otherDry.bypass -join ',') -ceq '*' -and ($otherDry.compare.Bypass -join ',') -ceq '' -and -not $otherDry.compare.SameLayout)
    # Checked once per item, before the matrix: one problem, not one per leg; a layout that is not there is its own problem only
    $twice = & $with { param($c) $s = & $scenario $c 'chain'; $s['compare'] = 'none'; $s['variants'] = @((& $v 'a'), (& $v 'a')) }
    & $add "variants: a variant id used twice in a scenario of four legs is one problem in all, the second is not expanded ($(@($twice.Problems) -join ' | '))" $true (
        @($twice.Problems).Count -eq 1 -and @($twice.Problems)[0] -like "*variant id 'a' is used twice*")
    $noLayout = try { & $with { param($c) $s = & $scenario $c 'bus'; $s['layout'] = 'nowhere'; & $renderOnly $s; $s['variants'] = @((& $v 'a' (& $gainP ([ordered]@{ Trim = 0.25 })))) } } catch { "threw: $($_.Exception.Message)" }
    & $add "variants: of a scenario whose layout is not defined only that is said, nothing throws ($(($noLayout -is [string]) ? $noLayout : (@($noLayout.Problems) -join ' | ')))" $true (
        $noLayout -isnot [string] -and @($noLayout.Problems).Count -eq 1 -and @($noLayout.Problems)[0] -like "*layout 'nowhere' is not defined in layouts*")
    # The tool's own dry layout is no layout of the configuration: a scenario with variants cannot name it, so its
    # variants are never dropped without a word
    $dryLayout = try { & $with { param($c) $s = & $scenario $c 'bus'; $s['layout'] = '@dry'; & $renderOnly $s; $s['variants'] = @((& $v 'a')) } } catch { "threw: $($_.Exception.Message)" }
    & $add "variants: a scenario with variants that names the tool's own dry layout is a usage error, nothing throws ($(($dryLayout -is [string]) ? $dryLayout : (@($dryLayout.Problems) -join ' | ')))" $true (
        $dryLayout -isnot [string] -and @($dryLayout.Problems).Count -ge 1 -and @($dryLayout.Problems | Where-Object { $_ -clike '*@dry*' }).Count -eq @($dryLayout.Problems).Count)
    # The displays of one learned setting: merged when one side gives none, refused when two differ (in any order, over
    # the layouts and the variant layouts)
    $dWithout = & $with { param($c) $c['layouts']['chain']['tracks'][0]['fx'][0]['params']['Gain'] = 0.25 } # chain (no display) is used before bus (0.25)
    $dWith = & $with { param($c) $c['layouts']['routing']['tracks'][2]['fx'][0]['params'] = [ordered]@{ Gain = 0.25 } } # bus (0.25) before routing (none)
    $entryOf = { param($r, $WantKey) @((Get-HarnessLearnVariants -Config $r.Config -Scenarios @($r.Config.Scenarios)) | Where-Object { $_.Key -ceq $WantKey })[0] }
    & $add 'displays: a display text one use of a setting gives and another leaves out is learned and checked, whichever comes first; the layouts are not changed' $false (
        @($dWithout.Problems).Count -eq 0 -and @($dWith.Problems).Count -eq 0 -and (& $entryOf $dWithout 'gain|Gain=0.25').Params['Gain'].Display -ceq '0.25' -and
        (& $entryOf $dWithout 'gain|Gain=0.25').For -ceq 'chain-offline-44100' -and (& $entryOf $dWith 'gain|Gain=0.25').Params['Gain'].Display -ceq '0.25' -and
        $null -eq $dWithout.Config.Layouts['chain'].Tracks[0].Fx[0].Params['Gain'].Display)
    # The same over the variants of scenarios, in either order
    $dvMerge = & $with {
        param($c)
        $s = & $scenario $c 'bus'; & $renderOnly $s
        $s['variants'] = @((& $v 'plain' (& $gainP ([ordered]@{ Gain = 0.4 }))), (& $v 'shown' (& $gainP ([ordered]@{ Gain = [ordered]@{ normalized = 0.4; display = '0.40' } }))))
        $c['scenarios'] += [ordered]@{ id = 'bus-again'; kind = 'render'; layout = 'bus'; compare = 'none'; variants = @((& $v 'shown' (& $gainP ([ordered]@{ Gain = [ordered]@{ normalized = 0.6; display = '0.60' } }))), (& $v 'plain' (& $gainP ([ordered]@{ Gain = 0.6 })))) }
    }
    $mergedOf = { param([string]$WantKey) @((& $learnOf $dvMerge.Config @($dvMerge.Config.Scenarios)) | Where-Object { $_.Key -ceq $WantKey } | ForEach-Object { "$($_.For)=$($_.Params['Gain'].Display)" }) -join ',' }
    & $add "displays: the same over the variants of scenarios, the variant without a display first or second; the variant layouts are not changed ($(& $mergedOf 'gain|Gain=0.4'); $(& $mergedOf 'gain|Gain=0.6'))" $false (
        @($dvMerge.Problems).Count -eq 0 -and (& $mergedOf 'gain|Gain=0.4') -ceq 'bus-plain=0.40' -and (& $mergedOf 'gain|Gain=0.6') -ceq 'bus-again-shown=0.60' -and
        $null -eq (& $byId $dvMerge 'bus-plain').variantLayout.Tracks[1].Fx[0].Params['Gain'].Display -and $null -eq (& $byId $dvMerge 'bus-again-plain').variantLayout.Tracks[1].Fx[0].Params['Gain'].Display)
    $dTwoLayouts = & $with { param($c) $c['layouts']['chain']['tracks'][0]['fx'][0]['params']['Gain'] = [ordered]@{ normalized = 0.25; display = '0.3' } }
    $dTwoLater = & $with { param($c) $c['layouts']['routing']['tracks'][2]['fx'][0]['params'] = [ordered]@{ Gain = [ordered]@{ normalized = 0.25; display = '0.3' } } }
    $dVariants = & $with { param($c) $c['scenarios'] += [ordered]@{ id = 'dv'; kind = 'render'; layout = 'states'; compare = 'none' }; $c['scenarios'][-1]['variants'] = @((& $v 'x' (& $gainP ([ordered]@{ Gain = [ordered]@{ normalized = 0.4; display = 'x' } }))), (& $v 'y' (& $gainP ([ordered]@{ Gain = [ordered]@{ normalized = 0.4; display = 'y' } })))) }
    $dLayoutVariant = & $with { param($c) $s = & $scenario $c 'bus'; & $renderOnly $s; $s['variants'] = @((& $v 'x' (& $gainP ([ordered]@{ Gain = [ordered]@{ normalized = 0.25; display = '0.3' } })))) }
    $both = { param($r) @($r.Problems | Where-Object { $_ -like "*parameter 'Gain' at * is asked to show both *" }) }
    & $add "displays: one setting asked to show two texts is a usage error, over two layouts in either order, over two variants (once per setting: two states), over a layout and a variant ($(@(& $both $dVariants) -join ' | '))" $true (
        @(& $both $dTwoLayouts).Count -eq 1 -and @(& $both $dTwoLater).Count -eq 1 -and @(& $both $dVariants).Count -eq 2 -and @(& $both $dLayoutVariant).Count -eq 1 -and
        @(& $both $dTwoLayouts)[0] -clike "plugin 'gain' parameter 'Gain' at 0.25 is asked to show both '0.3' and '0.25'*")

    # Batches of learning
    $e = { param([string]$EntryKey, [string]$For) [pscustomobject]@{ Key = $EntryKey; Plugin = 'p'; State = ''; Params = [ordered]@{}; For = $For } }
    $entryList = @((& $e 'a|' ''), (& $e 'b|' ''), (& $e 'c|' ''), (& $e 'x1' 's1'), (& $e 'x2' 's1'), (& $e 'y1' 's2'), (& $e 'y2' 's2'), (& $e 'z1' 's3'), (& $e 'z2' 's3'), (& $e 'z3' 's3'), (& $e 'z4' 's3'), (& $e 'z5' 's3'), (& $e 'w1' 's4'))
    $plan = { param($Size) $launches = Get-HarnessLearnBatches -Variants $entryList -Size $Size; @($launches | ForEach-Object { "$($_.No):" + (@($_.Entries | ForEach-Object { $_.Key }) -join ',') }) -join ' ' }
    $p4 = & $plan 4
    & $add "learn batches: the defaults first and together, then groups of one first use, whole where they fit; a group larger than the size cut in order ($p4)" $false (
        $p4 -ceq '1:a|,b|,c| 2:x1,x2,y1,y2 3:z1,z2,z3,z4 4:z5,w1')
    $p2 = & $plan 2
    $p1 = & $plan 1
    & $add "learn batches: more defaults than the size stay in the first launch; size 1 gives a launch per entry ($p2 / $p1)" $false (
        $p2 -ceq '1:a|,b|,c| 2:x1,x2 3:y1,y2 4:z1,z2 5:z3,z4 6:z5,w1' -and $p1 -ceq '1:a|,b|,c| 2:x1 3:x2 4:y1 5:y2 6:z1 7:z2 8:z3 9:z4 10:z5 11:w1')
    $launches3 = Get-HarnessLearnBatches -Variants $entryList -Size 3
    $flat = @($launches3 | ForEach-Object { $_.Entries } | ForEach-Object { $_.Key })
    & $add 'learn batches: no entry lost, none twice, the order kept' $false (($flat -join ',') -ceq (@($entryList | ForEach-Object { $_.Key }) -join ','))
    & $add 'learn batches: the row of a batch is learn with one batch, learn.<k> with several' $false ((Get-HarnessLearnRowId 1 1) -ceq 'learn' -and (Get-HarnessLearnRowId 2 3) -ceq 'learn.2')
    # One walk: every variant a scenario needs is in exactly one batch, over the fixture and configurations with variants
    $leaks = @(foreach ($r in @($m, $o, $fb, $cv, $dWithout)) {
            $needing = @($r.Config.Scenarios) + @($r.Config.Negative)
            $planned = Get-HarnessLearnBatches -Variants (& $learnOf $r.Config $needing) -Size 2
            foreach ($s in $needing) {
                foreach ($k in @((& $needs $r.Config $s) -split ',' | Where-Object { $_ })) {
                    $in = @($planned | Where-Object { @($_.Entries | Where-Object { $_.Key -ceq $k }).Count })
                    if ($in.Count -ne 1) { "$($s.id): $k in $($in.Count)" }
                }
            }
        })
    & $add "learn batches: every variant each scenario needs is in exactly one batch ($($leaks -join ', '))" $false ($leaks.Count -eq 0)
    # What each kind needs
    $fixture = Read-HarnessConfig -Path $configFile -Kinds $kinds
    $needOf = { param([string]$ScenarioId) & $needs $fixture @(@($fixture.Scenarios) + @($fixture.Negative) + @(Get-HarnessBuiltinNegatives -Transport) | Where-Object { $_.id -ceq $ScenarioId })[0] }
    & $add "learning needs: a render its layout and the layout it compares with, a device and a transport their layout, instances the defaults of its plugins, an extension its layout, a built-in negative nothing ($(& $needOf 'neg-bus-is-not-chain'))" $false (
        (& $needOf 'neg-bus-is-not-chain') -ceq 'bus|,gain|,gain|Gain=0.25,gain|Gain=0.5' -and (& $needOf 'bus-device') -ceq 'bus|,gain|,gain|Gain=0.25' -and (& $needOf 'monitor-states') -ceq 'gain|Gain=0.5,bus|' -and
        (& $needOf 'instances') -ceq ((@($fixture.Scenarios | Where-Object { $_.id -ceq 'instances' })[0].plugins | ForEach-Object { "$_|" }) -join ',') -and (& $needOf 'neg-offset-1-sample') -ceq '' -and
        (& $needOf 'states-device') -ceq 'gain@quiet|,gain@loud|')
    # Why a scenario does not run
    $twoStates = & $with { param($c) $c['layouts']['chain']['tracks'][0]['fx'][0]['state'] = 'quiet'; $c['layouts']['bus']['tracks'][2]['fx'][0]['state'] = 'quiet' }
    $gapCtx = { param($r, [string[]]$Have, [hashtable]$BatchOf, [int]$Count) $bl = @{}; foreach ($k in $Have) { $bl[$k] = @('x') }; @{ Config = $r.Config; Blocks = $bl; LearnBatchOf = $BatchOf; LearnBatchCount = $Count } }
    $sOf = { param($r, $ScenarioId) @(@($r.Config.Scenarios) + @($r.Config.Negative) | Where-Object { $_.id -ceq $ScenarioId })[0] }
    $planned = @{ 'gain@quiet|' = 2; 'gain@quiet|Gain=0.5' = 2; 'bus|' = 1; 'gain@quiet|Gain=0.25' = 3; 'gain|' = 1 }
    $noAlone = & $gapCtx $twoStates @('gain@quiet|Gain=0.5', 'bus|', 'gain@quiet|Gain=0.25', 'gain|') $planned 3
    $gaps = @('chain-repeat', 'bus', 'neg-bus-is-not-chain', 'bus-device' | ForEach-Object { Get-HarnessLearnGap -Context $noAlone -Scenario (& $sOf $twoStates $_) })
    & $add "learning gaps: a state learned alone that failed keeps every scenario using it with parameters on top from running, in either layout ($($gaps -join ' | '))" $true (
        @($gaps | Where-Object { $_ -cne 'not run: learning the plugin blocks it needs did not succeed (see the learn.2 row)' }).Count -eq 0)
    $all = & $gapCtx $twoStates @('gain@quiet|', 'gain@quiet|Gain=0.5', 'bus|', 'gain@quiet|Gain=0.25', 'gain|') $planned 3
    & $add 'learning gaps: a scenario all of whose variants were learned runs; a built-in negative case needs nothing' $false (
        (Get-HarnessLearnGap -Context $all -Scenario (& $sOf $twoStates 'bus-device')) -ceq '' -and (Get-HarnessLearnGap -Context $noAlone -Scenario @(Get-HarnessBuiltinNegatives)[0] -Halt 'not run: x') -ceq '')
    & $add 'learning gaps: a variant no batch was planned for is named; a halt is the reason for every scenario that needs learning' $true (
        (Get-HarnessLearnGap -Context (& $gapCtx $twoStates @() @{} 1) -Scenario (& $sOf $twoStates 'bus-device')) -ceq 'not run: learning did not cover bus as this scenario uses it' -and
        (Get-HarnessLearnGap -Context $all -Scenario (& $sOf $twoStates 'bus-device') -Halt 'not run: learning saw x') -ceq 'not run: learning saw x')
    & $add 'learning gaps: a kind of an extension runs only when every learn row passed (Complete)' $true (
        (Get-HarnessLearnGap -Context $all -Scenario (& $sOf $twoStates 'ext-count')) -clike 'not run: learning did not pass in every batch*(see the learn rows)' -and
        (Get-HarnessLearnGap -Context $all -Scenario (& $sOf $twoStates 'ext-count') -Complete $true) -ceq '')

    # The verdict of one batch: Foreign anywhere first, then a failed launch, then a failed entry, then an unseen binary of the batch
    $binA = 'P:\plugins\A.vst3\Contents\x86_64-win\A.vst3'; $binB = 'P:\plugins\B.vst3\Contents\x86_64-win\B.vst3'
    $inst = @{ a = [pscustomobject]@{ Binary = $binA; BinaryLeaf = 'A.vst3' }; b = [pscustomobject]@{ Binary = $binB; BinaryLeaf = 'B.vst3' } }
    $same = { param($x, $y) [string]::Equals($x, $y, [StringComparison]::OrdinalIgnoreCase) }
    $ent = { param([string]$Plugin, [string]$EntryKey) [pscustomobject]@{ Key = $EntryKey; Plugin = $Plugin; State = ''; Params = [ordered]@{} } }
    $chk = { param([string[]]$Clean, [string[]]$Fail = @(), [string[]]$FromOutside = @(), [string[]]$NotAdded = @()) $bl = @{}; foreach ($k in $Clean) { $bl[$k] = @('x') }; [pscustomobject]@{ Fail = $Fail; Incomplete = $NotAdded; Foreign = $FromOutside; Blocks = $bl } }
    $jsTable = @{ js = [pscustomobject]@{ Name = 'JS: js'; AddName = 'JS:js.jsfx'; Ident = 'js.jsfx' } }
    $verdict = { param($BatchEntries, $CheckResult, [hashtable]$ModuleList, [string]$LaunchFailed = '') Get-HarnessLearnVerdict -Variants $BatchEntries -Check $CheckResult -LaunchWhy $LaunchFailed -Installed $inst -Jsfx $jsTable -Seen $ModuleList -SameFile $same }
    $aOnly = @((& $ent 'a' 'a|x'), (& $ent 'js' 'js|'))
    $ok = & $verdict $aOnly (& $chk @('a|x', 'js|')) @{ 'A.vst3' = @($binA) }
    & $add 'learn verdict: a batch whose plugins loaded from the private copy passes, also when the binary of a plugin of another batch was not seen; its facts are about its own binaries' $false (
        $ok.Status -ceq 'PASS' -and ($ok.Commit -join ',') -ceq 'a|x,js|' -and $ok.Modules.Verdict -ceq 'Proven' -and (@($ok.Modules.Binaries.get_Keys()) -join ',') -ceq 'A.vst3' -and -not $ok.Foreign)
    $unseen = & $verdict @((& $ent 'a' 'a|x'), (& $ent 'b' 'b|y'), (& $ent 'js' 'js|')) (& $chk @('a|x', 'b|y', 'js|')) @{ 'A.vst3' = @($binA) }
    & $add 'learn verdict: a binary of a plugin of the batch never seen is INCOMPLETE; what was proven is committed, its entries are not' $true (
        $unseen.Status -ceq 'INCOMPLETE' -and $unseen.Detail -clike '*never showed B.vst3 loaded*' -and ($unseen.Commit -join ',') -ceq 'a|x,js|' -and -not $unseen.Foreign)
    $foreignAny = & $verdict $aOnly (& $chk @('a|x', 'js|')) @{ 'A.vst3' = @($binA); 'B.vst3' = @('S:\VST3\B.vst3') }
    $jsForeign = & $verdict @((& $ent 'js' 'js|')) (& $chk @('js|')) @{ 'B.vst3' = @('S:\VST3\B.vst3') }
    & $add 'learn verdict: a tested binary from outside the private copy, of any plugin, in a batch of JSFX only too, is INCOMPLETE, commits nothing and stops learning' $true (
        $foreignAny.Status -ceq 'INCOMPLETE' -and $foreignAny.Foreign -and $foreignAny.Commit.Count -eq 0 -and $foreignAny.Detail -clike 'not the private copy: a module named B.vst3*' -and
        $jsForeign.Foreign -and $jsForeign.Commit.Count -eq 0 -and $jsForeign.Modules.Verdict -ceq 'NoBinary')
    $identForeign = & $verdict $aOnly (& $chk @('js|') @() @('a was loaded from S:\x')) @{ 'A.vst3' = @($binA) }
    & $add 'learn verdict: an fx_ident outside the private copy is Foreign as well' $true ($identForeign.Foreign -and $identForeign.Commit.Count -eq 0)
    $failed = & $verdict @((& $ent 'a' 'a|x'), (& $ent 'b' 'b|y')) (& $chk @('a|x') @('b (variant 2) is offline')) @{ 'A.vst3' = @($binA) }
    & $add 'learn verdict: a failed entry is FAIL before an unseen binary, and the clean entries of the batch are committed' $true ($failed.Status -ceq 'FAIL' -and ($failed.Commit -join ',') -ceq 'a|x')
    $foreignFail = & $verdict $aOnly (& $chk @('js|') @('a (variant 1) is offline') @('a was loaded from S:\x')) @{ 'A.vst3' = @($binA) }
    $foreignNoLaunch = & $verdict $aOnly $null @{ 'B.vst3' = @('S:\VST3\B.vst3') } 'timed out after 30 s'
    & $add "learn verdict: Foreign comes first, before a failed entry and before a failed launch ($($foreignFail.Status): $($foreignFail.Detail) / $($foreignNoLaunch.Status): $($foreignNoLaunch.Detail))" $true (
        $foreignFail.Status -ceq 'INCOMPLETE' -and $foreignFail.Detail -ceq 'not the private copy: a was loaded from S:\x' -and $foreignFail.Foreign -and $foreignFail.Commit.Count -eq 0 -and
        $foreignNoLaunch.Status -ceq 'INCOMPLETE' -and $foreignNoLaunch.Detail -clike 'not the private copy: a module named B.vst3 *' -and $foreignNoLaunch.Foreign)
    $stranger = & $verdict @((& $ent 'a' 'a|x'), (& $ent 'zz' 'zz|')) (& $chk @('a|x', 'zz|')) @{ 'A.vst3' = @($binA) }
    & $add "learn verdict: an entry of a plugin neither installed nor a JSFX is never committed, whatever its check said ($($stranger.Commit -join ','))" $true (($stranger.Commit -join ',') -ceq 'a|x')
    $noLaunch = & $verdict $aOnly $null @{} 'timed out after 30 s'
    & $add 'learn verdict: a launch that failed is INCOMPLETE and commits nothing' $true ($noLaunch.Status -ceq 'INCOMPLETE' -and $noLaunch.Detail -ceq 'the learn launch failed: timed out after 30 s' -and $noLaunch.Commit.Count -eq 0 -and -not $noLaunch.Foreign)
    $jsOnly = & $verdict @((& $ent 'js' 'js|')) (& $chk @('js|')) @{}
    & $add 'learn verdict: a batch of JSFX only has no binary to prove and passes on fx_ident' $false ($jsOnly.Status -ceq 'PASS' -and $jsOnly.Modules.Verdict -ceq 'NoBinary' -and $jsOnly.Detail -clike '*no plugin binary to check (only JSFX)*')
    # An entry not added because REAPER shows its name for another installed effect too: nothing of it was tried
    $sharedWhyA = "a : REAPER shows the name 'VST3: A (V)' for another installed effect too, so it was not added (REAPER could load that one)"
    $notAddedV = & $verdict @((& $ent 'a' 'a|x'), (& $ent 'b' 'b|y')) (& $chk @('b|y') -NotAdded @($sharedWhyA)) @{ 'B.vst3' = @($binB) }
    $notAddedSeen = & $verdict @((& $ent 'a' 'a|x'), (& $ent 'b' 'b|y')) (& $chk @('b|y') -NotAdded @($sharedWhyA)) @{ 'A.vst3' = @($binA); 'B.vst3' = @($binB) }
    & $add "learn verdict: an entry not added for a name REAPER shows for another installed effect too is INCOMPLETE, not FAIL, saying so first (its binary unseen as well), also with every binary seen; the clean entries are committed ($($notAddedV.Detail))" $true (
        $notAddedV.Status -ceq 'INCOMPLETE' -and $notAddedV.Detail -ceq "$sharedWhyA; the module list never showed A.vst3 loaded, so the private copy is not proven" -and ($notAddedV.Commit -join ',') -ceq 'b|y' -and
        -not $notAddedV.Foreign -and $notAddedSeen.Status -ceq 'INCOMPLETE' -and $notAddedSeen.Detail -ceq $sharedWhyA -and ($notAddedSeen.Commit -join ',') -ceq 'b|y')
    $notAddedFail = & $verdict @((& $ent 'a' 'a|x'), (& $ent 'b' 'b|y')) (& $chk @() @('b is offline') -NotAdded @($sharedWhyA)) @{ 'B.vst3' = @($binB) }
    & $add "learn verdict: a failed entry next to one not added for its name is FAIL, naming both ($($notAddedFail.Detail))" $true (
        $notAddedFail.Status -ceq 'FAIL' -and $notAddedFail.Detail -ceq "b is offline; $sharedWhyA" -and $notAddedFail.Commit.Count -eq 0)
    # Which failed launch stops learning: one launch of a batch as its Lua step ends (no REAPER, no ini written)
    $stopDir = Join-Path $Tmp 'learn-stop'
    $null = New-Item -ItemType Directory -Force -Path $stopDir
    $stopOf = {
        param([string]$RunStatus, [bool]$Stuck = $false)
        $luaEnd = [pscustomobject]@{ Run = [pscustomobject]@{ Status = $RunStatus; StillRunning = $Stuck; Modules = @{} }; Result = @{}; Why = "the launch ended so: $RunStatus" }
        $luaStub = { $luaEnd }.GetNewClosure() # made here: a closure takes the variables of the scope it is made in
        $ctxL = @{ Work = $stopDir; Files = [Collections.Generic.List[string]]::new(); States = @{}; Jsfx = $jsTable; Installed = @{}; Limits = @{ learnTimeoutSec = 30 }; Blocks = @{}; LearnReads = @{}; Names = @{}; AddNames = @{} }
        $o = try {
            Invoke-WithModuleStub 'Invoke-HarnessLearn' 'Set-HarnessAudioConfig' { } {
                Invoke-WithModuleStub 'Invoke-HarnessLearn' 'Invoke-HarnessLuaStep' $luaStub { Invoke-HarnessLearn -Ctx $ctxL -Variants @(& $ent 'js' 'js|') -BatchNo 2 -BatchCount 3 }
            }
        } catch { [pscustomobject]@{ Stop = "threw: $($_.Exception.Message)" } }
        "$RunStatus$($Stuck ? '+StillRunning' : '')=$($o.Stop)"
    }
    $stops = @((& $stopOf 'LockBusy'), (& $stopOf 'SkipMarker'), (& $stopOf 'Blocked'), (& $stopOf 'Timeout' $true), (& $stopOf 'Timeout'), (& $stopOf 'Modal'), (& $stopOf 'Error')) -join ', '
    & $add "learn stop: a launch that was blocked (a busy lock, a skip marker, an earlier process not ended) or could not be ended stops learning; one that timed out, stuck on a dialog or broke does not ($stops)" $true (
        $stops -ceq 'LockBusy=launch, SkipMarker=launch, Blocked=launch, Timeout+StillRunning=launch, Timeout=, Modal=, Error=')

    # The latency of a plugin that only reports it
    $plugins = [ordered]@{ d = [pscustomobject]@{ ExpectPdc = 'report' }; n = [pscustomobject]@{ ExpectPdc = 64 }; z = [pscustomobject]@{ ExpectPdc = 0 } }
    $fxOf = { param([string]$Plugin) [pscustomobject]@{ Plugin = $Plugin; State = ''; Bypass = $false; Params = [ordered]@{}; Variant = "$Plugin|" } }
    $pl = [pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'V'; Fx = @((& $fxOf 'd'), (& $fxOf 'n'), (& $fxOf 'z')) }) }
    $facts = { param([string]$DelayPdc, [string]$NumPdc = '64', [string]$ZeroPdc = '0') @{ tracks = '1'; t0_fx_count = '3'; t0_fx0_pdc = $DelayPdc; t0_fx1_pdc = $NumPdc; t0_fx2_pdc = $ZeroPdc; t0_fx0_bypassed = 'false'; t0_fx1_bypassed = 'false'; t0_fx2_bypassed = 'false'; t0_fx0_offline = 'false'; t0_fx1_offline = 'false'; t0_fx2_offline = 'false' } }
    $fr = { param($FactSet) $g = [Collections.Generic.List[string]]::new(); $fxBad = Test-HarnessFxReport -Facts $FactSet -Layout $pl -Plugins $plugins -Gaps $g; [pscustomobject]@{ Bad = @($fxBad); Gaps = @($g) } }
    $read = & $fr (& $facts '512')
    $withoutGaps = try { $null = Test-HarnessFxReport -Facts (& $facts '') -Layout $pl -Plugins $plugins; 'no throw' } catch { $_.Exception.Message }
    $readWithoutGaps = Test-HarnessFxReport -Facts (& $facts '512') -Layout $pl -Plugins $plugins
    $unreadPdc = & $fr (& $facts '')
    & $add "latency: a plugin with expectPdc `"report`" is not compared, whatever it reports; a reading that is not there is a gap, and throws without -Gaps ($withoutGaps)" $true (
        $read.Bad.Count -eq 0 -and $read.Gaps.Count -eq 0 -and $unreadPdc.Bad.Count -eq 0 -and ($unreadPdc.Gaps -join ';') -ceq 't0_fx0_pdc was not read (the latency of d is only reported)' -and
        (& $fr (& $facts '-1')).Gaps.Count -eq 1 -and $withoutGaps -ceq 't0_fx0_pdc was not read (the latency of d is only reported), and the caller took no -Gaps' -and $readWithoutGaps.Count -eq 0)
    $numeric = try { (& $fr (& $facts '7' '32')).Bad -join ';' } catch { "threw: $($_.Exception.Message)" }
    & $add "latency: a numeric expectPdc is still compared, 0 included ($numeric)" $true ($numeric -ceq 't0_fx1_pdc=32, expected 64' -and (& $fr (& $facts '7' '64' '0')).Bad.Count -eq 0 -and (& $fr (& $facts '7' '64' '3')).Bad.Count -eq 1)
    $pf = Get-HarnessPdcFacts (& $facts '512') '' $pl $plugins
    & $add 'latency: the facts list each FX whose latency is only reported, with what it reported (null when nothing)' $false (
        $pf.Count -eq 1 -and $pf[0].track -ceq 'V' -and $pf[0].index -eq 0 -and $pf[0].plugin -ceq 'd' -and $pf[0].pdc -eq 512 -and $null -eq (Get-HarnessPdcFacts (& $facts '') '' $pl $plugins)[0].pdc)
    $scenarioModule = (Get-Command Get-HarnessPdcFacts).Module
    $gapOf = { param([string]$Judged) & $scenarioModule { param($st) $g = [Collections.Generic.List[string]]::new(); $g.Add('x was not read'); Get-HarnessGapOutcome $st 'judged' $g @() } $Judged }
    $gapFail = & $gapOf 'FAIL'
    $gapPass = & $gapOf 'PASS'
    & $add "latency: a reading that is not there makes a PASS INCOMPLETE and leaves a FAIL a FAIL, saying so ($($gapFail.Status): $($gapFail.Detail))" $true (
        $gapFail.Status -ceq 'FAIL' -and $gapFail.Detail -ceq 'judged; no evidence: x was not read' -and $gapPass.Status -ceq 'INCOMPLETE' -and $gapPass.Detail -ceq 'judged; no evidence: x was not read')
    $reopenPdc = Test-HarnessReopenFacts -Facts @{ before_t0_fx0_pdc = '64'; after1_t0_fx0_pdc = '32' } -Cycles 1
    & $add 'latency: a latency that changes on reopen is still a problem of savereopen' $true (($reopenPdc -join ';') -ceq "t0_fx0_pdc changed on reopen 1 of 1: '64' -> '32'")
    $cfgPdc = & $with { param($c) $c['plugins']['delay']['expectPdc'] = 'report' }
    & $add 'latency: expectPdc "report" is kept as that word, a number as a number' $false (@($cfgPdc.Problems).Count -eq 0 -and $cfgPdc.Config.Plugins['delay'].ExpectPdc -ceq 'report' -and $cfgPdc.Config.Plugins['bus'].ExpectPdc -is [int])
    # The layout a scenario renders
    $sl = { param($s) Get-HarnessScenarioLayout -Config $o.Config -Scenario $s }
    & $add 'scenario layout: the variant layout when there is one, else the layout of the configuration, the dry one for @dry, nothing without a layout' $false (
        [object]::ReferenceEquals((& $sl (& $byId $o 'bus-trim')), $trim) -and [object]::ReferenceEquals((& $sl (& $byId $o 'routing')), $o.Config.Layouts['routing']) -and
        (& $sl ([pscustomobject]@{ layout = '@dry' })).Id -ceq '@dry' -and $null -eq (& $sl ([pscustomobject]@{ id = 'i'; kind = 'instances' })))
    $cases
}

# ---------------------------------------------------------------- parameter listing
function Get-ListingCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    # What run.ps1 hands over: its bound parameters
    $req = { param([hashtable]$BoundArgs) Test-HarnessListRequest -Bound $BoundArgs }
    $sweepOf = { param([hashtable]$More = @{}) $h = @{ List = 'params'; ListPlugin = 'gain'; ListParam = 'Gain' }; foreach ($k in @($More.get_Keys())) { $h[$k] = $More[$k] }; $h }
    $none = & $req @{ Config = 'c.json'; Only = 'x'; Repeat = 2 }
    $plain = & $req @{ List = 'params' }
    $dflt = & $req (& $sweepOf)
    & $add 'list request: no -List is no listing ($null); -List params alone lists every plugin with no sweep; a sweep has the values 0, 0.25, 0.5, 0.75 and 1 by default' $false (
        $null -eq $none -and $plain.Kind -ceq 'params' -and $null -eq $plain.Plugins -and $null -eq $plain.Params -and $null -eq $plain['Values'] -and
        ($dflt.Plugins -join ',') -ceq 'gain' -and ($dflt.Params -join ',') -ceq 'Gain' -and ($dflt['Values'] -join ',') -ceq '0,0.25,0.5,0.75,1')
    $given = & $req (& $sweepOf @{ ListValues = '1, 0.5,0 0.25'; ListPlugin = ' gain ' })
    $blanks = & $req @{ List = 'params'; ListPlugin = 'gain bus' }
    & $add "list request: values are kept in the order given, commas or blanks between them; ids too ($($given['Values'] -join ','); $($blanks.Plugins -join ','))" $false (
        ($given['Values'] -join ',') -ceq '1,0.5,0,0.25' -and ($given.Plugins -join ',') -ceq 'gain' -and ($blanks.Plugins -join ',') -ceq 'gain,bus')
    & $add 'list request: the PowerShell bound parameters of a script (a dictionary that has no .Contains) are read as well as a hashtable' $false (
        & { function Get-Bound { param([string]$List, [string]$ListPlugin, [int]$Repeat = 1) $PSBoundParameters }; $b = Get-Bound -List params -ListPlugin gain; ((& $req $b).Plugins -join ',') -ceq 'gain' })
    foreach ($o in 'ListPlugin', 'ListParam', 'ListParamFile', 'ListValues') {
        & $add "list request: -$o without -List is a usage error" $true (Test-Usage { & $req @{ $o = 'x' } } "USAGE: -$o needs -List params*")
    }
    & $add 'list request: -List with anything but params or classes (case counts) is a usage error, saying so' $true (
        (Test-Usage { & $req @{ List = 'foo' } } 'USAGE: -List: only "params" or "classes" can be listed') -and (Test-Usage { & $req @{ List = 'Classes' } } 'USAGE: -List: only "params" or "classes" can be listed'))
    $clsAll = & $req @{ List = 'classes' }
    $clsTwo = & $req @{ List = 'classes'; ListPlugin = 'gain,bus' }
    & $add 'list request: -List classes lists every plugin, or those of -ListPlugin, with no sweep; -ListPlugin without -List says both kinds' $false (
        $clsAll.Kind -ceq 'classes' -and $null -eq $clsAll.Plugins -and $null -eq $clsAll.Params -and $null -eq $clsAll['Values'] -and ($clsTwo.Plugins -join ',') -ceq 'gain,bus' -and $clsTwo.Kind -ceq 'classes' -and
        (Test-Usage { & $req @{ ListPlugin = 'gain' } } 'USAGE: -ListPlugin needs -List params or -List classes'))
    foreach ($o in 'ListParam', 'ListParamFile', 'ListValues') {
        & $add "list request: -$o does not go with -List classes (a usage error)" $true (Test-Usage { & $req @{ List = 'classes'; ListPlugin = 'gain'; $o = 'x' } } "USAGE: -$o does not go with -List classes: it is for a parameter sweep")
    }
    & $add 'list request: -Only, -NoNegative and -Repeat do not go with -List classes either; nor an empty or repeated plugin id' $true (
        (Test-Usage { & $req @{ List = 'classes'; Only = 'x' } } 'USAGE: -Only does not go with -List*') -and (Test-Usage { & $req @{ List = 'classes'; Repeat = 1 } } 'USAGE: -Repeat does not go with -List*') -and
        (Test-Usage { & $req @{ List = 'classes'; NoNegative = $true } } 'USAGE: -NoNegative does not go with -List*') -and (Test-Usage { & $req @{ List = 'classes'; ListPlugin = 'gain,,bus' } } '*an empty plugin id*') -and
        (Test-Usage { & $req @{ List = 'classes'; ListPlugin = 'gain,gain' } } "*plugin 'gain' is given twice*"))
    foreach ($o in @(@{ Only = 'x' }, @{ NoNegative = $true }, @{ Repeat = 1 })) {
        $name = @($o.get_Keys())[0]
        & $add "list request: -List with -$name (given at all, -Repeat 1 too) is a usage error" $true (Test-Usage { & $req (@{ List = 'params' } + $o) } "USAGE: -$name does not go with -List*")
    }
    & $add 'list request: a sweep without -ListPlugin, or with two plugins, is a usage error' $true (
        (Test-Usage { & $req @{ List = 'params'; ListParam = 'Gain' } } '*needs exactly one plugin*') -and (Test-Usage { & $req (& $sweepOf @{ ListPlugin = 'gain,bus' }) } '*needs exactly one plugin*'))
    & $add 'list request: an empty plugin id, or one given twice, is a usage error' $true (
        (Test-Usage { & $req @{ List = 'params'; ListPlugin = 'gain,,bus' } } '*an empty plugin id*') -and (Test-Usage { & $req @{ List = 'params'; ListPlugin = 'gain,gain' } } "*plugin 'gain' is given twice*"))
    & $add 'list request: -ListValues without a sweep is a usage error' $true (Test-Usage { & $req @{ List = 'params'; ListPlugin = 'gain'; ListValues = '0.5' } } '*-ListValues needs -ListParam or -ListParamFile*')
    foreach ($wrongValue in '1.5', '-0.1', 'NaN', 'Infinity', 'x', '', '0,,1', '0;1', '0,5') {
        & $add "list request: -ListValues '$wrongValue' is a usage error" $true (Test-Usage { & $req (& $sweepOf @{ ListValues = $wrongValue }) } '*-ListValues:*')
    }
    & $add 'list request: a value given twice (0 and -0 too) is a usage error' $true ((Test-Usage { & $req (& $sweepOf @{ ListValues = '0.5,0.25,0.5' }) } '*0.5 is given twice*') -and (Test-Usage { & $req (& $sweepOf @{ ListValues = '0,-0' }) } '*is given twice*'))
    $values = { param([int]$n) (@(for ($i = 0; $i -lt $n; $i++) { ($i / 1000).ToString([Globalization.CultureInfo]::InvariantCulture) }) -join ',') }
    & $add 'list request: 101 values are fine, 102 are a usage error' $true (@((& $req (& $sweepOf @{ ListValues = (& $values 101) }))['Values']).Count -eq 101 -and (Test-Usage { & $req (& $sweepOf @{ ListValues = (& $values 102) }) } '*at most 101 values*'))
    & $add 'list request: a name of 128 characters (as a configuration takes) is fine; 129, an empty one or one with a control character is a usage error' $true (
        @((& $req (& $sweepOf @{ ListParam = ('n' * 128) })).Params)[0].Length -eq 128 -and (Test-Usage { & $req (& $sweepOf @{ ListParam = ('n' * 129) }) } '*parameter name 1 to sweep is empty, longer than 128*') -and
        (Test-Usage { & $req (& $sweepOf @{ ListParam = '' }) } '*parameter name 1 to sweep is empty*') -and (Test-Usage { & $req (& $sweepOf @{ ListParam = "a`tb" }) } '*control character*') -and
        (Test-Usage { & $req (& $sweepOf @{ ListParam = "ab`n" }) } '*control character*'))
    & $add 'list request: -ListParam and -ListParamFile together are a usage error' $true (Test-Usage { & $req (& $sweepOf @{ ListParamFile = 'x.txt' }) } '*-ListParam and -ListParamFile do not go together*')
    $nameFile = { param([byte[]]$FileBytes) $f = Join-Path $Tmp ('names-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt'); [IO.File]::WriteAllBytes($f, $FileBytes); @{ List = 'params'; ListPlugin = 'gain'; ListParamFile = $f } }
    $utf8 = { param([string]$NameText) [Text.UTF8Encoding]::new($false).GetBytes($NameText) }
    $fromFile = & $req (& $nameFile ([byte[]](0xEF, 0xBB, 0xBF) + (& $utf8 "Band 1 Gain`r`nGain`nEcho $([char]0xE9)`n`n")))
    & $add 'list request: -ListParamFile reads UTF-8 names one a line, a BOM and empty lines at the end left out' $false (($fromFile.Params -join '|') -ceq "Band 1 Gain|Gain|Echo $([char]0xE9)")
    & $add 'list request: -ListParamFile with 33 names, a name twice, an empty line inside, no name or bytes that are not UTF-8 is a usage error' $true (
        (Test-Usage { & $req (& $nameFile (& $utf8 ((@(1..33 | ForEach-Object { "p$_" }) -join "`n") + "`n"))) } '*1 to 32 parameter names*(found 33)') -and
        (Test-Usage { & $req (& $nameFile (& $utf8 "a`nb`na`n")) } '*name 3 to sweep is given twice*') -and (Test-Usage { & $req (& $nameFile (& $utf8 "a`n`nb`n")) } '*name 2 to sweep is empty*') -and
        (Test-Usage { & $req (& $nameFile (& $utf8 "`n")) } '*(found 0)') -and (Test-Usage { & $req (& $nameFile ([byte[]](0x61, 0xFF, 0x0A))) } '*cannot be read as UTF-8*') -and
        @((& $req (& $nameFile (& $utf8 ((@(1..32 | ForEach-Object { "p$_" }) -join "`n") + "`n")))).Params).Count -eq 32)
    & $add 'list request: -ListParamFile of up to 64 KiB is read; a larger one is a usage error' $true (
        ((& $req (& $nameFile (& $utf8 ('a' + ("`n" * 65535))))).Params -join '|') -ceq 'a' -and
        (Test-Usage { & $req (& $nameFile (& $utf8 ('a' + ("`n" * 65536)))) } 'USAGE: -ListParamFile: the file is larger than 64 KiB'))
    & $add 'list request: -ListParamFile that is not there is a usage error that does not repeat the path' $true (Test-Usage { & $req @{ List = 'params'; ListPlugin = 'gain'; ListParamFile = (Join-Path $Tmp 'no-such-names.txt') } } 'USAGE: -ListParamFile: no such file')

    # What the driver reports of a listing (Read-HarnessParamListing): three parameters, two of them of the same name
    $bin = 'P:\plugins\Fixture Gain.vst3\Contents\x86_64-win\Fixture Gain.vst3'
    $cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9'
    $inst = [pscustomobject]@{ Binary = $bin; Info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = $cid } }
    $same = { param($a, $b) [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase) }
    $one = { param([int]$p, [string]$ParamName, [string]$Value = '0.500000000', [string]$Display = '0.50', $Ident = "$p")
        $h = @{ "fx1_l${p}_name" = $ParamName; "fx1_l${p}_exact" = 'true'; "fx1_l${p}_value" = $Value; "fx1_l${p}_display" = $Display; "fx1_l${p}_dexact" = 'true' }
        if ($null -ne $Ident) { $h["fx1_l${p}_ident"] = $Ident }
        $h }
    $base = { param([object[]]$Rows)
        $h = @{ fx1_name = 'VST3: Fixture Gain (Fixture Audio)'; fx1_nparams = "$($Rows.Count)"; fx1_lcount = "$($Rows.Count)"; fx1_lcount_end = "$($Rows.Count)" }
        foreach ($r in $Rows) { foreach ($k in @($r.get_Keys())) { $h[$k] = $r[$k] } }
        $h }
    $three = { & $base @((& $one 0 'Gain'), (& $one 1 'Gain' '0.250000000' '0.25'), (& $one 2 'Mode' '1.000000000' 'On')) }
    $read = { param([hashtable]$Reported, [hashtable]$Sweep = $null) Read-HarnessParamListing -Report $Reported -Key 'fx1_' -Sweep $Sweep -Installed $inst -SameFile $same }
    $ok = & $read (& $three)
    $p0 = $ok.Params[0]; $p1 = $ok.Params[1]; $p2 = $ok.Params[2]
    & $add 'listing: every parameter as REAPER read it: index, name, normalized value, display text, ident; the count and nparams kept' $false (
        -not $ok.Problem -and $ok.Count -eq 3 -and $ok.Nparams -eq 3 -and $ok.Params.Count -eq 3 -and $ok.Unclean -eq 0 -and
        $p0.index -eq 0 -and $p0.name -ceq 'Gain' -and $p0.normalized -eq 0.5 -and $p0.display -ceq '0.50' -and $p0.ident -ceq '0' -and $p2.normalized -eq 1 -and $p2.display -ceq 'On' -and $p2.index -eq 2)
    & $add 'listing: a name used before points at the first parameter of that name (the one learn sets) and is not settable; the first one is' $true (
        $null -eq $p0.sameNameAs -and $p1.sameNameAs -eq 0 -and $p0.settable -and -not $p1.settable -and $p2.settable -and $null -eq $p2.sameNameAs)
    $mut = { param([scriptblock]$Edit, [hashtable]$Sweep = $null) $rep = & $three; & $Edit $rep; & $read $rep $Sweep }
    $whole = { param($res, [string]$Like) [bool]($res.Problem -clike $Like -and $res.Params.Count -eq 0 -and $res.Sweeps.Count -eq 0) }
    & $add 'listing: a parameter without a name is a problem of the whole listing (nothing of it is kept)' $true (& $whole (& $mut { param($r) $r.Remove('fx1_l1_name') }) 'parameter 1 has no name')
    & $add 'listing: no count, or one that is not a whole number from 0 to 65536, is a problem of the whole listing' $true (
        (& $whole (& $mut { param($r) $r.Remove('fx1_lcount') }) "the parameter count '' is not*") -and (& $whole (& $mut { param($r) $r.fx1_lcount = '2.5' }) "the parameter count '2.5'*") -and
        (& $whole (& $mut { param($r) $r.fx1_lcount = '-1' }) '*not a whole number*') -and (& $whole (& $mut { param($r) $r.fx1_lcount = '65537'; $r.fx1_lcount_end = '65537' }) '*from 0 to 65536'))
    & $add 'listing: a count at the end other than at the start is a problem of the whole listing' $true (& $whole (& $mut { param($r) $r.fx1_lcount_end = '4' }) "the parameter count changed while it was read (3, then '4')")
    & $add 'listing: the driver stopping with an error is a problem of the whole listing, with its message' $true (& $whole (& $mut { param($r) $r.fx1_lerror = 'driver.lua:9: boom' }) 'the driver stopped listing: driver.lua:9: boom')
    & $add 'listing: the driver stopping with an error while sweeping is a problem of the whole listing, next to an error while listing' $true (
        (& $whole (& $mut { param($r) $r.fx1_serror = 'driver.lua:9: sweep boom' }) 'the driver stopped sweeping: driver.lua:9: sweep boom') -and
        (& $whole (& $mut { param($r) $r.fx1_lerror = 'driver.lua:8: list boom'; $r.fx1_serror = 'driver.lua:9: sweep boom' }) '*stopped listing: driver.lua:8: list boom*stopped sweeping: driver.lua:9: sweep boom*'))
    $bad1 = { param([scriptblock]$Edit) $res = & $mut $Edit; [pscustomobject]@{ Res = $res; P = ($res.Params.Count -eq 3 ? $res.Params[1] : $null) } }
    $noValue = & $bad1 { param($r) $r.Remove('fx1_l1_value') }
    $high = & $bad1 { param($r) $r.fx1_l1_value = '1.200000000' }
    $word = & $bad1 { param($r) $r.fx1_l1_value = 'nan' }
    $below = & $bad1 { param($r) $r.fx1_l1_value = '-0.100000000' }
    $noDisplay = & $bad1 { param($r) $r.Remove('fx1_l1_display') }
    $inexact = & $bad1 { param($r) $r.fx1_l1_exact = 'false' }
    $perParam = { param($x, [string]$Like) [bool]($x.P -and -not $x.Res.Problem -and $x.Res.Unclean -eq 1 -and $x.P.problem -clike $Like -and -not $x.P.settable -and $x.Res.Params[0].settable) }
    & $add 'listing: a value that is missing, below 0, above 1 or not a number is a problem of that parameter only: written, not settable, counted as unclean' $true (
        (& $perParam $noValue 'its value is not a number from 0 to 1') -and (& $perParam $high 'its value*') -and (& $perParam $word 'its value*') -and (& $perParam $below 'its value*') -and
        $null -eq $noValue.P.normalized -and $null -eq $below.P.normalized)
    & $add 'listing: a display text that is missing is a problem of that parameter only' $true ((& $perParam $noDisplay 'it has no display text') -and $null -eq $noDisplay.P.display -and -not $noDisplay.P.displayUsable)
    & $add 'listing: a name that is not exact (a control character, or not UTF-8) is a problem of that parameter only' $true ((& $perParam $inexact '*control character or is not UTF-8') -and -not $inexact.P.exact)
    $long = & $read (& $base @((& $one 0 ('n' * 129)), (& $one 1 ('n' * 128))))
    & $add 'listing: a name longer than a configuration takes (129 characters) is not settable, and nothing else is said of it' $true (
        -not $long.Problem -and -not $long.Params[0].settable -and $null -eq $long.Params[0].problem -and -not $long.Params[0].masked -and $long.Params[0].exact -and $long.Params[1].settable)
    $pathName = & $read (& $base @((& $one 0 'Out D:\mixes\a.wav'), (& $one 1 'Level' '0.5' 'from //server/x'), (& $one 2 'Gain')))
    & $add 'listing: a name or a display text with a path in it is masked and not settable; a display text with a path is not usable, one next to a name with a path is' $true (
        $pathName.Params[0].masked -and -not $pathName.Params[0].settable -and $pathName.Params[0].displayUsable -and
        $pathName.Params[1].masked -and -not $pathName.Params[1].settable -and -not $pathName.Params[1].displayUsable -and
        -not $pathName.Params[2].masked -and $pathName.Params[2].settable)
    # REAPER's own by ident: ':bypass', ':wet' or ':delta', with the parameter's own index in front or nothing. REAPER 7.82
    # gives every parameter '<index>:<word or number>': the plugin's own its VST3 parameter ID, REAPER's three the words
    $hostAt = { param($res) @($res.Params | Where-Object { $_.host } | ForEach-Object { $_.index }) -join ',' }
    $asReaper = & $read (& $base @(@(for ($i = 0; $i -lt 611; $i++) { & $one $i "P$i" -Ident "${i}:$(97695900 + $i)" }) + @(
                (& $one 611 'Bypass' '0.000000000' 'normal' '611:bypass'), (& $one 612 'Wet' '1.000000000' '100' '612:wet'), (& $one 613 'Delta' '0.000000000' 'normal' '613:delta'))))
    & $add "listing: an ident '<index>:bypass', '<index>:wet' or '<index>:delta' with the parameter's own index is REAPER's own, not settable ('612:wet' of 614 parameters, as REAPER 7.82 gives it; host at $(& $hostAt $asReaper))" $true (
        -not $asReaper.Problem -and $asReaper.Params.Count -eq 614 -and $asReaper.Params[612].ident -ceq '612:wet' -and $asReaper.Params[611].host -and $asReaper.Params[612].host -and
        $asReaper.Params[613].host -and -not $asReaper.Params[612].settable -and -not $asReaper.Params[613].settable -and ($asReaper.HostBy -join ',') -ceq 'ident')
    $hostIdent = & $read (& $base @((& $one 0 'Gain'), (& $one 1 'Wet' '1.000000000' '100.0' ':wet')))
    & $add "listing: an ident ':wet' with nothing in front is REAPER's own, not settable ($($hostIdent.HostBy -join ','))" $true (
        $hostIdent.Params[1].host -and -not $hostIdent.Params[1].settable -and -not $hostIdent.Params[0].host -and ($hostIdent.HostBy -join ',') -ceq 'ident')
    $otherIndex = & $read (& $base @((& $one 0 'Gain' -Ident '0:1000'), (& $one 1 'Bypass' -Ident '11:bypass'), (& $one 2 'Wet' -Ident '5:wet'), (& $one 3 'Delta' -Ident '2:delta')))
    & $add "listing: an ident of REAPER's words with another index than the parameter's own is not REAPER's own, nor are the last three by their names ('11:bypass' at 1, '5:wet' at 2, '2:delta' at 3; host at $(& $hostAt $otherIndex))" $true (
        -not $otherIndex.Problem -and (& $hostAt $otherIndex) -ceq '' -and @($otherIndex.HostBy).Count -eq 0 -and @($otherIndex.Params | Where-Object { $_.settable }).Count -eq 4)
    & $add "listing: a plugin's own ident '<index>:<number>' (its VST3 parameter ID) is not REAPER's own, at its own index too ('15:97695915'; host at $(& $hostAt $asReaper))" $true (
        -not $asReaper.Problem -and @($asReaper.Params | Where-Object { $_.index -lt 611 -and $_.host }).Count -eq 0 -and $asReaper.Params[15].ident -ceq '15:97695915' -and $asReaper.Params[15].settable)
    $otherForm = & $read (& $base @((& $one 0 'Gain' -Ident '0:gain'), (& $one 1 'Wet' -Ident '1:Wet'), (& $one 2 'Delta' -Ident ':DELTA'), (& $one 3 'Wet 2' -Ident '3:wetx'), (& $one 4 'Mix' -Ident 'wet'), (& $one 5 'Wet 3' -Ident "5:wet`n")))
    & $add "listing: an ident with another word, REAPER's word in another case, more after it (a line break too) or no colon is not REAPER's own ('0:gain', '1:Wet', ':DELTA', '3:wetx', 'wet', '5:wet' and a line break; host at $(& $hostAt $otherForm))" $true (
        -not $otherForm.Problem -and (& $hostAt $otherForm) -ceq '' -and @($otherForm.HostBy).Count -eq 0)
    $noIdent = & $read (& $base @((& $one 0 'Gain' -Ident $null), (& $one 1 'Bypass' -Ident $null), (& $one 2 'Wet' -Ident $null), (& $one 3 'Delta' -Ident $null)))
    $notLast = & $read (& $base @((& $one 0 'Bypass' -Ident $null), (& $one 1 'Wet' -Ident $null), (& $one 2 'Delta' -Ident $null), (& $one 3 'Gain' -Ident $null)))
    & $add "listing: without idents the last three named Bypass, Wet and Delta are REAPER's own; the same names elsewhere are not ($($noIdent.HostBy -join ','))" $true (
        @($noIdent.Params | Where-Object { $_.host }).Count -eq 3 -and -not $noIdent.Params[0].host -and $noIdent.Params[0].settable -and ($noIdent.HostBy -join ',') -ceq 'names' -and
        @($notLast.Params | Where-Object { $_.host }).Count -eq 0 -and $null -eq $noIdent.Params[0].ident)
    $dispLong = & $read (& $base @((& $one 0 'Gain' '0.5' ('d' * 129)), (& $one 1 'Mode' '0.5' ('d' * 128))))
    $dispInexact = & $mut { param($r) $r.fx1_l2_dexact = 'false' }
    & $add 'listing: a display text is usable when it is exact and at most 128 characters long' $true (
        -not $dispLong.Params[0].displayUsable -and $dispLong.Params[1].displayUsable -and -not $dispInexact.Params[2].displayUsable -and $dispInexact.Params[2].settable -and $ok.Params[2].displayUsable)
    # Sweeps: a fresh instance per name, proven to be the plugin that was learned
    $sw = @{ Names = @('Gain', 'Volume'); Values = @(0.0, 1.0) }
    $sweepRep = {
        $r = & $three
        foreach ($kv in @{ fx1_s1_idx = '0'; fx1_s1_name = 'VST3: Fixture Gain (Fixture Audio)'; fx1_s1_ident = "$bin<1234567890{$cid"; fx1_s1_index = '0'
                fx1_s1_v1 = '0.000000000'; fx1_s1_v1_display = '0.00'; fx1_s1_v1_dexact = 'true'; fx1_s1_v2 = '1.000000000'; fx1_s1_v2_display = '1.00'; fx1_s1_v2_dexact = 'true'
                fx1_s2_idx = '0'; fx1_s2_name = 'VST3: Fixture Gain (Fixture Audio)'; fx1_s2_ident = "$bin<1234567890{$cid"; fx1_s2_index = 'missing' }.GetEnumerator()) { $r[$kv.Key] = $kv.Value }
        $r
    }
    $swOk = & $read (& $sweepRep) $sw
    & $add "listing: a sweep gives every value asked, read back and shown; a name the plugin does not have is not found ($($swOk.NotFound -join ','))" $false (
        -not $swOk.Problem -and $swOk.Sweeps.Count -eq 1 -and $swOk.Sweeps[0].name -ceq 'Gain' -and $swOk.Sweeps[0].index -eq 0 -and $swOk.Sweeps[0]['values'].Count -eq 2 -and
        $swOk.Sweeps[0]['values'][1].normalized -eq 1 -and $swOk.Sweeps[0]['values'][1].readNormalized -eq 1 -and $swOk.Sweeps[0]['values'][1].display -ceq '1.00' -and $swOk.Sweeps[0]['values'][0].displayUsable -and
        ($swOk.NotFound -join ',') -ceq 'Volume')
    $swMut = { param([scriptblock]$Edit) $r = & $sweepRep; & $Edit $r; & $read $r $sw }
    & $add 'listing: an instance to sweep that was not added is a problem of the whole listing' $true (& $whole (& $swMut { param($r) $r.fx1_s1_idx = '-1' }) "the instance to sweep 'Gain' could not be added (index '-1')")
    $sharedSweepWhy = "the instance to sweep 'Gain': REAPER shows the name 'VST3: Fixture Gain (Fixture Audio)' for another installed effect too, so it was not added (REAPER could load that one)"
    & $add 'listing: an instance to sweep the driver did not add because REAPER shows its name for another installed effect too (shared) is a problem of the whole listing, saying so, whatever else is reported of it' $true (
        (& $whole (& $swMut { param($r) $r.fx1_s1_shared = '1'; $r.fx1_s1_idx = '-1' }) $sharedSweepWhy) -and (& $whole (& $swMut { param($r) $r.fx1_s1_shared = '1' }) $sharedSweepWhy))
    & $add 'listing: a swept value that was not read back, or read back outside 0..1, is a problem of the whole listing' $true (
        (& $whole (& $swMut { param($r) $r.Remove('fx1_s1_v2') }) "*'Gain': value 2 was not read back") -and (& $whole (& $swMut { param($r) $r.Remove('fx1_s1_v1_display') }) '*value 1 was not read back') -and
        (& $whole (& $swMut { param($r) $r.fx1_s1_v2 = '1.500000000' }) "*'Gain': value 2 was not read back") -and (& $whole (& $swMut { param($r) $r.fx1_s1_v1 = '-0.500000000' }) "*'Gain': value 1 was not read back"))
    & $add 'listing: an instance to sweep that reports no parameter index for a name is a problem of the whole listing' $true (
        & $whole (& $swMut { param($r) $r.Remove('fx1_s1_index') }) "the instance to sweep 'Gain' has no parameter index")
    $swShown = & $swMut { param($r) $r.fx1_s1_v1_display = 'at //server/x'; $r.fx1_s1_v2_dexact = 'false' }
    $swLong = & $swMut { param($r) $r.fx1_s1_v1_display = ('d' * 129); $r.fx1_s1_v2_display = ('d' * 128) }
    $usable = { param($res) try { @($res.Sweeps[0]['values'] | ForEach-Object { [string]$_.displayUsable }) -join ',' } catch { 'no sweep' } }
    & $add "listing: a swept display text is usable only when it is exact, at most 128 characters long and has no path in it ($(& $usable $swShown); $(& $usable $swLong); $(& $usable $swOk))" $true (
        -not $swShown.Problem -and -not $swLong.Problem -and (& $usable $swShown) -ceq 'False,False' -and (& $usable $swLong) -ceq 'False,True' -and (& $usable $swOk) -ceq 'True,True')
    & $add 'listing: an instance to sweep with another name is not the plugin that was learned: a problem of the whole listing' $true (& $whole (& $swMut { param($r) $r.fx1_s1_name = 'VST3: Fixture Gain Pro (Fixture Audio)' }) "*'Gain' was added as 'VST3: Fixture Gain Pro*")
    & $add 'listing: an instance to sweep loaded from another binary, or of another class, is not the plugin that was learned' $true (
        (& $whole (& $swMut { param($r) $r.fx1_s1_ident = "S:\VST3\Fixture Gain.vst3\Contents\x86_64-win\Fixture Gain.vst3<1234567890{$cid" }) '*is not the plugin that was learned*') -and
        (& $whole (& $swMut { param($r) $r.fx1_s1_ident = "$bin<1234567890{FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" }) '*is not the plugin that was learned*') -and
        (& $whole (& $swMut { param($r) $r.fx1_s2_ident = 'x.dll' }) "the instance to sweep 'Volume' is not the plugin*"))
    $jsRow = [pscustomobject]@{ Ident = 'reaper-harness/harness-pdc-delay.jsfx' }
    $jsRep = { param([string]$Ident) $r = & $three; foreach ($kv in @{ fx1_s1_idx = '0'; fx1_s1_name = 'VST3: Fixture Gain (Fixture Audio)'; fx1_s1_ident = $Ident; fx1_s1_index = 'missing' }.GetEnumerator()) { $r[$kv.Key] = $kv.Value }; $r }
    & $add 'listing: a JSFX instance to sweep is proven by its path under Effects' $true (
        -not (Read-HarnessParamListing -Report (& $jsRep $jsRow.Ident) -Key 'fx1_' -Sweep @{ Names = @('x'); Values = @(0.5) } -Jsfx $jsRow).Problem -and
        (Read-HarnessParamListing -Report (& $jsRep 'other/harness-pdc-delay.jsfx') -Key 'fx1_' -Sweep @{ Names = @('x'); Values = @(0.5) } -Jsfx $jsRow).Problem -clike '*not the plugin that was learned*')

    # The row and the listing of the result (Get-HarnessParamListing), from a context as a learn launch leaves it
    $vstRow = [pscustomobject]@{ Id = 'gain'; Bundle = 'Fixture Gain.vst3'; Binary = $bin; Sha256 = ('ab' * 32); Info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = $cid; Version = '1.0.0' } }
    $jsfxRow = [pscustomobject]@{ Id = 'delay'; Jsfx = 'harness-pdc-delay'; Name = 'JS: reaper-harness PDC delay'; Ident = $jsRow.Ident; Sha256 = ('cd' * 32) }
    $block = @('<VST "VST3: Fixture Gain (Fixture Audio)" "Fixture Gain.vst3" 0 "" 1234567890{5A1B2C3D4E5F60718293A4B5C6D7E8F9} ""', 'FAKESTATE QUlFRA==', '>')
    $ctxOf = {
        param([hashtable]$ListingTable, [hashtable]$BlockTable = @{ 'gain|' = $block })
        @{ Config = [pscustomobject]@{ Plugins = [ordered]@{ gain = $null; bus = $null; delay = $null } }; Installed = @{ gain = $vstRow }; Jsfx = @{ delay = $jsfxRow }
            Listing = $ListingTable; Blocks = $BlockTable; LearnReads = @{ 'gain|' = [pscustomobject]@{ Pdc = '32' } } }
    }
    $request = @{ Kind = 'params'; Plugins = $null; Params = $null; Values = $null }
    $jsOk = Read-HarnessParamListing -Report (& $base @((& $one 0 'Delay (samples)'))) -Key 'fx1_' -Jsfx $jsRow
    $both = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = $ok; 'delay|' = $jsOk }) -Request $request
    $g = $both.Listing['plugins'][0]; $d = $both.Listing['plugins'][1]
    & $add "listing row: every plugin of the round listed cleanly is PASS; plugins that were not installed are not in it ($($both.Detail))" $false (
        $both.Status -ceq 'PASS' -and $both.Listing['plugins'].Count -eq 2 -and $g['id'] -ceq 'gain' -and $d['id'] -ceq 'delay' -and $both.Facts.listed -eq 2 -and $both.Facts.params -eq 4 -and
        $both.Detail -ceq '2 plugins listed, 4 parameters' -and $both.Lines[0] -ceq 'gain: 3 parameters (0 of them REAPER''s own, 2 settable), 1 name used more than once')
    & $add 'listing row: a plugin is named by its bundle and hash, its class from moduleinfo.json, its learned block by the hash a kept render records, its latency as learn read it' $false (
        $g['bundle'] -ceq 'Fixture Gain.vst3' -and $g['sha256'] -ceq 'abababababab' -and $g['class']['cid'] -ceq $cid -and $g['classFrom'] -ceq 'moduleinfo' -and $g['version'] -ceq '1.0.0' -and
        $g['blockSha256'] -ceq (Get-HarnessBlockTextSha $block) -and $g['blockSha256'] -cmatch '^[0-9a-f]{64}$' -and $g['pdc'] -eq 32 -and $g['paramCount'] -eq 3 -and $g['listed'] -and $null -eq $g['why'] -and
        $null -eq $d['bundle'] -and $d['jsfx'] -ceq 'harness-pdc-delay' -and $null -eq $d['class'] -and $null -eq $d['classFrom'] -and $null -eq $d['blockSha256'])
    & $add 'listing row: the block hash is the SHA-256 of the block as a project holds it (indented, line feeds), the one a kept render manifest has' $false (
        (Get-HarnessBlockTextSha $block) -ceq [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.UTF8Encoding]::new($false).GetBytes(-join @($block | ForEach-Object { "      $_`n" })))).ToLowerInvariant())
    $missingOne = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = $ok }) -Request $request
    & $add 'listing row: a plugin its learn entry did not pass for is INCOMPLETE, not listed, pointing at the learn row' $true (
        $missingOne.Status -ceq 'INCOMPLETE' -and -not $missingOne.Listing['plugins'][1]['listed'] -and $missingOne.Listing['plugins'][1]['why'] -ceq 'not listed: its learn entry did not pass (see the learn row)' -and
        $missingOne.Listing['plugins'][1]['params'].Count -eq 0 -and $missingOne.Listing['plugins'][0]['listed'])
    $probRow = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = (& $mut { param($r) $r.fx1_lcount_end = '9' }); 'delay|' = $jsOk }) -Request $request
    & $add 'listing row: a listing with a problem is INCOMPLETE, not listed, its why says the problem; no block hash or latency for it' $true (
        $probRow.Status -ceq 'INCOMPLETE' -and -not $probRow.Listing['plugins'][0]['listed'] -and $probRow.Listing['plugins'][0]['why'] -clike 'not listed: the parameter count changed*' -and
        $null -eq $probRow.Listing['plugins'][0]['blockSha256'] -and $null -eq $probRow.Listing['plugins'][0]['pdc'] -and $probRow.Detail -clike 'gain: not listed: *')
    $uncleanRow = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = $noDisplay.Res; 'delay|' = $jsOk }) -Request $request
    & $add 'listing row: parameters not read cleanly make it INCOMPLETE; every parameter that was read is written all the same' $true (
        $uncleanRow.Status -ceq 'INCOMPLETE' -and $uncleanRow.Listing['plugins'][0]['listed'] -and $uncleanRow.Listing['plugins'][0]['params'].Count -eq 3 -and
        $uncleanRow.Listing['plugins'][0]['why'] -ceq '1 parameter could not be read cleanly')
    $swRequest = @{ Kind = 'params'; Plugins = @('gain'); Params = $sw.Names; Values = $sw['Values'] }
    $notFoundRow = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = $swOk; 'delay|' = $jsOk }) -Request $swRequest
    & $add "listing row: a swept name the plugin does not have is a FAIL naming it ($($notFoundRow.Detail))" $true (
        $notFoundRow.Status -ceq 'FAIL' -and $notFoundRow.Detail -ceq "gain: no parameter named 'Volume' in gain" -and ($notFoundRow.Facts.notFound -join ',') -ceq 'Volume' -and
        ($notFoundRow.Listing['values'] -join ',') -ceq '0,1' -and $notFoundRow.Listing['plugins'][0]['status'] -ceq 'FAIL' -and $notFoundRow.Listing['plugins'][0]['sweeps'].Count -eq 1)
    & $add "listing row: the line of a plugin says how many parameters were swept, at how many values ($($notFoundRow.Lines[0]))" $false (
        $notFoundRow.Lines[0] -ceq 'gain: 3 parameters (0 of them REAPER''s own, 2 settable), 1 name used more than once, 1 swept at 2 values')
    $notRead = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = $ok; 'delay|' = $jsOk }) -Request $request -NotRead 'not listed: the round stopped'
    & $add 'listing row: before anything is read every plugin is not listed, for that reason' $true (
        $notRead.Status -ceq 'INCOMPLETE' -and @($notRead.Listing['plugins'] | Where-Object { $_['listed'] -or $_['why'] -cne 'not listed: the round stopped' }).Count -eq 0 -and $null -eq $notRead.Listing['values'])
    $maskedRow = Get-HarnessParamListing -Ctx (& $ctxOf @{ 'gain|' = $pathName; 'delay|' = $jsOk }) -Request $request
    & $add 'listing row: the listing of the result is masked: no path of a parameter name or display reaches it' $true (
        $maskedRow.Listing['plugins'][0]['params'][0]['name'] -ceq 'Out <path>' -and (ConvertTo-HarnessJsonText -Value $maskedRow.Listing) -cnotmatch 'mixes|//server')
    $nothing = Get-HarnessParamListing -Ctx @{ Config = [pscustomobject]@{ Plugins = [ordered]@{ x = $null } }; Installed = @{}; Jsfx = @{}; Listing = @{}; Blocks = @{}; LearnReads = @{} } -Request $request
    & $add 'listing row: nothing to list is INCOMPLETE, never PASS' $true ($nothing.Status -ceq 'INCOMPLETE' -and $nothing.Detail -ceq 'no plugin to list' -and $nothing.Listing['plugins'].Count -eq 0)
    # A class from the configuration in a parameter listing
    $cfgVst = [pscustomobject]@{ Id = 'gain'; Bundle = 'Fixture Gain.vst3'; Binary = $bin; Sha256 = ('ab' * 32); Info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = $cid; Version = $null; From = 'config' } }
    $cfgCtx = & $ctxOf @{ 'gain|' = $ok; 'delay|' = $jsOk }
    $cfgCtx.Installed = @{ gain = $cfgVst }
    $cfgListed = Get-HarnessParamListing -Ctx $cfgCtx -Request $request
    & $add 'listing row: a class from the configuration (no moduleinfo.json) is classFrom config, with no version' $true (
        $cfgListed.Listing['plugins'][0]['classFrom'] -ceq 'config' -and $null -eq $cfgListed.Listing['plugins'][0]['version'] -and $cfgListed.Listing['plugins'][0]['class']['cid'] -ceq $cid)

    # ---- the class listing (run.ps1 -List classes): what the driver's classes step reported ----
    $privBin = 'P:\cfg\plugins\Fixture Gain.vst3\Contents\x86_64-win\Fixture Gain.vst3'
    $fileBin = 'P:\cfg\plugins\Comp (x64).vst3'
    $compCid = '3E7A1C5B9D2F4860A1B3C5D7E9F10243'
    $clsInstalled = @{
        gain = [pscustomobject]@{ Id = 'gain'; Bundle = 'Fixture Gain.vst3'; Layout = 'bundle'; Binary = $privBin; BinaryLeaf = 'Fixture Gain.vst3'; Sha256 = ('ab' * 32); Info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = $cid; Version = '1.0.0'; From = 'moduleinfo' } }
        comp = [pscustomobject]@{ Id = 'comp'; Bundle = 'Comp (x64).vst3'; Layout = 'file'; Binary = $fileBin; BinaryLeaf = 'Comp (x64).vst3'; Sha256 = ('cd' * 32); Info = $null }
    }
    $sameText = { param($a, $b) [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase) }
    $clsReport = {
        @{
            classes = '3'
            c1_name = 'VST3: Fixture Gain (Fixture Audio)'; c1_ident = $privBin; c1_idx = '0'; c1_fxname = 'VST3: Fixture Gain (Fixture Audio)'; c1_fxident = "$privBin<1234567890{$cid"; c1_nparams = '3'
            c2_name = 'VST3: Stale One (Old Vendor)'; c2_ident = 'P:\cfg\plugins\Stale One.vst3'; c2_idx = '0'; c2_fxname = 'VST3: Stale One (Old Vendor)'; c2_fxident = 'P:\cfg\plugins\Stale One.vst3<1{0123456789ABCDEF0123456789ABCDEF'; c2_nparams = '2'
            c3_name = 'VST3: Comp (Wide) (Other Audio)'; c3_ident = $fileBin.ToLowerInvariant(); c3_idx = '0'; c3_fxname = 'VST3: Comp (Wide) (Other Audio)'; c3_fxident = "$fileBin<1357924680{$compCid"; c3_nparams = '21'
        }
    }
    $clsCtx = @{ Config = [pscustomobject]@{ Plugins = [ordered]@{ gain = $null; comp = $null; delay = $null } }; Installed = $clsInstalled }
    $seenBoth = @{ 'Fixture Gain.vst3' = @($privBin); 'Comp (x64).vst3' = @($fileBin) }
    $readCls = { param([scriptblock]$Edit = { param($r) }) $rep = & $clsReport; & $Edit $rep; Read-HarnessClassListing -Report $rep -Installed $clsInstalled -SameFile $sameText }
    $listCls = { param($Reported, [hashtable]$SeenModules = $seenBoth, [string]$NotReadWhy = '', [string]$LaunchWhy = '') Get-HarnessClassListing -Ctx $clsCtx -FromDriver $Reported -Seen $SeenModules -NotRead $NotReadWhy -LaunchWhy $LaunchWhy -SameFile $sameText }
    $clsOk = & $listCls (& $readCls)
    $clsOf = { param($ListedRes, [string]$PluginId) @($ListedRes.Listing['plugins'] | Where-Object { $_['id'] -ceq $PluginId })[0] }
    $holds = { param([scriptblock]$Condition) try { [bool](& $Condition) } catch { $false } }
    $clsJson = ConvertTo-HarnessJsonText -Value $clsOk.Listing
    & $add "class listing: each private entry is matched to its plugin by its file; selected marks the class the configuration uses (null when it names none); an entry of no configured plugin is dropped ($($clsOk.Detail))" $true (& $holds {
        $clsOk.Status -ceq 'PASS' -and $clsOk.Listing['kind'] -ceq 'classes' -and (@($clsOk.Listing['plugins'] | ForEach-Object { "$($_['id'])/$($_['layout'])/$($_['status'])" }) -join ',') -ceq 'gain/bundle/PASS,comp/file/PASS' -and
        (& $clsOf $clsOk 'gain')['classes'].Count -eq 1 -and (& $clsOf $clsOk 'gain')['classes'][0]['selected'] -eq $true -and (& $clsOf $clsOk 'gain')['classes'][0]['cid'] -ceq $cid -and
        (& $clsOf $clsOk 'gain')['classes'][0]['params'] -eq 3 -and (& $clsOf $clsOk 'gain')['sha256'] -ceq 'abababababab' -and (& $clsOf $clsOk 'gain')['bundle'] -ceq 'Fixture Gain.vst3' -and
        $null -eq (& $clsOf $clsOk 'comp')['classes'][0]['selected'] -and $clsJson -cnotmatch 'Stale|Old Vendor' -and $clsOk.Detail -ceq '2 plugins listed, 2 classes' -and $clsOk.Facts.classes -eq 2 })
    $compClass = try { (& $clsOf $clsOk 'comp')['classes'][0] } catch { @{} }
    & $add "class listing: the name REAPER shows is split at its last ' (' into name and vendor ($($compClass['name']) / $($compClass['vendor']))" $false (
        $compClass['reaperName'] -ceq 'VST3: Comp (Wide) (Other Audio)' -and $compClass['name'] -ceq 'Comp (Wide)' -and $compClass['vendor'] -ceq 'Other Audio' -and $compClass['cid'] -ceq $compCid -and $compClass['params'] -eq 21)
    & $add "class listing: a line per class to copy into the configuration ($($clsOk.Lines -join ' | '))" $false (
        ($clsOk.Lines -join '|') -ceq ('gain: "class": {"name":"Fixture Gain","vendor":"Fixture Audio","cid":"' + $cid + '"}, 3 parameters, the class this configuration uses|comp: "class": {"name":"Comp (Wide)","vendor":"Other Audio","cid":"' + $compCid + '"}, 21 parameters'))
    $otherCid = '00FF00FF00FF00FF00FF00FF00FF00FF'
    $twoGain = & $listCls (& $readCls { param($r) $r.classes = '4'; $r.c4_name = 'VST3: Fixture Gain Mono (Fixture Audio)'; $r.c4_ident = $privBin; $r.c4_idx = '0'; $r.c4_fxname = $r.c4_name; $r.c4_fxident = "$privBin<1234567891{$otherCid"; $r.c4_nparams = '2' })
    $twoGainClasses = try { @((& $clsOf $twoGain 'gain')['classes']) } catch { @() }
    & $add "class listing: of two classes of a plugin whose class is known, selected is true for that one and false for the other, whose line has no mark ($(try { $twoGain.Lines -join ' | ' } catch { 'none' }))" $true (& $holds {
        $twoGainClasses.Count -eq 2 -and $twoGainClasses[0]['selected'] -eq $true -and $twoGainClasses[1]['selected'] -is [bool] -and -not $twoGainClasses[1]['selected'] -and $twoGainClasses[1]['cid'] -ceq $otherCid -and
        $twoGain.Lines[1] -ceq ('gain: "class": {"name":"Fixture Gain Mono","vendor":"Fixture Audio","cid":"' + $otherCid + '"}, 2 parameters') -and $twoGain.Status -ceq 'PASS' -and @($twoGain.Lines -clike '*none of these*').Count -eq 0 })
    $noneSel = & $listCls (& $readCls { param($r) $r.c1_fxident = "$privBin<1234567890{$otherCid" })
    & $add "class listing: when none of the classes listed for a plugin is the one the configuration uses, a line says so, and the listing stays PASS ($(try { $noneSel.Lines -join ' | ' } catch { 'none' }))" $true (& $holds {
        ($noneSel.Lines -join '|') -clike "gain: *, 3 parameters|gain: none of these is the class this configuration uses (cid $cid)|comp: *" -and (& $clsOf $noneSel 'gain')['classes'][0]['selected'] -eq $false -and $noneSel.Status -ceq 'PASS' })
    $synth = & $listCls (& $readCls { param($r) $r.c3_name = 'VST3i: Comp Synth (Other Audio)'; $r.c3_fxname = $r.c3_name })
    $synthClass = try { (& $clsOf $synth 'comp')['classes'][0] } catch { @{} }
    & $add "class listing: under another prefix (VST3i: for an instrument) name and vendor are null and the line says it cannot be configured ($(try { $synth.Lines[1] } catch { 'none' }))" $true (& $holds {
        $synthClass.Count -and $null -eq $synthClass['name'] -and $null -eq $synthClass['vendor'] -and $synthClass['reaperName'] -ceq 'VST3i: Comp Synth (Other Audio)' -and
        $synth.Lines[1] -ceq "comp: REAPER shows it as 'VST3i: Comp Synth (Other Audio)', which is not a VST3 effect: it cannot be configured (21 parameters)" })
    $unlisted = & $listCls (& $readCls { param($r) $r.classes = '2' })
    & $add 'class listing: a configured plugin REAPER did not list is INCOMPLETE, saying so (REAPER may leave a plugin out)' $true (& $holds {
        $unlisted.Status -ceq 'INCOMPLETE' -and (& $clsOf $unlisted 'comp')['status'] -ceq 'INCOMPLETE' -and (& $clsOf $unlisted 'comp')['why'] -ceq 'REAPER listed no class of it' -and
        (& $clsOf $unlisted 'gain')['status'] -ceq 'PASS' -and $unlisted.Detail -ceq 'comp: REAPER listed no class of it' })
    $classWhy = { param([scriptblock]$Edit) $res = & $listCls (& $readCls $Edit); "$($res.Status)/$((& $clsOf $res 'comp')['classes'].Count)/$((& $clsOf $res 'comp')['why'])" }
    & $add 'class listing: a class whose fx_ident names another file than the private copy is not listed: INCOMPLETE, saying why' $true (& $holds {
        (& $classWhy { param($r) $r.c3_fxident = "S:\VST3\Comp (x64).vst3<1357924680{$compCid" }) -ceq "INCOMPLETE/0/'VST3: Comp (Wide) (Other Audio)' was added from another file than the private copy (fx_ident)" -and
        (& $classWhy { param($r) $r.c3_fxident = 'x.dll' }) -clike 'INCOMPLETE/0/*added from another file*' })
    & $add 'class listing: a class that could not be added, was added as something else or has no parameter count is not listed: INCOMPLETE' $true (& $holds {
        (& $classWhy { param($r) $r.c3_idx = '-1' }) -ceq "INCOMPLETE/0/'VST3: Comp (Wide) (Other Audio)' could not be added by its name (index '-1')" -and
        (& $classWhy { param($r) $r.c3_fxname = 'VST3: Comp (Other Audio)' }) -ceq "INCOMPLETE/0/'VST3: Comp (Wide) (Other Audio)' was added as 'VST3: Comp (Other Audio)' (another plugin matched the name)" -and
        (& $classWhy { param($r) $r.Remove('c3_nparams') }) -ceq "INCOMPLETE/0/'VST3: Comp (Wide) (Other Audio)' has no parameter count" })
    $sharedWhy = "INCOMPLETE/0/REAPER shows the name 'VST3: Comp (Wide) (Other Audio)' for another installed effect too, so it was not added (REAPER could load that one)"
    & $add 'class listing: a class whose name REAPER shows for another installed effect too (shared) is not listed, even in a report that has it added: INCOMPLETE, saying why' $true (& $holds {
        (& $classWhy { param($r) $r.c3_shared = '1'; foreach ($k in 'idx', 'fxname', 'fxident', 'nparams') { $r.Remove("c3_$k") } }) -ceq $sharedWhy -and (& $classWhy { param($r) $r.c3_shared = '1' }) -ceq $sharedWhy })
    $foreignSeen = & $listCls (& $readCls) @{ 'Fixture Gain.vst3' = @($privBin); 'Comp (x64).vst3' = @('S:\VST3\Comp (x64).vst3') }
    $unseen = & $listCls (& $readCls) @{ 'Fixture Gain.vst3' = @($privBin) }
    & $add 'class listing: the private copy must be proven by the module list: a module of that name from elsewhere, or none seen, is INCOMPLETE' $true (& $holds {
        (& $clsOf $foreignSeen 'comp')['why'] -ceq 'a module named Comp (x64).vst3 was loaded from outside the private plugins directory' -and $foreignSeen.Status -ceq 'INCOMPLETE' -and
        (& $clsOf $unseen 'comp')['why'] -ceq 'the module list never showed Comp (x64).vst3 loaded, so the private copy is not proven' -and (& $clsOf $unseen 'gain')['status'] -ceq 'PASS' })
    $capped = & $listCls (& $readCls { param($r) $r.classes_capped = '1' })
    & $add 'class listing: more private entries than the step reads makes every plugin INCOMPLETE; so does a count that is not a whole number up to 256' $true (
        @($capped.Listing['plugins'] | Where-Object { $_['status'] -cne 'INCOMPLETE' -or $_['why'] -cne 'not listed: more than 256 entries of REAPER''s list are of the plugins listed' }).Count -eq 0 -and
        (& $listCls (& $readCls { param($r) $r.classes = '257' })).Detail -clike "gain: not listed: the class count '257' is not a whole number from 0 to 256*" -and
        (& $listCls (& $readCls { param($r) $r.Remove('classes') })).Status -ceq 'INCOMPLETE')
    $notReadCls = & $listCls $null $seenBoth 'not listed: the round stopped'
    $failedCls = & $listCls $null $seenBoth '' 'timed out after 30 s'
    & $add 'class listing: before anything is read, or when the launch failed, every plugin is INCOMPLETE with no class, saying why' $true (& $holds {
        @($notReadCls.Listing['plugins'] | Where-Object { $_['why'] -cne 'not listed: the round stopped' -or $_['classes'].Count }).Count -eq 0 -and $notReadCls.Listing['plugins'].Count -eq 2 -and
        (& $clsOf $failedCls 'gain')['why'] -ceq 'the listing launch failed: timed out after 30 s' -and $failedCls.Status -ceq 'INCOMPLETE' })
    $noneCls = Get-HarnessClassListing -Ctx @{ Config = [pscustomobject]@{ Plugins = [ordered]@{ delay = $null } }; Installed = @{} } -FromDriver $null
    & $add 'class listing: nothing to list is INCOMPLETE, never PASS' $true ($noneCls.Status -ceq 'INCOMPLETE' -and $noneCls.Detail -ceq 'no plugin to list')
    $pathCls = & $listCls (& $readCls { param($r) $r.c3_name = 'VST3: Comp D:\mixes\x (Other Audio)'; $r.c3_fxname = $r.c3_name })
    & $add 'class listing: the listing of the result is masked: no path in a name REAPER shows reaches it' $true (& $holds {
        (ConvertTo-HarnessJsonText -Value $pathCls.Listing) -cnotmatch 'mixes' -and (& $clsOf $pathCls 'comp')['classes'][0]['reaperName'] -clike '*<path>*' })
    # The driver's classes step (FakeReaper stands in for it end to end; what only REAPER can run is pinned by its text)
    $classStep = [regex]::Match([IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua')), '(?s)\nfunction steps\.classes\(\)\r?\n.*?\r?\nend\r?\n').Value
    $filterAt = $classStep.IndexOf('if type(ident) == "string" and listed[norm(ident)] then')
    & $add 'driver: the classes step keeps only entries whose file is the private binary of a plugin being listed (job.binaries, the whole path, slashes made backslashes, case aside), not every entry of the private plugins directory' $true (
        $filterAt -gt 0 -and $classStep.Contains('local function norm(path) return (path:gsub("/", "\\")):lower() end') -and
        $classStep -cmatch 'local listed = \{\}\r?\n    for _, path in ipairs\(job\.binaries\) do listed\[norm\(path\)\] = true end\r?\n' -and $classStep -cnotmatch 'privateDir|:sub\(|:find\(|:match\(')
    $putsBefore = @([regex]::Matches($classStep.Substring(0, [Math]::Max($filterAt, 0)), '\bput\(|TrackFX_|InsertTrack')).Count
    & $add 'driver: the classes step adds nothing and writes nothing about an entry before that filter, not even a count; the count it writes is of kept entries' $true (
        $filterAt -gt 0 -and $putsBefore -eq 0 -and $classStep -cmatch '\n    put\("classes", kept\)\r?\nend' -and @([regex]::Matches($classStep, '\bi\b')).Count -eq 4)
    & $add 'driver: the classes step goes through EnumInstalledFX until its first value is false' $true ($classStep -cmatch 'while true do\r?\n\s+local ok, name, ident = reaper\.EnumInstalledFX\(i\)\r?\n\s+if not ok then break end\r?\n\s+i = i \+ 1')
    & $add 'driver: the classes step reads at most job.max entries, and says so when there are more' $true (
        $classStep -cmatch 'if kept == job\.max then\r?\n\s+put\("classes_capped", 1\)\r?\n\s+break\r?\n\s+end\r?\n\s+kept = kept \+ 1' -and $classStep.IndexOf('kept == job.max') -gt $filterAt)
    & $add 'driver: the classes step adds each entry by its name on a track of its own, reads it, then deletes the FX and the track' $true (
        $classStep -cmatch '(?s)InsertTrackAtIndex.*TrackFX_AddByName\(track, name, false, -1\).*put\(q \.\. "fxname", fxName\).*put\(q \.\. "fxident", named\(track, idx, "fx_ident"\)\).*put\(q \.\. "nparams", reaper\.TrackFX_GetNumParams\(track, idx\)\).*wait\(0\.5\)\r?\n\s+reaper\.TrackFX_Delete\(track, idx\)\r?\n\s+end\r?\n\s+reaper\.DeleteTrack\(track\)')
    # One counting pass in the file, which every step that adds a plugin under test by name calls once before its first add
    $driverText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua'))
    $countFn = [regex]::Match($driverText, '(?s)\nlocal function countNames\(\)\r?\n.*?\r?\nend\r?\n').Value
    & $add 'driver: one helper counts how often REAPER shows each name (case aside), through EnumInstalledFX until its first value is false, in memory only: it writes, adds and inserts nothing; the only other EnumInstalledFX is the classes step''s selection' $true (
        $countFn -cmatch '\A\nlocal function countNames\(\)\r?\n    local shown = \{\}\r?\n    local j = 0\r?\n    while true do\r?\n        local ok, name = reaper\.EnumInstalledFX\(j\)\r?\n        if not ok then break end\r?\n        j = j \+ 1\r?\n        if type\(name\) == "string" then shown\[name:lower\(\)\] = \(shown\[name:lower\(\)\] or 0\) \+ 1 end\r?\n    end\r?\n    return shown\r?\nend\r?\n\z' -and
        $countFn -cnotmatch '\bput\(|TrackFX_|InsertTrack|\bio\.|\bos\.' -and @([regex]::Matches($driverText, 'reaper\.EnumInstalledFX\(')).Count -eq 2 -and @([regex]::Matches($classStep, 'EnumInstalledFX\(i\)')).Count -eq 1)
    & $add 'driver: the rule: a name counted more than once is not added, one not counted at all is (sharedName)' $true (
        $driverText -cmatch '\nlocal function sharedName\(shown, name\) return \(shown\[name:lower\(\)\] or 0\) > 1 end\r?\n' -and @([regex]::Matches($driverText, 'function sharedName')).Count -eq 1)
    & $add 'driver: the classes step takes its count from that helper, before the filter and its add' $true (
        @([regex]::Matches($classStep, 'countNames\(\)')).Count -eq 1 -and $classStep -cmatch '\n    local shown = countNames\(\)\r?\n    local kept = 0\r?\n    local i = 0\r?\n    while true do\r?\n' -and
        @([regex]::Matches($classStep, '\bshown\b')).Count -eq 2 -and @([regex]::Matches($classStep, '\bj\b')).Count -eq 0)
    $stepOf = { param([string]$StepName) [regex]::Match($driverText, "(?s)\nfunction steps\.$StepName\(\)\r?\n.*?\r?\nend\r?\n").Value }
    $learnText = & $stepOf 'learn'; $instText = & $stepOf 'instances'; $transText = & $stepOf 'transport'
    $sweepText = [regex]::Match($driverText, '(?s)\nlocal function sweepParams\(key, e, shown\)\r?\n.*?\r?\nend\r?\n').Value
    & $add 'driver: the learn step counts once, before its first add, and adds an entry by name only when its name is not shown for another effect too: else fx<n>_shared=1 and index -1; a preloaded entry is not added by name' $true (
        @([regex]::Matches($learnText, 'countNames\(\)')).Count -eq 1 -and $learnText -cmatch '\n    local shown = countNames\(\)\r?\n    local added = \{\}\r?\n    for n, e in ipairs\(job\.fx\) do\r?\n' -and
        @([regex]::Matches($learnText, 'TrackFX_AddByName')).Count -eq 1 -and
        $learnText -cmatch 'if e\.preloaded then[^\n]*\r?\n            idx = \(reaper\.TrackFX_GetCount\(track\) == 1\) and 0 or -1\r?\n        elseif sharedName\(shown, e\.name\) then\r?\n            put\(key \.\. "shared", 1\)\r?\n            idx = -1\r?\n        else\r?\n            idx = reaper\.TrackFX_AddByName\(track, e\.name, false, -1\)\r?\n        end\r?\n')
    & $add 'driver: a sweep takes the learn step''s count (no second pass) and adds nothing for a name shown for another effect too: s<s>_shared=1 and index -1 per name, before its only add' $true (
        $learnText -cmatch 'pcall\(sweepParams, "fx" \.\. n \.\. "_", e, shown\)' -and $sweepText -cnotmatch 'countNames' -and @([regex]::Matches($sweepText, 'TrackFX_AddByName')).Count -eq 1 -and
        $sweepText -cmatch '\A\nlocal function sweepParams\(key, e, shown\)\r?\n    if sharedName\(shown, e\.name\) then\r?\n        for s in ipairs\(e\.sweep\.names\) do put\(key \.\. "s" \.\. s \.\. "_shared", 1\); put\(key \.\. "s" \.\. s \.\. "_idx", -1\) end\r?\n        return\r?\n    end\r?\n')
    & $add 'driver: the instances step counts once and stops with an error naming a name shown for another effect too before the first cycle and its marks, so it adds nothing' $true (
        $instText -cmatch '\n    openAndWait\(job\.project\)\r?\n    local shown = countNames\(\)\r?\n    for _, name in ipairs\(job\.names\) do\r?\n        if sharedName\(shown, name\) then error\(name \.\. " is shown by REAPER for another installed effect too, so it was not added", 0\) end\r?\n    end\r?\n' -and
        $instText.IndexOf('sharedName(') -lt $instText.IndexOf('touch(') -and $instText.IndexOf('sharedName(') -lt $instText.IndexOf('TrackFX_AddByName') -and @([regex]::Matches($instText, 'TrackFX_AddByName')).Count -eq 1)
    & $add 'driver: the transport step''s adds (the tool''s own probe and feed JSFX, by their path) are the only adds the count does not guard, and every add of the file is one of those named here' $true (
        $transText -cnotmatch 'countNames\(\)|sharedName\(' -and $transText -cmatch '-- The tool''s own JSFX, added by their path under the private Effects directory: no name count' -and @([regex]::Matches($transText, 'TrackFX_AddByName\((clock|tested), job\.(probe|feed), ')).Count -eq 3 -and
        @([regex]::Matches($driverText, 'TrackFX_AddByName\(')).Count -eq 7 -and @([regex]::Matches($driverText, 'countNames\(\)')).Count -eq 4)
    $sharedAt = $classStep.IndexOf('if type(name) ~= "string" or shown[name:lower()] ~= 1 then')
    & $add 'driver: the classes step adds no kept entry whose name REAPER shows for another installed effect too: it writes c<k>_shared=1 and inserts no track; the only add is in the other branch' $true (
        $sharedAt -gt $filterAt -and $sharedAt -lt $classStep.IndexOf('InsertTrackAtIndex') -and @([regex]::Matches($classStep, 'TrackFX_AddByName|InsertTrackAtIndex')).Count -eq 2 -and
        $classStep -cmatch 'put\(q \.\. "ident", ident\)\r?\n            if type\(name\) ~= "string" or shown\[name:lower\(\)\] ~= 1 then\r?\n                put\(q \.\. "shared", 1\)\r?\n            else\r?\n                reaper\.InsertTrackAtIndex' -and
        $classStep -cmatch '\n                reaper\.DeleteTrack\(track\)\r?\n            end\r?\n        end\r?\n    end\r?\n    put\("classes", kept\)')
    $cases
}

# ---------------------------------------------------------------- source files
function Get-SourceCases([string]$Tmp) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $dir = Join-Path $Tmp 'sources-config'
    $audio = Join-Path $dir 'audio'
    $null = New-Item -ItemType Directory -Force -Path $audio
    $wav = {
        param([string]$WavName, [int]$WavRate, [int]$WavChannels, [string]$WavFormat, [long]$WavFrames)
        $samples = [double[]]::new($WavFrames * $WavChannels)
        for ($i = 0; $i -lt [Math]::Min($samples.Length, 4000); $i++) { $samples[$i] = (($i % 7) - 3) / 8.0 }
        [HarnessWav]::Write((Join-Path $audio $WavName), $WavRate, $WavChannels, $WavFormat, $false, $samples)
    }
    & $wav 'v16.wav' 44100 1 'pcm16' 1000; & $wav 'v24.wav' 48000 2 'pcm24' 1200; & $wav 'f32.wav' 48000 1 'float32' 900
    & $wav 'p32.wav' 48000 1 'pcm32' 100; & $wav 'f64.wav' 48000 1 'float64' 100; & $wav 'three.wav' 48000 3 'pcm16' 100; & $wav 'empty.wav' 48000 1 'pcm16' 0
    & $wav 'long.wav' 8000 1 'pcm16' (601 * 8000)
    [IO.File]::WriteAllText((Join-Path $audio 'text.wav'), 'not audio')
    [IO.File]::WriteAllText((Join-Path $Tmp 'outside.wav'), 'outside')
    # A configuration whose layouts each have one track playing a file and one playing the test signal
    $conf = {
        param([System.Collections.Specialized.OrderedDictionary]$FileMap, [object[]]$ScenarioList, [object[]]$NegativeList = @())
        $layouts = [ordered]@{ plain = [ordered]@{ tracks = @([ordered]@{ name = 'Tone'; source = $true }) } }
        foreach ($k in $FileMap.get_Keys()) { $layouts[$k] = [ordered]@{ tracks = @([ordered]@{ name = 'File'; source = $true; file = $FileMap[$k] }, [ordered]@{ name = 'Tone'; source = $true }) } }
        $raw = [ordered]@{ schema = 1; name = 'sources'; plugins = [ordered]@{ gain = [ordered]@{ bundle = 'G.vst3' } }; layouts = $layouts; scenarios = $ScenarioList; negative = $NegativeList }
        $r = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson (ConvertTo-HarnessJsonText -Value $raw))
        if (@($r.Problems).Count) { throw "the configuration of this case has problems: $($r.Problems -join '; ')" }
        $r.Config | Add-Member -NotePropertyName ConfigDir -NotePropertyValue $dir -PassThru
    }
    $render = { param([string]$ScenarioId, [string]$LayoutId, [hashtable]$More = @{}) $s = [ordered]@{ id = $ScenarioId; kind = 'render'; layout = $LayoutId }; foreach ($k in $More.get_Keys()) { $s[$k] = $More[$k] }; $s }
    $all = { param($c) @($c.Scenarios) + @($c.Negative) }
    $good = & $conf ([ordered]@{ f16 = 'audio/v16.wav'; f24 = 'audio/v24.wav'; f32 = './audio/x/../f32.wav'; again = 'audio/V24.wav'; unused = 'audio/missing.wav' }) @(
        (& $render 's16' 'f16' @{ sr = 44100; mono = $true }), (& $render 's24' 'f24'), (& $render 's32' 'f32' @{ mono = $true }), (& $render 'twice' 'again'), (& $render 'other' 'unused'))
    $picked = @($good.Scenarios | Where-Object { $_.id -cne 'other' })
    $checked = try { Read-HarnessSourceFiles -Config $good -Scenarios $picked } catch { $_.Exception.Message }
    $sha = { param([string]$FileLeaf) (Get-FileHash -LiteralPath (Join-Path $audio $FileLeaf) -Algorithm SHA256).Hash.ToLowerInvariant() }
    $ok = $checked -is [System.Collections.IDictionary]
    & $add "sources: the files of the picked scenarios are checked: path relative to the configuration with forward slashes, full SHA-256, frames, channels, rate, format ($(if ($ok) { @($checked.get_Keys()) -join ', ' } else { $checked }))" $false (
        $ok -and (@($checked.get_Keys()) -join ',') -ceq 'audio/v16.wav,audio/v24.wav,audio/f32.wav' -and $checked['audio/v16.wav'].Sha256 -ceq (& $sha 'v16.wav') -and $checked['audio/v16.wav'].Frames -eq 1000 -and
        $checked['audio/v16.wav'].Channels -eq 1 -and $checked['audio/v16.wav'].Rate -eq 44100 -and $checked['audio/v16.wav'].Format -ceq 'pcm16' -and $checked['audio/v24.wav'].Channels -eq 2 -and $checked['audio/v24.wav'].Format -ceq 'pcm24' -and
        $checked['audio/f32.wav'].Format -ceq 'float32' -and $checked['audio/f32.wav'].Path -ceq (Join-Path $audio 'f32.wav'))
    & $add 'sources: one file named two ways (other case, ./ and ..) is one file; a file only a scenario that was not picked names is not read' $false ($ok -and $checked.get_Count() -eq 3)
    $fact = $ok ? (ConvertTo-HarnessSourceFact $checked['audio/v24.wav']) : $null
    & $add 'sources: the result lists a file by its relative path, sha256 (64 hex), frames, channels, sampleRate and format' $false (
        $null -ne $fact -and (@($fact.get_Keys()) -join ',') -ceq 'path,sha256,frames,channels,sampleRate,format' -and $fact.path -ceq 'audio/v24.wav' -and $fact.sha256 -cmatch '^[0-9a-f]{64}$' -and $fact.sampleRate -eq 48000)
    $badConf = & $conf ([ordered]@{ p32 = 'audio/p32.wav'; f64 = 'audio/f64.wav'; three = 'audio/three.wav'; empty = 'audio/empty.wav'; long = 'audio/long.wav'; text = 'audio/text.wav'; gone = 'audio/gone.wav'; out = '../outside.wav'; abs = (Join-Path $audio 'v16.wav') }) @(
        (& $render 'a' 'p32'), (& $render 'b' 'f64'), (& $render 'c' 'three'), (& $render 'd' 'empty'), (& $render 'e' 'long' @{ sr = 8000 }), (& $render 'f' 'text'), (& $render 'g' 'gone'), (& $render 'h' 'out'), (& $render 'i' 'abs'), (& $render 'j' 'p32'))
    $msg = try { $null = Read-HarnessSourceFiles -Config $badConf -Scenarios (& $all $badConf); 'accepted' } catch { $_.Exception.Message }
    & $add "sources: every problem is one usage error, each file named once however many scenarios use it ($msg)" $true ($msg -clike 'USAGE: sources: 9 problem(s): *')
    foreach ($p in @(
            @('a pcm32 file', 'source audio/p32.wav is pcm32: only pcm16, pcm24 and float32 are accepted'), @('a float64 file', 'source audio/f64.wav is float64: only pcm16'),
            @('a file of 3 channels', 'source audio/three.wav has 3 channels: 1 or 2 are accepted'), @('a file without samples', 'source audio/empty.wav holds no samples'),
            @('a file longer than 600 s', 'source audio/long.wav is longer than 600 s'), @('a file that is not a WAV', 'source audio/text.wav cannot be used: not a RIFF/WAVE file'),
            @('a file that is not there', 'source audio/gone.wav cannot be used: source file not found'), @('a path that leaves the directory of the configuration', "source ../outside.wav cannot be used: source path '../outside.wav' leaves the directory"),
            @('an absolute path', 'cannot be used: source path * must be relative to the configuration file'))) {
        & $add "sources: $($p[0]) is refused before REAPER starts" $true ($msg -clike "*$($p[1])*")
    }
    $rates = & $conf ([ordered]@{ f16 = 'audio/v16.wav'; f24 = 'audio/v24.wav' }) @(
        (& $render 'r48' 'f16'), (& $render 'vs' 'plain' @{ sr = 48000; compare = [ordered]@{ layout = 'f16' } }), (& $render 'm' 'f16' @{ matrix = [ordered]@{ sr = @(44100, 48000) } }),
        (& $render 'mono' 'f24' @{ mono = $true }), (& $render 'fine' 'f16' @{ sr = 44100 }), [ordered]@{ id = 'dev'; kind = 'device'; layout = 'f16' }) @(
        [ordered]@{ id = 'neg'; kind = 'render'; layout = 'f16'; expect = 'FAIL'; expectDetail = 'x' })
    $msg = try { $null = Read-HarnessSourceFiles -Config $rates -Scenarios (& $all $rates); 'accepted' } catch { $_.Exception.Message }
    & $add "sources: a scenario at another rate than its file is refused, nothing is resampled ($msg)" $true ($msg -clike '*r48: source audio/v16.wav is at 44100 Hz and the scenario runs at 48000 Hz: nothing is resampled*')
    & $add 'sources: so is a scenario whose compared layout plays the file' $true ($msg -clike '*; vs: source audio/v16.wav is at 44100 Hz*')
    & $add 'sources: a matrix is checked per rate: only the expanded scenario at the other rate is refused' $true ($msg -clike '*; m-48000: source audio/v16.wav*' -and $msg -cnotlike '*m-44100:*')
    & $add 'sources: a file of two channels in a mono render is refused, nothing is mixed down' $true ($msg -clike '*mono: source audio/v24.wav has two channels and the scenario renders one (mono): nothing is mixed down*')
    & $add 'sources: other kinds that play the file are checked too (device), and negative cases of the configuration' $true ($msg -clike '*; dev: source audio/v16.wav is at 44100 Hz*' -and $msg -clike '*; neg: source audio/v16.wav is at 44100 Hz*')
    & $add 'sources: a scenario at the rate of its file is fine (one problem per refused scenario, no more)' $false ($msg -clike 'USAGE: sources: 6 problem(s): *' -and $msg -cnotlike '*fine:*')
    # Item lengths: the product with the rate must not fall short of the frames (REAPER may cut the fraction off)
    $short = 0; $wrong = [Collections.Generic.List[string]]::new()
    foreach ($itemRate in 8000, 11025, 22050, 44100, 48000, 88200, 96000, 192000) {
        for ($n = 1; $n -le 2000; $n++) {
            if (($n / [double]$itemRate) * $itemRate -lt $n) { $short++ }
            $l = Get-HarnessItemLength $n $itemRate
            if ($l * $itemRate -lt $n -or [Math]::Floor($l * $itemRate) -ne $n) { $wrong.Add("$n/$itemRate") }
        }
    }
    & $add "item length: 1 to 2000 frames at 8 rates: frames x rate is never short of the frames ($short of them are as frames / rate; wrong: $(@($wrong | Select-Object -First 5) -join ', '))" $true ($short -gt 0 -and $wrong.Count -eq 0)
    & $add 'item length: exact where the quotient is exact (4 s at 48000)' $false ((Get-HarnessItemLength 192000 48000) -eq 4.0 -and (Get-HarnessItemLength 13 44100) * 44100 -ge 13)
    # Each round: one copy per content in the work directory, checked against the hash taken before the start
    $work = Join-Path $Tmp 'sources-work'
    $null = New-Item -ItemType Directory -Force -Path $work
    $ctx = @{ Work = $work; Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $good; Kinds = @{}; Api = $null }
    if ($ok) { Copy-HarnessSourceFiles -Ctx $ctx -Sources $checked }
    $copies = @(Get-ChildItem -LiteralPath $work -Filter '_source-*.wav')
    $c24 = $ctx.SourceCopies['audio/v24.wav']
    & $add "source copies: one copy per file in the work directory, named by its hash, the same bytes, registered for cleanup ($(@($copies | ForEach-Object Name) -join ', '))" $false (
        $copies.Count -eq 3 -and $null -ne $c24 -and (Split-Path -Leaf $c24.Path) -ceq "_source-$((& $sha 'v24.wav').Substring(0, 12)).wav" -and (Get-FileHash -LiteralPath $c24.Path -Algorithm SHA256).Hash.ToLowerInvariant() -ceq (& $sha 'v24.wav') -and
        @($copies | Where-Object { $_.FullName -notin $ctx.Files }).Count -eq 0 -and $null -eq $c24.Why -and $c24.Length -eq $checked['audio/v24.wav'].Length -and $ctx.Files.Count -eq 3)
    & $add 'source copies: a track gets the copy, never the file in the directory of the configuration' $false (
        $null -ne $c24 -and (Get-HarnessSourceCopy -Ctx $ctx -File 'audio/V24.wav').Path -ceq $c24.Path -and $null -eq (Get-HarnessSourceGap -Ctx $ctx -Scenario @($good.Scenarios | Where-Object id -ceq 's24')[0]))
    $chg = & $conf ([ordered]@{ chg = 'audio/chg.wav'; f16 = 'audio/v16.wav' }) @((& $render 'uses' 'chg'), (& $render 'other' 'f16' @{ sr = 44100 }))
    Copy-Item -LiteralPath (Join-Path $audio 'v24.wav') -Destination (Join-Path $audio 'chg.wav')
    $chgFiles = Read-HarnessSourceFiles -Config $chg -Scenarios @($chg.Scenarios)
    & $wav 'chg.wav' 48000 2 'pcm24' 1201
    $work2 = Join-Path $Tmp 'sources-work2'
    $null = New-Item -ItemType Directory -Force -Path $work2
    $newCtx = { param($w) @{ Work = $w; Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $chg; Kinds = @{}; Api = $null } }
    $ctx2 = & $newCtx $work2
    Copy-HarnessSourceFiles -Ctx $ctx2 -Sources $chgFiles
    $uses = @($chg.Scenarios | Where-Object id -ceq 'uses')[0]
    & $add 'source copies: a file changed after it was checked: its scenarios cannot use it' $true (
        (Get-HarnessSourceGap -Ctx $ctx2 -Scenario $uses) -ceq 'source file audio/chg.wav changed since it was checked' -and $(try { $null = Get-HarnessSourceCopy -Ctx $ctx2 -File 'audio/chg.wav'; $false } catch { $_.Exception.Message -clike '*changed since it was checked*' }))
    & $add 'source copies: the other scenarios still can' $false ($null -eq (Get-HarnessSourceGap -Ctx $ctx2 -Scenario @($chg.Scenarios | Where-Object id -ceq 'other')[0]))
    $o = Invoke-HarnessScenario -Ctx $ctx2 -Scenario $uses
    & $add "source copies: such a scenario is INCOMPLETE with that reason, and nothing of it runs ($($o.Detail))" $true ($o.Status -ceq 'INCOMPLETE' -and $o.Detail -ceq 'source file audio/chg.wav changed since it was checked' -and -not (Test-Path -LiteralPath (Join-Path $work2 'uses.rpp')))
    Remove-Item -LiteralPath (Join-Path $audio 'chg.wav')
    $ctx3 = & $newCtx (Join-Path $Tmp 'sources-work3')
    $null = New-Item -ItemType Directory -Force -Path $ctx3.Work
    Copy-HarnessSourceFiles -Ctx $ctx3 -Sources $chgFiles
    & $add 'source copies: a file gone after it was checked cannot be used either' $true ((Get-HarnessSourceGap -Ctx $ctx3 -Scenario $uses) -clike 'source file audio/chg.wav could not be copied: *')
    $ctx4 = & $newCtx $work2
    & $add 'source copies: a file no check before the start has seen is never used' $true (
        (Get-HarnessSourceGap -Ctx $ctx4 -Scenario $uses) -ceq 'source file audio/chg.wav was not checked before the start' -and $(try { $null = Get-HarnessSourceCopy -Ctx $ctx4 -File 'audio/chg.wav'; $false } catch { $_.Exception.Message -clike '*was not checked before the start*' }))
    & $add 'source copies: a copy that failed its check is not left under the name of the content that was checked, nor kept for cleanup' $true (
        -not (Test-Path -LiteralPath (Join-Path $work2 "_source-$($chgFiles['audio/chg.wav'].Sha256.Substring(0, 12)).wav")) -and -not $ctx2.Files.Contains($ctx2.SourceCopies['audio/chg.wav'].Path) -and
        $ctx2.SourceCopies['audio/v16.wav'].Path -cin $ctx2.Files -and (Test-Path -LiteralPath $ctx2.SourceCopies['audio/v16.wav'].Path))
    # Header and hash are two reads of the file: a header that is not the one of the bytes hashed (the file was written over
    # in between) shows in the copy, whose header is read again
    $f16 = $checked['audio/v16.wav']
    $stale = [Collections.Specialized.OrderedDictionary]::new()
    $stale['audio/v16.wav'] = [pscustomobject]@{ Rel = $f16.Rel; Path = $f16.Path; Sha256 = $f16.Sha256; Frames = $f16.Frames + 1; Channels = $f16.Channels; Rate = $f16.Rate; Format = $f16.Format; Length = $f16.Length }
    $ctx5 = & $newCtx (Join-Path $Tmp 'sources-work5')
    $null = New-Item -ItemType Directory -Force -Path $ctx5.Work
    Copy-HarnessSourceFiles -Ctx $ctx5 -Sources $stale
    & $add 'source copies: the same bytes with another header than the one checked before the start (written over between the two reads) are not used either' $true (
        $ctx5.SourceCopies['audio/v16.wav'].Why -ceq 'source file audio/v16.wav changed since it was checked' -and @(Get-ChildItem -LiteralPath $ctx5.Work).Count -eq 0 -and $ctx5.Files.Count -eq 0)
    # A copy whose hash cannot be taken right after it was written (a scanner holding it): only the scenarios that use that
    # file cannot run; the call does not throw (it runs outside the round's error handling) and the other files are copied
    $heldName = "_source-$($f16.Sha256.Substring(0, 12)).wav"
    $held = { param([string]$Path) if ((Split-Path -Leaf $Path) -ceq $heldName) { throw 'the file is in use by another process' }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }.GetNewClosure()
    $ctx8 = @{ Work = (Join-Path $Tmp 'sources-work8'); Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $good; Kinds = @{}; Api = $null }
    $null = New-Item -ItemType Directory -Force -Path $ctx8.Work
    $heldThrew = try { Invoke-WithModuleStub 'Copy-HarnessSourceFiles' 'Get-HarnessSha256' $held { Copy-HarnessSourceFiles -Ctx $ctx8 -Sources $checked }; '' } catch { $_.Exception.Message }
    & $add "source copies: a copy that cannot be read back makes only its own scenarios INCOMPLETE, the round goes on ($heldThrew)" $true (
        $heldThrew -ceq '' -and $ctx8.SourceCopies['audio/v16.wav'].Why -ceq 'source file audio/v16.wav could not be read back: the file is in use by another process' -and
        -not (Test-Path -LiteralPath (Join-Path $ctx8.Work $heldName)) -and -not $ctx8.Files.Contains((Join-Path $ctx8.Work $heldName)) -and
        $null -eq $ctx8.SourceCopies['audio/v24.wav'].Why -and $null -eq (Get-HarnessSourceGap -Ctx $ctx8 -Scenario @($good.Scenarios | Where-Object id -ceq 's24')[0]) -and $ctx8.Files.Count -eq 2)
    # Two names of one content share one copy: when the check of the second name fails (here its read of the copy), the
    # copy the first name made and checked stays, and only the second name's scenarios cannot run
    foreach ($n in 'pairC.wav', 'pairD.wav') { Copy-Item -LiteralPath (Join-Path $audio 'v16.wav') -Destination (Join-Path $audio $n) }
    $pair = & $conf ([ordered]@{ pc = 'audio/pairC.wav'; pd = 'audio/pairD.wav' }) @((& $render 'uc' 'pc' @{ sr = 44100 }), (& $render 'ud' 'pd' @{ sr = 44100 }))
    $pairFiles = Read-HarnessSourceFiles -Config $pair -Scenarios @($pair.Scenarios)
    $pairKeys = @($pairFiles.get_Keys())
    $sharedName = "_source-$($f16.Sha256.Substring(0, 12)).wav"
    $sharedReads = [ref]0
    $second = { param([string]$Path) if ((Split-Path -Leaf $Path) -ceq $sharedName) { $sharedReads.Value++; if ($sharedReads.Value -ge 2) { throw 'the file is in use by another process' } }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }.GetNewClosure()
    $ctx9 = @{ Work = (Join-Path $Tmp 'sources-work9'); Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $pair; Kinds = @{}; Api = $null }
    $null = New-Item -ItemType Directory -Force -Path $ctx9.Work
    Invoke-WithModuleStub 'Copy-HarnessSourceFiles' 'Get-HarnessSha256' $second { Copy-HarnessSourceFiles -Ctx $ctx9 -Sources $pairFiles }
    $first = $ctx9.SourceCopies[$pairKeys[0]]; $later = $ctx9.SourceCopies[$pairKeys[1]]
    $firstSc = @($pair.Scenarios | Where-Object { (Get-HarnessScenarioSourceKeys $pair $_) -ccontains $pairKeys[0] })[0]
    & $add "source copies: a shared copy stays for the name that made and checked it when the other name's check fails ($($later.Why))" $true (
        $sharedReads.Value -eq 2 -and $pairKeys.Count -eq 2 -and $null -eq $first.Why -and (Test-Path -LiteralPath $first.Path) -and $ctx9.Files.Contains($first.Path) -and $ctx9.Files.Count -eq 1 -and
        $later.Path -ceq $first.Path -and $later.Why -ceq "source file $($pairKeys[1]) could not be read back: the file is in use by another process" -and $null -eq (Get-HarnessSourceGap -Ctx $ctx9 -Scenario $firstSc))
    # The bytes of a shared copy that are not the checked ones any more (another hash on the second name's read) are wrong
    # for every name that plays them: the copy goes, and so does the first name's use of it
    $swapReads = [ref]0
    $swapped = { param([string]$Path) if ((Split-Path -Leaf $Path) -ceq $sharedName) { $swapReads.Value++; if ($swapReads.Value -ge 2) { return ('0' * 64) } }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }.GetNewClosure()
    $ctx10 = @{ Work = (Join-Path $Tmp 'sources-work10'); Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $pair; Kinds = @{}; Api = $null }
    $null = New-Item -ItemType Directory -Force -Path $ctx10.Work
    Invoke-WithModuleStub 'Copy-HarnessSourceFiles' 'Get-HarnessSha256' $swapped { Copy-HarnessSourceFiles -Ctx $ctx10 -Sources $pairFiles }
    $first10 = $ctx10.SourceCopies[$pairKeys[0]]; $later10 = $ctx10.SourceCopies[$pairKeys[1]]
    & $add "source copies: a shared copy whose bytes are not the checked ones any more is taken from every name that plays it ($($first10.Why); $($later10.Why))" $true (
        $swapReads.Value -eq 2 -and $first10.Why -ceq "the copy of source file $($pairKeys[0]) changed after it was checked" -and $later10.Why -ceq "the copy of source file $($pairKeys[1]) changed after it was checked" -and
        -not (Test-Path -LiteralPath $first10.Path) -and $ctx10.Files.Count -eq 0 -and (Get-HarnessSourceGap -Ctx $ctx10 -Scenario $firstSc) -ceq $first10.Why)
    # A third name of that content, after the copy was taken away from the first two, makes and checks a copy of its own
    foreach ($n in 'trioE.wav', 'trioF.wav', 'trioG.wav') { Copy-Item -LiteralPath (Join-Path $audio 'v16.wav') -Destination (Join-Path $audio $n) }
    $trio = & $conf ([ordered]@{ te = 'audio/trioE.wav'; tf = 'audio/trioF.wav'; tg = 'audio/trioG.wav' }) @((& $render 'ue' 'te' @{ sr = 44100 }), (& $render 'uf' 'tf' @{ sr = 44100 }), (& $render 'ug' 'tg' @{ sr = 44100 }))
    $trioFiles = Read-HarnessSourceFiles -Config $trio -Scenarios @($trio.Scenarios)
    $trioKeys = @($trioFiles.get_Keys())
    $trioReads = [ref]0
    $swapOnce = { param([string]$Path) if ((Split-Path -Leaf $Path) -ceq $sharedName) { $trioReads.Value++; if ($trioReads.Value -eq 2) { return ('0' * 64) } }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }.GetNewClosure()
    $ctx11 = @{ Work = (Join-Path $Tmp 'sources-work11'); Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $trio; Kinds = @{}; Api = $null }
    $null = New-Item -ItemType Directory -Force -Path $ctx11.Work
    Invoke-WithModuleStub 'Copy-HarnessSourceFiles' 'Get-HarnessSha256' $swapOnce { Copy-HarnessSourceFiles -Ctx $ctx11 -Sources $trioFiles }
    $trioCopies = @($trioKeys | ForEach-Object { $ctx11.SourceCopies[$_] })
    $trioScenario = { param([string]$Key) @($trio.Scenarios | Where-Object { (Get-HarnessScenarioSourceKeys $trio $_) -ccontains $Key })[0] }
    & $add "source copies: after a shared copy was taken away, a later name of that content makes and checks its own ($(@($trioCopies | ForEach-Object { if ($_.Why) { $_.Why } else { 'ok' } }) -join '; '))" $false (
        $trioReads.Value -eq 3 -and $trioKeys.Count -eq 3 -and $trioCopies[0].Why -ceq "the copy of source file $($trioKeys[0]) changed after it was checked" -and
        $trioCopies[1].Why -ceq "the copy of source file $($trioKeys[1]) changed after it was checked" -and $null -eq $trioCopies[2].Why -and (Test-Path -LiteralPath $trioCopies[2].Path) -and
        $ctx11.Files.Count -eq 1 -and $ctx11.Files.Contains($trioCopies[2].Path) -and $null -eq (Get-HarnessSourceGap -Ctx $ctx11 -Scenario (& $trioScenario $trioKeys[2])) -and
        $null -ne (Get-HarnessSourceGap -Ctx $ctx11 -Scenario (& $trioScenario $trioKeys[0])))
    # Before the start, header and hash are two reads of the file: a file that cannot be read for its hash is one more problem
    # of the one usage error, not an error of its own
    $lockedSource = { param([string]$Path) if ((Split-Path -Leaf $Path) -ceq 'v16.wav') { throw 'the file is in use by another process' }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $lockedMsg = try { $null = Invoke-WithModuleStub 'Read-HarnessSourceFiles' 'Get-HarnessSha256' $lockedSource { Read-HarnessSourceFiles -Config $good -Scenarios $picked }; 'accepted' } catch { $_.Exception.Message }
    & $add "sources: a file that cannot be read for its hash after its header is one more problem of the usage error ($lockedMsg)" $true (
        $lockedMsg -clike 'USAGE: sources: *' -and $lockedMsg -clike '*source audio/v16.wav cannot be used: the file is in use by another process*')
    # Two names of one content share one copy; when the first of them changed, the second still makes it
    foreach ($n in 'twinA.wav', 'twinB.wav') { Copy-Item -LiteralPath (Join-Path $audio 'v16.wav') -Destination (Join-Path $audio $n) }
    $twins = & $conf ([ordered]@{ ta = 'audio/twinA.wav'; tb = 'audio/twinB.wav' }) @((& $render 'ua' 'ta' @{ sr = 44100 }), (& $render 'ub' 'tb' @{ sr = 44100 }))
    $twinFiles = Read-HarnessSourceFiles -Config $twins -Scenarios @($twins.Scenarios)
    & $wav 'twinA.wav' 44100 1 'pcm16' 999
    $ctx6 = @{ Work = (Join-Path $Tmp 'sources-work6'); Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $twins; Kinds = @{}; Api = $null }
    $null = New-Item -ItemType Directory -Force -Path $ctx6.Work
    Copy-HarnessSourceFiles -Ctx $ctx6 -Sources $twinFiles
    $tb = $ctx6.SourceCopies['audio/twinB.wav']
    & $add 'source copies: two names of one content share a copy; when the first has changed since the check, the second still gets its own' $false (
        $ctx6.SourceCopies['audio/twinA.wav'].Why -ceq 'source file audio/twinA.wav changed since it was checked' -and $null -eq $tb.Why -and (Test-Path -LiteralPath $tb.Path) -and
        (Get-FileHash -LiteralPath $tb.Path -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $twinFiles['audio/twinB.wav'].Sha256 -and $ctx6.Files.Count -eq 1)
    # A read-only file of the configuration: its copy can be written over and deleted like any work file
    $ro = Join-Path $audio 'ro.wav'
    Copy-Item -LiteralPath (Join-Path $audio 'v24.wav') -Destination $ro
    [IO.File]::SetAttributes($ro, [IO.FileAttributes]::ReadOnly)
    $ctx7 = @{ Work = (Join-Path $Tmp 'sources-work7'); Files = [Collections.Generic.List[string]]::new(); SourceCopies = @{}; Config = $null; Kinds = @{}; Api = $null }
    $null = New-Item -ItemType Directory -Force -Path $ctx7.Work
    try {
        $roConf = & $conf ([ordered]@{ ro = 'audio/ro.wav' }) @((& $render 'r' 'ro'))
        $ctx7.Config = $roConf
        Copy-HarnessSourceFiles -Ctx $ctx7 -Sources (Read-HarnessSourceFiles -Config $roConf -Scenarios @($roConf.Scenarios))
        $roCopy = $ctx7.SourceCopies['audio/ro.wav'].Path
        $roAttributes = [IO.File]::GetAttributes($roCopy)
    } finally {
        [IO.File]::SetAttributes($ro, [IO.FileAttributes]::Normal)
        foreach ($c in @(Get-ChildItem -LiteralPath $ctx7.Work -File)) { [IO.File]::SetAttributes($c.FullName, [IO.FileAttributes]::Normal) }
    }
    & $add 'source copies: the copy of a read-only file is not read-only, so the cleanup of a green round deletes it' $false (
        $null -eq $ctx7.SourceCopies['audio/ro.wav'].Why -and -not ($roAttributes -band [IO.FileAttributes]::ReadOnly))
    # 600 s is the most a file may be: exactly 600 s is fine, one frame more is not
    & $wav 'edge.wav' 8000 1 'pcm16' (600 * 8000); & $wav 'over.wav' 8000 1 'pcm16' (600 * 8000 + 1)
    $edges = & $conf ([ordered]@{ edge = 'audio/edge.wav'; over = 'audio/over.wav' }) @((& $render 'at' 'edge' @{ sr = 8000 }), (& $render 'past' 'over' @{ sr = 8000 }))
    $msg = try { $null = Read-HarnessSourceFiles -Config $edges -Scenarios @($edges.Scenarios); 'accepted' } catch { $_.Exception.Message }
    & $add "sources: a file of exactly 600 s is accepted, one frame more is refused ($msg)" $true ($msg -ceq 'USAGE: sources: 1 problem(s): source audio/over.wav is longer than 600 s')
    $cases
}

# ---------------------------------------------------------------- kept renders
function Get-RenderCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $root = Join-Path $Tmp 'kept-renders'
    $put = { param([string]$FileRel, [string]$FileText) $p = Join-Path $root $FileRel; $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p); [IO.File]::WriteAllText($p, $FileText) }
    $c1 = '0123456789abcdef0123456789abcdef01234567'
    $c2 = 'fedcba9876543210fedcba9876543210fedcba98'
    # The commit of the harness, read from .git without running git
    & $put 'detached/.git/HEAD' "$c1`n"
    & $put 'loose/.git/HEAD' "ref: refs/heads/main`n"; & $put 'loose/.git/refs/heads/main' "$c2`n"
    & $put 'packed/.git/HEAD' "ref: refs/heads/feat/x`n"
    & $put 'packed/.git/packed-refs' "# pack-refs with: peeled fully-peeled sorted`n$c1 refs/heads/other`n$c2 refs/heads/feat/x`n^$c1`n"
    & $put 'main/.git/HEAD' "ref: refs/heads/main`n"; & $put 'main/.git/refs/heads/topic' "$c1`n"
    & $put 'main/.git/worktrees/w/HEAD' "ref: refs/heads/topic`n"; & $put 'main/.git/worktrees/w/commondir' "../..`n"
    & $put 'wt/.git' "gitdir: $(Join-Path $root 'main/.git/worktrees/w')`n"
    & $put 'wt-rel/.git' "gitdir: ../main/.git/worktrees/w`n"
    $commit = { param([string]$DirRel) Get-HarnessGitCommit (Join-Path $root $DirRel) }
    & $add 'tool commit: a detached HEAD, a branch as a loose ref and a branch only in packed-refs are read without running git' $false (
        (& $commit 'detached') -ceq $c1 -and (& $commit 'loose') -ceq $c2 -and (& $commit 'packed') -ceq $c2)
    & $add 'tool commit: a worktree (.git is a gitdir: file, absolute or relative) finds its branch through commondir' $false ((& $commit 'wt') -ceq $c1 -and (& $commit 'wt-rel') -ceq $c1)
    & $put 'g-head/.git/HEAD' "not a ref`n"
    & $put 'g-upper/.git/HEAD' "$($c1.ToUpperInvariant())`n"
    & $put 'g-short/.git/HEAD' "$($c1.Substring(1))`n"
    & $put 'g-noref/.git/HEAD' "ref: refs/heads/gone`n"
    & $put 'g-escape/.git/HEAD' "ref: refs/../../../detached/.git/HEAD`n"
    & $put 'g-badref/.git/HEAD' "ref: refs/heads/main`n"; & $put 'g-badref/.git/refs/heads/main' "$($c1.Substring(2)) and more`n"
    & $put 'g-badpack/.git/HEAD' "ref: refs/heads/main`n"; & $put 'g-badpack/.git/packed-refs' "$($c1.ToUpperInvariant()) refs/heads/main`n"
    & $put 'g-file/.git' "nonsense`n"
    & $put 'g-gone/.git' "gitdir: ../nowhere/.git`n"
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $root 'g-none')
    $got = @(foreach ($g in 'g-head', 'g-upper', 'g-short', 'g-noref', 'g-escape', 'g-badref', 'g-badpack', 'g-file', 'g-gone', 'g-none') { try { $v = & $commit $g; if ($null -ne $v) { "${g}: $v" } } catch { "${g} threw" } })
    & $add "tool commit: anything unexpected gives null, never an error or a path ($($got -join ', '))" $true ($got.Count -eq 0)
    $tv = Get-HarnessToolVersion
    & $add "tool version: one constant, and the commit of this checkout or null ($($tv.version), $($tv.commit))" $false (
        $tv.version -ceq '0.2.1' -and ($null -eq $tv.commit -or $tv.commit -cmatch '^[0-9a-f]{40}$') -and $tv.commit -ceq (Get-HarnessGitCommit $RepoRoot))

    # Moving one file: only under the result directory, never over another file
    $res = Join-Path $root 'results'
    $null = New-Item -ItemType Directory -Force -Path $res
    $w1 = Join-Path $root 'w1.wav'; [IO.File]::WriteAllText($w1, 'first')
    $dest = Join-Path $res 'renders/s/run1/a.wav'
    $m1 = Move-HarnessKeptFile -From $w1 -To $dest -ResultDir $res
    & $add 'keep: a render moves to its place under the result directory, the directories made on the way' $false ($null -eq $m1 -and -not (Test-Path -LiteralPath $w1) -and [IO.File]::ReadAllText($dest) -ceq 'first')
    $w2 = Join-Path $root 'w2.wav'; [IO.File]::WriteAllText($w2, 'second')
    $m2 = Move-HarnessKeptFile -From $w2 -To $dest -ResultDir $res
    & $add "keep: a file already at the place is never overwritten: the reason names it, both files stay as they were ($m2)" $true (
        $m2 -ceq 'a.wav is there already and is never overwritten' -and [IO.File]::ReadAllText($dest) -ceq 'first' -and [IO.File]::ReadAllText($w2) -ceq 'second')
    $m3 = Move-HarnessKeptFile -From $w2 -To (Join-Path $res '../escaped.wav') -ResultDir $res
    $elsewhere = Join-Path $root 'elsewhere'
    $null = New-Item -ItemType Directory -Force -Path $elsewhere
    $link = Join-Path $res 'renders/linked'
    New-DirLink $link $elsewhere
    try { $m4 = Move-HarnessKeptFile -From $w2 -To (Join-Path $link 'run1/b.wav') -ResultDir $res } finally { Remove-DirLink $link }
    & $add "keep: a place outside the result directory, by its path or through a junction, is refused and nothing moves ($m3; $m4)" $true (
        $m3 -ceq 'escaped.wav would not be under the result directory' -and $m4 -ceq 'b.wav would not be under the result directory' -and (Test-Path -LiteralPath $w2) -and
        -not (Test-Path -LiteralPath (Join-Path $root 'escaped.wav')) -and @(Get-ChildItem -LiteralPath $elsewhere -Recurse).Count -eq 0)

    # What a kept file is said to be
    $kf = Join-Path $root 'facts.wav'
    [HarnessWav]::Write($kf, 48000, 2, 'float32', $false, [double[]]@(0.5, -0.25, [double]::NaN, 0, [double]::PositiveInfinity, [double]::NegativeInfinity))
    $f = Get-HarnessKeptFileFacts $kf 'run1/facts.wav'
    $silent = Join-Path $root 'silent.wav'
    [HarnessWav]::Write($silent, 44100, 1, 'pcm16', $false, [double[]]::new(10))
    $sf = Get-HarnessKeptFileFacts $silent 'run1/silent.wav'
    $nf = Get-HarnessKeptFileFacts (Join-Path $root 'not-there.wav') ''
    & $add 'keep: a kept file is described by its header and its samples: peak over the finite samples, NaN and Inf counted; silence has no peak; nothing kept, nothing known' $false (
        $f.path -ceq 'run1/facts.wav' -and $f.sha256 -ceq (Get-FileHash -LiteralPath $kf -Algorithm SHA256).Hash.ToLowerInvariant() -and $f.frames -eq 3 -and $f.channels -eq 2 -and $f.sampleRate -eq 48000 -and
        $f.format -ceq 'float32' -and [Math]::Abs($f.peakDb - 20 * [Math]::Log10(0.5)) -lt 1e-5 -and $f.nanCount -eq 1 -and $f.infCount -eq 2 -and
        $null -eq $sf.peakDb -and $sf.nanCount -eq 0 -and $sf.infCount -eq 0 -and $sf.frames -eq 10 -and $sf.format -ceq 'pcm16' -and @($nf.get_Values() | Where-Object { $null -ne $_ }).Count -eq 0)

    # dataSha256: the payload of the data chunk as stored, nothing else of the file. The files are built byte by byte
    # here: RIFF/WAVE, then the chunks given as id, body, id, body, ... (an odd body gets its pad byte); the expected
    # hash is taken of the payload bytes built here, not by the code under test
    $ascii = [Text.Encoding]::ASCII
    $dataFile = {
        param([string]$FileLeaf, [object[]]$Parts)
        $ms = [IO.MemoryStream]::new(); $bw = [IO.BinaryWriter]::new($ms)
        $bw.Write($ascii.GetBytes('RIFF')); $bw.Write([uint32]0); $bw.Write($ascii.GetBytes('WAVE'))
        for ($k = 0; $k -lt $Parts.Count; $k += 2) {
            $body = [byte[]]$Parts[$k + 1]
            $bw.Write($ascii.GetBytes([string]$Parts[$k])); $bw.Write([uint32]$body.Length); $bw.Write($body); if ($body.Length % 2) { $bw.Write([byte]0) }
        }
        $bw.Flush(); $all = $ms.ToArray(); [BitConverter]::GetBytes([uint32]($all.Length - 8)).CopyTo($all, 4)
        $p = Join-Path $root $FileLeaf; [IO.File]::WriteAllBytes($p, $all); $p
    }
    # A fmt chunk at 48000 Hz, of two channels unless given; Extensible: WAVE_FORMAT_EXTENSIBLE (40 bytes), Tag being
    # its sub-format
    $fmtOf = {
        param([int]$Tag, [int]$Bits, [int]$ChannelCount = 2, [switch]$Extensible)
        $ms = [IO.MemoryStream]::new(); $bw = [IO.BinaryWriter]::new($ms)
        $bw.Write([uint16]($Extensible ? 0xFFFE : $Tag)); $bw.Write([uint16]$ChannelCount); $bw.Write([uint32]48000); $bw.Write([uint32](48000 * $ChannelCount * $Bits / 8)); $bw.Write([uint16]($ChannelCount * $Bits / 8)); $bw.Write([uint16]$Bits)
        if ($Extensible) { $bw.Write([uint16]22); $bw.Write([uint16]$Bits); $bw.Write([uint32]3); $bw.Write([uint16]$Tag); $bw.Write([byte[]](0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71)) }
        $bw.Flush(); , $ms.ToArray()
    }
    $shaOfBytes = { param([byte[]]$PayloadBytes) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($PayloadBytes)).ToLowerInvariant() }
    $fileSha = { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $describe = {
        param([string]$FileLeaf, [object[]]$Parts)
        $why = [Collections.Generic.List[string]]::new()
        $p = & $dataFile $FileLeaf $Parts
        [pscustomobject]@{ Path = $p; Facts = (Get-HarnessKeptFileFacts $p "run1/$FileLeaf" $why); Why = $why }
    }
    $short = { param($Value) ($Value -is [string] -and $Value.Length -ge 12) ? $Value.Substring(0, 12) : "$Value" }
    $listBody = $ascii.GetBytes("INFOICMT`u{8}`0`0`0a render")
    $oddBody = [byte[]](1, 2, 3)
    $dataSets = @(foreach ($dataSet in @(
                @('f32', 3, 32, [byte[]]@([single[]](0.5, -0.25, 0.125, 1.0, -1.0, 0.0) | ForEach-Object { [BitConverter]::GetBytes([single]$_) })),
                @('p16', 1, 16, [byte[]]@([int16[]](1000, -2000, 32767, -32768, 0, 7) | ForEach-Object { [BitConverter]::GetBytes([int16]$_) })))) {
            $fmtBody = & $fmtOf $dataSet[1] $dataSet[2]
            $payload = [byte[]]$dataSet[3]
            $flip = [byte[]]$payload.Clone(); $flip[1] = $flip[1] -bxor 0x01
            [pscustomobject]@{
                Name = $dataSet[0]; Payload = $payload; Expected = (& $shaOfBytes $payload)
                Plain = (& $describe "$($dataSet[0])-plain.wav" @('fmt ', $fmtBody, 'data', $payload))
                Listed = (& $describe "$($dataSet[0])-list.wav" @('fmt ', $fmtBody, 'LIST', $listBody, 'data', $payload))
                Padded = (& $describe "$($dataSet[0])-pad.wav" @('fmt ', $fmtBody, 'junk', $oddBody, 'data', $payload, 'id3 ', $oddBody))
                Flipped = (& $describe "$($dataSet[0])-flip.wav" @('fmt ', $fmtBody, 'data', $flip))
            }
        })
    $dataShown = @($dataSets | ForEach-Object { "$($_.Name): $($_.Plain.Facts.format) $(& $short $_.Plain.Facts.dataSha256) / $(& $short $_.Listed.Facts.dataSha256) / $(& $short $_.Padded.Facts.dataSha256)" }) -join '; '
    & $add "keep: dataSha256 is the SHA-256 of the data chunk's payload exactly as stored, float32 and pcm16: the same samples behind other headers (a LIST chunk before the data, an odd chunk with its pad byte before and after it) share it while the whole-file sha256 differs ($dataShown)" $false (
        $dataSets.Count -eq 2 -and @($dataSets | Where-Object {
                $_.Plain.Facts.dataSha256 -cne $_.Expected -or $_.Listed.Facts.dataSha256 -cne $_.Expected -or $_.Padded.Facts.dataSha256 -cne $_.Expected -or
                $_.Plain.Facts.sha256 -ceq $_.Listed.Facts.sha256 -or $_.Plain.Facts.sha256 -ceq $_.Padded.Facts.sha256 -or $_.Listed.Facts.sha256 -ceq $_.Padded.Facts.sha256 -or
                $_.Padded.Facts.sha256 -cne (& $fileSha $_.Padded.Path) -or $_.Plain.Facts.frames -ne 3 -or $_.Padded.Facts.frames -ne 3 -or $_.Plain.Facts.sampleRate -ne 48000 -or $_.Plain.Why.Count -or $_.Listed.Why.Count -or $_.Padded.Why.Count }).Count -eq 0 -and
        $dataSets[0].Plain.Facts.format -ceq 'float32' -and $dataSets[1].Plain.Facts.format -ceq 'pcm16' -and $dataSets[0].Expected -cmatch '^[0-9a-f]{64}$' -and
        (@($dataSets[0].Plain.Facts.get_Keys()) -join ',') -ceq 'path,sha256,dataSha256,frames,channels,sampleRate,format,peakDb,nanCount,infCount')
    & $add "keep: one bit of one sample flipped changes dataSha256, float32 and pcm16 ($(@($dataSets | ForEach-Object { & $short $_.Flipped.Facts.dataSha256 }) -join ', '))" $true (
        @($dataSets | Where-Object { $_.Flipped.Facts.dataSha256 -cnotmatch '^[0-9a-f]{64}$' -or $_.Flipped.Facts.dataSha256 -ceq $_.Expected -or $_.Flipped.Why.Count }).Count -eq 0)
    $notWav = Join-Path $root 'not-a-wav.wav'
    [IO.File]::WriteAllBytes($notWav, $ascii.GetBytes('not a WAV file at all'))
    $notWhy = [Collections.Generic.List[string]]::new()
    $notFacts = Get-HarnessKeptFileFacts $notWav 'run1/not-a-wav.wav' $notWhy
    & $add "keep: a kept file that is not a WAV has its sha256 and a null dataSha256, the reason recorded ($($notWhy -join '; '))" $true (
        $notFacts.sha256 -ceq (& $fileSha $notWav) -and $notFacts.Contains('dataSha256') -and $null -eq $notFacts.dataSha256 -and $null -eq $notFacts.frames -and
        ($notWhy -join '; ') -ceq 'not-a-wav.wav could not be read: WAV: not a RIFF/WAVE file')

    # The data chunk's own pad byte: pcm24 mono of 3 frames is a payload of 9 bytes, so a pad byte follows it; it is not
    # hashed, neither with a LIST chunk after it nor as the last byte of the file
    $oddPayload = [byte[]](0x10, 0x20, 0x30, 0x40, 0x50, 0xF0, 0x01, 0x02, 0x83)
    $oddFmt = & $fmtOf 1 24 1
    $oddFiles = @((& $describe 'p24-odd-list.wav' @('fmt ', $oddFmt, 'data', $oddPayload, 'LIST', $listBody)), (& $describe 'p24-odd-end.wav' @('fmt ', $oddFmt, 'data', $oddPayload)))
    $oddExpected = & $shaOfBytes $oddPayload
    & $add "keep: dataSha256 of an odd data chunk (pcm24 mono, 3 frames, 9 bytes) leaves out the chunk's pad byte, with a LIST chunk after it and with the pad byte last in the file ($(@($oddFiles | ForEach-Object { & $short $_.Facts.dataSha256 }) -join ', '))" $false (
        $oddFiles.Count -eq 2 -and @($oddFiles | Where-Object { $_.Facts.dataSha256 -cne $oddExpected -or $_.Facts.format -cne 'pcm24' -or $_.Facts.channels -ne 1 -or $_.Facts.frames -ne 3 -or $_.Why.Count }).Count -eq 0 -and
        ([IO.File]::ReadAllBytes($oddFiles[1].Path)).Length -eq 54)
    # The other formats the reader takes, each the hash of its own stored bytes: pcm24 (3 bytes a sample), pcm32,
    # float64, and WAVE_FORMAT_EXTENSIBLE (a fmt chunk of 40 bytes) of float32 and pcm24; the float32 samples of the
    # cases above behind the EXTENSIBLE header keep the plain file's dataSha256
    $bytePattern = { param([int]$Count) , [byte[]]@(0..($Count - 1) | ForEach-Object { ($_ * 37 + 11) % 256 }) }
    $formatFiles = @(foreach ($fmtCase in @(
                @('pcm24', 1, 24, $false, (& $bytePattern 18)), @('pcm32', 1, 32, $false, (& $bytePattern 24)),
                @('float64', 3, 64, $false, [byte[]]@([double[]](0.5, -0.25, 0.125, 1.0, -1.0, 0.0) | ForEach-Object { [BitConverter]::GetBytes([double]$_) })),
                @('float32', 3, 32, $true, $dataSets[0].Payload), @('pcm24', 1, 24, $true, (& $bytePattern 18)))) {
            $casePayload = [byte[]]$fmtCase[4]
            [pscustomobject]@{
                Format = $fmtCase[0]; Ext = [bool]$fmtCase[3]; Expected = (& $shaOfBytes $casePayload)
                Got = (& $describe "$($fmtCase[0])$($fmtCase[3] ? '-ext' : '')-fmt.wav" @('fmt ', (& $fmtOf $fmtCase[1] $fmtCase[2] -Extensible:([bool]$fmtCase[3])), 'data', $casePayload))
            }
        })
    & $add "keep: dataSha256 of pcm24 (3 bytes a sample), pcm32, float64 and WAVE_FORMAT_EXTENSIBLE (float32, pcm24) is the SHA-256 of the payload as stored; the float32 samples behind the EXTENSIBLE header have the plain file's ($(@($formatFiles | ForEach-Object { "$($_.Got.Facts.format)$($_.Ext ? '/ext' : '') $(& $short $_.Got.Facts.dataSha256)" }) -join ', '))" $false (
        $formatFiles.Count -eq 5 -and @($formatFiles | Where-Object { $_.Got.Facts.dataSha256 -cne $_.Expected -or $_.Got.Facts.format -cne $_.Format -or $_.Got.Facts.frames -ne 3 -or $_.Got.Why.Count }).Count -eq 0 -and
        $formatFiles[3].Ext -and $formatFiles[3].Got.Facts.dataSha256 -ceq $dataSets[0].Expected -and $formatFiles[3].Got.Facts.sha256 -cne $dataSets[0].Plain.Facts.sha256)
    # More than one block: the samples are read 65536 at a time, and every block goes into the hash (float32 stereo of
    # 70000 frames: 140000 samples, three blocks)
    $blockPayload = [byte[]]::new(70000 * 2 * 4); [Random]::new(1119).NextBytes($blockPayload)
    $blockFile = & $describe 'f32-blocks.wav' @('fmt ', (& $fmtOf 3 32), 'data', $blockPayload)
    & $add "keep: dataSha256 of a file of more than one block (float32 stereo, 70000 frames: 140000 samples, read 65536 at a time) is the SHA-256 of the whole payload ($(& $short $blockFile.Facts.dataSha256))" $false (
        $blockFile.Facts.dataSha256 -ceq (& $shaOfBytes $blockPayload) -and $blockFile.Facts.frames -eq 70000 -and $blockFile.Why.Count -eq 0)

    # One scenario kept: with no render, with its render and stem, and by a run of the same second
    $raw = [ordered]@{
        schema = 1; name = 'keep'; plugins = [ordered]@{ gain = [ordered]@{ bundle = 'G.vst3' } }
        layouts = [ordered]@{ one = [ordered]@{ tracks = @([ordered]@{ name = 'Tone'; source = $true; fx = @([ordered]@{ plugin = 'gain' }) }) } }
        scenarios = @([ordered]@{ id = 'gone'; kind = 'render'; layout = 'one'; keep = $true; stems = @('Tone'); matrix = [ordered]@{ block = @(256) } })
    }
    $cr = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson (ConvertTo-HarnessJsonText -Value $raw))
    $cfg = $cr.Config | Add-Member -NotePropertyName ConfigDir -NotePropertyValue $root -PassThru
    $work = Join-Path $root 'work'
    $null = New-Item -ItemType Directory -Force -Path $work
    $ctx = New-HarnessContext -ReaperExe 'stand-in' -WorkDir $work -Driver 'x' -Config $cfg -Locks @('Local\x')
    $sc = @($cfg.Scenarios)[0]
    $stamp = '20260101-000000'
    $keep = New-HarnessKeep -ResultDir $res -Stamp $stamp -Run ([ordered]@{ reaper = '7.0'; toolVersion = '0.1.0' })
    $manifest = Join-Path $res "renders/$stamp/manifest.jsonl"
    $k1 = Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 1 -Status 'FAIL' -Detail 'the render failed'
    $l1 = @([IO.File]::ReadAllLines($manifest))
    $e1 = ConvertFrom-HarnessJson $l1[0]
    & $add 'keep: no render file: nothing moves, the status stays, and the manifest gets its line at once, saying how the scenario ended and the id it was written with' $false (
        $e1['scenario'] -ceq 'gone-256' -and $e1['baseScenario'] -ceq 'gone' -and $e1['render']['block'] -eq ($IsMacOS ? $null : 256) -and $k1.Status -ceq 'FAIL' -and $k1.Detail -ceq 'the render failed' -and $l1.Count -eq 1 -and $e1['status'] -ceq 'FAIL' -and $e1['detail'] -ceq 'the render failed' -and $e1['round'] -eq 1 -and
        $null -eq $e1['output']['path'] -and $e1['stems'][0]['track'] -ceq 'Tone' -and $null -eq $e1['stems'][0]['path'] -and $e1['reaper'] -ceq '7.0' -and
        @(Get-ChildItem -LiteralPath (Join-Path $res "renders/$stamp") -Recurse -File).Count -eq 1)
    $mk = { foreach ($n in 'gone-256-stem-Master.wav', 'gone-256-stem-Tone.wav', '_dry-48000-2.wav') { $p = Join-Path $work $n; [HarnessWav]::Write($p, 48000, 2, 'float32', $false, [double[]]@(0.25, 0.25)); if (-not $ctx.Files.Contains($p)) { $ctx.Files.Add($p) } } }
    & $mk
    $k2 = Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 2 -Status 'PASS' -Detail 'ok'
    $l2 = @([IO.File]::ReadAllLines($manifest))
    $e2 = ConvertFrom-HarnessJson $l2[1]
    $keptMaster = Join-Path $res "renders/$stamp/run2/gone-256.wav"
    & $add 'keep: the master of a render with stems is kept as run<k>/<id>.wav, its stems as run<k>/<id>-stem-<track>.wav; they leave the files a green round deletes, a reference stays' $false (
        $k2.Status -ceq 'PASS' -and (Test-Path -LiteralPath $keptMaster) -and (Test-Path -LiteralPath (Join-Path $res "renders/$stamp/run2/gone-256-stem-Tone.wav")) -and
        -not (Test-Path -LiteralPath (Join-Path $work 'gone-256-stem-Master.wav')) -and $ctx.Files.Count -eq 1 -and $ctx.Files[0] -clike '*_dry-48000-2.wav' -and (Test-Path -LiteralPath $ctx.Files[0]) -and
        $l2.Count -eq 2 -and $e2['round'] -eq 2 -and $e2['output']['path'] -ceq 'run2/gone-256.wav' -and $e2['output']['sha256'] -ceq (Get-FileHash -LiteralPath $keptMaster -Algorithm SHA256).Hash.ToLowerInvariant() -and
        $e2['stems'][0]['path'] -ceq 'run2/gone-256-stem-Tone.wav')
    $rowFacts = ConvertTo-HarnessKeptFacts $k2.Record $keep.Rel
    & $add 'keep: the row repeats the line with its paths relative to the result directory, the line itself unchanged' $false (
        $rowFacts['output']['path'] -ceq "renders/$stamp/run2/gone-256.wav" -and $rowFacts['stems'][0]['path'] -ceq "renders/$stamp/run2/gone-256-stem-Tone.wav" -and $k2.Record['output']['path'] -ceq 'run2/gone-256.wav')
    & $mk
    $again = New-HarnessKeep -ResultDir $res -Stamp $stamp
    $k3 = Save-HarnessKeptRender -Keep $again -Ctx $ctx -Scenario $sc -Round 1 -Status 'PASS'
    $k4 = Save-HarnessKeptRender -Keep $again -Ctx $ctx -Scenario $sc -Round 1 -Status 'FAIL'
    & $add "keep: a run that finds the manifest of its second there already keeps nothing and writes no line: INCOMPLETE, a FAIL stays FAIL ($($k3.Detail))" $true (
        $k3.Status -ceq 'INCOMPLETE' -and $k3.Detail -clike "; not kept: renders/$stamp/manifest.jsonl is there already*" -and $k4.Status -ceq 'FAIL' -and $k4.Detail -clike '*not kept: *' -and
        @([IO.File]::ReadAllLines($manifest)).Count -eq 2 -and (Test-Path -LiteralPath (Join-Path $work 'gone-256-stem-Master.wav')) -and -not (Test-Path -LiteralPath (Join-Path $res "renders/$stamp/run1/gone-256.wav")) -and $ctx.Files.Count -eq 3)

    # renders/ leading out of the result directory through a junction: the directory of the run is checked before anything
    # is made in it, so nothing (no directory, no manifest, no render) gets there
    $linkedRes = Join-Path $root 'results-linked'
    $outside = Join-Path $root 'renders-elsewhere'
    $null = New-Item -ItemType Directory -Force -Path $linkedRes, $outside
    New-DirLink (Join-Path $linkedRes 'renders') $outside
    try {
        & $mk
        $kl = Save-HarnessKeptRender -Keep (New-HarnessKeep -ResultDir $linkedRes -Stamp $stamp) -Ctx $ctx -Scenario $sc -Round 1 -Status 'PASS' -Detail 'ok'
        $leftOutside = @(Get-ChildItem -LiteralPath $outside -Recurse -Force).Count
    } finally { Remove-DirLink (Join-Path $linkedRes 'renders') }
    & $add "keep: renders/ leading out of the result directory through a junction: nothing is made there, nothing moves, no line is written, INCOMPLETE ($($kl.Detail))" $true (
        $kl.Status -ceq 'INCOMPLETE' -and $kl.Detail -ceq "ok; not kept: renders/$stamp would not be under the result directory" -and $leftOutside -eq 0 -and
        (Test-Path -LiteralPath (Join-Path $work 'gone-256-stem-Master.wav')) -and $null -ne $kl.Record -and $null -eq $kl.Record['output']['path'])
    # Junctions in a circle: a real path that cannot be read proves nothing. At the claim nothing of the run is kept, also
    # by the scenarios after it; at one place that file stays where it is and the line is still written.
    $circle = {
        param([string]$LinkA, [string]$LinkB)
        $null = New-Item -ItemType Directory -Force -Path $LinkB
        New-DirLink $LinkA $LinkB
        [IO.Directory]::Delete($LinkB)
        New-DirLink $LinkB $LinkA
    }
    $loopRes = Join-Path $root 'results-loop'
    & $circle (Join-Path $loopRes 'renders') (Join-Path $loopRes 'loop')
    try {
        $loopKeep = New-HarnessKeep -ResultDir $loopRes -Stamp $stamp
        $kc = @(foreach ($n in 1, 2) { Save-HarnessKeptRender -Keep $loopKeep -Ctx $ctx -Scenario $sc -Round $n -Status 'PASS' -Detail 'ok' })
    } finally { foreach ($j in 'renders', 'loop') { Remove-DirLink (Join-Path $loopRes $j) } }
    & $add "keep: renders/ whose real path cannot be read (junctions in a circle) is refused for the whole run: INCOMPLETE, a line for none ($(Hide-HarnessPaths $kc[0].Detail))" $true (
        @($kc | Where-Object { $_.Status -cne 'INCOMPLETE' -or $_.Detail -cnotlike "ok; not kept: renders/$stamp cannot be shown to be under the result directory: *" }).Count -eq 0 -and
        (Test-Path -LiteralPath (Join-Path $work 'gone-256-stem-Master.wav')) -and $kc.Count -eq 2)
    $runLoop = Join-Path $res "renders/$stamp/run7"
    & $circle $runLoop (Join-Path $res "renders/$stamp/loop7")
    try { & $mk; $kr = Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 7 -Status 'PASS' -Detail 'ok' }
    finally { foreach ($j in $runLoop, (Join-Path $res "renders/$stamp/loop7")) { Remove-DirLink $j } }
    $lr = @([IO.File]::ReadAllLines($manifest))
    & $add "keep: a place whose real path cannot be read is refused like one outside, and the line is still written ($(Hide-HarnessPaths $kr.Detail))" $true (
        $kr.Status -ceq 'INCOMPLETE' -and $kr.Detail -clike 'ok; not kept: gone-256.wav cannot be shown to be under the result directory: *; gone-256-stem-Tone.wav cannot be shown to be under the result directory: *' -and
        $lr.Count -eq 3 -and (ConvertFrom-HarnessJson $lr[2])['round'] -eq 7 -and (Test-Path -LiteralPath (Join-Path $work 'gone-256-stem-Master.wav')))
    # A kept file whose hash cannot be taken (a scanner holding it right after the move): its line is still written, the
    # stems after it are still kept, and the row is INCOMPLETE with the reason
    & $mk
    $holding = { param([string]$Path) if ($Path -clike '*run3?gone-256.wav') { throw 'the file is in use by another process' }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $kh = Invoke-WithModuleStub 'Save-HarnessKeptRender' 'Get-HarnessSha256' $holding { Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 3 -Status 'PASS' -Detail 'ok' }
    $lh = @([IO.File]::ReadAllLines($manifest))
    $eh = ConvertFrom-HarnessJson $lh[-1]
    & $add "keep: a kept file that cannot be read keeps its line and the stems after it: INCOMPLETE with the reason, sha256 and dataSha256 of that file null ($($kh.Detail))" $true (
        $kh.Status -ceq 'INCOMPLETE' -and $kh.Detail -ceq 'ok; kept, but gone-256.wav could not be read: the file is in use by another process' -and $lh.Count -eq 4 -and $eh['round'] -eq 3 -and $eh['status'] -ceq 'INCOMPLETE' -and
        $eh['output']['path'] -ceq 'run3/gone-256.wav' -and $null -eq $eh['output']['sha256'] -and $null -eq $eh['output']['frames'] -and $eh['stems'][0]['path'] -ceq 'run3/gone-256-stem-Tone.wav' -and
        $eh['stems'][0]['sha256'] -cmatch '^[0-9a-f]{64}$' -and $eh['output'].Contains('dataSha256') -and $null -eq $eh['output']['dataSha256'] -and $eh['stems'][0]['dataSha256'] -cmatch '^[0-9a-f]{64}$' -and (Test-Path -LiteralPath (Join-Path $res "renders/$stamp/run3/gone-256.wav")) -and -not (Test-Path -LiteralPath (Join-Path $work 'gone-256-stem-Tone.wav')))
    # Local paths: an exception text in the detail, a name a plugin reported. The line is masked as a whole, and the row's
    # copy of it with it
    & $mk
    $gainVariant = $cfg.Layouts['one'].Tracks[0].Fx[0].Variant
    $ctx.LearnReads[$gainVariant] = [pscustomobject]@{ Name = 'VST3: G (D:\Plug-ins\G.vst3)'; Pdc = '0'; Params = [ordered]@{}; Sr = 48000; Block = 512 }
    $km = Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 4 -Status 'PASS' -Detail "ok; it threw: Could not find a part of the path 'C:\audio work\x.wav'."
    $ctx.LearnReads.Remove($gainVariant)
    $lm = @([IO.File]::ReadAllLines($manifest))[-1]
    $em = ConvertFrom-HarnessJson $lm
    $rowCopy = ConvertTo-HarnessJsonText -Value (ConvertTo-HarnessKeptFacts $km.Record $keep.Rel)
    & $add "keep: a local path in a detail or in a name a plugin reported is masked in the manifest line and in the row's copy of it ($($em['detail']); $($em['fx'][0]['name']))" $true (
        $em['round'] -eq 4 -and $lm -cnotmatch '[A-Za-z]:[\\/]' -and $rowCopy -cnotmatch '[A-Za-z]:[\\/]' -and $em['detail'] -ceq "ok; it threw: Could not find a part of the path '<path>'." -and $em['fx'][0]['name'] -clike 'VST3: G (<path>*' -and
        $km.Record['detail'] -ceq $em['detail'])
    # The files of the configuration are named by their key, as in `sources` of the result: a folder called media after a
    # name that is not ASCII reads as the start of a POSIX path in a text, but a key is relative by its own check
    & $mk
    $folderKey = "$([char]0x7D20)$([char]0x6750)/media/kick.wav"
    $tone = $cfg.Layouts['one'].Tracks[0]
    $toneFile = $tone.PSObject.Properties['File'] ? $tone.File : ''
    $tone | Add-Member -NotePropertyName File -NotePropertyValue $folderKey -Force
    $probeOf = { param($Key) [ordered]@{ variables = @([ordered]@{ name = 'NO_FILE'; path = $null }, [ordered]@{ name = 'EXAMPLE'; path = $Key }); dir = $null } }
    try { $ks = Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 8 -Status 'PASS' -Detail "at $folderKey" -Probe (& $probeOf $folderKey) }
    finally { $tone.File = $toneFile }
    $es = ConvertFrom-HarnessJson @([IO.File]::ReadAllLines($manifest))[-1]
    & $add "keep: the key of a source file and of a probe input stays whole in the manifest line and in the row's copy, also where the same text in a detail is masked ($($es['sources'][0]['file']['path']); $($es['detail']))" $false (
        $es['round'] -eq 8 -and $es['sources'][0]['file']['path'] -ceq $folderKey -and $es['probe']['variables'][1]['path'] -ceq $folderKey -and $null -eq $es['probe']['variables'][0]['path'] -and
        $es['detail'] -ceq "at $([char]0x7D20)$([char]0x6750)<path>" -and (ConvertTo-HarnessKeptFacts $ks.Record $keep.Rel)['sources'][0]['file']['path'] -ceq $folderKey -and
        (ConvertTo-HarnessProbeRowFacts (& $probeOf $folderKey) 'renders/x')['variables'][1]['path'] -ceq $folderKey)
    # Rooted, or with a .. in it: the check before the start lets a feed out of the directory and in again, past a user name
    $feedRow = { param($Key, [string]$RowKind = 'transport') (ConvertTo-HarnessRowFacts $RowKind ([ordered]@{ track = 'T'; feed = [ordered]@{ source = $Key; sha256 = $null }; states = @([ordered]@{ problems = @("at $Key") }) })) }
    foreach ($outKey in '/tmp/Jo Ann/in.json', '/data/Jo Ann/in.json', 'D:\Jo Ann\in.json', '\\host\Jo Ann\in.json', '../../Volumes/Jo Ann/in.json', 'a/../../Jo Ann/in.json', '..\Jo Ann\in.json', 'a\..\..\Jo Ann\in.json', 'Jo Ann/..') {
        & $add "keep: '$outKey' is no key of a file in the configuration's directory: <path> for a probe input and for a feed" $true (
            (ConvertTo-HarnessProbeRowFacts (& $probeOf $outKey) 'renders/x')['variables'][1]['path'] -ceq '<path>' -and (& $feedRow $outKey)['feed']['source'] -ceq '<path>')
    }
    & $add 'row facts: the file a transport scenario feeds stays whole, dots in a name included, where the same text in a problem is masked; the test signal and no feed stay as they are' $false (
        (& $feedRow $folderKey)['feed']['source'] -ceq $folderKey -and (& $feedRow $folderKey)['states'][0]['problems'][0] -ceq "at $([char]0x7D20)$([char]0x6750)<path>" -and (& $feedRow 'a..b/..c/x.wav')['feed']['source'] -ceq 'a..b/..c/x.wav' -and
        (& $feedRow 'test signal')['feed']['source'] -ceq 'test signal' -and $null -eq (ConvertTo-HarnessRowFacts 'transport' ([ordered]@{ feed = $null }))['feed'] -and $null -eq (ConvertTo-HarnessRowFacts 'transport' $null))
    $oneFact = ConvertTo-HarnessRowFacts 'my-kind' @('D:\Jo Ann\x')
    & $add "row facts: the facts of an extension's kind are masked as they were, a feed of its own too, and a list of one stays a list" $true (
        (& $feedRow $folderKey 'my-kind')['feed']['source'] -ceq "$([char]0x7D20)$([char]0x6750)<path>" -and $oneFact -is [array] -and $oneFact.Count -eq 1 -and $oneFact[0] -ceq '<path>')
    # A line a write that failed left unfinished stays as it is, on a line of its own; the next one starts after it
    [IO.File]::AppendAllText($manifest, '{"schema":1,"cut')
    & $mk
    $kn = Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 5 -Status 'PASS' -Detail 'ok'
    $ln = @([IO.File]::ReadAllLines($manifest))
    & $add 'keep: a line an earlier write left unfinished stays on a line of its own, and the next line starts after it' $false (
        $kn.Status -ceq 'PASS' -and $ln.Count -eq 8 -and $ln[6] -ceq '{"schema":1,"cut' -and $(try { (ConvertFrom-HarnessJson $ln[7])['round'] -eq 5 } catch { $false }))
    # What was kept but cannot be described makes a PASS INCOMPLETE (above); a FAIL stays FAIL, and says so
    & $mk
    $holdingSix = { param([string]$Path) if ($Path -clike '*run6?gone-256.wav') { throw 'the file is in use by another process' }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $keptFail = Invoke-WithModuleStub 'Save-HarnessKeptRender' 'Get-HarnessSha256' $holdingSix { Save-HarnessKeptRender -Keep $keep -Ctx $ctx -Scenario $sc -Round 6 -Status 'FAIL' -Detail 'differs' }
    & $add "keep: a FAIL whose kept file cannot be read stays FAIL, its detail saying what was not read ($($keptFail.Detail))" $true (
        $keptFail.Status -ceq 'FAIL' -and $keptFail.Detail -ceq 'differs; kept, but gone-256.wav could not be read: the file is in use by another process')
    $cases
}

# ---------------------------------------------------------------- plugin states
function Get-StateCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $cid = '5A1B2C3D4E5F60718293A4B5C6D7E8F9'
    $hdr = { param($rename = '""', $name = 'VST3: Fixture Gain (Fixture Audio)', $c = $cid) "<VST `"$name`" `"Fixture Gain.vst3`" 0 $rename 1234567890{$c} `"`"" }
    $vst = { param($body, $h = (& $hdr)) "      BYPASS 0 0 0`n      $h`n        $body`n      >`n      FLOATPOS 0 0 0 0`n      FXID {X}`n" }
    $js = "      BYPASS 0 0 0`n      <JS loudness_meter `"`"`n        0 0 -`n      >`n"
    $track = { param([string]$NameLine, [string]$Chain, [string]$Extra = '') "  <TRACK {G}`n    $NameLine`n    VOLPAN 1 0 -1 -1 1`n$Extra    <FXCHAIN`n      SHOW 0`n$Chain    >`n  >`n" }
    $proj = { param([string[]]$Parts) "<REAPER_PROJECT 0.1 `"7.82/win64`" 1`n  RIPPLE 0`n" + ($Parts -join '') + ">`n" }
    $pick = { param($text, $name, $n) Get-HarnessTemplateFxBlock -Text $text -Track $name -Fx $n }
    # Templates: the n-th FX of the one track of that name
    $t1 = & $proj @((& $track 'NAME Lead' ($js + (& $vst 'B2'))), (& $track 'NAME "Lead vocal"' (& $vst 'LV')))
    $b = & $pick $t1 'Lead' 2
    & $add 'template: FX 2 of the track is taken (FX are counted like REAPER counts them, a JSFX included); an unquoted name is matched' $false ($b.Problem -eq '' -and $b.Lines.Count -eq 3 -and $b.Lines[0] -ceq (& $hdr) -and $b.Lines[1] -ceq 'B2')
    & $add 'template: a quoted track name with a space is matched exactly' $false ((& $pick $t1 'Lead vocal' 1).Lines[1] -ceq 'LV')
    & $add 'template: an FX that is not a VST3 plugin is a problem' $true ((& $pick $t1 'Lead' 1).Problem -ceq "FX 1 of track 'Lead' is a JS block, not a VST3 plugin")
    & $add 'template: an FX number beyond the chain is a problem' $true ((& $pick $t1 'Lead' 3).Problem -ceq "track 'Lead' has 2 FX, not 3")
    & $add 'template: a track name matches whole, case and all' $true ((& $pick $t1 'lead' 1).Problem -ceq "has no track named 'lead'")
    $t2 = & $proj @((& $track 'NAME Lead' (& $vst 'A')), (& $track 'NAME Lead' (& $vst 'B')))
    & $add 'template: two tracks of that name make the state ambiguous: a problem' $true ((& $pick $t2 'Lead' 1).Problem -ceq "has 2 tracks named 'Lead'; the state is ambiguous")
    $t3 = & $proj @((& $track 'NAME Other' (& $vst 'O') "    <ITEM`n      NAME Lead`n      <SOURCE WAVE`n        FILE `"x.wav`"`n      >`n    >`n"))
    & $add 'template: the name of an item on another track is not a track name' $true ((& $pick $t3 'Lead' 1).Problem -ceq "has no track named 'Lead'")
    $t4 = & $proj @((& $track 'NAME Lead' ("      BYPASS 0 0 0`n      <CONTAINER Container `"`"`n" + (& $vst 'INSIDE') + "      >`n" + (& $vst 'AFTER'))))
    & $add 'template: a container counts as one FX; the plugin after it is FX 2, not one inside it' $false ((& $pick $t4 'Lead' 2).Lines[1] -ceq 'AFTER' -and (& $pick $t4 'Lead' 1).Problem -like '*is a CONTAINER block*')
    # State files: exactly one plugin block at the top level (FX chain files have BYPASS, FLOATPOS, FXID, WAK around it)
    $chainFile = "BYPASS 0 0 0`n$(& $hdr)`n  S`n>`nFLOATPOS 0 0 0 0`nFXID {X}`nWAK 0 0`n"
    $sf = Get-HarnessStateFileBlock $chainFile
    & $add 'state file: an FX chain file with one plugin gives its block' $false ($sf.Problem -eq '' -and ($sf.Lines -join '|') -ceq "$(& $hdr)|S|>")
    & $add 'state file: two plugin blocks are a problem' $true ((Get-HarnessStateFileBlock ($chainFile + $chainFile)).Problem -like 'holds 2 plugin blocks at its top level, expected 1*')
    & $add 'state file: the plugin data alone, without its block, is refused' $true ((Get-HarnessStateFileBlock "AAAAQUJDRA==`nRUZHSA==`n").Problem -like 'holds 0 plugin blocks*')
    & $add 'state file: a JSFX block is not a VST3 state' $true ((Get-HarnessStateFileBlock "<JS a.jsfx `"`"`n  0`n>`n").Problem -ceq 'holds a JS block, not a VST3 plugin')
    & $add 'state file: a block that is not closed is a problem' $true ((Get-HarnessStateFileBlock "$(& $hdr)`n  S`n").Problem -ceq 'has a block that is not closed')
    & $add 'state file: a closing line without a block is a problem' $true ((Get-HarnessStateFileBlock ">`n$chainFile").Problem -ceq 'has a ">" without a block')
    # The block header: a custom FX name is emptied (it would change the name REAPER shows); the rest stays
    $h1 = Read-HarnessStateHeader @((& $hdr '"Loud one"'), 'S', '>')
    & $add 'state header: a custom FX name is emptied; name, class ID and the rest of the block are kept' $false ($h1.Problem -eq '' -and $h1.Lines[0] -ceq (& $hdr) -and $h1.Lines[1] -ceq 'S' -and $h1.Name -ceq 'VST3: Fixture Gain (Fixture Audio)' -and $h1.Cid -ceq $cid)
    & $add 'state header: a custom name holding a double quote (REAPER quotes it with '') is emptied too' $false ((Read-HarnessStateHeader @((& $hdr "'say `"hi`"'"), 'S', '>')).Lines[0] -ceq (& $hdr))
    & $add 'state header: a block without a custom name is kept as it is' $false ((Read-HarnessStateHeader @((& $hdr), 'S', '>')).Lines[0] -ceq (& $hdr))
    & $add 'state header: a VST2 block is not a VST3 state' $true ((Read-HarnessStateHeader @((& $hdr '""' 'VST: Old (Vendor)'), 'S', '>')).Problem -like '*not a VST3 plugin block*')
    $info = [pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = $cid }
    & $add 'state header: the block of the plugin described by moduleinfo matches' $false ((Test-HarnessStateHeader -State $h1 -Info $info) -eq '')
    & $add 'state header: the block of another plugin (name) does not match' $true ((Test-HarnessStateHeader -State $h1 -Info ([pscustomobject]@{ Name = 'Fixture Bus'; Vendor = 'Fixture Audio'; Cid = $cid })) -like "the block is of 'VST3: Fixture Gain (Fixture Audio)', the plugin is 'VST3: Fixture Bus (Fixture Audio)'")
    & $add 'state header: a block with another class ID does not match' $true ((Test-HarnessStateHeader -State $h1 -Info ([pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = '0123456789ABCDEF0123456789ABCDEF' })) -like '*class ID*')
    & $add 'state header: the class ID check says where the class came from: the configured class, or moduleinfo.json' $true (
        (Test-HarnessStateHeader -State $h1 -Info ([pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = '0123456789ABCDEF0123456789ABCDEF'; From = 'config' })) -ceq "the block has class ID $cid, the configured class says 0123456789ABCDEF0123456789ABCDEF" -and
        (Test-HarnessStateHeader -State $h1 -Info ([pscustomobject]@{ Name = 'Fixture Gain'; Vendor = 'Fixture Audio'; Cid = '0123456789ABCDEF0123456789ABCDEF'; From = 'moduleinfo' })) -ceq "the block has class ID $cid, moduleinfo.json says 0123456789ABCDEF0123456789ABCDEF")
    $sha = Get-HarnessBlockSha @('a', 'b')
    & $add 'state hash: sha256 of the block lines; any change of a line changes it' $false ($sha -cmatch '^[0-9a-f]{64}$' -and $sha -ceq (Get-HarnessBlockSha @('a', 'b')) -and $sha -cne (Get-HarnessBlockSha @('a', 'c')))
    # The states of the fixture configuration
    $configFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $kinds = (Import-HarnessExtensions (Read-HarnessConfigExtensions $configFile)).Kinds
    $read = { param([scriptblock]$Edit = { param($c) }) $c = Read-HarnessConfig -Path $configFile -Kinds $kinds; & $Edit $c; Read-HarnessStates -Config $c }
    $st = & $read
    & $add 'states: the fixture template block (track Lead, FX 1) and the state file block (custom name emptied) are read, each with a 12-digit hash' $false (
        (@($st.get_Keys()) -join ',') -ceq 'gain@quiet,gain@loud' -and $st['gain@quiet'].Lines[1] -ceq 'FAKESTATE VHJpbT0wLjI1Ow==' -and $st['gain@loud'].Lines[0] -ceq (& $hdr) -and
        $st['gain@loud'].Lines[1] -ceq 'FAKESTATE VHJpbT0xOw==' -and $st['gain@quiet'].Sha -cmatch '^[0-9a-f]{12}$' -and $st['gain@quiet'].Sha -cne $st['gain@loud'].Sha -and $st['gain@loud'].Cid -ceq $cid)
    & $add 'states: a template state keeps the name of the track it came from (the learn project names its track so); a state file has none' $false (
        $st['gain@quiet'].Track -ceq 'Lead' -and $st['gain@loud'].Track -ceq '')
    $msg = { param([scriptblock]$Edit) try { $null = & $read $Edit; '' } catch { $_.Exception.Message } }
    $out = & $msg { param($c) $c.Plugins['gain'].States['quiet'].Template = '../config.json' }
    & $add "states: a path outside the configuration's directory is a usage error ($out)" $true ($out -like 'USAGE: states: *plugins.gain.states.quiet*')
    $out = & $msg { param($c) $c.Plugins['gain'].States['loud'].StateFile = 'states/none.RfxChain' }
    & $add "states: a missing file is a usage error ($out)" $true ($out -like 'USAGE: states: *plugins.gain.states.loud*')
    $out = & $msg { param($c) $c.Plugins['gain'].States['quiet'].Track = 'Nobody'; $c.Plugins['gain'].States['loud'].StateFile = 'states/template.rpp' }
    & $add "states: every problem is listed at once; a problem names file, track and FX number, never the content ($out)" $true (
        $out -like "USAGE: states: 2 problem(s): *template.rpp has no track named 'Nobody'*template.rpp holds 0 plugin blocks*" -and $out -notmatch 'FAKESTATE|Lead backup')
    # A state file that is there but cannot be read (held open by another program without sharing)
    $held = Join-Path $Tmp 'held-states'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $held 'states')
    foreach ($f in 'template.rpp', 'loud.RfxChain') { Copy-Item -LiteralPath (Join-Path $RepoRoot "tests/fixtures/states/$f") -Destination (Join-Path $held 'states') }
    $lock = [IO.File]::Open((Join-Path $held 'states/loud.RfxChain'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { $out = & $msg { param($c) $c.ConfigDir = $held } } finally { $lock.Dispose() }
    & $add "states: a file that cannot be read is a usage error naming the file only, not the path the exception text holds ($out)" $true (
        $out -ceq 'USAGE: states: 1 problem(s): plugins.gain.states.loud: loud.RfxChain cannot be read (IOException)')
    $gainInfo = Read-HarnessModuleInfo (Join-Path $RepoRoot 'tests/fixtures/plugins/Fixture Gain.vst3')
    $busInfo = Read-HarnessModuleInfo (Join-Path $RepoRoot 'tests/fixtures/plugins/Fixture Bus.vst3')
    & $add 'states: blocks of the plugin they are configured for pass the identity check' $false ($(try { Assert-HarnessStateIdentity -States $st -Infos ([ordered]@{ gain = $gainInfo; bus = $busInfo }); $true } catch { $false }))
    & $add 'states: a block of another plugin is a usage error naming the state' $true (Test-Usage { Assert-HarnessStateIdentity -States $st -Infos ([ordered]@{ gain = $busInfo }) } '*plugins.gain.states.quiet: the block is of*plugins.gain.states.loud*')
    & $add 'states: a plugin the preflight could not read is left to the preflight' $false ($(try { Assert-HarnessStateIdentity -States $st -Infos ([ordered]@{ bus = $busInfo }); $true } catch { $false }))
    $cases
}

# ---------------------------------------------------------------- extensions
function Get-ExtensionCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $dir = Join-Path $Tmp 'ext-config'
    $null = New-Item -ItemType Directory -Path (Join-Path $dir 'ext')
    $outside = Join-Path $Tmp 'ext-outside'
    $null = New-Item -ItemType Directory -Path $outside
    Set-Content -LiteralPath (Join-Path $outside 'evil.psm1') -Value 'Set-StrictMode -Version Latest'
    $link = Join-Path $dir 'ext\linked'
    New-DirLink $link $outside
    try {
        Set-Content -LiteralPath (Join-Path $dir 'ext\ok.lua') -Value "-- harness-steps: ok_step`nreturn {}"
        $res = { param($rel) Resolve-HarnessExtensionPath -ConfigDir $dir -Relative $rel }
        & $add 'extension path: a file inside the configuration directory resolves to its real path' $false ((& $res 'ext/ok.lua') -ceq (Join-Path $dir 'ext\ok.lua'))
        & $add 'extension path: an absolute path is a usage error' $true (Test-Usage { & $res (Join-Path $outside 'evil.psm1') } '*must be relative*')
        & $add 'extension path: a drive-relative path is a usage error' $true (Test-Usage { & $res 'C:evil.psm1' } '*must be relative*')
        & $add 'extension path: .. leading out of the directory is a usage error' $true (Test-Usage { & $res '../ext-outside/evil.psm1' } '*leaves the directory*')
        & $add 'extension path: a junction inside the directory pointing out of it is a usage error (real paths compared)' $true (Test-Usage { & $res 'ext/linked/evil.psm1' } '*leaves the directory*')
        & $add 'extension path: a missing file is a usage error' $true (Test-Usage { & $res 'ext/none.psm1' } '*not found*')
    } finally { Remove-DirLink $link }
    $luaFile = { param($name, $body) $p = Join-Path $dir "ext\$name"; Set-Content -LiteralPath $p -Value $body; $p }
    & $add 'Lua steps: the harness-steps line names the steps' $false (((Get-HarnessLuaSteps (& $luaFile 'two.lua' "-- comment`n-- harness-steps: a_one, b2`nreturn {}")) -join ',') -ceq 'a_one,b2')
    & $add 'Lua steps: no harness-steps line is a usage error' $true (Test-Usage { Get-HarnessLuaSteps (& $luaFile 'none.lua' 'return {}') } '*harness-steps*')
    & $add 'Lua steps: a step name outside the pattern is a usage error' $true (Test-Usage { Get-HarnessLuaSteps (& $luaFile 'bad.lua' '-- harness-steps: Bad-Name') } '*step name*')
    $valid = { @{ Name = 'demo'; Kinds = @{ 'demo-kind' = @{ Validate = { }; Run = { } } } } }
    $reg = { param($r, [string[]]$Taken = @('render'), [string[]]$Names = @()) @(Test-HarnessRegistration -Registration $r -Source 'x.psm1' -Taken $Taken -TakenNames $Names) }
    & $add 'registration: a valid registration has no problems' $false ((& $reg (& $valid)).Count -eq 0 -and (& $reg @{ Name = 'pre'; Preflight = { } }).Count -eq 0)
    & $add 'registration: kinds named keys and values are two kinds, not the members of the Kinds table' $false ((& $reg @{ Name = 'odd'; Kinds = @{ keys = @{ Validate = { }; Run = { } }; values = @{ Validate = { }; Run = { } } } }).Count -eq 0)
    $badRegs = @(
        @{ L = 'not a hashtable'; R = 'text'; M = 'must return a hashtable' }
        @{ L = 'an unknown key'; R = ((& $valid) + @{ Extra = 1 }); M = "unknown key 'Extra'" }
        @{ L = 'a name outside the pattern'; R = @{ Name = 'Demo'; Preflight = { } }; M = 'Name must match' }
        @{ L = 'neither kinds nor preflight'; R = @{ Name = 'demo' }; M = 'neither Kinds nor Preflight' }
        @{ L = 'a built-in kind name'; R = @{ Name = 'demo'; Kinds = @{ render = @{ Validate = { }; Run = { } } } }; M = "kind 'render' is already defined" }
        @{ L = 'a kind without Run'; R = @{ Name = 'demo'; Kinds = @{ 'demo-kind' = @{ Validate = { } } } }; M = 'needs Run' }
        @{ L = 'a Run that is not a script block'; R = @{ Name = 'demo'; Kinds = @{ 'demo-kind' = @{ Validate = { }; Run = 'x' } } }; M = 'needs Run' }
        @{ L = 'a Preflight that is not a script block'; R = @{ Name = 'demo'; Preflight = 'x' }; M = 'Preflight must be a script block' }
    )
    foreach ($b in $badRegs) { & $add "registration: $($b.L) is a problem" $true (@((& $reg $b.R) -match [regex]::Escape($b.M)).Count -gt 0) }
    foreach ($rk in 'learn', 'internal', 'params', 'classes') {
        & $add "registration: the kind '$rk' of rows the harness writes itself is a problem, also when not in the taken list" $true (
            @((& $reg @{ Name = 'demo'; Kinds = @{ $rk = @{ Validate = { }; Run = { } } } } @()) -match [regex]::Escape("kind '$rk' is the kind of rows the harness writes itself")).Count -eq 1)
    }
    & $add 'registration: an extension name registered before is a problem' $true (@((& $reg (& $valid) @('render') @('demo')) -match 'already registered').Count -eq 1)
    # Whole imports from small configurations
    $import = {
        param([string[]]$Modules = @(), [string[]]$Lua = @())
        Import-HarnessExtensions ([pscustomobject]@{ Modules = $Modules; Lua = $Lua; ConfigDir = $dir })
    }
    Set-Content -LiteralPath (Join-Path $dir 'ext\NoRegister.psm1') -Value "Set-StrictMode -Version Latest`nfunction Get-Nothing { }`nExport-ModuleMember -Function Get-Nothing"
    Set-Content -LiteralPath (Join-Path $dir 'ext\Guard.psm1') -Value 'Set-StrictMode -Version Latest'
    Set-Content -LiteralPath (Join-Path $dir 'ext\Throws.psm1') -Value "Set-StrictMode -Version Latest`nfunction Register-HarnessExtension { throw 'no' }`nExport-ModuleMember -Function Register-HarnessExtension"
    Set-Content -LiteralPath (Join-Path $dir 'ext\Clash.psm1') -Value "Set-StrictMode -Version Latest`nfunction Register-HarnessExtension { @{ Name = 'clash'; Kinds = @{ 'fixture-count' = @{ Validate = { }; Run = { } } } } }`nExport-ModuleMember -Function Register-HarnessExtension"
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'tests/fixtures/ext/FixtureExtension.psm1') -Destination (Join-Path $dir 'ext\FixtureExtension.psm1')
    & $add 'import: a module that does not export Register-HarnessExtension is a usage error' $true (Test-Usage { & $import @('ext/NoRegister.psm1') } '*does not export Register-HarnessExtension*')
    & $add "import: a module with the name of one of the harness's own modules is a usage error" $true (Test-Usage { & $import @('ext/Guard.psm1') } "*harness's own modules*")
    & $add 'import: a registration function that throws is a usage error' $true (Test-Usage { & $import @('ext/Throws.psm1') } '*threw*')
    & $add 'import: two extensions registering the same kind is a usage error' $true (Test-Usage { & $import @('ext/FixtureExtension.psm1', 'ext/Clash.psm1') } "*kind 'fixture-count' is already defined*")
    & $add 'import: a Lua step with a built-in name is a usage error' $true (Test-Usage { & $import @() @((Split-Path -Leaf (& $luaFile 'learn.lua' '-- harness-steps: learn')) | ForEach-Object { "ext/$_" }) } "*Lua step 'learn'*already defined*")
    # Every step of the driver and every module of the harness is taken, not just the one named above
    $driverSteps = @([regex]::Matches([IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua')), '(?m)^function steps\.(\w+)\(') | ForEach-Object { $_.Groups[1].Value })
    $stepsLet = @(foreach ($builtIn in $driverSteps) {
            $leaf = Split-Path -Leaf (& $luaFile "taken-$builtIn.lua" "-- harness-steps: $builtIn")
            if (-not (Test-Usage { & $import @() @("ext/$leaf") } "*Lua step '$builtIn'*already defined*")) { $builtIn }
        })
    & $add "import: every step of the driver is taken ($($driverSteps -join ', '); let through: $($stepsLet -join ', '))" $true ($driverSteps.Count -ge 7 -and $stepsLet.Count -eq 0)
    $ownNames = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1' | ForEach-Object { $_.BaseName })
    $modulesLet = @(foreach ($own in $ownNames) {
            Set-Content -LiteralPath (Join-Path $dir "ext\$own.psm1") -Value 'Set-StrictMode -Version Latest'
            if (-not (Test-Usage { & $import @("ext/$own.psm1") } "*harness's own modules*")) { $own }
        })
    & $add "import: every module of the harness is taken ($($ownNames.Count) of them; let through: $($modulesLet -join ', '))" $true ($ownNames.Count -ge 15 -and $modulesLet.Count -eq 0)
    $null = & $luaFile 'dup.lua' '-- harness-steps: ok_step'
    & $add 'import: two Lua files declaring the same step is a usage error' $true (Test-Usage { & $import @() @('ext/ok.lua', 'ext/dup.lua') } "*Lua step 'ok_step'*already defined*")
    $good = & $import @('ext/FixtureExtension.psm1') @('ext/ok.lua')
    & $add 'import: the fixture extension and a Lua file give the kind, the preflight, the step and the real Lua path' $false ($good.Kinds.ContainsKey('fixture-count') -and $good.Kinds['fixture-count'].Extension -ceq 'fixture' -and $good.Preflight.Count -eq 1 -and ($good.LuaSteps -join ',') -ceq 'ok_step' -and $good.Lua[0] -ceq (Join-Path $dir 'ext\ok.lua'))
    # The Lua driver checks the same at run time: a step an extension file returns that it did not declare, or that
    # the driver already has, makes the job fail (the stand-in cannot run Lua; this checks the driver's text)
    $driver = [IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua'))
    & $add 'Lua driver: it loads the extension files of the job and refuses a step name that is already taken' $false ($driver -match 'extensions' -and $driver -match 'already')
    $cases
}

# ---------------------------------------------------------------- the worked example
# examples/scvb is what docs/INTEGRATING.md walks plugin projects through, and docs/validation records its rows, so
# it is read here as a run reads it, without REAPER: its extension registers, the configuration validates with the
# rows the notes count, and the five states come out of the template, each the plugin it is meant for and from the
# track the routing layout names the same way. The preflight check itself is not run: its answer depends on what
# else runs on the machine.
function Get-ExampleCases([string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $exampleFile = Join-Path $RepoRoot 'examples/scvb/reaper-harness.json'
    $exampleExt = Import-HarnessExtensions (Read-HarnessConfigExtensions $exampleFile)
    & $add 'example: the SCVB preflight module registers one preflight check and no kinds' $false (($exampleExt.Modules -join ',') -ceq 'scvb-preflight' -and $exampleExt.Preflight.Count -eq 1 -and $exampleExt.Kinds.get_Count() -eq 0)
    $exampleConf = Read-HarnessConfig -Path $exampleFile -Kinds $exampleExt.Kinds # a problem is a usage error, which fails the group
    & $add 'example: the SCVB configuration validates, with the 47 scenario rows and 2 negative cases its validation notes count' $false ($exampleConf.Scenarios.Count -eq 47 -and $exampleConf.Negative.Count -eq 2)
    $exampleStates = Read-HarnessStates -Config $exampleConf
    $wantStates = [ordered]@{
        'input@ch1'       = @('VST3: SCVB Input (Synchain)', 'ABCDEF019182FAEB536E636853637669', 'Vox 1')
        'input@ch2'       = @('VST3: SCVB Input (Synchain)', 'ABCDEF019182FAEB536E636853637669', 'Vox 2')
        'input@ch3'       = @('VST3: SCVB Input (Synchain)', 'ABCDEF019182FAEB536E636853637669', 'Vox 3')
        'output@group-8'  = @('VST3: SCVB Output (Synchain)', 'ABCDEF019182FAEB536E63685363766F', 'Bus')
        'monitor@group-8' = @('VST3: SCVB Monitor (Synchain)', 'ABCDEF019182FAEB536E63685363766D', 'Bus')
    }
    $stateKeys = @($exampleStates.get_Keys())
    $wrongStates = @($wantStates.get_Keys() | Where-Object { -not $exampleStates.Contains($_) -or $exampleStates[$_].Name -cne $wantStates[$_][0] -or $exampleStates[$_].Cid -cne $wantStates[$_][1] -or $exampleStates[$_].Track -cne $wantStates[$_][2] })
    & $add 'example: the five states come out of routing-template.rpp, each block the plugin it is configured for, from its track' $false (($stateKeys -join ',') -ceq (@($wantStates.get_Keys()) -join ',') -and $wrongStates.Count -eq 0)
    $routingNames = @($exampleConf.Layouts['routing'].Tracks | ForEach-Object { $_.Name })
    & $add 'example: the routing layout names its tracks as the template does' $false (($routingNames -join ',') -ceq 'Bus,Vox 1,Vox 2,Vox 3')
    $againRows = @($exampleConf.Scenarios | Where-Object { $_.id -ceq 'routing-repeat' })
    & $add 'example: the repeat of the routing layout only reports its vocal stems and still judges the master by its level' $false (
        $againRows.Count -eq 1 -and $againRows[0].compare.Kind -ceq 'repeat' -and $againRows[0].maxDiffDb -eq 12 -and
        (@($againRows[0].rmsChangeDb.get_Values() | ForEach-Object { "$($_.Key) $($_.Min) $($_.Max)" }) -join ',') -ceq 'L -0.5 0.5,R -0.5 0.5' -and
        (@($againRows[0].stems | ForEach-Object { "$($_.Track)=$($_.Criteria.maxDiffDb)" }) -join ',') -ceq 'Vox 1=report,Vox 2=report,Vox 3=report')
    $fsvFile = Join-Path $RepoRoot 'examples/file-source-variants/reaper-harness.json'
    $fsvText = [IO.File]::ReadAllText($fsvFile)
    $fsvConf = Read-HarnessConfig -Path $fsvFile # a problem is a usage error, which fails the group
    $fsvRows = @($fsvConf.Scenarios)
    $fsvVariants = @($fsvRows | Where-Object { $_.baseId -ceq 'verb' })
    & $add "example: the file-source configuration validates: one plugin on a track that plays a file, five variants compared with dry and their residual reported, a reported repeat, a render with a tail, none of them may be silent ($(@($fsvRows | ForEach-Object { $_.id }) -join ', '))" $false (
        @($fsvConf.Plugins.get_Keys()).Count -eq 1 -and $fsvConf.Layouts['voice'].Tracks[0].File -ceq 'sources/voice.wav' -and $fsvVariants.Count -eq 5 -and
        @($fsvVariants | Where-Object { $_.compare.Kind -cne 'dry' -or $_.maxDiffDb -cne 'report' }).Count -eq 0 -and
        @($fsvRows | Where-Object { $_.compare.Kind -ceq 'repeat' -and $_.maxDiffDb -ceq 'report' }).Count -eq 1 -and @($fsvRows | Where-Object { $_.tailFrames -eq 144000 }).Count -eq 1 -and
        @($fsvRows | Where-Object { -not $_.notSilent }).Count -eq 0)
    $fsvSchemaOk = try { Test-Json -Json $fsvText -Schema ([IO.File]::ReadAllText((Join-Path $RepoRoot 'schema/config.schema.json'))) -ErrorAction Stop } catch { $false }
    & $add 'example: the file-source configuration names a placeholder plugin and no local path, and the schema accepts it' $false (
        $fsvText -cmatch '"bundle": "My Reverb\.vst3"' -and $fsvText -cnotmatch '[A-Za-z]:[\\/]' -and $fsvSchemaOk)
    # A test build with probe variables: two recordings, each a layout with its own scenario and script, a shifted script as a variant
    $probeFile = Join-Path $RepoRoot 'examples/plugin-probe/reaper-harness.json'
    $probeText = [IO.File]::ReadAllText($probeFile)
    $probeConf = Read-HarnessConfig -Path $probeFile # a problem is a usage error, which fails the group
    $probeRows = @($probeConf.Scenarios)
    $scriptOf = { param([string]$RowId) $row = @($probeRows | Where-Object { $_.id -ceq $RowId })[0]; ($row -and $row.probe) ? $row.probe['EXAMPLE_PROBE_SCRIPT'].File : '' }
    $tb = $probeConf.Plugins['tb']
    $probeIds = 'take1-1x-as-written,take1-1x-shifted,take1-online-as-written,take1-online-shifted,take2-1x-as-written,take2-1x-shifted,take2-online-as-written,take2-online-shifted,counts'
    & $add "example: the probe configuration validates: one plugin with two probe variables and a report variable, two recordings with their scenarios, variants and legs ($(@($probeRows | ForEach-Object { $_.id }) -join ','))" $false (
        @($probeConf.Plugins.get_Keys()).Count -eq 1 -and (@($tb.Probe.get_Keys()) -join ',') -ceq 'EXAMPLE_PROBE_SCRIPT,EXAMPLE_PROBE_OUT' -and $tb.Report.Env -ceq 'EXAMPLE_PROBE_JSON' -and
        (@($probeRows | ForEach-Object { $_.id }) -join ',') -ceq $probeIds -and $probeConf.Limits.renderTimeoutSec -eq 600)
    & $add 'example: each recording and variant has its own script; every probe scenario compares with none and asks for at least one file; counts has no probe' $false (
        (& $scriptOf 'take1-1x-shifted') -ceq 'probe/take1-shifted.json' -and (& $scriptOf 'take1-online-as-written') -ceq 'probe/take1.json' -and (& $scriptOf 'take2-1x-as-written') -ceq 'probe/take2.json' -and
        (& $scriptOf 'take2-online-shifted') -ceq 'probe/take2-shifted.json' -and @($probeRows | Where-Object { $_.probe -and ($_.compare.Kind -cne 'none' -or $_.probe['EXAMPLE_PROBE_OUT'].Min -ne 1 -or $_.host.InformOfflineState) }).Count -eq 0 -and
        @($probeRows | Where-Object { $_.probe }).Count -eq 8 -and $null -eq @($probeRows | Where-Object { $_.id -ceq 'counts' })[0].probe)
    $probeSchemaOk = try { Test-Json -Json $probeText -Schema ([IO.File]::ReadAllText((Join-Path $RepoRoot 'schema/config.schema.json'))) -ErrorAction Stop } catch { $false }
    & $add 'example: the probe configuration names placeholders only and no local path, and the schema accepts it' $false (
        $probeText -cmatch '"bundle": "My Probe Test Build\.vst3"' -and $probeText -cnotmatch '[A-Za-z]:[\\/]' -and $probeSchemaOk)
    $lunaFile = Join-Path $RepoRoot 'examples/luna-preview/luna.json'
    $lunaConf = Read-HarnessLunaConfig $lunaFile # a problem is a usage error, which fails the group
    & $add 'example: the LUNA preview configuration validates, with placeholders for its plugins and no local path' $false (
        (@($lunaConf.Checks | ForEach-Object Id) -join ',') -ceq 'verb-changes,gain-null,both-changes' -and -not @($lunaConf.Plugins.get_Values() | Where-Object { $_.LunaId -cnotlike 'com.my-company.*' -or $_.Bundle -cnotlike 'My *' }) -and [IO.File]::ReadAllText($lunaFile) -cnotmatch '[A-Za-z]:[\\/]')
    $cases
}

# ---------------------------------------------------------------- transport states
function Get-TransportCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    # A state as the configuration gives it, and what the driver reports for it: by default armed, monitoring on,
    # stopped, a stereo feed with different channels in each of 10 blocks
    $state = {
        param([hashtable]$Expect, [string]$Transport = 'stop', [bool]$Arm = $true, [string]$Monitor = 'on')
        $x = ($null -eq $Expect) ? $null : [pscustomobject]@{ Called = $Expect['called']; Input = $Expect['input']; Channels = $Expect['channels']; Monitoring = $Expect['monitoring'] }
        [pscustomobject]@{ Name = 's'; Transport = $Transport; Arm = $Arm; Monitor = $Monitor; Samples = 4800; Windows = $null; Report = [ordered]@{}; Expect = $x }
    }
    $row = {
        param([hashtable]$Set = @{})
        $v = [ordered]@{ clock = 10; clock_samples = 5120; blocks = 10; samples = 5120; silent = 0; signal = 10; left = 10; right = 10; equal = 0; fed = 10; fed_samples = 5120; playstate = 0; arm = 1; monitor = 1; monitoring = 1 }
        foreach ($k in $Set.get_Keys()) { $v[$k] = $Set[$k] }
        [pscustomobject]$v
    }
    $judge = { param($Expect, [hashtable]$Set = @{}, [string]$Transport = 'stop', [bool]$Arm = $true, [string]$Monitor = 'on') Test-HarnessTransportState -State (& $state $Expect $Transport $Arm $Monitor) -Row (& $row $Set) }
    $quiet = @{ silent = 10; signal = 0; left = 0; right = 0 }
    $idle = @{ blocks = 0; samples = 0; silent = 0; signal = 0; left = 0; right = 0 }
    $ok = & $judge @{ called = $true; input = 'signal'; channels = 'different'; monitoring = $true }
    & $add "transport: armed, monitoring on, a stereo feed in every block: PASS, and the line says what was seen ($($ok.Line))" $false (
        $ok.Status -ceq 'PASS' -and $ok.Line -ceq 's: blocks=10/10 silent=0 signal=10 left=10 right=10 same=0 transport=stop monitoring=1' -and @($ok.Problems).Count -eq 0)
    $fails = @(
        @{ L = 'called, and the chain ran in no block'; X = @{ called = $true }; S = $idle; W = 'not called (0 blocks while the device ran 10)' }
        @{ L = 'not called, and the chain ran'; X = @{ called = $false }; S = @{ blocks = 3 }; W = 'called in 3 blocks' }
        @{ L = 'silent, with signal in some blocks'; X = @{ input = 'silent' }; S = @{ silent = 8; signal = 2; left = 2; right = 2 }; W = 'signal in 2 of 10 blocks' }
        @{ L = 'a signal, with a silent block'; X = @{ input = 'signal' }; S = @{ silent = 1; signal = 9; left = 9; right = 9 }; W = 'silent in 1 of 10 blocks' }
        @{ L = 'an input expected of a chain that never ran'; X = @{ input = 'silent' }; S = $idle; W = 'not called, so it has no input' }
        @{ L = 'left only, with signal on the right'; X = @{ channels = 'left' }; S = @{ right = 3 }; W = 'signal on the right in 3 of 10 blocks' }
        @{ L = 'left only, the left missing in some blocks'; X = @{ channels = 'left' }; S = @{ left = 7; right = 0 }; W = 'no signal on the left in 3 of 10 blocks with signal' }
        @{ L = 'left only, no signal at all'; X = @{ channels = 'left' }; S = $quiet; W = 'no signal' }
        @{ L = 'the same on both, differing in some blocks'; X = @{ channels = 'same' }; S = @{ equal = 8 }; W = 'left and right differ in 2 of 10 blocks with signal' }
        @{ L = 'the same on both, no signal'; X = @{ channels = 'same' }; S = $quiet; W = 'no signal' }
        @{ L = 'different, the left missing in a block'; X = @{ channels = 'different' }; S = @{ left = 9 }; W = 'no signal on the left in 1 of 10 blocks with signal' }
        @{ L = 'different, the right missing in a block'; X = @{ channels = 'different' }; S = @{ right = 9 }; W = 'no signal on the right in 1 of 10 blocks with signal' }
        @{ L = 'different, the same on both in a block'; X = @{ channels = 'different' }; S = @{ equal = 1 }; W = 'left and right are the same in 1 of 10 blocks with signal' }
        @{ L = 'different, no signal'; X = @{ channels = 'different' }; S = $quiet; W = 'no signal' }
        @{ L = 'monitoring expected, and not in effect'; X = @{ monitoring = $true }; S = @{ monitoring = 0 }; W = 'monitoring in effect reads 0, expected 1' }
        @{ L = 'no monitoring expected, and in effect'; X = @{ monitoring = $false }; S = @{}; W = 'monitoring in effect reads 1, expected 0' }
    )
    foreach ($c in $fails) {
        $j = & $judge $c.X $c.S
        & $add "transport: $($c.L) is FAIL: $($c.W) ($($j.Line))" $true ($j.Status -ceq 'FAIL' -and $j.Line.EndsWith("; failed: $($c.W)", [StringComparison]::Ordinal) -and (@($j.Problems) -join '|') -ceq $c.W)
    }
    $passes = @(
        @{ L = 'called false, and the chain never ran'; X = @{ called = $false }; S = $idle }
        @{ L = 'called, silent in every block, no monitoring'; X = @{ called = $true; input = 'silent'; monitoring = $false }; S = $quiet + @{ monitoring = 0 } }
        @{ L = 'left only'; X = @{ channels = 'left' }; S = @{ right = 0 } }
        @{ L = 'a signal, the same on both'; X = @{ input = 'signal'; channels = 'same' }; S = @{ equal = 10 } }
    )
    foreach ($c in $passes) {
        $j = & $judge $c.X $c.S
        & $add "transport: $($c.L) is PASS ($($j.Line))" $false ($j.Status -ceq 'PASS' -and @($j.Problems).Count -eq 0 -and $j.Line -cnotmatch 'failed|no evidence')
    }
    $two = & $judge @{ called = $true; input = 'signal'; monitoring = $true } ($idle + @{ monitoring = 0 })
    & $add "transport: every failed criterion is listed in order; a chain that never ran is not blamed for its input as well ($($two.Line))" $true (
        $two.Status -ceq 'FAIL' -and $two.Line.EndsWith('; failed: not called (0 blocks while the device ran 10); monitoring in effect reads 0, expected 1', [StringComparison]::Ordinal))
    # Numbers that describe another state than the one asked for are no evidence: INCOMPLETE, even where the expectation fails
    $gaps = @(
        @{ L = 'a device that ran less than the window'; S = @{ clock_samples = 4000 }; W = 'the device ran 4000 of 4800 samples' }
        @{ L = 'the transport reading play when stop was asked for'; S = @{ playstate = 1 }; W = 'the transport reads play, expected stop' }
        @{ L = 'the transport reading the record bit'; S = @{ playstate = 5 }; W = 'the transport reads 5, expected stop' }
        @{ L = 'arm reading off'; S = @{ arm = 0 }; W = 'arm reads 0, expected 1' }
        @{ L = 'the monitoring mode reading auto when on was asked for'; S = @{ monitor = 2 }; W = 'monitoring mode reads 2, expected 1' }
    )
    foreach ($c in $gaps) {
        $j = & $judge @{ called = $false } $c.S
        & $add "transport: $($c.L) is INCOMPLETE, not FAIL ($($j.Line))" $true ($j.Status -ceq 'INCOMPLETE' -and $j.Line.EndsWith("; no evidence: $($c.W)", [StringComparison]::Ordinal))
    }
    $unseen = Test-HarnessTransportState -State (& $state @{ called = $true }) -Row $null
    & $add 'transport: a state the driver did not report is INCOMPLETE (not observed)' $true ($unseen.Status -ceq 'INCOMPLETE' -and $unseen.Line -ceq 's: not observed')
    # The feed in the window of an armed state: a silent input proves nothing when the feed played nothing
    $feedIdle = @{ fed = 0; fed_samples = 0; silent = 10; signal = 0; left = 0; right = 0 }
    $noFeedBlocks = '; no evidence: the feed played no block in the window although the track is armed'
    $idleSilent = Test-HarnessTransportState -State (& $state @{ input = 'silent' }) -Row (& $row $feedIdle) -HasFeed
    & $add "transport: armed with a feed that played nothing is INCOMPLETE, even where 'silent' holds ($($idleSilent.Line))" $true ($idleSilent.Status -ceq 'INCOMPLETE' -and $idleSilent.Line.EndsWith($noFeedBlocks, [StringComparison]::Ordinal))
    $idleRecorded = Test-HarnessTransportState -State (& $state $null) -Row (& $row $feedIdle) -HasFeed
    & $add 'transport: armed with a feed that played nothing is INCOMPLETE in a state without expectations too' $true ($idleRecorded.Status -ceq 'INCOMPLETE' -and $idleRecorded.Line.EndsWith($noFeedBlocks, [StringComparison]::Ordinal))
    $emptyCalls = Test-HarnessTransportState -State (& $state @{ input = 'silent' }) -Row (& $row @{ fed = 3; fed_samples = 0; silent = 10; signal = 0; left = 0; right = 0 }) -HasFeed
    & $add 'transport: armed with a feed that was called without samples is INCOMPLETE' $true ($emptyCalls.Status -ceq 'INCOMPLETE' -and $emptyCalls.Line.EndsWith($noFeedBlocks, [StringComparison]::Ordinal))
    & $add 'transport: armed with a feed that played is judged as usual' $false ((Test-HarnessTransportState -State (& $state @{ input = 'silent' }) -Row (& $row @{ silent = 10; signal = 0; left = 0; right = 0 }) -HasFeed).Status -ceq 'PASS')
    & $add 'transport: not armed, the feed is not expected to play' $false ((Test-HarnessTransportState -State (& $state @{ called = $true } 'stop' $false 'off') -Row (& $row @{ fed = 0; fed_samples = 0; arm = 0; monitor = 0 }) -HasFeed).Status -ceq 'PASS')
    & $add 'transport: armed in a scenario without a feed, nothing is expected to play' $false ((Test-HarnessTransportState -State (& $state @{ input = 'silent' }) -Row (& $row $feedIdle)).Status -ceq 'PASS')
    $rec = & $judge $null $idle
    & $add 'transport: a state without expectations is recorded, never judged' $false ($rec.Status -ceq 'recorded' -and @($rec.Problems).Count -eq 0 -and $rec.Line -cnotmatch 'failed')
    & $add 'transport: paused, playing, auto monitoring and unarmed read back as asked' $false (
        (& $judge @{ called = $true } @{ playstate = 2 } 'pause').Status -ceq 'PASS' -and (& $judge @{ called = $true } @{ playstate = 1 } 'play').Status -ceq 'PASS' -and
        (& $judge @{ called = $true } @{ monitor = 2 } 'stop' $true 'auto').Status -ceq 'PASS' -and (& $judge @{ called = $true } @{ arm = 0; monitor = 0 } 'stop' $false 'off').Status -ceq 'PASS')
    # The numbers as the driver writes them
    $facts = @{}
    foreach ($k in 'clock', 'clock_samples', 'blocks', 'samples', 'silent', 'signal', 'left', 'right', 'equal', 'fed', 'fed_samples', 'playstate', 'arm', 'monitor', 'monitoring') { $facts["st2_$k"] = '7.0' }
    $r2 = Read-HarnessTransportRow $facts 2
    & $add 'transport: the numbers of state n are read from st<n>_ (Lua may write whole numbers as 7.0)' $false ($null -ne $r2 -and $r2.blocks -eq 7 -and $r2.monitoring -eq 7 -and $null -eq (Read-HarnessTransportRow $facts 1))
    foreach ($badValue in $null, 'seven', 'NaN', 'inf', '-nan(ind)') {
        $f2 = $facts.Clone()
        if ($null -eq $badValue) { $f2.Remove('st2_equal') } else { $f2['st2_equal'] = $badValue }
        $rowRead = try { Read-HarnessTransportRow $f2 2 } catch { "threw: $($_.Exception.Message)" }
        & $add "transport: a state with a number $(($null -eq $badValue) ? 'missing' : "reading '$badValue'") is not observed" $true ($null -eq $rowRead)
    }
    foreach ($fedField in 'fed', 'fed_samples') {
        $f3 = $facts.Clone(); $f3.Remove("st2_$fedField")
        & $add "transport: a state without $fedField is not observed" $true ($null -eq (Read-HarnessTransportRow $f3 2))
    }
    # The setup the driver reports
    $idents = @{ 'harness-block-probe' = 'reaper-harness/harness-block-probe.jsfx'; 'harness-feed' = 'reaper-harness/harness-feed.jsfx' }
    $fed = [pscustomobject]@{ sr = 48000; states = @([pscustomobject]@{ Arm = $false }, [pscustomobject]@{ Arm = $true }); feed = [pscustomobject]@{ FileChannels = 2 } }
    $setup = {
        param([hashtable]$Set = @{}, [string[]]$Drop = @(), $Scen = $fed)
        $f = @{ probe_ident = $idents['harness-block-probe']; probe_idx = '0'; probe_fx_count = '3'; clock_ident = $idents['harness-block-probe']; record_path = 'ok'; states_done = '2'
            feed_ident = $idents['harness-feed']; feed_handle = '1'; feed_channels = '2'; feed_rate = '48000' }
        foreach ($k in $Set.get_Keys()) { $f[$k] = $Set[$k] }
        foreach ($k in $Drop) { $f.Remove($k) }
        @(Test-HarnessTransportSetup -Facts $f -Scenario $Scen -Idents $idents -FxCount 2)
    }
    & $add 'transport setup: the probes of the harness first in the chain and on the clock, the record path, every state, the feed opened at the rate: no problem' $false ((& $setup).Count -eq 0)
    $setupBad = @(
        @{ L = 'a probe that is not the copy of the harness'; S = @{ probe_ident = 'other/probe.jsfx' }; W = "not the harness's own first in its chain" }
        @{ L = 'the probe not first in the chain'; S = @{ probe_idx = '1' }; W = "not the harness's own first in its chain" }
        @{ L = 'a chain that does not hold the probe'; S = @{ probe_fx_count = '2' }; W = 'the tested track has 2 FX with the probe, expected 3' }
        @{ L = 'a clock track without the probe'; S = @{ clock_ident = '' }; W = 'the clock track has no block probe' }
        @{ L = 'a record path that could not be set'; S = @{ record_path = 'failed' }; W = 'the record path of the project could not be set' }
        @{ L = 'a state not observed'; S = @{ states_done = '1' }; W = '1 of 2 states were observed' }
        @{ L = 'a feed that is not the copy of the harness'; S = @{ feed_ident = 'other/feed.jsfx' }; W = "the feed of the input chain is not the harness's own" }
        @{ L = 'a feed that reported nothing'; D = @('feed_handle'); W = 'the feed reported nothing' }
        @{ L = 'a feed that could not open its file'; S = @{ feed_handle = '-1' }; W = 'the feed could not open its source' }
        @{ L = 'a feed handle below -2'; S = @{ feed_handle = '-3' }; W = 'the feed could not open its source' }
        @{ L = 'a feed that never ran although a state arms the track'; S = @{ feed_handle = '-2'; feed_channels = '0'; feed_rate = '0' }; W = 'the feed never ran although a state arms the track' }
        @{ L = 'a feed that opened another channel count'; S = @{ feed_channels = '1' }; W = 'with 1 channels, expected 2' }
        @{ L = 'a feed that opened another rate'; S = @{ feed_rate = '44100' }; W = 'at 44100 Hz, expected 48000' }
    )
    foreach ($c in $setupBad) {
        $found = & $setup ($c['S'] ?? @{}) ($c['D'] ?? @())
        & $add "transport setup: $($c.L) leaves no evidence ($($found -join ' | '))" $true ($found.Count -eq 1 -and $found[0] -clike "*$($c.W)*")
    }
    $neverArmed = [pscustomobject]@{ sr = 48000; states = @([pscustomobject]@{ Arm = $false }, [pscustomobject]@{ Arm = $false }); feed = [pscustomobject]@{ FileChannels = 2 } }
    & $add 'transport setup: a feed that never ran (-2) is no problem when no state arms the track' $false ((& $setup @{ feed_handle = '-2'; feed_channels = '0'; feed_rate = '0' } @() $neverArmed).Count -eq 0)
    & $add 'transport setup: without a feed its facts are not asked for' $false ((& $setup @{} @('feed_ident', 'feed_handle', 'feed_channels', 'feed_rate') ([pscustomobject]@{ sr = 48000; states = @(1, 2); feed = $null })).Count -eq 0)
    # The time the step gets: the driver's own deadlines (3 n / sr + 10 s a wait, two waits a state) come first
    $timed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = $null }, [pscustomobject]@{ Samples = 9600; Windows = $null }) }
    $timedDefault = [pscustomobject]@{ sr = 48000; settleSamples = $null; states = $timed.states }
    & $add 'transport timeout: luaTimeoutSec, the settle times and windows three times over, and 20 s a state' $false ([Math]::Abs((Get-HarnessTransportTimeout -Scenario $timed -LuaTimeoutSec 60) - 101.5) -lt 1e-9)
    & $add 'transport timeout: without a settle time it counts 5 s a state' $false ([Math]::Abs((Get-HarnessTransportTimeout -Scenario $timedDefault -LuaTimeoutSec 60) - 130.9) -lt 1e-9)
    # The job of the driver, from the fixture configuration
    $cfgFile = Join-Path $RepoRoot 'tests/fixtures/config.json'
    $cfgExt = Import-HarnessExtensions (Read-HarnessConfigExtensions $cfgFile)
    $conf = Read-HarnessConfig -Path $cfgFile -Kinds $cfgExt.Kinds
    $ms = @($conf.Scenarios | Where-Object id -ceq 'monitor-states')[0]
    $tools = @{ 'harness-block-probe' = 'JS:p'; 'harness-feed' = 'JS:f' }
    $job = Get-HarnessTransportJob -Scenario $ms -Layout $conf.Layouts[$ms.layout] -Tools $tools -RecordDir 'R'
    $codes = @($job.states | ForEach-Object { "$($_.name)/$($_.transport)/$($_.arm)/$($_.monitor)/$($_.samples)" }) -join ','
    & $add "transport job: the tested track by index, the probe and the feed by name, the feed mode, the settle time, each state as numbers ($codes)" $false (
        $job.track -eq 0 -and $job.probe -ceq 'JS:p' -and $job.feed -ceq 'JS:f' -and $job.feedMode -eq 2 -and $job.settle -eq 240000 -and $job.sr -eq 48000 -and $job.recordDir -ceq 'R' -and
        $codes -ceq 'stopped-unarmed/stop/0/0/4800,stopped-armed-on/stop/1/1/4800,playing-auto/play/1/2/4800,paused-unarmed/pause/0/0/4800')
    $leftOnly = @($conf.Scenarios | Where-Object { $_.id -like 'monitor-stopped-off-*' })[0]
    & $add 'transport job: the feed mode of left only is 0' $false ((Get-HarnessTransportJob -Scenario $leftOnly -Layout $conf.Layouts[$leftOnly.layout] -Tools $tools -RecordDir 'R').feedMode -eq 0)
    $plain = [pscustomobject]@{ track = $ms.track; sr = 44100; settleSamples = $null; feed = $null; states = $ms.states }
    $job2 = Get-HarnessTransportJob -Scenario $plain -Layout $conf.Layouts[$ms.layout] -Tools $tools -RecordDir 'R'
    & $add 'transport job: without a feed or a settle time the job has neither (the driver then waits for run FX after stopping plus half a second)' $false (-not $job2.Contains('feed') -and -not $job2.Contains('feedMode') -and -not $job2.Contains('settle') -and $job2.sr -eq 44100)
    $ghost = [pscustomobject]@{ track = 'Ghost'; sr = 48000; settleSamples = $null; feed = $null; states = $ms.states }
    & $add 'transport job: a tested track that is not in the layout throws' $true $(try { $null = Get-HarnessTransportJob -Scenario $ghost -Layout $conf.Layouts[$ms.layout] -Tools $tools -RecordDir 'R'; $false } catch { $_.Exception.Message -clike "*'Ghost' is not in the layout*" })
    # What the configuration makes of transport scenarios
    & $add 'configuration: a transport scenario on a one-track layout tests that track; feed and settle time as given; Run FX when stopped on unless turned off; a state without expect has none' $false (
        $ms.track -ceq 'Voice' -and $ms.feed.Channels -ceq 'different' -and $ms.feed.Wav -ceq '' -and $ms.settleSamples -eq 240000 -and $ms.host.RunFxWhenStopped -and @($ms.states).Count -eq 4 -and
        $null -eq $ms.states[3].Expect -and $ms.states[1].Expect.Channels -ceq 'different' -and $ms.states[0].Expect.Called -eq $true -and $null -eq $ms.states[2].Expect.Called)
    $offRows = @($conf.Scenarios | Where-Object { $_.id -like 'monitor-stopped-off-*' })
    & $add "configuration: the block matrix of a transport scenario gives one scenario per block size, each with its settings ($(@($offRows | ForEach-Object { $_.id }) -join ', '))" $false (
        $offRows.Count -eq 2 -and (@($offRows | ForEach-Object { $_.block }) -join ',') -ceq '64,1024' -and @($offRows | Where-Object { $_.host.RunFxWhenStopped -or $_.feed.Channels -cne 'left' }).Count -eq 0)
    $raw = ConvertFrom-HarnessJson ([IO.File]::ReadAllText($cfgFile))
    $msRaw = @($raw['scenarios'] | Where-Object { $_['id'] -ceq 'monitor-states' })[0]
    $msRaw.Remove('settleSamples'); $msRaw['feed'] = [ordered]@{}; $msRaw['states'][0].Remove('samples'); $msRaw['sr'] = 44100
    $res = Test-HarnessConfigData -Raw $raw -Kinds $cfgExt.Kinds
    $d = $res.Config ? @($res.Config.Scenarios | Where-Object id -ceq 'monitor-states')[0] : $null
    & $add "configuration: a window defaults to 2 seconds at the scenario rate; an empty feed is the test signal with different channels; no settle time unless given ($(@($res.Problems) -join ' | '))" $false (
        @($res.Problems).Count -eq 0 -and $d.states[0].Samples -eq 88200 -and $d.feed.Channels -ceq 'different' -and $null -eq $d.settleSamples)
    $msRaw.Remove('feed')
    $res = Test-HarnessConfigData -Raw $raw -Kinds $cfgExt.Kinds
    & $add 'configuration: a transport scenario without a feed has none (its tested track gets no input)' $false (@($res.Problems).Count -eq 0 -and $null -eq @($res.Config.Scenarios | Where-Object id -ceq 'monitor-states')[0].feed)
    $chainLayout = $conf.Layouts['chain']
    $withItems = New-HarnessProjectText -Layout $chainLayout -SourceWav 'S.wav' -RenderDir 'D' -RenderName 'N' -NoFx
    $noItems = New-HarnessProjectText -Layout $chainLayout -SourceWav 'S.wav' -RenderDir 'D' -RenderName 'N' -NoFx -NoItems
    & $add 'project: the transport kind gets its tracks without items (an item would make REAPER run an unarmed track while playing)' $true ($withItems -cmatch '<ITEM' -and $noItems -cnotmatch '<ITEM')
    # Run FX when stopped in the private ini, and read back
    & $add 'Run FX when stopped: bit 0 of runallonstop set or cleared, the other bits kept; no readable value counts as REAPER''s default 1' $false (
        (Get-HarnessRunAllOnStop '6' $true) -eq 7 -and (Get-HarnessRunAllOnStop '7' $false) -eq 6 -and (Get-HarnessRunAllOnStop $null $true) -eq 1 -and (Get-HarnessRunAllOnStop '' $false) -eq 0 -and (Get-HarnessRunAllOnStop 'x' $true) -eq 1)
    $rb = { param($Reads, $Asked) @(Test-HarnessHostReadback -Facts @{ dev_bsize = '512'; dev_srate = '48000'; cfg_workrender = '1'; cfg_runallonstop = $Reads } -Block 512 -Sr 48000 -AnticipativeFx $true -RunFxWhenStopped $Asked) }
    & $add 'readback: Run FX when stopped reading as asked is no problem' $false ((& $rb '1' $true).Count -eq 0 -and (& $rb '6' $false).Count -eq 0)
    & $add 'readback: Run FX when stopped reading the other way is a problem' $true (((& $rb '0' $true) -join '') -ceq 'Run FX when stopped reads off, expected on' -and ((& $rb '3' $false) -join '') -ceq 'Run FX when stopped reads on, expected off')
    & $add 'readback: a runallonstop that cannot be read is a problem' $true (((& $rb 'unavailable' $true) -join '') -ceq "runallonstop reads 'unavailable'")
    $notAsked = Test-HarnessHostReadback -Facts @{ dev_bsize = '512'; dev_srate = '48000'; cfg_workrender = '1' } -Block 512 -Sr 48000 -AnticipativeFx $true
    & $add 'readback: when not asked for, runallonstop is not looked at' $false (@($notAsked).Count -eq 0)
    # Feed files of the configuration
    $feedDir = Join-Path $Tmp 'feed cfg'
    $null = New-Item -ItemType Directory -Path (Join-Path $feedDir 'feeds')
    $wav = { param([string]$WavName, [int]$WavRate, [int]$Channels, [int]$Frames) [HarnessWav]::Write((Join-Path $feedDir "feeds/$WavName"), $WavRate, $Channels, 'float32', $false, [double[]](, 0.25 * ($Frames * $Channels))) }
    $frameFile = { param([string]$WavName, [double[]]$Frame) [HarnessWav]::Write((Join-Path $feedDir "feeds/$WavName"), 48000, $Frame.Count, 'float32', $false, [double[]](1..480 | ForEach-Object { $Frame })) }
    & $frameFile 'zero.wav' @(0.0, 0.0); & $frameFile 'mono-zero.wav' @(, 0.0); & $frameFile 'left-zero.wav' @(0.0, 0.25); & $frameFile 'right-zero.wav' @(0.25, 0.0); & $frameFile 'left-nan.wav' @([double]::NaN, 0.25); & $frameFile 'left-inf.wav' @([double]::PositiveInfinity, 0.25)
    & $wav 'stereo.wav' 48000 2 480; & $wav 'mono.wav' 48000 1 480; & $wav 'slow.wav' 44100 2 480; & $wav 'three.wav' 48000 3 480; & $wav 'empty.wav' 48000 2 0
    [IO.File]::WriteAllText((Join-Path $feedDir 'feeds/text.wav'), 'not a wav file')
    [IO.File]::WriteAllText((Join-Path $Tmp 'outside.wav'), 'x')
    $feedOf = { param([string]$RelPath, [string]$Channels = 'different') [pscustomobject]@{ id = 'fs'; kind = 'transport'; sr = 48000; feed = [pscustomobject]@{ Wav = $RelPath; Channels = $Channels; File = ''; Sha256 = ''; FileChannels = 2 } } }
    $feedConf = { param([object[]]$List) [pscustomobject]@{ ConfigDir = $feedDir; Scenarios = $List; Negative = @() } }
    $stereo = & $feedOf 'feeds/stereo.wav'; $mono = & $feedOf 'feeds/mono.wav' 'left'; $signal = & $feedOf ''
    # A refusal leaves the fields empty, and the case below goes red
    try { Read-HarnessFeeds -Config (& $feedConf @($stereo, $mono, $signal, [pscustomobject]@{ id = 'r'; kind = 'render' })) } catch { $null = $_ }
    & $add 'feeds: a stereo and a mono file at the rate are read: path, hash prefix and channel count filled in; a feed without a file and other kinds are left alone' $false (
        $stereo.feed.File -clike '*stereo.wav' -and (Test-Path -LiteralPath $stereo.feed.File) -and $stereo.feed.Sha256 -cmatch '^[0-9a-f]{12}$' -and $stereo.feed.FileChannels -eq 2 -and $mono.feed.FileChannels -eq 1 -and $signal.feed.File -ceq '')
    $feedBad = @(
        @{ L = 'a file at another rate (nothing is resampled)'; R = 'feeds/slow.wav'; C = 'different'; W = '*is at 44100 Hz and the scenario runs at 48000 Hz: nothing is resampled*' }
        @{ L = 'a mono file for different channels'; R = 'feeds/mono.wav'; C = 'different'; W = '*has one channel: channels "different" needs two*' }
        @{ L = 'a file of 3 channels'; R = 'feeds/three.wav'; C = 'same'; W = '*has 3 channels: 1 or 2 are accepted*' }
        @{ L = 'a file without samples'; R = 'feeds/empty.wav'; C = 'different'; W = '*holds no samples*' }
        @{ L = 'a file of nothing but zeros'; R = 'feeds/zero.wav'; C = 'same'; W = '*feeds/zero.wav has a peak of 0 on channel 1: a silent feed proves nothing*' }
        @{ L = 'a mono file of nothing but zeros'; R = 'feeds/mono-zero.wav'; C = 'left'; W = '*has a peak of 0 on channel 1*' }
        @{ L = 'a silent first channel for left only'; R = 'feeds/left-zero.wav'; C = 'left'; W = '*has a peak of 0 on channel 1*' }
        @{ L = 'a silent first channel for different channels'; R = 'feeds/left-zero.wav'; C = 'different'; W = '*has a peak of 0 on channel 1*' }
        @{ L = 'a silent second channel for different channels'; R = 'feeds/right-zero.wav'; C = 'different'; W = '*has a peak of 0 on channel 2*' }
        @{ L = 'a first channel of nothing but NaN (no finite peak)'; R = 'feeds/left-nan.wav'; C = 'same'; W = '*has a peak of 0 on channel 1*' }
        @{ L = 'a first channel of nothing but infinities (no finite peak)'; R = 'feeds/left-inf.wav'; C = 'same'; W = '*has a peak of 0 on channel 1*' }
        @{ L = 'a file that is not a WAV'; R = 'feeds/text.wav'; C = 'different'; W = '*feeds/text.wav cannot be read*' }
        @{ L = 'a file that is not there'; R = 'feeds/none.wav'; C = 'different'; W = '*feed file not found: feeds/none.wav*' }
        @{ L = 'a path that leaves the directory of the configuration'; R = '../outside.wav'; C = 'different'; W = '*leaves the directory of the configuration file*' }
        @{ L = 'an absolute path'; R = 'D:\feeds\x.wav'; C = 'different'; W = '*must be relative to the configuration file*' }
    )
    foreach ($c in $feedBad) {
        & $add "feeds: $($c.L) is a usage error before REAPER starts" $true (Test-Usage { Read-HarnessFeeds -Config (& $feedConf @(& $feedOf $c.R $c.C)) } "USAGE: feeds: 1 problem(s): fs: $($c.W)")
    }
    & $add 'feeds: a silent second channel is fine where only the first is played' $false ($(try { Read-HarnessFeeds -Config (& $feedConf @((& $feedOf 'feeds/right-zero.wav' 'left'), (& $feedOf 'feeds/right-zero.wav' 'same'))); $true } catch { $false }))
    & $add 'feeds: every problem is listed at once' $true (Test-Usage { Read-HarnessFeeds -Config (& $feedConf @((& $feedOf 'feeds/slow.wav'), (& $feedOf 'feeds/none.wav'))) } 'USAGE: feeds: 2 problem(s): *resampled*; *not found*')
    # The built-in negative case: what REAPER does with Run FX when stopped off and an armed, fed track
    $probeNeg = @(Get-HarnessBuiltinNegatives -Transport)[-1]
    $negLine = {
        param($RowOne, $RowTwo)
        @((Test-HarnessTransportState -State $probeNeg.states[0] -Row $RowOne), (Test-HarnessTransportState -State $probeNeg.states[1] -Row $RowTwo) | ForEach-Object { $_.Line }) -join ' | '
    }
    $long = @{ clock = 94; clock_samples = 48128 }
    $unarmedIdle = & $row ($long + $idle + @{ arm = 0; monitor = 0; monitoring = 0 })
    $unarmedRan = & $row ($long + @{ blocks = 94; samples = 48128; silent = 94; signal = 0; left = 0; right = 0; arm = 0; monitor = 0; monitoring = 0 })
    $armedFed = & $row ($long + @{ blocks = 94; samples = 48128; signal = 94; left = 94; right = 94 })
    $armedQuiet = & $row ($long + @{ blocks = 94; samples = 48128; silent = 94; signal = 0; left = 0; right = 0 })
    & $add 'built-in transport negative: only with the transport switch, last, and with its own id' $false (
        'neg-transport-probe' -cnotin @(Get-HarnessBuiltinNegatives | ForEach-Object { $_.id }) -and $probeNeg.id -ceq 'neg-transport-probe' -and $probeNeg.kind -ceq 'transport' -and -not $probeNeg.host.RunFxWhenStopped -and $null -ne $probeNeg.feed)
    & $add "built-in transport negative: the unarmed chain not called and the armed one fed match its reason ($(& $negLine $unarmedIdle $armedFed))" $false ((& $negLine $unarmedIdle $armedFed) -cmatch $probeNeg.expectDetail)
    & $add 'built-in transport negative: an unarmed chain that ran (the setting not applied) does not match' $true ((& $negLine $unarmedRan $armedFed) -cnotmatch $probeNeg.expectDetail)
    & $add 'built-in transport negative: an armed track that got no feed does not match' $true ((& $negLine $unarmedIdle $armedQuiet) -cnotmatch $probeNeg.expectDetail)
    $noTransport = ConvertFrom-HarnessJson ([IO.File]::ReadAllText($cfgFile))
    $noTransport['scenarios'] = @($noTransport['scenarios'] | Where-Object { $_['kind'] -cne 'transport' })
    $noTransport['negative'] = @($noTransport['negative'] | Where-Object { $_['kind'] -cne 'transport' })
    $pickedNo = Select-HarnessScenarios -Config (Test-HarnessConfigData -Raw $noTransport -Kinds $cfgExt.Kinds).Config
    & $add 'selection: a configuration without a transport scenario does not get the built-in transport negative' $true ('neg-transport-probe' -cnotin @($pickedNo.Negative | ForEach-Object { $_.id }) -and @($pickedNo.Negative).Count -eq 11)
    # The licence reminder retry, with the guarded launch replaced by a list of outcomes
    $queue = [Collections.Generic.Queue[object]]::new()
    $calls = @{ N = 0; Plugins = [Collections.Generic.List[string]]::new() }
    # The named arguments of the call land in $args: the name, then its value
    $fakeLaunch = {
        $calls.N++
        for ($k = 0; $k -lt $args.Count - 1; $k++) { if ($args[$k] -is [string] -and $args[$k] -ceq '-Plugins') { $calls.Plugins.Add(@($args[$k + 1]) -join ',') } }
        $queue.Dequeue()
    }.GetNewClosure()
    $swap = { param([scriptblock]$Replacement) & (@(Get-Module Scenarios)[0]) { param($b) $was = ${function:Invoke-HarnessLaunchOnce}; Set-Item function:script:Invoke-HarnessLaunchOnce $b; $was } $Replacement }
    $res = { param([string]$Status, [string]$Modal = '', [bool]$Still = $false) [pscustomobject]@{ Status = $Status; Modal = $Modal; StillRunning = $Still } }
    $retry = {
        param([object[]]$Results, [string[]]$Outputs = @(), [string]$LaunchName = 'step-x')
        $queue.Clear(); foreach ($x in $Results) { $queue.Enqueue($x) }; $calls.N = 0
        $ctx = [pscustomobject]@{ Retries = [Collections.Generic.List[object]]::new() }
        $calls.Plugins.Clear()
        $run = Invoke-HarnessLaunch -Ctx $ctx -HostArgs @{} -Label $LaunchName -Outputs $Outputs -Plugins 'gain', 'delay'
        [pscustomobject]@{ Run = $run; Calls = $calls.N; Retries = @($ctx.Retries); Plugins = @($calls.Plugins) }
    }
    $was = & $swap $fakeLaunch
    try {
        $leftOver = Join-Path $Tmp 'retry-a.wav'; Set-Content -LiteralPath $leftOver -Value 'left by the first launch'
        $a = & $retry @((& $res Modal license-nag), (& $res Exited)) @($leftOver, (Join-Path $Tmp 'retry-none.wav'))
        & $add 'retry: a launch ended by the licence reminder is started once more, after its outputs are deleted, and the retry is listed' $false (
            $a.Run.Status -ceq 'Exited' -and $a.Calls -eq 2 -and $a.Retries.Count -eq 1 -and $a.Retries[0].Label -ceq 'step-x' -and $a.Retries[0].Reason -ceq 'license-nag' -and -not (Test-Path -LiteralPath $leftOver))
        & $add "retry: both launches are logged with the plugins the step was given, so the module check asks for the list of the second one too ($($a.Plugins -join ' | '))" $true (($a.Plugins -join '|') -ceq 'gain,delay|gain,delay')
        $b = & $retry @((& $res Modal license-nag), (& $res Modal license-nag))
        & $add 'retry: only once: a second reminder ends the launch as stuck (Modal license-nag)' $true ($b.Run.Status -ceq 'Modal' -and $b.Run.Modal -ceq 'license-nag' -and $b.Calls -eq 2 -and $b.Retries.Count -eq 1)
        $named = @(& $retry -Results @((& $res Modal license-nag), (& $res Exited)) -LaunchName 'load /Volumes/Jo Ann/x' 6>&1) # the console line, then the retry
        $pathNamed = $named[-1]
        & $add "retry: and on the console line that announces it ($($named[0]))" $true ($named.Count -eq 2 -and "$($named[0])" -clike '*`[retry`] load <path>: the evaluation licence reminder ended the launch*')
        & $add 'retry: a path in the name an extension gave its launch is masked where the retry is listed' $true ($pathNamed.Retries.Count -eq 1 -and $pathNamed.Retries[0].Label -ceq 'load <path>')
        $c = & $retry @((& $res Modal license-nag $true), (& $res Exited))
        & $add 'retry: never after a process that could not be ended' $true ($c.Calls -eq 1 -and $c.Retries.Count -eq 0 -and $c.Run.StillRunning)
        foreach ($other in @((& $res Modal unknown-dialog), (& $res Modal reaper-error), (& $res Timeout), (& $res Killed), (& $res LockBusy), (& $res SkipMarker), (& $res Exited))) {
            $o = & $retry @($other, (& $res Exited))
            & $add "retry: a launch that ended $($other.Status)$($other.Modal ? " ($($other.Modal))" : '') is not started again" $true ($o.Calls -eq 1 -and $o.Retries.Count -eq 0 -and $o.Run.Status -ceq $other.Status)
        }
        $locked = Join-Path $Tmp 'retry-locked.wav'; Set-Content -LiteralPath $locked -Value 'x'
        $hold = [IO.File]::Open($locked, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try { $e = & $retry @((& $res Modal license-nag), (& $res Exited)) @($locked) } finally { $hold.Dispose() }
        $notRetriedOf = { param($Launched) $Launched.PSObject.Properties['NotRetried'] ? [string]$Launched.NotRetried : '' }
        $eWhy = & $notRetriedOf $e.Run
        $cases.Add((Get-WindowsCase "retry: an output of the first launch that cannot be deleted means no retry (it would be read as the second one's), and the run says why ($eWhy)" $true {
            $e.Calls -eq 1 -and $e.Retries.Count -eq 0 -and $e.Run.Status -ceq 'Modal' -and $eWhy -ceq 'retry-locked.wav of the first launch could not be deleted' }))
        # A probe directory among the outputs: it stays (the plugin is told its path again), and it must be empty
        $emptyOut = Join-Path $Tmp 'retry-empty.out'; $null = New-Item -ItemType Directory -Path $emptyOut
        $f = & $retry @((& $res Modal license-nag), (& $res Exited)) @($emptyOut)
        & $add 'retry: an output that is an empty directory is kept, and the launch is started once more' $false ($f.Calls -eq 2 -and $f.Retries.Count -eq 1 -and (Test-Path -LiteralPath $emptyOut -PathType Container))
        $fullOut = Join-Path $Tmp 'retry-full.out'; $null = New-Item -ItemType Directory -Path $fullOut; [IO.File]::WriteAllText((Join-Path $fullOut 'step-001.json'), '{}')
        $g = & $retry @((& $res Modal license-nag), (& $res Exited)) @($fullOut)
        $gWhy = & $notRetriedOf $g.Run
        & $add "retry: an output directory the first launch wrote into means no retry, what it wrote stays, and the run says why ($gWhy)" $true (
            $g.Calls -eq 1 -and $g.Retries.Count -eq 0 -and $g.Run.Status -ceq 'Modal' -and (Test-Path -LiteralPath (Join-Path $fullOut 'step-001.json')) -and
            $gWhy -ceq 'the first launch wrote into retry-full.out' -and (& $notRetriedOf $f.Run) -ceq '')
        $nagOf = { param([string[]]$Because) $o = [pscustomobject]@{ Status = 'Modal'; Modal = 'license-nag'; Windows = @('license-nag'); StillRunning = $false; Seconds = 1; ExitCode = $null }
            if ($Because) { $o | Add-Member -NotePropertyName NotRetried -NotePropertyValue $Because[0] }; $o }
        $nagText = @((Get-HarnessHostFailure (& $nagOf 'the first launch wrote into t1.out')), (Get-HarnessHostFailure (& $nagOf)))
        & $add "retry: the reason of a launch that was not started again says why ($($nagText -join ' | '))" $true (
            $nagText[0] -ceq 'stuck on dialog license-nag (seen: license-nag), ended; not retried: the first launch wrote into t1.out' -and $nagText[1] -ceq 'stuck on dialog license-nag (seen: license-nag), ended')
        # A probe variable under the name of the job or of a report variable is refused before anything is written or started
        $takenNames = foreach ($pair in @(@{ R = @{ EXAMPLE_PROBE_JSON = 'a' }; P = @{ EXAMPLE_PROBE_JSON = 'b' } }, @{ R = @{}; P = @{ REAPER_HARNESS_JOB = 'c' } })) {
            $queue.Clear(); $queue.Enqueue((& $res Exited)); $calls.N = 0
            try { $null = Invoke-HarnessLuaStep -Ctx ([pscustomobject]@{ Work = $Tmp }) -Name 'taken' -Step 'render' -ReportEnv $pair.R -ProbeEnv $pair.P; 'not refused' } catch { "$($_.Exception.Message) ($($calls.N) launches)" }
        }
        & $add "lua step: a probe variable named like the job or a report variable is refused before anything starts ($($takenNames -join ' | '))" $true (
            ($takenNames -join '|') -ceq 'the variable EXAMPLE_PROBE_JSON is taken (0 launches)|the variable REAPER_HARNESS_JOB is taken (0 launches)' -and -not (Test-Path -LiteralPath (Join-Path $Tmp 'taken.job.lua')))
    } finally { $null = & $swap $was }
    $cases
}

# ---------------------------------------------------------------- probe variables and collected files
function Get-ProbeCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $holds = { param([scriptblock]$Condition) try { [bool](& $Condition) } catch { $false } }
    $root = Join-Path $Tmp 'probe'
    $null = New-Item -ItemType Directory -Force -Path $root
    # The names collection may use
    $long = 'a' * 100
    $good = @('final.json', 'step-gain-001-pid4242.json', 'a', 'final.json.4242.tmp', $long, 'A_b-9.x')
    $badNames = @(('a' * 101), '.hidden', '-x', 'x.', 'a b.json', "$([char]0xE9).json", 'CON', 'nul.json', 'COM1.txt', 'lpt9', 'a\b', 'a/b', 'a:b', '"a"', "a`nb", '', "final.json`n")
    $wrong = @($good | Where-Object { -not (Test-HarnessProbeFileName $_) }) + @($badNames | Where-Object { Test-HarnessProbeFileName $_ })
    & $add "probe names: letters, digits, '.', '_' and '-', 1 to 100, starting with a letter or digit, not ending in '.', no device name ($($wrong.Count) wrong)" $true ($wrong.Count -eq 0)

    # What to move out of the directory (pure)
    $file = { param([string]$EntryName, [long]$Size = 1) @{ Name = $EntryName; Kind = 'file'; Bytes = $Size } }
    $movedNames = { param($sel) @($sel.Move | ForEach-Object { $_.Name }) -join ',' }
    $many = @(1..33 | ForEach-Object { & $file ('m-{0:d2}' -f $_) }) + @(& $file 'M-10')
    $many = @($many | Where-Object { $_.Name -cne 'm-33' })
    $s1 = Get-HarnessProbeSelection -Entries $many -Min 1
    & $add "probe selection: at most 32 files, in ordinal order (M-10 before m-01); the rest stays and is counted ($($s1.Problems -join ' | '))" $true (
        $s1.Move.Count -eq 32 -and $s1.Move[0].Name -ceq 'M-10' -and $s1.Move[31].Name -ceq 'm-31' -and $s1.Left -eq 1 -and ($s1.Problems -join '|') -ceq 'more than 32 files: 1 file left in the work directory')
    $s2 = Get-HarnessProbeSelection -Entries @(1..5 | ForEach-Object { & $file "t$_.bin" 4194304 }) -Min 1
    & $add "probe selection: 16 MiB in all exactly is allowed, one byte more is not ($($s2.Problems -join ' | '))" $true (
        (& $movedNames $s2) -ceq 't1.bin,t2.bin,t3.bin,t4.bin' -and $s2.Left -eq 1 -and ($s2.Problems -join '|') -ceq 'more than 16777216 bytes in all: 1 file left in the work directory')
    $s3 = Get-HarnessProbeSelection -Entries @((& $file 'a.json'), (& $file 'big.bin' 4194305), (& $file 'c.json'), (& $file 'edge.bin' 4194304)) -Min 1
    & $add "probe selection: a file over 4 MiB is passed over and the walk goes on after it ($($s3.Problems -join ' | '))" $true (
        (& $movedNames $s3) -ceq 'a.json,c.json,edge.bin' -and $s3.Left -eq 1 -and ($s3.Problems -join '|') -ceq 'big.bin is larger than 4194304 bytes')
    $s4 = Get-HarnessProbeSelection -Entries @((& $file 'ok.json'), @{ Name = 'sub'; Kind = 'dir'; Bytes = 0 }, @{ Name = 'lnk'; Kind = 'link'; Bytes = 0 }, (& $file 'bad name!.json'), @{ Name = '.hidden'; Kind = 'dir'; Bytes = 0 }) -Min 1
    $s4Text = $s4.Problems -join ' | '
    & $add "probe selection: a subdirectory, a link and entries with a name that is not allowed stay and are counted; a bad name is never named ($s4Text)" $true (
        (& $movedNames $s4) -ceq 'ok.json' -and $s4.Left -eq 4 -and $s4.Problems -ccontains 'a subdirectory sub' -and $s4.Problems -ccontains 'a link or junction lnk (not followed)' -and
        $s4.Problems -ccontains "2 entries whose name is not allowed (letters, digits, '.', '_' and '-', at most 100)" -and $s4Text -cnotlike '*bad name*' -and $s4Text -cnotlike '*.hidden*')
    $s5 = Get-HarnessProbeSelection -Entries @(& $file 'x.json.1.TMP') -Min 1
    $s6 = Get-HarnessProbeSelection -Entries @((& $file 'x.json.1.tmp'), (& $file 'x.json')) -Min 1
    & $add "probe selection: a .tmp file (any case) is moved, marked temporary and not counted for min ($($s5.Problems -join ' | '))" $true (
        $s5.Move.Count -eq 1 -and $s5.Move[0].Temporary -and ($s5.Problems -join '|') -ceq '0 files to collect, fewer than the 1 asked for (min)' -and $s6.Problems.Count -eq 0 -and $s6.Move.Count -eq 2 -and -not $s6.Move[0].Temporary)
    & $add 'probe selection: min 0 and an empty directory is no problem; min 2 and one file is' $true (
        (Get-HarnessProbeSelection -Entries @() -Min 0).Problems.Count -eq 0 -and ((Get-HarnessProbeSelection -Entries @(& $file 'a.json') -Min 2).Problems -join '|') -ceq '1 file to collect, fewer than the 2 asked for (min)')

    # The plan (pure): the places in the work directory
    $cfgDir = Join-Path $root 'config'
    $work = Join-Path $root 'work'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $cfgDir 'probe'), $work
    $entry = { param([string]$VarName, [string]$EntryKind, [string]$FileRel = '', $Least = 1) [pscustomobject]@{ Name = $VarName; Plugin = 'tb'; Kind = $EntryKind; File = $FileRel; Min = (($EntryKind -ceq 'dir') ? $Least : 0) } }
    $probeOf = { param([string]$FileRel, $Least = 1) $m = [ordered]@{}; $m['EXAMPLE_PROBE_SCRIPT'] = & $entry 'EXAMPLE_PROBE_SCRIPT' 'file' $FileRel; $m['EXAMPLE_PROBE_OUT'] = & $entry 'EXAMPLE_PROBE_OUT' 'dir' '' $Least; $m }
    $probeScen = { param([string]$ScId, [string]$FileRel = 'probe/take1.json', $Least = 1) [pscustomobject]@{ id = $ScId; kind = 'render'; probe = (& $probeOf $FileRel $Least) } }
    $plan = Get-HarnessProbePlan -ConfigDir $cfgDir -Scenario (& $probeScen 'take1') -Work $work
    & $add 'probe plan: a file variable is the copy <id>.probe-<NAME><ext>, the dir variable <id>.out, full paths in the work directory' $false (
        $plan.Vars.Count -eq 2 -and $plan.Vars[0].Path -ceq [IO.Path]::GetFullPath((Join-Path $work 'take1.probe-EXAMPLE_PROBE_SCRIPT.json')) -and $plan.Vars[0].Key -ceq 'probe/take1.json' -and
        $plan.Dir.Path -ceq [IO.Path]::GetFullPath((Join-Path $work 'take1.out')) -and $plan.Dir.Min -eq 1 -and $plan.Env.Count -eq 2 -and $plan.Env['EXAMPLE_PROBE_OUT'] -ceq $plan.Dir.Path -and $null -eq $plan.Vars[0].Checked)
    $odd = Get-HarnessProbePlan -ConfigDir $cfgDir -Scenario (& $probeScen 'take1' 'probe/x.JSON5x!') -Work $work
    $shifted = Get-HarnessProbePlan -ConfigDir $cfgDir -Scenario (& $probeScen 'take1-shifted' 'probe/take1-shifted.json') -Work $work
    & $add 'probe plan: an extension that is not plain letters and digits is dropped; a variant has its own places and its own source key' $false (
        $odd.Vars[0].Path -ceq [IO.Path]::GetFullPath((Join-Path $work 'take1.probe-EXAMPLE_PROBE_SCRIPT')) -and $shifted.Vars[0].Key -ceq 'probe/take1-shifted.json' -and
        $shifted.Vars[0].Path -ceq [IO.Path]::GetFullPath((Join-Path $work 'take1-shifted.probe-EXAMPLE_PROBE_SCRIPT.json')) -and $shifted.Dir.Path -ceq [IO.Path]::GetFullPath((Join-Path $work 'take1-shifted.out')))
    & $add 'probe plan: none for a render without probe (no field, or null)' $true (
        $null -eq (Get-HarnessProbePlan -ConfigDir $cfgDir -Scenario ([pscustomobject]@{ id = 'x'; kind = 'render' }) -Work $work) -and
        $null -eq (Get-HarnessProbePlan -ConfigDir $cfgDir -Scenario ([pscustomobject]@{ id = 'x'; kind = 'render'; probe = $null }) -Work $work))

    # The check of every launch's environment (pure)
    $inWork = Join-Path $work 'take1.out'
    $envWhy = { param($EnvValues) Test-HarnessLaunchEnvironment $EnvValues $work }
    & $add 'launch environment: nothing, the job file and probe paths in the work directory pass' $false (
        $null -eq (& $envWhy @{}) -and $null -eq (Test-HarnessLaunchEnvironment $null $work) -and $null -eq (& $envWhy @{ REAPER_HARNESS_JOB = (Join-Path $work 'x.job.lua') }) -and
        $null -eq (& $envWhy @{ EXAMPLE_PROBE_OUT = $inWork; EXAMPLE_PROBE_SCRIPT = (Join-Path $work 'take1.probe-EXAMPLE_PROBE_SCRIPT.json') }))
    $refusedEnv = @(
        @{ L = 'a value outside the work directory'; V = @{ X_ONE = (Join-Path $root 'elsewhere') } }
        @{ L = 'the work directory itself'; V = @{ X_ONE = $work } }
        @{ L = 'the work directory with a trailing separator'; V = @{ X_ONE = "$work\" } }
        @{ L = 'a relative path'; V = @{ X_ONE = 'take1.out' } }
        @{ L = 'a path that leads out with ..'; V = @{ X_ONE = (Join-Path $work '..\x') } }
        @{ L = 'a drive-relative path'; V = @{ X_ONE = 'C:x' } }
        @{ L = 'the name PATH with a value in work'; V = @{ PATH = $inWork } }
        @{ L = 'the name REAPER_X'; V = @{ REAPER_X = $inWork } }
        @{ L = 'the job name in lower case'; V = @{ reaper_harness_job = $inWork } }
        @{ L = 'a name that only starts with the job name'; V = @{ REAPER_HARNESS_JOB2 = $inWork } }
        @{ L = 'the job name with a line break after it'; V = @{ "REAPER_HARNESS_JOB`n" = $inWork } }
    )
    $letThrough = @($refusedEnv | Where-Object { $null -eq (& $envWhy $_.V) } | ForEach-Object { $_.L })
    & $add "launch environment: refused: $(@($refusedEnv | ForEach-Object { $_.L }) -join ', ') (let through: $($letThrough -join ', '))" $true ($letThrough.Count -eq 0)
    & $add 'launch environment: a denied name says the harness may not set it' $true ((& $envWhy @{ PATH = $inWork }) -clike "*; the harness may not set it")
    # Wherever the harness runs: REAPER starts in the work directory, so a relative value would mean something else there
    $notFull = @(& $envWhy @{ X_ONE = 'take1.out' }; & $envWhy @{ X_ONE = 'C:x' })
    & $add "launch environment: a relative and a drive-relative value are refused as not a full path ($($notFull -join ' | '))" $true (
        ($notFull -join '|') -ceq 'the value of X_ONE is not a full path|the value of X_ONE is not a full path')
    # A declared report name (exact) is held to the list of a report, the released one; every other name, a probe
    # variable or whatever an extension asks for, to the strict one
    $declaredWhy = { param($EnvValues, [string[]]$Declared) Test-HarnessLaunchEnvironment $EnvValues $work $Declared }
    & $add 'launch environment: names of the added families pass when they are declared report names (HTTP_REPORT_PATH, NODE_REPORT, MY_PROXY, SSLKEYLOGFILE)' $false (
        $null -eq (& $declaredWhy @{ HTTP_REPORT_PATH = $inWork; NODE_REPORT = $inWork; MY_PROXY = $inWork; SSLKEYLOGFILE = $inWork } @('HTTP_REPORT_PATH', 'NODE_REPORT', 'MY_PROXY', 'SSLKEYLOGFILE')))
    $undeclared = @(
        @{ L = 'HTTP_REPORT_PATH without report names'; V = @{ HTTP_REPORT_PATH = $inWork }; D = @(); W = "'HTTP_REPORT_PATH' starts with HTTP, *; the harness may not set it" }
        @{ L = 'HTTP_REPORT_PATH when the report name is HTTP_REPORT'; V = @{ HTTP_REPORT_PATH = $inWork }; D = @('HTTP_REPORT'); W = "'HTTP_REPORT_PATH' starts with HTTP, *; the harness may not set it" }
        @{ L = 'HTTP_REPORT_PATH when the report name differs in case'; V = @{ HTTP_REPORT_PATH = $inWork }; D = @('Http_Report_Path'); W = "'HTTP_REPORT_PATH' starts with HTTP, *; the harness may not set it" }
        @{ L = 'the probe variable NODE_PROBE next to the report name NODE_REPORT'; V = @{ NODE_REPORT = $inWork; NODE_PROBE = $inWork }; D = @('NODE_REPORT'); W = "'NODE_PROBE' starts with NODE_, *; the harness may not set it" }
        @{ L = 'MY_PROXY, not declared'; V = @{ MY_PROXY = $inWork }; D = @('MY_REPORT'); W = "'MY_PROXY' ends with _PROXY, which network libraries read; the harness may not set it" }
        @{ L = 'SSLKEYLOGFILE, not declared'; V = @{ SSLKEYLOGFILE = $inWork }; D = @(); W = "'SSLKEYLOGFILE' is a variable Windows or a runtime reads; the harness may not set it" }
        @{ L = 'PATH, declared as a report name all the same'; V = @{ PATH = $inWork }; D = @('PATH'); W = "'PATH' is a variable Windows or a runtime reads; the harness may not set it" }
    )
    $undeclaredGot = @($undeclared | ForEach-Object { [string](& $declaredWhy $_.V $_.D) })
    $undeclaredLet = @(for ($i = 0; $i -lt $undeclared.Count; $i++) { if ($undeclaredGot[$i] -cnotlike $undeclared[$i].W) { "$($undeclared[$i].L): $($undeclaredGot[$i])" } })
    & $add "launch environment: a name of the added families that is not a declared report name is refused, and a declared one still meets the list of a report: $(@($undeclared | ForEach-Object { $_.L }) -join ', ') (wrong: $($undeclaredLet -join ' | '))" $true ($undeclaredLet.Count -eq 0)
    # The wiring: the context takes the configuration's report names, and each launch hands them to that check. The
    # configuration is built by hand, so its probe name NODE_PROBE (validation refuses it) shows that the check holds a
    # probe name to the strict list too; a REAPER of the round that could not be ended stops each launch right after it
    $wiredConf = [pscustomobject]@{ Limits = [pscustomobject]@{ lockWaitSec = 1 }; Signal = $null; Plugins = [ordered]@{
            rec = [pscustomobject]@{ Report = [pscustomobject]@{ Env = 'HTTP_REPORT_PATH' }; Probe = [ordered]@{} }
            tb = [pscustomobject]@{ Report = $null; Probe = [ordered]@{ NODE_PROBE = $null } } } }
    $wiredCtx = New-HarnessContext -ReaperExe 'stand-in' -WorkDir $work -Driver 'x' -Config $wiredConf -Locks @('Local\x')
    $wiredCtx.StillRunning = [pscustomobject]@{ Pid = 0; Label = 'self-test'; Lock = $null }
    $onceWhy = { param($EnvValues) try { $once = & @(Get-Module Scenarios)[0] { param($c, $h) Invoke-HarnessLaunchOnce -Ctx $c -HostArgs $h } $wiredCtx @{ Environment = $EnvValues }; "not refused: $($once.Status)" } catch { $_.Exception.Message } }
    $asReport = & $onceWhy @{ HTTP_REPORT_PATH = $inWork }
    $asProbe = & $onceWhy @{ NODE_PROBE = $inWork }
    $asOther = & $onceWhy @{ NODE_X = $inWork }
    & $add "launch wiring: the context holds the configuration's report names only, and a launch that sets the report name HTTP_REPORT_PATH passes the check ($(@($wiredCtx.ReportEnvNames) -join ','); $asReport)" $false (
        (@($wiredCtx.ReportEnvNames) -join ',') -ceq 'HTTP_REPORT_PATH' -and $asReport -ceq 'not refused: Blocked' -and $wiredCtx.Launches -eq 0)
    & $add "launch wiring: a launch that sets the probe name NODE_PROBE or the undeclared NODE_X is refused before anything is taken ($asProbe | $asOther)" $true (
        $asProbe -clike "REAPER was not started: 'NODE_PROBE' starts with NODE_, *; the harness may not set it" -and
        $asOther -clike "REAPER was not started: 'NODE_X' starts with NODE_, *; the harness may not set it" -and $wiredCtx.Launches -eq 0)

    # The input files, before REAPER (one usage error for every problem; files of scenarios not picked are not read)
    [IO.File]::WriteAllText((Join-Path $cfgDir 'probe/take1.json'), '{"gain":-6}')
    $fs = [IO.File]::Create((Join-Path $cfgDir 'probe/big.json')); try { $fs.SetLength(1048577) } finally { $fs.Dispose() }
    $fs = [IO.File]::Create((Join-Path $cfgDir 'probe/edge.json')); try { $fs.SetLength(1048576) } finally { $fs.Dispose() }
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $cfgDir 'probe/adir')
    [IO.File]::WriteAllText((Join-Path $root 'out.json'), '{}')
    $cfgObj = [pscustomobject]@{ ConfigDir = $cfgDir }
    $readFiles = Read-HarnessProbeFiles -Config $cfgObj -Scenarios @((& $probeScen 'take1'), (& $probeScen 'take2'), (& $probeScen 'edge' 'probe/edge.json'))
    $wantSha = (Get-FileHash -LiteralPath (Join-Path $cfgDir 'probe/take1.json') -Algorithm SHA256).Hash.ToLowerInvariant()
    & $add 'probe files: a file is read once, by its key: sha256 and bytes; 1 MiB exactly is allowed' $false (
        $readFiles.Count -eq 2 -and $readFiles['probe/take1.json'].Sha256 -ceq $wantSha -and $readFiles['probe/take1.json'].Bytes -eq 11 -and $readFiles['PROBE/TAKE1.JSON'].Rel -ceq 'probe/take1.json' -and $readFiles['probe/edge.json'].Bytes -eq 1048576)
    $absolute = Join-Path $cfgDir 'probe/take1.json'
    $badScenarios = @((& $probeScen 'a' 'probe/big.json'), (& $probeScen 'b' '../out.json'), (& $probeScen 'c' $absolute), (& $probeScen 'd' 'probe/missing.json'), (& $probeScen 'e' 'probe/adir'), (& $probeScen 'f'))
    $usage = try { $null = Read-HarnessProbeFiles -Config $cfgObj -Scenarios $badScenarios; '' } catch { $_.Exception.Message }
    & $add "probe files: over 1 MiB, outside the directory, absolute, missing and a directory are one usage error naming all five ($usage)" $true (
        $usage -clike 'USAGE: probe files: 5 problem(s): *' -and $usage -clike '*probe probe/big.json is larger than 1048576 bytes*' -and $usage -clike '*probe ../out.json cannot be used*' -and
        $usage -clike '*must be relative*' -and $usage -clike '*probe probe/missing.json cannot be used*' -and $usage -clike '*probe probe/adir cannot be used*')
    & $add 'probe files: a file only a scenario that is not picked names is not read' $true ($null -ne (Read-HarnessProbeFiles -Config $cfgObj -Scenarios @(& $probeScen 'take1')) -and -not (Test-Path -LiteralPath (Join-Path $cfgDir 'probe/unpicked.json')))

    # Making the run: the copy of this launch and a new empty directory
    $newCtx = { param([string]$WorkDir, $Known)
        $null = New-Item -ItemType Directory -Force -Path $WorkDir
        @{ Config = $cfgObj; Work = $WorkDir; Files = [Collections.Generic.List[string]]::new(); Dirs = [Collections.Generic.List[string]]::new(); ProbeFiles = $Known; ProbeRuns = @{}
            Started = [Collections.Generic.List[object]]::new(); StillRunning = $null } }
    $checked = Read-HarnessProbeFiles -Config $cfgObj -Scenarios @(& $probeScen 'take1')
    $w6 = Join-Path $root 'w6'
    $ctx6 = & $newCtx $w6 $checked
    $ctx6.Started.Add([pscustomobject]@{ Pid = 111; StartUtc = $null })
    $run6 = New-HarnessProbeRun -Ctx $ctx6 -Scenario (& $probeScen 'take1')
    $copy6 = Join-Path $w6 'take1.probe-EXAMPLE_PROBE_SCRIPT.json'
    $dir6 = Join-Path $w6 'take1.out'
    & $add "probe run: the copy has the checked bytes and is a work file; the directory is new, empty and registered; the run is recorded ($($run6.Why))" $false (
        $null -eq $run6.Why -and (Get-FileHash -LiteralPath $copy6 -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $wantSha -and $ctx6.Files -ccontains $copy6 -and
        (Test-Path -LiteralPath $dir6 -PathType Container) -and @(Get-ChildItem -LiteralPath $dir6 -Force).Count -eq 0 -and $ctx6.Dirs -ccontains $dir6 -and
        $run6.Env['EXAMPLE_PROBE_OUT'] -ceq $dir6 -and $run6.Env['EXAMPLE_PROBE_SCRIPT'] -ceq $copy6 -and $ctx6.ProbeRuns['take1'].From -eq 1)
    $again = New-HarnessProbeRun -Ctx (& $newCtx $w6 $checked) -Scenario (& $probeScen 'take1')
    & $add "probe run: a directory that is there already is not reused ($($again.Why))" $true ($again.Why -ceq 'the probe directory take1.out is there already' -and $again.Env.Count -eq 0)
    $w6b = Join-Path $root 'w6b'
    $ctx6b = & $newCtx $w6b $checked
    [IO.File]::WriteAllText((Join-Path $cfgDir 'probe/take1.json'), '{"gain":-7}')
    $changedRun = New-HarnessProbeRun -Ctx $ctx6b -Scenario (& $probeScen 'take1')
    [IO.File]::WriteAllText((Join-Path $cfgDir 'probe/take1.json'), '{"gain":-6}')
    & $add "probe run: an input changed since it was checked is not given to the plugin, and no copy is left ($($changedRun.Why))" $true (
        $changedRun.Why -ceq 'probe file probe/take1.json changed since it was checked' -and -not (Test-Path -LiteralPath (Join-Path $w6b 'take1.probe-EXAMPLE_PROBE_SCRIPT.json')) -and -not $ctx6b.ProbeRuns.Contains('take1'))
    $unchecked = New-HarnessProbeRun -Ctx (& $newCtx (Join-Path $root 'w6c') @{}) -Scenario (& $probeScen 'take1')
    & $add "probe run: a file that was not checked before the start is never copied ($($unchecked.Why))" $true ($unchecked.Why -ceq 'probe file probe/take1.json was not checked before the start')
    # The limit itself: <work>\take1.out of 140 characters is allowed (a name of 100 then fits in a path of 241), one of
    # 141 is not
    $workOf = { param([int]$DirLength) Join-Path $root ('d' * ($DirLength - $root.Length - 11)) }
    $at140 = New-HarnessProbeRun -Ctx (& $newCtx (& $workOf 140) $checked) -Scenario (& $probeScen 'take1')
    $dir140 = Join-Path (& $workOf 140) 'take1.out'
    & $add "probe run: a directory path of 140 characters is allowed ($($dir140.Length) characters; $($at140.Why))" $false ($null -eq $at140.Why -and $dir140.Length -eq 140 -and (Test-Path -LiteralPath $dir140 -PathType Container))
    $deep = & $workOf 141
    $tooLong = New-HarnessProbeRun -Ctx (& $newCtx $deep $checked) -Scenario (& $probeScen 'take1')
    & $add "probe run: a directory path of 141 characters, one over the limit, is refused before the render starts ($($tooLong.Why))" $true (
        $tooLong.Why -ceq 'the probe directory path is too long for a plugin to write into it' -and (Join-Path $deep 'take1.out').Length -eq 141 -and -not (Test-Path -LiteralPath (Join-Path $deep 'take1.out')))
    # A read-only file of the configuration gives a copy that is not read-only; a copy an earlier launch left is replaced
    $roSource = Join-Path $cfgDir 'probe/take1.json'
    [IO.File]::SetAttributes($roSource, [IO.FileAttributes]::ReadOnly)
    try { $roRun = New-HarnessProbeRun -Ctx (& $newCtx (Join-Path $root 'w6e') $checked) -Scenario (& $probeScen 'take1') }
    finally { [IO.File]::SetAttributes($roSource, [IO.FileAttributes]::Normal) }
    $roCopy = Join-Path $root 'w6e/take1.probe-EXAMPLE_PROBE_SCRIPT.json'
    & $add "probe run: the copy of a read-only file of the configuration is not read-only ($($roRun.Why))" $false (
        $null -eq $roRun.Why -and [int]([IO.File]::GetAttributes($roCopy) -band [IO.FileAttributes]::ReadOnly) -eq 0)
    $w6f = Join-Path $root 'w6f'
    $null = New-Item -ItemType Directory -Force -Path $w6f
    [IO.File]::WriteAllText((Join-Path $w6f 'take1.probe-EXAMPLE_PROBE_SCRIPT.json'), 'left by an earlier launch')
    $overRun = New-HarnessProbeRun -Ctx (& $newCtx $w6f $checked) -Scenario (& $probeScen 'take1')
    & $add "probe run: a copy an earlier launch left is replaced by one with the checked bytes ($($overRun.Why))" $false (
        $null -eq $overRun.Why -and (Get-FileHash -LiteralPath (Join-Path $w6f 'take1.probe-EXAMPLE_PROBE_SCRIPT.json') -Algorithm SHA256).Hash.ToLowerInvariant() -ceq $wantSha)
    $plain = New-HarnessProbeRun -Ctx (& $newCtx (Join-Path $root 'w6d') $checked) -Scenario ([pscustomobject]@{ id = 'x'; kind = 'render'; probe = $null })
    & $add 'probe run: nothing for a render without probe' $false ($null -eq $plain.Why -and $plain.Env.Count -eq 0)

    # Collecting (Save-HarnessProbeFiles) with a hand-made Keep, Ctx and directory
    $resDir = Join-Path $root 'results'
    $null = New-Item -ItemType Directory -Force -Path $resDir
    $outside = Join-Path $root 'outside'
    $null = New-Item -ItemType Directory -Force -Path $outside
    [IO.File]::WriteAllText((Join-Path $outside 'secret.json'), 'not the harness''s')
    $made = { param([string]$WorkName, [string]$ScId = 'take1', [string]$WorkRoot = $root)
        $c = & $newCtx (Join-Path $WorkRoot $WorkName) $checked
        $c.Started.Add([pscustomobject]@{ Pid = 111; StartUtc = $null }) # the learn launch, before the run
        $r = New-HarnessProbeRun -Ctx $c -Scenario (& $probeScen $ScId)
        if ($r.Why) { throw $r.Why }
        $c.Started.Add([pscustomobject]@{ Pid = 4242; StartUtc = $null }) # the scenario's own render
        @{ Ctx = $c; Out = $r.Env['EXAMPLE_PROBE_OUT'] } }
    $write = { param([string]$Into, [string[]]$Leaves) foreach ($l in $Leaves) { [IO.File]::WriteAllText((Join-Path $Into $l), "{""leaf"":""$l""}") } }
    $collect = { param($m, [string]$KeepStamp, [string]$Status = 'PASS', [string]$ScId = 'take1') $k = New-HarnessKeep -ResultDir $resDir -Stamp $KeepStamp
        @{ Keep = $k; Got = (Save-HarnessProbeFiles -Keep $k -Ctx $m.Ctx -Scenario (& $probeScen $ScId) -Round 1 -Status $Status -Detail 'frames=1') } }
    $m7 = & $made 'w7'
    & $write $m7.Out @('step-001.json', 'final.json', 'final.json.4242.tmp')
    $r7 = & $collect $m7 'p7'
    $dest7 = Join-Path $resDir 'renders/p7/run1/take1.out'
    $f7 = $r7.Got.Facts
    $hashOk = @($f7.files | Where-Object { $_.sha256 -cne (Get-HarnessSha256 (Join-Path $dest7 $_.name)) -or $_.bytes -ne ([IO.FileInfo]::new((Join-Path $dest7 $_.name))).Length }).Count -eq 0
    & $add "probe collection: the files move to run1/<id>.out/ with their names, sizes and hashes; the detail says how many ($($r7.Got.Status): $($r7.Got.Detail))" $false (
        $r7.Got.Status -ceq 'PASS' -and $r7.Got.Detail -ceq 'frames=1; probe: 3 files collected, 75 bytes, 1 temporary' -and $f7.dir -ceq 'run1/take1.out' -and $f7.collected -eq 3 -and $f7.left -eq 0 -and $f7.temporary -eq 1 -and
        (@($f7.files | ForEach-Object { $_.name }) -join ',') -ceq 'final.json,final.json.4242.tmp,step-001.json' -and $hashOk -and @(Get-ChildItem -LiteralPath $m7.Out -Force).Count -eq 0 -and $f7.pid -eq 4242 -and
        $f7.bytes -eq 75 -and (Test-Path -LiteralPath (Join-Path $resDir 'renders/p7/manifest.jsonl')))
    & $add 'probe collection: the variables are recorded: the input''s key, sha256 and bytes; the directory''s min' $false (
        $f7.variables.Count -eq 2 -and $f7.variables[0].name -ceq 'EXAMPLE_PROBE_SCRIPT' -and $f7.variables[0].path -ceq 'probe/take1.json' -and $f7.variables[0].sha256 -ceq $wantSha -and $f7.variables[0].bytes -eq 11 -and
        $null -eq $f7.variables[0].min -and $f7.variables[1].kind -ceq 'dir' -and $null -eq $f7.variables[1].path -and $f7.variables[1].min -eq 1 -and $f7.variables[1].plugin -ceq 'tb')
    # The same run directory once more (another scenario of the run): claimed once, so it is used again, not refused
    $m7b = & $made 'w7b' 'take2'
    & $write $m7b.Out @('final.json')
    $again7 = Save-HarnessProbeFiles -Keep $r7.Keep -Ctx $m7b.Ctx -Scenario (& $probeScen 'take2') -Round 1 -Status 'PASS'
    & $add "probe collection: the run directory is claimed once: the next scenario of the run (and keep) uses it again ($($again7.Detail))" $false (
        $again7.Status -ceq 'PASS' -and (Test-Path -LiteralPath (Join-Path $resDir 'renders/p7/run1/take2.out/final.json')) -and '' -ceq (Get-HarnessKeepClaim $r7.Keep) -and $r7.Keep.Checked)
    $m7c = & $made 'w7c'
    & $write $m7c.Out @('final.json')
    $other7 = & $collect $m7c 'p7'
    & $add "probe collection: another run that started in the same second finds the run directory taken: nothing is moved ($($other7.Got.Status): $($other7.Got.Detail))" $true ($other7.Got.Status -ceq 'INCOMPLETE' -and $other7.Got.Detail -clike '*manifest.jsonl is there already*' -and (Test-Path -LiteralPath (Join-Path $m7c.Out 'final.json')))
    $m8 = & $made 'w8'
    & $write $m8.Out @('final.json', 'step-001.json')
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $resDir 'renders/p8/run1/take1.out')
    [IO.File]::WriteAllText((Join-Path $resDir 'renders/p8/run1/take1.out/final.json'), 'taken')
    $r8 = & $collect $m8 'p8'
    & $add "probe collection: a place that is taken is never overwritten: that file stays in the work directory ($($r8.Got.Detail))" $true (
        $r8.Got.Status -ceq 'INCOMPLETE' -and $r8.Got.Detail -clike '*; not collected: final.json is there already and is never overwritten*' -and [IO.File]::ReadAllText((Join-Path $resDir 'renders/p8/run1/take1.out/final.json')) -ceq 'taken' -and
        (Test-Path -LiteralPath (Join-Path $m8.Out 'final.json')) -and $r8.Got.Facts.left -eq 1 -and $r8.Got.Facts.collected -eq 1)
    $m9 = & $made 'w9'
    & $write $m9.Out @('final.json')
    $m9.Ctx.StillRunning = [pscustomobject]@{ Pid = 4242; Label = 'take1'; Lock = $null }
    $r9 = & $collect $m9 'p9'
    & $add "probe collection: nothing is looked at while a REAPER of the round may still write ($($r9.Got.Detail))" $true (
        $r9.Got.Status -ceq 'INCOMPLETE' -and $r9.Got.Detail -clike '*; probe: nothing collected: a REAPER of this round could not be ended and may still write there' -and (Test-Path -LiteralPath (Join-Path $m9.Out 'final.json')) -and
        $null -eq $r9.Got.Facts.left -and -not (Test-Path -LiteralPath (Join-Path $resDir 'renders/p9')))
    $m10 = & $made 'w10'
    Remove-Item -LiteralPath $m10.Out
    New-DirLink $m10.Out $outside
    $r10 = & $collect $m10 'p10'
    & $add "probe collection: a directory replaced by a junction is neither followed nor emptied ($($r10.Got.Detail))" $true (
        $r10.Got.Status -ceq 'INCOMPLETE' -and $r10.Got.Detail -clike '*nothing collected: the directory was replaced by a link or junction' -and (Test-Path -LiteralPath (Join-Path $outside 'secret.json')) -and
        -not (Test-Path -LiteralPath (Join-Path $resDir 'renders/p10')))
    Remove-Item -LiteralPath $m10.Out # the junction only
    # The work directory reached through a junction above it (a result directory may be): collected all the same
    $realAbove = Join-Path $root 'real-above'
    $null = New-Item -ItemType Directory -Force -Path $realAbove
    $viaLink = Join-Path $root 'via'
    New-DirLink $viaLink $realAbove
    $m11 = & $made 'w11' 'take1' $viaLink
    & $write $m11.Out @('final.json')
    $r11 = & $collect $m11 'p11'
    & $add "probe collection: a link above the work directory is allowed; only the directory itself may not be one ($($r11.Got.Detail))" $false ($r11.Got.Status -ceq 'PASS' -and $r11.Got.Facts.collected -eq 1)
    $m12 = & $made 'w12'
    & $write $m12.Out @('final.json')
    $r12 = & $collect $m12 'p12' 'FAIL'
    & $add "probe collection: a failed render stays FAIL, its files are collected all the same ($($r12.Got.Detail))" $true ($r12.Got.Status -ceq 'FAIL' -and $r12.Got.Facts.collected -eq 1)
    $m13 = & $made 'w13'
    & $write $m13.Out @('final.json')
    $k13 = New-HarnessKeep -ResultDir $resDir -Stamp 'p13'
    $k13.Checked = $true; $k13.Refused = 'renders/p13 would not be under the result directory'
    $r13 = Save-HarnessProbeFiles -Keep $k13 -Ctx $m13.Ctx -Scenario (& $probeScen 'take1') -Round 1 -Status 'PASS'
    & $add "probe collection: a refused run directory moves nothing ($($r13.Detail))" $true (
        $r13.Status -ceq 'INCOMPLETE' -and $r13.Detail -clike '*not collected: renders/p13 would not be under the result directory*' -and (Test-Path -LiteralPath (Join-Path $m13.Out 'final.json')) -and $r13.Facts.left -eq 1 -and $null -eq $r13.Facts.dir)
    $c14 = & $newCtx (Join-Path $root 'w14') $checked
    $r14 = Save-HarnessProbeFiles -Keep (New-HarnessKeep -ResultDir $resDir -Stamp 'p14') -Ctx $c14 -Scenario (& $probeScen 'take1') -Round 1 -Status 'PASS' -Detail 'x'
    & $add "probe collection: a render that never made its directory is not a pass ($($r14.Detail))" $true ($r14.Status -ceq 'INCOMPLETE' -and $r14.Detail -ceq 'x; probe: the directory was not made' -and $null -eq $r14.Facts.dir -and $null -eq $r14.Facts.pid)
    # A directory this round did not make is not looked at, even when it is there
    $c14b = & $newCtx (Join-Path $root 'w14b') $checked
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'w14b/take1.out'); & $write (Join-Path $root 'w14b/take1.out') @('final.json')
    $r14b = Save-HarnessProbeFiles -Keep (New-HarnessKeep -ResultDir $resDir -Stamp 'p14b') -Ctx $c14b -Scenario (& $probeScen 'take1') -Round 1 -Status 'PASS'
    & $add 'probe collection: a directory that is there but was not made by this round is not collected from' $true ($r14b.Status -ceq 'INCOMPLETE' -and (Test-Path -LiteralPath (Join-Path $root 'w14b/take1.out/final.json')))
    $m15 = & $made 'w15'
    $null = 1..10001 | ForEach-Object { [IO.File]::Create((Join-Path $m15.Out "e$_.json")).Dispose() }
    $r15 = & $collect $m15 'p15'
    & $add "probe collection: more than 10000 entries: nothing is collected ($($r15.Got.Detail))" $true ($r15.Got.Status -ceq 'INCOMPLETE' -and $r15.Got.Detail -clike '*nothing collected: more than 10000 entries' -and -not (Test-Path -LiteralPath (Join-Path $resDir 'renders/p15')))
    $m16 = & $made 'w16'
    & $write $m16.Out @('final.json', 'step-001.json')
    $held = [IO.File]::Open((Join-Path $m16.Out 'final.json'), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { $r16 = & $collect $m16 'p16' } finally { $held.Dispose() }
    $cases.Add((Get-WindowsCase "probe collection: a file held open (tried again three times) stays where it is and the row is INCOMPLETE ($($r16.Got.Detail))" $true {
        $r16.Got.Status -ceq 'INCOMPLETE' -and $r16.Got.Detail -clike '*final.json could not be moved there*' -and (Test-Path -LiteralPath (Join-Path $m16.Out 'final.json')) -and $r16.Got.Facts.collected -eq 1 -and $r16.Got.Facts.left -eq 1 }))
    # A file another program holds for a moment (a scanner): a retry moves it. The holder says when it has the file open
    $m16b = & $made 'w16b'
    & $write $m16b.Out @('final.json')
    $heldMark = Join-Path $root 'w16b-held'
    $holdPsi = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($part in '-NoProfile', '-NonInteractive', '-Command', '$h = [IO.File]::Open($env:HOLD_FILE, ''Open'', ''Read'', ''None''); [IO.File]::WriteAllText($env:HOLD_MARK, ''x''); Start-Sleep -Milliseconds 150; $h.Dispose()') { $holdPsi.ArgumentList.Add($part) }
    $holdPsi.UseShellExecute = $false; $holdPsi.CreateNoWindow = $true
    $holdPsi.Environment['HOLD_FILE'] = Join-Path $m16b.Out 'final.json'; $holdPsi.Environment['HOLD_MARK'] = $heldMark
    $holdProc = [Diagnostics.Process]::Start($holdPsi)
    $holdUntil = [datetime]::UtcNow.AddSeconds(20)
    while (-not (Test-Path -LiteralPath $heldMark) -and -not $holdProc.HasExited -and [datetime]::UtcNow -lt $holdUntil) { Start-Sleep -Milliseconds 10 }
    $wasHeld = Test-Path -LiteralPath $heldMark
    $r16b = & $collect $m16b 'p16b'
    $null = $holdProc.WaitForExit(20000)
    $cases.Add((Get-WindowsCase "probe collection: a file another program holds for a moment is moved on a retry ($($r16b.Got.Status): $($r16b.Got.Detail))" $false {
        $wasHeld -and $r16b.Got.Status -ceq 'PASS' -and $r16b.Got.Facts.collected -eq 1 -and -not (Test-Path -LiteralPath (Join-Path $m16b.Out 'final.json')) }))
    # Only a sharing violation is tried again (Start-Sleep counted, not slept): three times for a held file, never for one
    # that is gone
    $renders = (Get-Command Move-HarnessKeptFile).Module
    $naps = [Collections.Generic.List[int]]::new()
    & $renders { param($l) Set-Item function:script:Start-Sleep { param([int]$Milliseconds) $l.Add($Milliseconds) }.GetNewClosure() } $naps
    try {
        $goneWhy = Move-HarnessKeptFile -From (Join-Path $root 'no-such.json') -To (Join-Path $resDir 'renders/p16c/gone.json') -ResultDir $resDir -Retry
        $goneNaps = $naps.Count
        $heldFile = Join-Path $root 'held-16c.json'; [IO.File]::WriteAllText($heldFile, '{}')
        $h16c = [IO.File]::Open($heldFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        try { $heldWhy = Move-HarnessKeptFile -From $heldFile -To (Join-Path $resDir 'renders/p16c/held.json') -ResultDir $resDir -Retry } finally { $h16c.Dispose() }
    } finally { & $renders { Remove-Item function:script:Start-Sleep } }
    $cases.Add((Get-WindowsCase "probe collection: a move is tried again only after a sharing violation: three times, 200 ms apart, for a held file; never for a file that is gone ($goneNaps, then $($naps.Count))" $true {
        $goneWhy -clike 'gone.json could not be moved there: *' -and $goneNaps -eq 0 -and $heldWhy -clike 'held.json could not be moved there: *' -and $naps.Count -eq 3 -and
        @($naps | Where-Object { $_ -ne 200 }).Count -eq 0 -and (Test-Path -LiteralPath $heldFile) }))
    # A collected file whose hash cannot be taken: the row says which, it has no hash or size, and it stays under renders
    $m16d = & $made 'w16d'
    & $write $m16d.Out @('final.json', 'step-001.json')
    $unreadableHash = { param([string]$Path) if ($Path -clike '*take1.out?final.json') { throw 'the file is in use by another process' }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $r16d = Invoke-WithModuleStub 'Save-HarnessProbeFiles' 'Get-HarnessSha256' $unreadableHash { & $collect $m16d 'p16d' }
    $f16d = @($r16d.Got.Facts.files | Where-Object { $_.name -ceq 'final.json' })
    & $add "probe collection: a collected file that cannot be read back: INCOMPLETE with its name, no sha256 or bytes, and it stays under renders ($($r16d.Got.Detail))" $true (
        $r16d.Got.Status -ceq 'INCOMPLETE' -and $r16d.Got.Detail -ceq 'frames=1; probe: 2 files collected, 24 bytes; probe: collected, but final.json could not be read: the file is in use by another process' -and
        $f16d.Count -eq 1 -and $null -eq $f16d[0].sha256 -and $null -eq $f16d[0].bytes -and (Test-Path -LiteralPath (Join-Path $resDir 'renders/p16d/run1/take1.out/final.json')))
    # Held for a moment (two sharing violations): read on a retry
    $m16e = & $made 'w16e'
    & $write $m16e.Out @('final.json')
    $busy = @{ N = 0 }
    $briefly = { param([string]$Path)
        if ($Path -clike '*take1.out?final.json') { $busy.N++; if ($busy.N -le 2) { throw [IO.IOException]::new('held by another process', -2147024864) } }
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }.GetNewClosure()
    $r16e = Invoke-WithModuleStub 'Save-HarnessProbeFiles' 'Get-HarnessSha256' $briefly { & $collect $m16e 'p16e' }
    & $add "probe collection: a collected file held for a moment is read on a retry ($($r16e.Got.Status): $($r16e.Got.Detail); $($busy.N) reads)" $false (
        $r16e.Got.Status -ceq 'PASS' -and $busy.N -eq 3 -and $r16e.Got.Facts.files[0].sha256 -ceq (Get-HarnessSha256 (Join-Path $resDir 'renders/p16e/run1/take1.out/final.json')))
    # An input copy that cannot be read back: noted, and the files are collected all the same
    $m16f = & $made 'w16f'
    & $write $m16f.Out @('final.json')
    $inputHeld = { param([string]$Path) if ($Path -clike '*take1.probe-EXAMPLE_PROBE_SCRIPT.json') { throw 'the file is in use by another process' }; (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    $r16f = Invoke-WithModuleStub 'Save-HarnessProbeFiles' 'Get-HarnessSha256' $inputHeld { & $collect $m16f 'p16f' }
    & $add "probe collection: an input copy that cannot be read back is INCOMPLETE, and the files are collected all the same ($($r16f.Got.Detail))" $true (
        $r16f.Got.Status -ceq 'INCOMPLETE' -and $r16f.Got.Detail -ceq 'frames=1; probe: the probe input EXAMPLE_PROBE_SCRIPT could not be read back: the file is in use by another process; probe: 1 file collected, 21 bytes' -and
        $null -ne $r16f.Got.Facts -and $r16f.Got.Facts.collected -eq 1 -and (Test-Path -LiteralPath (Join-Path $resDir 'renders/p16f/run1/take1.out/final.json')))
    # A directory swapped for a link after its attributes were read: its real path is not the work directory's leaf
    $m16g = & $made 'w16g'
    & $write $m16g.Out @('final.json')
    $swapped = { param([string]$Path, [int]$Depth = 0) $real = Guard\Resolve-HarnessRealPath $Path $Depth; ($Path -clike '*w16g?take1.out') ? "$real-elsewhere" : $real }
    $r16g = Invoke-WithModuleStub 'Save-HarnessProbeFiles' 'Resolve-HarnessRealPath' $swapped { & $collect $m16g 'p16g' }
    & $add "probe collection: a directory whose real path is not in the work directory (swapped after its attributes were read) is not collected from ($($r16g.Got.Detail))" $true (
        $r16g.Got.Status -ceq 'INCOMPLETE' -and $r16g.Got.Detail -clike '*; probe: nothing collected: the directory was replaced by a link or junction' -and (Test-Path -LiteralPath (Join-Path $m16g.Out 'final.json')) -and
        -not (Test-Path -LiteralPath (Join-Path $resDir 'renders/p16g')))
    $m17 = & $made 'w17'
    & $write $m17.Out @('final.json')
    [IO.File]::WriteAllText((Join-Path $root 'w17/take1.probe-EXAMPLE_PROBE_SCRIPT.json'), '{"gain":0}')
    $r17 = & $collect $m17 'p17'
    & $add "probe collection: an input copy the launch changed makes the row INCOMPLETE ($($r17.Got.Detail))" $true ($r17.Got.Status -ceq 'INCOMPLETE' -and $r17.Got.Detail -clike '*; probe: the probe input EXAMPLE_PROBE_SCRIPT changed during the launch*' -and $r17.Got.Facts.collected -eq 1)
    $m18 = & $made 'w18'
    $r18 = & $collect $m18 'p18'
    & $add "probe collection: an empty directory with min 1 is no evidence ($($r18.Got.Detail))" $true ($r18.Got.Status -ceq 'INCOMPLETE' -and $r18.Got.Detail -ceq 'frames=1; probe: 0 files collected, 0 bytes; not collected: 0 files to collect, fewer than the 1 asked for (min)' -and $null -eq $r18.Got.Facts.dir)
    $noDir = [pscustomobject]@{ id = 'take1'; kind = 'render'; probe = [ordered]@{ EXAMPLE_PROBE_SCRIPT = (& $entry 'EXAMPLE_PROBE_SCRIPT' 'file' 'probe/take1.json') } }
    $c19 = & $newCtx (Join-Path $root 'w19') $checked
    $null = New-HarnessProbeRun -Ctx $c19 -Scenario $noDir
    $r19 = Save-HarnessProbeFiles -Keep (New-HarnessKeep -ResultDir $resDir -Stamp 'p19') -Ctx $c19 -Scenario $noDir -Round 1 -Status 'PASS' -Detail 'x'
    & $add 'probe collection: without a dir variable the row keeps its status and lists the variables' $false (
        $r19.Status -ceq 'PASS' -and $r19.Detail -ceq 'x' -and $null -eq $r19.Facts.dir -and $r19.Facts.files.Count -eq 0 -and $r19.Facts.collected -eq 0 -and $r19.Facts.left -eq 0 -and $r19.Facts.variables.Count -eq 1)
    $r20 = Save-HarnessProbeFiles -Keep (New-HarnessKeep -ResultDir $resDir -Stamp 'p20') -Ctx @{ Work = $work } -Scenario (& $probeScen 'take1') -Round 1 -Status 'FAIL' -Detail 'x'
    & $add "probe collection: an unexpected error is INCOMPLETE (FAIL stays FAIL) with no facts, never thrown ($($r20.Detail))" $true ($r20.Status -ceq 'FAIL' -and $r20.Detail -clike 'x; probe: collection stopped on an unexpected error: *' -and $null -eq $r20.Facts)

    # The facts of the row and of the manifest line: dir relative to the result directory; a null dir stays null
    $rowFacts = ConvertTo-HarnessProbeRowFacts $f7 'renders/p7'
    $keptFacts = ConvertTo-HarnessKeptFacts ([ordered]@{ output = [ordered]@{ path = 'run1/take1.wav' }; stems = @(); comparison = $null; probe = $f7 }) 'renders/p7'
    $nullDir = ConvertTo-HarnessProbeRowFacts $r18.Got.Facts 'renders/p18'
    & $add 'probe facts: the row and facts.kept name the directory from the result directory; a null dir and null facts stay null' $false (
        $rowFacts['dir'] -ceq 'renders/p7/run1/take1.out' -and $keptFacts['probe']['dir'] -ceq 'renders/p7/run1/take1.out' -and $keptFacts['output']['path'] -ceq 'renders/p7/run1/take1.wav' -and
        $null -eq $nullDir['dir'] -and $null -eq (ConvertTo-HarnessProbeRowFacts $null 'renders/x') -and $rowFacts['files'][0]['name'] -ceq 'final.json' -and $f7.dir -ceq 'run1/take1.out' -and
        $null -eq (ConvertTo-HarnessKeptFacts ([ordered]@{ output = $null; stems = @(); comparison = $null; probe = $null }) 'renders/x')['probe'])
    $leaky = [ordered]@{ variables = @([ordered]@{ name = 'EXAMPLE_PROBE_SCRIPT'; path = 'D:\Plug-ins\probe\take1.json' }); dir = 'run1/take1.out'
        files = @([ordered]@{ name = 'final.json'; note = "Could not find a part of the path 'C:\audio work\x.json'." }) }
    $maskedText = ConvertTo-HarnessJsonText -Value (ConvertTo-HarnessProbeRowFacts $leaky 'renders/p7')
    & $add "probe facts: a local path anywhere in the probe facts is masked in the row ($maskedText)" $true (
        $maskedText -cnotmatch '[A-Za-z]:[\\/]' -and $maskedText.Contains('"path":"<path>"') -and $maskedText.Contains('renders/p7/run1/take1.out'))

    # The cleanup after a green round: never recursive, never through a link
    $emptyDir = Join-Path $root 'clean-empty'; $null = New-Item -ItemType Directory -Path $emptyDir
    $fullDir = Join-Path $root 'clean-full'; $null = New-Item -ItemType Directory -Path $fullDir; [IO.File]::WriteAllText((Join-Path $fullDir 'x.json'), '{}')
    $linkDir = Join-Path $root 'clean-link'; New-DirLink $linkDir $emptyDir
    $linkGone = Remove-HarnessEmptyDirectory -Path $linkDir
    $fileOnly = Join-Path $root 'clean-file.json'; [IO.File]::WriteAllText($fileOnly, '{}')
    & $add 'probe cleanup: an empty directory is removed; one with a file in it, a junction and a file are left as they are' $true (
        -not $linkGone -and (Test-Path -LiteralPath $linkDir) -and -not (Remove-HarnessEmptyDirectory -Path $fullDir) -and (Test-Path -LiteralPath (Join-Path $fullDir 'x.json')) -and
        -not (Remove-HarnessEmptyDirectory -Path $fileOnly) -and (Test-Path -LiteralPath $fileOnly -PathType Leaf) -and
        (Remove-HarnessEmptyDirectory -Path $emptyDir) -and -not (Test-Path -LiteralPath $emptyDir) -and -not (Remove-HarnessEmptyDirectory -Path (Join-Path $root 'nothing-here')))
    Remove-Item -LiteralPath $linkDir, $viaLink # the junctions only
    $cases
}

# ---------------------------------------------------------------- plugin reports and windows
function Get-ReportCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    # A condition that looks into what may be missing: missing is false, not a group that throws
    $holds = { param([scriptblock]$Condition) try { [bool](& $Condition) } catch { $false } }
    # The variable that tells a plugin where to write: never one that Windows, a runtime, REAPER or WebView2 reads
    & $add 'report variable: a name of the plugin''s own is accepted' $false ($null -eq (Test-HarnessReportEnvName 'FIXTURE_REPORT_JSON'))
    $refused = 'APPDATA', 'LOCALAPPDATA', 'USERPROFILE', 'PATH', 'TEMP', 'TMP', 'SYSTEMROOT', 'COMSPEC', 'PSMODULEPATH', 'WEBVIEW2_USER_DATA_FOLDER', 'REAPER_HARNESS_JOB', 'COR_PROFILER',
        'CORECLR_PROFILER', 'COMPLUS_X', 'DOTNET_STARTUP_HOOKS', 'POWERSHELL_X', 'VST3_PATH', 'JUCE_X', 'fixture_report', 'AB', '1ABC'
    $let = @($refused | Where-Object { $null -eq (Test-HarnessReportEnvName $_) })
    & $add "report variable: system, runtime, REAPER and WebView2 names, lower case and short names are refused (let through: $($let -join ', '))" $true ($let.Count -eq 0)
    & $add 'report variable: the reason names the prefix' $true ((Test-HarnessReportEnvName 'WEBVIEW2_X') -clike "*starts with WEBVIEW2_*")
    # What REAPER loads reads some too: ReaScript's Python and Lua, Qt in a plugin; and the Unix-style home and temp
    $loaded = @(
        @{ L = 'PYTHON names (ReaScript''s Python reads PYTHONHOME and PYTHONPATH)'; N = 'PYTHONHOME', 'PYTHONPATH', 'PYTHONSTARTUP'; W = 'PYTHON' }
        @{ L = 'LUA_ names (Lua reads LUA_PATH and LUA_CPATH)'; N = 'LUA_PATH', 'LUA_CPATH', 'LUA_INIT'; W = 'LUA_' }
        @{ L = 'QT_ names (Qt loads plugins from QT_PLUGIN_PATH)'; N = 'QT_PLUGIN_PATH', 'QT_QPA_PLATFORM'; W = 'QT_' }
        @{ L = 'HOME'; N = @('HOME'); W = '' }
        @{ L = 'TMPDIR'; N = @('TMPDIR'); W = '' }
    )
    foreach ($c in $loaded) {
        $why = @(foreach ($n in $c.N) { [string](Test-HarnessReportEnvName $n) })
        & $add "report variable: refused, $($c.L) ($($why -join ' | '))" $true ($why.Count -eq $c.N.Count -and @($why | Where-Object { -not $_ -or ($c.W -and $_ -cnotlike "*starts with $($c.W),*") }).Count -eq 0)
    }
    # The families that load a file or take options in whatever a plugin links (TLS, proxies, language runtimes, git,
    # browsers): refused for a probe variable and at launch (-Strict); a report variable keeps the list of the released
    # version, so a configuration valid before stays valid
    $families = @(
        @{ L = 'TLS names (a key log, a CA bundle)'; N = 'SSLKEYLOGFILE', 'SSL_CERT_FILE', 'OPENSSL_CONF', 'CURL_CA_BUNDLE', 'REQUESTS_CA_BUNDLE'; W = '' }
        @{ L = 'runtime names (Node, Java, Perl, Ruby)'; N = 'NODE_OPTIONS', 'JAVA_TOOL_OPTIONS', 'JDK_JAVA_OPTIONS', 'PERL5LIB', 'RUBYOPT'; W = '' }
        @{ L = 'git and browser names'; N = 'GIT_SSH_COMMAND', 'CHROME_PATH', 'MSEDGE_ARGS'; W = '' }
        @{ L = 'proxy names (HTTP_PROXY, HTTPS_PROXY, NO_PROXY, ALL_PROXY and any name ending in _PROXY)'; N = 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY', 'ALL_PROXY', 'MY_PROXY'; W = '' }
        @{ L = 'names only the prefix HTTP, NO_PROXY or ALL_PROXY catches (not ending in _PROXY)'; N = 'HTTP_CA_FILE', 'HTTPS_CA_FILE', 'NO_PROXY_LIST', 'ALL_PROXY_X'; W = '' }
    )
    foreach ($c in $families) {
        $why = @(foreach ($n in $c.N) { [string](Test-HarnessReportEnvName $n -What 'a probe variable' -Strict) })
        & $add "probe variable: refused, $($c.L) ($($why -join ' | '))" $true ($why.Count -eq $c.N.Count -and @($why | Where-Object { -not $_ -or $_ -cnotlike '*; a probe variable may not set it' }).Count -eq 0)
        $reportLet = @($c.N | Where-Object { $null -ne (Test-HarnessReportEnvName $_) })
        & $add "report variable: accepted as in the released version, $($c.L) (refused: $($reportLet -join ', '))" $false ($reportLet.Count -eq 0)
    }
    # One name, two answers: a report may have it, a probe variable may not
    $sameName = @(
        @{ N = 'NODE_REPORT'; T = "'NODE_REPORT' starts with NODE_, which REAPER, what it loads, WebView2, a runtime or the harness reads; a probe variable may not set it" }
        @{ N = 'HTTP_REPORT_PATH'; T = "'HTTP_REPORT_PATH' starts with HTTP, which REAPER, what it loads, WebView2, a runtime or the harness reads; a probe variable may not set it" }
        @{ N = 'MY_PROXY'; T = "'MY_PROXY' ends with _PROXY, which network libraries read; a probe variable may not set it" }
    )
    & $add "report variable: NODE_REPORT, HTTP_REPORT_PATH and MY_PROXY are accepted for a report" $false (@($sameName | Where-Object { $null -ne (Test-HarnessReportEnvName $_.N) }).Count -eq 0)
    foreach ($c in $sameName) {
        $probeWhy = Test-HarnessReportEnvName $c.N -What 'a probe variable' -Strict
        & $add "probe variable: $($c.N) is refused, with the reason ($probeWhy)" $true ($probeWhy -ceq $c.T)
    }
    $strictLet = @($refused | Where-Object { $null -eq (Test-HarnessReportEnvName $_ -Strict) })
    & $add "probe variable: every name a report may not have is refused too (let through: $($strictLet -join ', '))" $true ($strictLet.Count -eq 0)
    & $add 'report variable: names that only contain a refused word are accepted, for a probe variable too (PROXY_X, MY_HTTP, NODEX is not NODE_)' $false (@(@('PROXY_X', 'MY_HTTP', 'NODEX', 'GITX') | Where-Object { $null -ne (Test-HarnessReportEnvName $_ -Strict) }).Count -eq 0)
    # The same list names who would set it: a report (default), a probe variable, the harness
    & $add 'report variable: -What names who would set it; without it every text says a report' $true (
        (Test-HarnessReportEnvName 'APPDATA' -What 'a probe variable') -ceq "'APPDATA' is a variable Windows or a runtime reads; a probe variable may not set it" -and
        (Test-HarnessReportEnvName 'REAPER_X' -What 'the harness') -clike "*starts with REAPER_, *; the harness may not set it" -and
        (Test-HarnessReportEnvName 'APPDATA') -ceq "'APPDATA' is a variable Windows or a runtime reads; a report may not set it")
    & $add 'report variable: a name with a line break after it is refused (the pattern holds for the whole text)' $true ((Test-HarnessReportEnvName "FIXTURE_REPORT_JSON`n") -clike '*must match*')
    # The plan of one step: only plugins of the layout that declare a report
    $rep = { param($Env, [string[]]$Fields, $PidField = 'pid') [pscustomobject]@{ Env = $Env; Fields = $Fields; PidField = $PidField; PeriodMs = 250 } }
    $plugins = [ordered]@{ rec = [pscustomobject]@{ Report = (& $rep 'REC_JSON' @('blocks', 'opens')) }; mon = [pscustomobject]@{ Report = $null }; spare = [pscustomobject]@{ Report = (& $rep 'SPARE_JSON' @('x') '') } }
    $layout = [pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'Voice'; Fx = @([pscustomobject]@{ Plugin = 'mon' }, [pscustomobject]@{ Plugin = 'rec' }) }) }
    $plan = Get-HarnessReportPlan -Plugins $plugins -Layout $layout -Work $Tmp -Name 'sc'
    & $add 'report plan: only the plugins of the layout that declare a report, each with a file of this step in the work directory' $false (
        $plan.Count -eq 1 -and $plan[0].Plugin -ceq 'rec' -and $plan[0].Path -ceq (Join-Path $Tmp 'sc.report-rec.json') -and $plan[0].Copy -ceq (Join-Path $Tmp 'sc.report-rec.copy-'))
    $vars = Get-HarnessReportEnvironment $plan
    $jobRows = @(ConvertTo-HarnessReportJob $plan)
    & $add 'report plan: the variable names that file; the driver gets the file, the prefix of the copies and the period in seconds' $false (
        $vars.Count -eq 1 -and $vars['REC_JSON'] -ceq $plan[0].Path -and $jobRows.Count -eq 1 -and $jobRows[0].path -ceq $plan[0].Path -and $jobRows[0].copy -ceq $plan[0].Copy -and $jobRows[0].period -eq 0.25)
    $none = Get-HarnessReportPlan -Plugins $plugins -Layout ([pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'A'; Fx = @([pscustomobject]@{ Plugin = 'mon' }) }) }) -Work $Tmp -Name 'sc'
    & $add 'report plan: a layout without a reporting plugin sets no variable' $true ($none.Count -eq 0 -and (Get-HarnessReportEnvironment $none).Count -eq 0)
    # One copy, checked
    $copy = Join-Path $Tmp 'report-copy.json'
    $readCopy = { param([string]$Json) [IO.File]::WriteAllText($copy, $Json); Read-HarnessReportCopy -Path $copy -Fields 'blocks', 'opens' -PidField 'pid' -ProcessId 4242 }
    $good = & $readCopy '{"schema":1,"pid":4242,"blocks":120,"opens":2.5,"name":"x","flag":true}'
    & $add 'report copy: the declared fields as numbers, nothing else of the file' $false ($null -eq $good.Problem -and (@($good.Numbers.get_Keys()) -join ',') -ceq 'blocks,opens' -and $good.Numbers['blocks'] -eq 120 -and $good.Numbers['opens'] -eq 2.5)
    $badCopies = @(
        @{ L = 'a copy that is not JSON'; B = 'not json'; W = 'it is not JSON' }
        @{ L = 'a key twice'; B = '{"pid":4242,"blocks":1,"blocks":2,"opens":1}'; W = 'it is not JSON' }
        @{ L = 'a JSON array'; B = '[1,2]'; W = 'it is not a JSON object' }
        @{ L = 'a pid that is a string'; B = '{"pid":"4242","blocks":1,"opens":1}'; W = 'its pid is not an integer' }
        @{ L = 'no pid'; B = '{"blocks":1,"opens":1}'; W = 'its pid is not an integer' }
        @{ L = 'the pid of another process'; B = '{"pid":4243,"blocks":1,"opens":1}'; W = 'it was written by process 4243, not by the REAPER of this step (4242)' }
        @{ L = 'a declared field missing'; B = '{"pid":4242,"blocks":1}'; W = 'it has no field opens' }
        @{ L = 'a declared field null'; B = '{"pid":4242,"blocks":null,"opens":1}'; W = 'it has no field blocks' }
        @{ L = 'a field that is a string'; B = '{"pid":4242,"blocks":"1","opens":1}'; W = 'its field blocks is not a number' }
        @{ L = 'a field that is true'; B = '{"pid":4242,"blocks":true,"opens":1}'; W = 'its field blocks is not a number' }
        @{ L = 'a field too large for a number'; B = '{"pid":4242,"blocks":1e999,"opens":1}'; W = 'its field blocks is not a number' }
        @{ L = 'a copy over 64 KiB'; B = ('{"pid":4242,"blocks":1,"opens":1,"pad":"' + ('x' * 65536) + '"}'); W = 'it is larger than 65536 bytes' }
    )
    foreach ($c in $badCopies) {
        $got = & $readCopy $c.B
        & $add "report copy: $($c.L) is no evidence ($($got.Problem))" $true ($null -eq $got.Numbers -and $got.Problem -ceq $c.W)
    }
    [IO.File]::WriteAllText($copy, '{"blocks":1}')
    $noPid = Read-HarnessReportCopy -Path $copy -Fields 'blocks' -ProcessId 4242
    & $add 'report copy: without a pid field the writer is not asked for' $false ($null -eq $noPid.Problem -and $noPid.Numbers['blocks'] -eq 1)
    # Reading k of a plan, from the driver's word on it
    $reading = { param([hashtable]$Said) (Read-HarnessReportReading -Facts $Said -Plan $plan -K 3 -ProcessId 4242)['rec'] }
    $copyFile = "$($plan[0].Copy)3.json"
    [IO.File]::WriteAllText($copyFile, '{"pid":4242,"blocks":7,"opens":0}')
    $fresh = @(foreach ($st in 'changed', 'quiet') { $got = (& $reading @{ rep1_3 = $st }); $got.Numbers ? $got.Numbers['blocks'] : "none: $($got.Problem)" })
    & $add "report reading: a changed or a quiet reading is read from its copy ($($fresh -join ', '))" $false (($fresh -join ',') -ceq '7,7')
    $words = @(
        @{ S = 'missing'; W = 'the plugin wrote no report (REC_JSON)' }; @{ S = 'toolarge'; W = 'its report is larger than 65536 bytes' }
        @{ S = 'stale'; W = 'no fresh report could be read in time' }; @{ S = 'busy'; W = 'its report kept changing where it had to stay the same: the plugin was still being run' }
        @{ S = 'Changed'; W = 'the driver took no reading' }; @{ S = $null; W = 'the driver took no reading' }
    )
    foreach ($w in $words) {
        $got = & $reading ($w.S ? @{ rep1_3 = $w.S } : @{})
        & $add "report reading: the driver's '$($w.S)' is no evidence ($($got.Problem)), whatever copy there is" $true ($null -eq $got.Numbers -and $got.Problem -ceq $w.W)
    }
    Remove-Item -LiteralPath $copyFile
    & $add 'report reading: a fresh reading without its copy is no evidence' $true ((& $reading @{ rep1_3 = 'changed' }).Problem -ceq 'no copy of it was made')
    # Criteria against two readings
    $val = { param([double]$BlockCount, [double]$OpenCount) [ordered]@{ rec = [pscustomobject]@{ Numbers = [ordered]@{ blocks = $BlockCount; opens = $OpenCount }; Problem = $null } } }
    $bound = { param($Exact = $null, $Min = $null, $Max = $null) [pscustomobject]@{ Exact = $Exact; Min = $Min; Max = $Max } }
    $crit = [ordered]@{ rec = [ordered]@{ opens = [pscustomobject]@{ Delta = (& $bound 20); Value = $null }; blocks = [pscustomobject]@{ Delta = (& $bound -Min 1); Value = (& $bound -Max 1000) } } }
    $okCrit = Test-HarnessReportCriteria -Criteria $crit -Start (& $val 100 3) -End (& $val 150 23)
    & $add "report criteria: a delta and a range met; what was seen is said ($($okCrit.Text))" $false (
        $okCrit.Gaps.Count -eq 0 -and $okCrit.Problems.Count -eq 0 -and $okCrit.Text -ceq 'rec.opens=23 (+20) rec.blocks=150 (+50)' -and $okCrit.Facts['rec']['blocks'].delta -eq 50 -and $okCrit.Facts['rec']['opens'].start -eq 3)
    $critBad = @(
        @{ L = 'a delta one short'; E = (& $val 150 22); W = 'rec.opens grew by 19, expected 20' }
        @{ L = 'a delta one over'; E = (& $val 150 24); W = 'rec.opens grew by 21, expected 20' }
        @{ L = 'a delta under its minimum'; E = (& $val 100 23); W = 'rec.blocks grew by 0, expected 1..' }
        @{ L = 'a value over its maximum'; E = (& $val 1001 23); W = 'rec.blocks is 1001, expected ..1000' }
    )
    foreach ($c in $critBad) {
        $got = Test-HarnessReportCriteria -Criteria $crit -Start (& $val 100 3) -End $c.E
        & $add "report criteria: $($c.L) fails ($($got.Problems -join ' | '))" $true ($got.Gaps.Count -eq 0 -and $got.Problems.Count -eq 1 -and $got.Problems[0] -ceq $c.W)
    }
    $gapStart = [ordered]@{ rec = [pscustomobject]@{ Numbers = $null; Problem = 'no fresh report could be read in time' } }
    $gapped = Test-HarnessReportCriteria -Criteria $crit -Start $gapStart -End (& $val 150 23)
    & $add "report criteria: a reading that is no evidence leaves the plugin unjudged ($($gapped.Gaps -join ' | '))" $true (
        $gapped.Problems.Count -eq 0 -and $gapped.Gaps.Count -eq 1 -and $gapped.Gaps[0] -ceq 'the report of rec is no evidence: no fresh report could be read in time')
    $unjudged = Test-HarnessReportCriteria -Start (& $val 1 2) -End (& $val 5 2)
    & $add 'report criteria: without criteria the fields are recorded and nothing is judged' $false ($unjudged.Problems.Count -eq 0 -and $unjudged.Text -ceq '' -and $unjudged.Facts['rec']['blocks'].delta -eq 4)
    # A transport state with windows and report criteria
    $st = { param($Windows = $null, $Judged = [ordered]@{}, $Expect = $null) [pscustomobject]@{ Name = 's'; Transport = 'play'; Arm = $false; Monitor = 'off'; Samples = 4800; Windows = $Windows; Report = $Judged; Expect = $Expect } }
    $rowOf = {
        param([hashtable]$Set = @{})
        $v = [ordered]@{ clock = 10; clock_samples = 5120; blocks = 10; samples = 5120; silent = 10; signal = 0; left = 0; right = 0; equal = 0; fed = 0; fed_samples = 0; playstate = 1; arm = 0; monitor = 0; monitoring = 0; win_open = 20; win_closed = 20 }
        foreach ($k in $Set.get_Keys()) { $v[$k] = $Set[$k] }
        [pscustomobject]$v
    }
    $win = [pscustomobject]@{ Plugin = 'rec'; Count = 20; HoldMs = 0; MaxBlockDiff = 4; Fx = 1 }
    $okWin = Test-HarnessTransportState -State (& $st $win) -Row (& $rowOf)
    & $add "windows: 20 of 20 opened and closed, the chain ran with the device: PASS ($($okWin.Line))" $false ($okWin.Status -ceq 'PASS' -and $okWin.Line -clike '* windows=20/20 of 20')
    & $add 'windows: a chain 4 blocks behind the device is within the tolerance' $false ((Test-HarnessTransportState -State (& $st $win) -Row (& $rowOf @{ blocks = 6 })).Status -ceq 'PASS')
    $calledNot = [pscustomobject]@{ Called = $false; Input = $null; Channels = $null; Monitoring = $null }
    & $add 'windows: a state whose chain must not run is not held to the device''s blocks' $false ((Test-HarnessTransportState -State (& $st $win -Expect $calledNot) -Row (& $rowOf @{ blocks = 0 })).Status -ceq 'PASS')
    $winBad = @(
        @{ L = 'a window that opened 19 times'; S = @{ win_open = 19 }; W = 'the window of rec opened 19 of 20 times' }
        @{ L = 'a window that closed 18 times'; S = @{ win_closed = 18 }; W = 'the window of rec closed 18 of 20 times' }
        @{ L = 'a chain 5 blocks behind'; S = @{ blocks = 5 }; W = 'the chain ran 5 blocks and the device 10 while the window opened and closed, more than 4 apart' }
        @{ L = 'a chain 5 blocks ahead'; S = @{ blocks = 15 }; W = 'the chain ran 15 blocks and the device 10 while the window opened and closed, more than 4 apart' }
    )
    foreach ($c in $winBad) {
        $got = Test-HarnessTransportState -State (& $st $win) -Row (& $rowOf $c.S)
        & $add "windows: $($c.L) fails ($($got.Line))" $true ($got.Status -ceq 'FAIL' -and @($got.Problems).Count -eq 1 -and $got.Problems[0] -ceq $c.W)
    }
    $noCount = Test-HarnessTransportState -State (& $st $win) -Row (& $rowOf @{ win_open = $null })
    & $add 'windows: no window counts from the driver is no evidence' $true ($noCount.Status -ceq 'INCOMPLETE' -and $noCount.Line -clike '*no evidence: the driver reported no window counts')
    # A window held open (holdMs): the shortest hold the driver reports is judged against it
    $winHeld = [pscustomobject]@{ Plugin = 'rec'; Count = 20; HoldMs = 5000; MaxBlockDiff = 4; Fx = 1 }
    $heldOk = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf @{ win_held = 5003 })
    $heldJust = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf @{ win_held = 5000 })
    & $add "windows held: a hold of at least holdMs passes, and the line says how long right after the window counts ($($heldOk.Line))" $false (
        $heldOk.Status -ceq 'PASS' -and $heldOk.Line -clike '* windows=20/20 of 20 held=5003/5000ms' -and $heldJust.Status -ceq 'PASS')
    $heldShort = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf @{ win_held = 4999 })
    & $add "windows held: a hold 1 ms short fails, for that alone ($($heldShort.Line))" $true (
        $heldShort.Status -ceq 'FAIL' -and @($heldShort.Problems).Count -eq 1 -and $heldShort.Problems[0] -ceq 'the window of rec was held 4999 of 5000 ms')
    $heldNone = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf @{ win_held = $null })
    $heldUnread = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf)
    & $add "windows held: no hold time from the driver is no evidence ($($heldNone.Line))" $true (
        @($heldNone, $heldUnread | Where-Object { $_.Status -ceq 'INCOMPLETE' -and @($_.Problems).Count -eq 1 -and $_.Line -clike '* windows=20/20 of 20 held=/5000ms; no evidence: the driver reported no hold time' }).Count -eq 2)
    $sent = @((Test-HarnessTransportState -State (& $st $win) -Row (& $rowOf @{ win_held = 1 })), (Test-HarnessTransportState -State (& $st $win) -Row (& $rowOf @{ win_held = $null })))
    & $add "windows held: without holdMs a win_held the driver sent is not looked at, and the line has no held= ($($sent[0].Line))" $false (
        @($sent | Where-Object { $_.Status -ceq 'PASS' -and $_.Line -cnotlike '*held=*' }).Count -eq 2)
    $winOlder = [pscustomobject]@{ Plugin = 'rec'; Count = 20; MaxBlockDiff = 4; Fx = 1 }
    & $add 'windows held: the windows of an older caller or an extension, without HoldMs, are judged, timed and given to the driver as without a hold, and nothing throws' $false (& $holds {
            $olderJudged = Test-HarnessTransportState -State (& $st $winOlder) -Row (& $rowOf @{ win_held = 1 })
            $olderTimed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = $winOlder }) }
            $zeroTimed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = $win }) }
            $olderJob = Get-HarnessTransportJob -Scenario ([pscustomobject]@{ track = 'Voice'; sr = 48000; settleSamples = $null; feed = $null; states = @(& $st $winOlder) }) -Layout ([pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'Voice' }) }) `
                -Tools @{ 'harness-block-probe' = 'JS:p'; 'harness-feed' = 'JS:f' } -RecordDir 'R'
            $olderJudged.Status -ceq 'PASS' -and $olderJudged.Line -cnotlike '*held=*' -and (Get-HarnessTransportTimeout -Scenario $olderTimed -LuaTimeoutSec 60) -eq (Get-HarnessTransportTimeout -Scenario $zeroTimed -LuaTimeoutSec 60) -and
            (@($olderJob.states[0].windows.get_Keys() | Sort-Object) -join ',') -ceq 'count,fx' })
    # The shortest hold as the driver writes it: read for a state that holds its windows, and only then
    $heldFacts = @{ st1_win_open = '20'; st1_win_closed = '20'; st1_win_held = '5003.0' }
    foreach ($k in 'clock', 'clock_samples', 'blocks', 'samples', 'silent', 'signal', 'left', 'right', 'equal', 'fed', 'fed_samples', 'playstate', 'arm', 'monitor', 'monitoring') { $heldFacts["st1_$k"] = '3' }
    $heldRow = Read-HarnessTransportRow $heldFacts 1 -Held
    $plainRow = Read-HarnessTransportRow $heldFacts 1
    & $add 'windows held: the shortest hold is read from st<n>_win_held for a state that holds its windows' $false (& $holds { $heldRow.win_held -eq 5003 -and $heldRow.win_open -eq 20 })
    & $add 'windows held: for a state without holdMs a win_held the driver sent is not read, so its facts have none' $false (& $holds { $null -ne $plainRow -and $null -eq $plainRow.PSObject.Properties['win_held'] -and $plainRow.win_open -eq 20 })
    # Shots of a held window (windows.capture): a state is judged by whether each was taken, never by what is in it
    $winShots = [pscustomobject]@{ Plugin = 'rec'; Count = 20; HoldMs = 5000; MaxBlockDiff = 4; Fx = 1; Capture = [int[]]@(0, 300, 5000) }
    $shotsOf = {
        param([hashtable]$NotTaken = @{})
        , @(foreach ($ms in 0, 300, 5000) {
                $listed = [ordered]@{ at = $ms; held = $ms + 2; wallMs = $ms + 5; name = "s-$ms.png"; taken = $true; problem = $null; path = $null; bytes = $null; sha256 = $null; width = 640; height = 427; view = $null; dpi = 96 }
                if ($NotTaken.Contains($ms)) { $listed.taken = $false; $listed.problem = $NotTaken[$ms]; $listed.width = $null; $listed.height = $null; $listed.dpi = $null }
                $listed
            })
    }
    $shotsAll = Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_held = 5003 }) -Shots (& $shotsOf)
    & $add "shots: three shots taken: PASS, the line says how many right after the hold ($($shotsAll.Line))" $false (
        $shotsAll.Status -ceq 'PASS' -and @($shotsAll.Problems).Count -eq 0 -and $shotsAll.Line -clike '* windows=20/20 of 20 held=5003/5000ms shots=3/3')
    $shotLate = Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_held = 5003 }) -Shots (& $shotsOf @{ 5000 = 'no answer within 10 s' })
    & $add "shots: a shot not taken makes a passing state INCOMPLETE, with its reason as the only problem ($($shotLate.Line))" $true (
        $shotLate.Status -ceq 'INCOMPLETE' -and @($shotLate.Problems).Count -eq 1 -and $shotLate.Problems[0] -ceq 'shot s-5000.png not taken: no answer within 10 s' -and
        $shotLate.Line.EndsWith(' held=5003/5000ms shots=2/3; not taken: s-5000.png (no answer within 10 s)', [StringComparison]::Ordinal))
    $never = 'it was never asked for: the window did not open, or the request could not be written'
    $shotFail = Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_open = 0; win_closed = 0; win_held = 0 }) -Shots (& $shotsOf @{ 0 = $never; 300 = $never; 5000 = $never })
    & $add "shots: a failing state with shots not taken stays FAIL and lists both ($($shotFail.Line))" $true (
        $shotFail.Status -ceq 'FAIL' -and $shotFail.Problems -ccontains 'the window of rec opened 0 of 20 times' -and $shotFail.Problems -ccontains "shot s-300.png not taken: $never" -and
        $shotFail.Line -clike "* shots=0/3; failed: *; not taken: s-0.png ($never), s-300.png ($never), s-5000.png ($never)")
    $shotGap = Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_held = $null }) -Shots (& $shotsOf @{ 300 = 'the window was gone before the shot was taken' })
    & $add "shots: a state without evidence stays INCOMPLETE and lists the shot not taken after the gap ($($shotGap.Line))" $true (
        $shotGap.Status -ceq 'INCOMPLETE' -and @($shotGap.Problems).Count -eq 2 -and $shotGap.Problems[1] -ceq 'shot s-300.png not taken: the window was gone before the shot was taken' -and
        $shotGap.Line.EndsWith('; no evidence: the driver reported no hold time; not taken: s-300.png (the window was gone before the shot was taken)', [StringComparison]::Ordinal))
    $noAsk = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf @{ win_held = 5003 })
    $shotRow = Read-HarnessTransportRow ($heldFacts + @{ st1_shot1 = 'done'; st1_shot1_held = '2'; st1_shot1_wall = '5' }) 1 -Held
    & $add "shots: a state without capture has nothing about shots in its line or its row, whatever the driver sent ($($noAsk.Line))" $false (& $holds {
            $noAsk.Status -ceq 'PASS' -and $noAsk.Line -cnotlike '*shot*' -and $null -ne $shotRow -and @($shotRow.PSObject.Properties | Where-Object { $_.Name -clike '*shot*' }).Count -eq 0 })
    $unlisted = @((Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_held = 5003 })), (Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_held = 5003 }) -Shots @((& $shotsOf)[0])))
    $unlistedFail = Test-HarnessTransportState -State (& $st $winShots) -Row (& $rowOf @{ win_open = 19; win_held = 5003 })
    & $add "shots: asked for and not listed, or fewer listed than asked, is INCOMPLETE; a FAIL stays FAIL ($($unlisted[0].Line))" $true (
        @($unlisted | Where-Object { $_.Status -ceq 'INCOMPLETE' -and @($_.Problems).Count -eq 1 -and $_.Problems[0] -ceq 'shots were asked for and not reported' -and $_.Line -clike '*; not taken: shots were asked for and not reported' }).Count -eq 2 -and
        $unlistedFail.Status -ceq 'FAIL' -and $unlistedFail.Problems -ccontains 'shots were asked for and not reported')
    $nothing = 'the driver reported nothing about it'
    $unseenShots = Test-HarnessTransportState -State (& $st $winShots) -Row $null -Shots (& $shotsOf @{ 0 = $nothing; 300 = $nothing; 5000 = $nothing })
    & $add "shots: a state not observed lists its shots as not taken ($($unseenShots.Line))" $true (
        $unseenShots.Status -ceq 'INCOMPLETE' -and @($unseenShots.Problems).Count -eq 4 -and $unseenShots.Line -ceq "s: not observed; not taken: s-0.png ($nothing), s-300.png ($nothing), s-5000.png ($nothing)")
    & $add 'shots: held windows of an older caller or an extension, without Capture, are judged and given to the driver without shots, and nothing throws' $false (& $holds {
            $olderHeld = Test-HarnessTransportState -State (& $st $winHeld) -Row (& $rowOf @{ win_held = 5003 }) -Shots $null
            $olderPlan = Get-HarnessCapturePlan -Scenario ([pscustomobject]@{ id = 'old'; states = @(& $st $winHeld) }) -Work $Tmp
            $olderHeldJob = Get-HarnessTransportJob -Scenario ([pscustomobject]@{ track = 'Voice'; sr = 48000; settleSamples = $null; feed = $null; states = @(& $st $winHeld) }) -Layout ([pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'Voice' }) }) `
                -Tools @{ 'harness-block-probe' = 'JS:p'; 'harness-feed' = 'JS:f' } -RecordDir 'R' -Capture $olderPlan
            $olderHeld.Status -ceq 'PASS' -and $olderHeld.Line -cnotlike '*shots=*' -and $null -eq $olderPlan -and @(Get-HarnessTransportCapture $winHeld).Count -eq 0 -and @(Get-HarnessTransportCapture $null).Count -eq 0 -and
            (@($olderHeldJob.states[0].windows.get_Keys() | Sort-Object) -join ',') -ceq 'count,fx,hold' })
    # The driver is never sent an offset past the hold, nor shots for a window without one: a hand-built state's others
    # are then not taken
    $pastHold = & $st ([pscustomobject]@{ Plugin = 'rec'; Count = 1; HoldMs = 1000; MaxBlockDiff = 4; Fx = 1; Capture = [int[]]@(500, 2000) })
    $noHoldShots = & $st ([pscustomobject]@{ Plugin = 'rec'; Count = 1; HoldMs = 0; MaxBlockDiff = 4; Fx = 1; Capture = [int[]]@(0) })
    $noHoldShots.Name = 't'
    $handScenario = [pscustomobject]@{ id = 'hand'; track = 'Voice'; sr = 48000; settleSamples = $null; feed = $null; states = @($pastHold, $noHoldShots) }
    $handPlan = Get-HarnessCapturePlan -Scenario $handScenario -Work $Tmp
    $handJob = Get-HarnessTransportJob -Scenario $handScenario -Layout ([pscustomobject]@{ Tracks = @([pscustomobject]@{ Name = 'Voice' }) }) -Tools @{ 'harness-block-probe' = 'JS:p'; 'harness-feed' = 'JS:f' } -RecordDir 'R' -Capture $handPlan
    $handJudged = Test-HarnessTransportState -State $pastHold -Row (& $rowOf @{ win_open = 1; win_closed = 1; win_held = 1003 }) -Shots (Get-HarnessShotFacts -Plan $handPlan -Facts @{ st1_shot1 = 'gone' } -StateNo 1)
    & $add "shots: the driver is sent only the offsets up to the hold, and none for a window without a hold; a hand-built state's shot past its hold is not taken ($($handJudged.Line))" $true (& $holds {
            @($handJob.states[0].windows.capture).Count -eq 1 -and $handJob.states[0].windows.capture[0].at -eq 500 -and (@($handJob.states[1].windows.get_Keys() | Sort-Object) -join ',') -ceq 'count,fx' -and
            $handJudged.Status -ceq 'INCOMPLETE' -and $handJudged.Problems -ccontains "shot s-2000.png not taken: $nothing" -and $handJudged.Problems -ccontains 'shot s-500.png not taken: the window was gone before the shot was taken' })
    $readings = { param($Start, $End) @{ Start = $Start; End = $End } }
    $repOk = Test-HarnessTransportState -State (& $st $win $crit) -Row (& $rowOf) -Readings (& $readings (& $val 100 3) (& $val 150 23))
    & $add "state report: criteria met with the windows: PASS, the line says what the plugin reported ($($repOk.Line))" $false ($repOk.Status -ceq 'PASS' -and $repOk.Line -clike '* windows=20/20 of 20 report rec.opens=23 (+20) rec.blocks=150 (+50)')
    $repBad = Test-HarnessTransportState -State (& $st $win $crit) -Row (& $rowOf) -Readings (& $readings (& $val 100 3) (& $val 150 22))
    & $add 'state report: a criterion not met fails the state' $true ($repBad.Status -ceq 'FAIL' -and $repBad.Problems -ccontains 'rec.opens grew by 19, expected 20')
    $repGap = Test-HarnessTransportState -State (& $st $win $crit) -Row (& $rowOf) -Readings (& $readings $gapStart (& $val 150 23))
    & $add 'state report: a reading that is no evidence makes the state INCOMPLETE' $true ($repGap.Status -ceq 'INCOMPLETE' -and $repGap.Problems -ccontains 'the report of rec is no evidence: no fresh report could be read in time')
    $repNone = Test-HarnessTransportState -State (& $st $null $crit ([pscustomobject]@{ Called = $null; Input = $null; Channels = $null; Monitoring = $null })) -Row (& $rowOf)
    & $add 'state report: criteria without readings are no evidence' $true ($repNone.Status -ceq 'INCOMPLETE' -and $repNone.Problems -ccontains 'no report was read')
    $older = [pscustomobject]@{ Name = 's'; Transport = 'play'; Arm = $false; Monitor = 'off'; Samples = 4800; Expect = [pscustomobject]@{ Called = $true; Input = $null; Channels = $null; Monitoring = $null } }
    & $add 'transport state: a state without Windows and Report (an older caller''s or an extension''s) is judged, with readings or without, and nothing throws' $false (& $holds {
            (Test-HarnessTransportState -State $older -Row (& $rowOf)).Status -ceq 'PASS' -and (Test-HarnessTransportState -State $older -Row (& $rowOf) -Readings (& $readings (& $val 100 3) (& $val 150 23))).Status -ceq 'PASS' })
    # "Inform plug-ins of offline rendering state": bit 8 of vstfullstate, the other bits kept
    & $add 'offline-state preference: only bit 8 changes; without a key it starts from what REAPER reads then (49989, on)' $false (
        (Get-HarnessVstFullState '49989' $false) -eq 49733 -and (Get-HarnessVstFullState '49733' $true) -eq 49989 -and (Get-HarnessVstFullState '49989' $true) -eq 49989 -and (Get-HarnessVstFullState '0' $true) -eq 256 -and
        (Get-HarnessVstFullState $null $false) -eq 49733 -and (Get-HarnessVstFullState '' $true) -eq 49989 -and (Get-HarnessVstFullState 'x' $true) -eq 49989)
    $vsRead = { param($Reads, $Asked) @(Test-HarnessHostReadback -Facts @{ dev_bsize = '512'; dev_srate = '48000'; cfg_workrender = '1'; cfg_vstfullstate = $Reads } -Block 512 -Sr 48000 -AnticipativeFx $true -InformOfflineState $Asked) }
    & $add 'offline-state preference: the bit that was asked for reads back' $false ((& $vsRead '49989' $true).Count -eq 0 -and (& $vsRead '49733' $false).Count -eq 0)
    & $add 'offline-state preference: another bit reads as a problem, in both directions' $true (
        ((& $vsRead '49733' $true) -join ';') -ceq 'Inform plug-ins of offline rendering state reads off, expected on' -and ((& $vsRead '49989' $false) -join ';') -ceq 'Inform plug-ins of offline rendering state reads on, expected off')
    & $add 'offline-state preference: an unreadable value is a problem' $true (((& $vsRead 'unavailable' $true) -join ';') -ceq "vstfullstate reads 'unavailable'")
    & $add 'offline-state preference: not asked for, it is not looked at' $false ((Test-HarnessHostReadback -Facts @{ dev_bsize = '512'; dev_srate = '48000'; cfg_workrender = '1' } -Block 512 -Sr 48000 -AnticipativeFx $true).Count -eq 0)
    # What a render left: the same check for both ways of rendering
    $wavFile = Join-Path $Tmp 'gap.wav'; $stemFile = Join-Path $Tmp 'gap-stem.wav'
    & $add 'render files: no file is a gap, whatever else is there' $true ((Get-HarnessRenderGap $wavFile) -ceq 'the render produced no file')
    [IO.File]::WriteAllText($wavFile, 'x')
    & $add 'render files: a stem that is not there is a gap, and it is named' $true ((Get-HarnessRenderGap $wavFile @($stemFile)) -ceq 'the render produced no stem file gap-stem.wav')
    [IO.File]::WriteAllText($stemFile, 'x')
    & $add 'render files: all of them there is no gap' $false ($null -eq (Get-HarnessRenderGap $wavFile @($stemFile)))
    # With a tail every file must have exactly the frames asked for
    $gapWav = { param([string]$GapLeaf, [int]$GapFrames) $p = Join-Path $Tmp $GapLeaf; [HarnessWav]::Write($p, 48000, 2, 'float32', $false, [double[]]::new(2 * $GapFrames)); $p }
    $gapMaster = & $gapWav 'gap-m.wav' 10; $gapStem = & $gapWav 'gap-s.wav' 10; $gapShort = & $gapWav 'gap-short.wav' 9
    & $add 'render files: with a tail, files of exactly the frames asked for are no gap' $false ($null -eq (Get-HarnessRenderGap $gapMaster @($gapStem) 10))
    & $add 'render files: with a tail, a master one frame short is a gap, named with its frames' $true ((Get-HarnessRenderGap $gapShort @($gapStem) 10) -ceq 'the render gap-short.wav has 9 frames, not 10: the tail was not rendered as asked')
    & $add 'render files: with a tail, a stem one frame short is a gap, and it is named' $true ((Get-HarnessRenderGap $gapMaster @($gapStem, $gapShort) 10) -ceq 'the render gap-short.wav has 9 frames, not 10: the tail was not rendered as asked')
    & $add 'render files: with a tail, a file whose header cannot be read is a gap; without one no header is read' $true (
        (Get-HarnessRenderGap $wavFile @() 10) -clike 'the render gap.wav cannot be read: WAV: *' -and $null -eq (Get-HarnessRenderGap $wavFile @($stemFile) 0))
    $cutStem = Join-Path $Tmp 'gap-cut.wav'; [IO.File]::WriteAllBytes($cutStem, [IO.File]::ReadAllBytes($gapStem)[0..99])
    & $add 'render files: without an exit code every file has to be finished, however long it is' $true (
        $null -eq (Get-HarnessRenderGap $gapMaster @($gapStem, $gapShort) 0 -Whole) -and (Get-HarnessRenderGap $gapMaster @($gapStem, $cutStem) 0 -Whole) -clike 'the render gap-cut.wav cannot be read: WAV: *')
    # The time the step gets, and what the driver is told
    $timed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = $win }, [pscustomobject]@{ Samples = 9600; Windows = $null }) }
    & $add 'transport timeout: 20 s more for every window opened and closed, 60 s a state with reports' $false (& $holds {
        [Math]::Abs((Get-HarnessTransportTimeout -Scenario $timed -LuaTimeoutSec 60) - 501.5) -lt 1e-9 -and [Math]::Abs((Get-HarnessTransportTimeout -Scenario $timed -LuaTimeoutSec 60 -Reports) - 621.5) -lt 1e-9 })
    $heldTimed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = [pscustomobject]@{ Plugin = 'rec'; Count = 2; HoldMs = 5000; MaxBlockDiff = 4; Fx = 1 } }) }
    $unwindowed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = $null }) }
    & $add 'transport timeout: 2 windows held 5000 ms each add 2 x (20 + 3 x 5) s' $false (& $holds {
        [Math]::Abs((Get-HarnessTransportTimeout -Scenario $heldTimed -LuaTimeoutSec 60) - (Get-HarnessTransportTimeout -Scenario $unwindowed -LuaTimeoutSec 60) - 70) -lt 1e-9 })
    $shotTimed = [pscustomobject]@{ sr = 48000; settleSamples = 4800; states = @([pscustomobject]@{ Samples = 4800; Windows = [pscustomobject]@{ Plugin = 'rec'; Count = 2; HoldMs = 5000; MaxBlockDiff = 4; Fx = 1; Capture = [int[]]@(0, 300, 5000) } }) }
    & $add 'transport timeout: three shots add 10 s each, on top of 2 x (20 + 3 x 5) s for the two windows held 5000 ms; held windows without Capture add none' $false (& $holds {
        [Math]::Abs((Get-HarnessTransportTimeout -Scenario $shotTimed -LuaTimeoutSec 60) - (Get-HarnessTransportTimeout -Scenario $unwindowed -LuaTimeoutSec 60) - 100) -lt 1e-9 -and
        [Math]::Abs((Get-HarnessTransportTimeout -Scenario $shotTimed -LuaTimeoutSec 60) - (Get-HarnessTransportTimeout -Scenario $heldTimed -LuaTimeoutSec 60) - 30) -lt 1e-9 })
    # What a configuration makes of reports and windows
    $cfgText = @'
{ "schema": 1, "name": "t",
  "plugins": { "rec": { "bundle": "R.vst3", "report": { "env": "REC_PROBE_JSON", "fields": ["blocksRealtime", "editorOpens"], "pid": "pid", "periodMs": 250 } }, "mon": { "bundle": "M.vst3" } },
  "layouts": { "one": { "tracks": [ { "name": "Voice", "source": true, "fx": [ { "plugin": "mon" }, { "plugin": "rec" } ] } ] } },
  "scenarios": [
    { "id": "t1", "kind": "transport", "layout": "one", "states": [
      { "name": "p", "transport": "play", "arm": false, "monitor": "off", "windows": { "plugin": "rec", "count": 20, "holdMs": 5000, "capture": [0, 300, 5000] }, "expect": { "report": { "rec": { "editorOpens": { "delta": 20 }, "blocksRealtime": { "delta": { "min": 1 } } } } } },
      { "name": "q", "transport": "play", "arm": false, "monitor": "off", "windows": { "plugin": "mon", "count": 3, "maxBlockDiff": 9 } } ] },
    { "id": "r1", "kind": "render", "layout": "one", "host": { "runFxWhenStopped": false, "informOfflineState": false }, "report": { "rec": { "blocksRealtime": { "value": 0 } } } } ] }
'@
    $cfgRes = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $cfgText)
    $t1 = $cfgRes.Config ? $cfgRes.Config.Scenarios[0] : $null
    & $add "configuration: windows by the plugin's place on the tested track, tolerance 4 unless given; criteria per plugin and field; a state with windows only is judged ($(@($cfgRes.Problems) -join ' | '))" $false (& $holds {
            @($cfgRes.Problems).Count -eq 0 -and $t1.states[0].Windows.Fx -eq 1 -and $t1.states[0].Windows.MaxBlockDiff -eq 4 -and $t1.states[1].Windows.Fx -eq 0 -and $t1.states[1].Windows.MaxBlockDiff -eq 9 -and
            $cfgRes.Config.Plugins['rec'].Report.PeriodMs -eq 250 })
    & $add 'configuration: holdMs is kept, and 0 unless given' $false (& $holds { $t1.states[0].Windows.HoldMs -eq 5000 -and $t1.states[1].Windows.HoldMs -eq 0 })
    $tenMinutes = $cfgText.Replace('"count": 20, "holdMs": 5000', '"count": 10, "holdMs": 60000')
    $tenRes = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $tenMinutes)
    & $add "configuration: 10 windows held 60000 ms each, exactly ten minutes of holding, are accepted ($(@($tenRes.Problems) -join ' | '))" $false ($tenMinutes -cne $cfgText -and @($tenRes.Problems).Count -eq 0)
    & $add 'configuration: the criteria of a state are kept per plugin and field' $false (& $holds {
            $t1.states[0].Report['rec']['editorOpens'].Delta.Exact -eq 20 -and $t1.states[0].Report['rec']['blocksRealtime'].Delta.Min -eq 1 -and $null -eq $t1.states[0].Report['rec']['blocksRealtime'].Value })
    & $add 'configuration: the criteria of a render are kept per plugin and field' $false (& $holds { $cfgRes.Config.Scenarios[1].report['rec']['blocksRealtime'].Value.Exact -eq 0 })
    & $add 'configuration: the offline-state preference is on unless a scenario turns it off' $false (& $holds { $t1.host.InformOfflineState -eq $true -and $cfgRes.Config.Scenarios[1].host.InformOfflineState -eq $false })
    $noPeriod = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $cfgText.Replace(', "periodMs": 250', ''))
    & $add 'configuration: a report writes every 500 ms unless it says otherwise' $false (@($noPeriod.Problems).Count -eq 0 -and $noPeriod.Config.Plugins['rec'].Report.PeriodMs -eq 500)
    $upTo = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $cfgText.Replace('{ "min": 1 }', '{ "max": 7 }'))
    & $add 'configuration: a range with only a maximum keeps it' $false (& $holds { @($upTo.Problems).Count -eq 0 -and $upTo.Config.Scenarios[0].states[0].Report['rec']['blocksRealtime'].Delta.Max -eq 7 -and $null -eq $upTo.Config.Scenarios[0].states[0].Report['rec']['blocksRealtime'].Delta.Min })
    $onlyWindows = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $cfgText.Replace(', "expect": { "report": { "rec": { "editorOpens": { "delta": 20 }, "blocksRealtime": { "delta": { "min": 1 } } } } }', ''))
    & $add "configuration: a scenario whose states have windows and no expect judges something ($(@($onlyWindows.Problems) -join ' | '))" $false (@($onlyWindows.Problems).Count -eq 0)
    if ($t1) {
        $job = Get-HarnessTransportJob -Scenario $t1 -Layout $cfgRes.Config.Layouts['one'] -Tools @{ 'harness-block-probe' = 'JS:p'; 'harness-feed' = 'JS:f' } -RecordDir 'R'
        & $add 'transport job: the window''s FX counts the block probe in front of the chain' $false ($job.states[0].windows.fx -eq 2 -and $job.states[0].windows.count -eq 20 -and $job.states[1].windows.fx -eq 1)
        & $add 'transport job: a window held open gives the driver its hold in ms' $false (& $holds { $job.states[0].windows.hold -eq 5000 })
        & $add 'transport job: a state without holdMs gives the driver exactly fx and count under windows, as before' $false ((@($job.states[1].windows.get_Keys() | Sort-Object) -join ',') -ceq 'count,fx')
    }
    # Shots (windows.capture): kept as integers in order, and only a held window with shots sends the driver their files
    $capWork = Join-Path $Tmp 'capture-work'
    $jobTools = @{ 'harness-block-probe' = 'JS:p'; 'harness-feed' = 'JS:f' }
    if ($t1) {
        $capJob = Get-HarnessTransportJob -Scenario $t1 -Layout $cfgRes.Config.Layouts['one'] -Tools $jobTools -RecordDir 'R' -Capture (Get-HarnessCapturePlan -Scenario $t1 -Work $capWork)
        $noShotsT = (Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $cfgText.Replace(', "capture": [0, 300, 5000]', ''))).Config.Scenarios[0]
        $heldJob = Get-HarnessTransportJob -Scenario $noShotsT -Layout $cfgRes.Config.Layouts['one'] -Tools $jobTools -RecordDir 'R' -Capture (Get-HarnessCapturePlan -Scenario $noShotsT -Work $capWork)
        $shotDir = [IO.Path]::GetFullPath((Join-Path $capWork 't1.shots'))
        $pWin = $capJob.states[0].windows
        & $add 'configuration: capture is kept as integers in order; without it, an empty list' $false (& $holds {
                $t1.states[0].Windows.Capture -is [int[]] -and ($t1.states[0].Windows.Capture -join ',') -ceq '0,300,5000' -and $t1.states[1].Windows.Capture -is [int[]] -and $t1.states[1].Windows.Capture.Count -eq 0 })
        & $add 'transport job: a held window with shots gives the driver exactly capture, count, fx and hold, each shot exactly at, done, err and req in <work>\<id>.shots; the others keep their keys' $false (& $holds {
                (@($pWin.get_Keys() | Sort-Object) -join ',') -ceq 'capture,count,fx,hold' -and @($pWin.capture).Count -eq 3 -and
                @($pWin.capture | Where-Object { (@($_.get_Keys() | Sort-Object) -join ',') -cne 'at,done,err,req' }).Count -eq 0 -and (@($pWin.capture | ForEach-Object { $_.at }) -join ',') -ceq '0,300,5000' -and
                $pWin.capture[1].req -ceq (Join-Path $shotDir 'p-300.req') -and $pWin.capture[1].done -ceq (Join-Path $shotDir 'p-300.done') -and $pWin.capture[1].err -ceq (Join-Path $shotDir 'p-300.err') -and
                (@($capJob.states[1].windows.get_Keys() | Sort-Object) -join ',') -ceq 'count,fx' -and (@($heldJob.states[0].windows.get_Keys() | Sort-Object) -join ',') -ceq 'count,fx,hold' })
        $oneShot = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $cfgText.Replace('[0, 300, 5000]', '[300]'))
        $oneShotT = $oneShot.Config ? $oneShot.Config.Scenarios[0] : $null
        $oneShotJob = $oneShotT ? (Get-HarnessTransportJob -Scenario $oneShotT -Layout $cfgRes.Config.Layouts['one'] -Tools $jobTools -RecordDir 'R' -Capture (Get-HarnessCapturePlan -Scenario $oneShotT -Work $capWork)) : $null
        & $add 'configuration: a single shot stays a list, in the configuration and in what the driver is sent' $false (& $holds {
                @($oneShot.Problems).Count -eq 0 -and $oneShotT.states[0].Windows.Capture -is [int[]] -and $oneShotT.states[0].Windows.Capture.Count -eq 1 -and
                $oneShotJob.states[0].windows.capture -is [array] -and $oneShotJob.states[0].windows.capture.Count -eq 1 -and (ConvertTo-HarnessLuaTable $oneShotJob.states[0].windows) -cmatch '\["capture"\]=\{\{\["at"\]=300,\["done"\]="' })
    }
    $eight = '[0, 1, 2, 3, 4, 5, 6, 7]'
    $qEnd = '"count": 3, "maxBlockDiff": 9 } }'
    $heldState = { param([string]$name, [string]$List) ", { ""name"": ""$name"", ""transport"": ""play"", ""arm"": false, ""monitor"": ""off"", ""windows"": { ""plugin"": ""rec"", ""count"": 1, ""holdMs"": 5000, ""capture"": $List } }" }
    $thirtyTwo = $cfgText.Replace('[0, 300, 5000]', $eight).Replace($qEnd, $qEnd + (& $heldState 'x1' $eight) + (& $heldState 'x2' $eight) + (& $heldState 'x3' $eight))
    $negShots = $cfgText.TrimEnd().TrimEnd('}') + ', "negative": [ { "id": "n1", "kind": "transport", "layout": "one", "expect": "FAIL", "expectDetail": "x", "states": [ { "name": "p", "transport": "play", "arm": false, "monitor": "off", "windows": { "plugin": "rec", "count": 1, "holdMs": 5000, "capture": [0] } } ] } ] }'
    $holdNeeded = 'config.scenarios[0].states[0].windows.capture: shots are taken while the window is held open: it needs holdMs above 0'
    $capBad = @(
        @{ L = 'shots without holdMs'; J = $cfgText.Replace('"holdMs": 5000, "capture"', '"capture"'); W = $holdNeeded }
        @{ L = 'shots with holdMs 0'; J = $cfgText.Replace('"holdMs": 5000, "capture"', '"holdMs": 0, "capture"'); W = $holdNeeded }
        @{ L = 'offsets that fall'; J = $cfgText.Replace('[0, 300, 5000]', '[2000, 300]'); W = 'config.scenarios[0].states[0].windows.capture: the offsets must rise: 300 comes after 2000' }
        @{ L = 'an offset after the hold'; J = $cfgText.Replace('[0, 300, 5000]', '[0, 300, 5001]'); W = 'config.scenarios[0].states[0].windows.capture: 5001 ms is after the hold of 5000 ms' }
        @{ L = '33 shots in a scenario'; J = $thirtyTwo.Replace($qEnd, $qEnd + (& $heldState 'x4' '[0]')); W = 'config.scenarios[0].states: 33 shots in one scenario, more than 32' }
        @{ L = 'shots in a negative case'; J = $negShots; W = 'config.negative[0].states[0].windows.capture: no shots in a negative case' }
    )
    foreach ($c in $capBad) {
        $res = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $c.J)
        & $add "configuration: $($c.L) is refused, for that alone ($(@($res.Problems) -join ' | '))" $true ($c.J -cne $cfgText -and @($res.Problems).Count -eq 1 -and $res.Problems[0] -ceq $c.W)
    }
    $capFine = @(
        @{ L = 'a shot at 0'; J = $cfgText.Replace('[0, 300, 5000]', '[0]') }
        @{ L = 'a shot at the end of the hold'; J = $cfgText.Replace('[0, 300, 5000]', '[5000]') }
        @{ L = '8 shots in a state'; J = $cfgText.Replace('[0, 300, 5000]', $eight) }
        @{ L = 'exactly 32 shots in a scenario'; J = $thirtyTwo }
        @{ L = 'shots in the first of 20 windows'; J = $cfgText }
    )
    foreach ($c in $capFine) {
        $res = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $c.J)
        & $add "configuration: $($c.L) is accepted ($(@($res.Problems) -join ' | '))" $false ($c.J.Contains('"capture"') -and @($res.Problems).Count -eq 0)
    }
    $cfgBad = @(
        @{ L = 'a report variable REAPER reads'; F = '"REC_PROBE_JSON"'; T = '"REAPER_X"'; W = "config.plugins.rec.report.env: 'REAPER_X' starts with REAPER_*" }
        @{ L = 'the same variable for two plugins'; F = '"bundle": "M.vst3" }'; T = '"bundle": "M.vst3", "report": { "env": "REC_PROBE_JSON", "fields": ["a"] } }'; W = "config.plugins.mon.report.env: 'REC_PROBE_JSON' is the report variable of rec too" }
        @{ L = 'a field the report does not declare'; F = '"editorOpens": { "delta": 20 }'; T = '"nope": { "delta": 20 }'; W = "*.expect.report.rec.nope: 'nope' is not one of the report's fields" }
        @{ L = 'a criterion with neither delta nor value'; F = '"editorOpens": { "delta": 20 }'; T = '"editorOpens": { }'; W = '*.expect.report.rec.editorOpens: needs delta or value' }
        @{ L = 'a range with neither end'; F = '{ "min": 1 }'; T = '{ }'; W = '*.expect.report.rec.blocksRealtime.delta: needs min or max' }
        @{ L = 'a range upside down'; F = '{ "min": 1 }'; T = '{ "min": 5, "max": 1 }'; W = '*.expect.report.rec.blocksRealtime.delta: min is above max' }
        @{ L = 'criteria of a plugin without a report'; F = '"report": { "rec": { "blocksRealtime": { "value": 0 } } }'; T = '"report": { "mon": { "x": { "value": 0 } } }'; W = "config.scenarios[[]1[]].report.mon: plugin 'mon' declares no report" }
        @{ L = 'a judged plugin twice in the layout'; F = '{ "plugin": "rec" } ]'; T = '{ "plugin": "rec" }, { "plugin": "rec" } ]'; W = "*.expect.report.rec: the layout uses 'rec' 2 times; a judged report needs exactly one instance"; N = 3 }
        @{ L = 'a judged render with Run FX when stopped on'; F = '"runFxWhenStopped": false, '; T = ''; W = 'config.scenarios[[]1[]].report: judging a render by a report needs host.runFxWhenStopped false: *' }
        @{ L = 'a window of a plugin that is not on the tested track'; F = '"plugin": "mon", "count": 3'; T = '"plugin": "ghost", "count": 3'; W = "*.windows.plugin: 'ghost' is on the tested track 0 times; its window needs exactly one" }
        @{ L = 'a repeat that reports its residual and judges plugin reports'; F = '"report": { "rec": { "blocksRealtime": { "value": 0 } } }'; T = '"report": { "rec": { "blocksRealtime": { "value": 0 } } }, "compare": "repeat", "maxDiffDb": "report"'; W = 'config.scenarios[[]1[]].report: a repeat that reports its residual cannot judge plugin reports as well*' }
        @{ L = 'a repeat with a stem that reports its residual and plugin reports judged'; F = '"report": { "rec": { "blocksRealtime": { "value": 0 } } }'; T = '"report": { "rec": { "blocksRealtime": { "value": 0 } } }, "compare": "repeat", "stems": [ { "track": "Voice", "maxDiffDb": "report" } ]'; W = 'config.scenarios[[]1[]].report: a repeat that reports its residual cannot judge plugin reports as well*' }
        @{ L = 'a window of a plugin twice on the tested track'; F = '{ "plugin": "mon" },'; T = '{ "plugin": "mon" }, { "plugin": "mon" },'; W = "*.windows.plugin: 'mon' is on the tested track 2 times; its window needs exactly one" }
        @{ L = 'windows held 1 ms more than ten minutes in one state'; F = '"count": 20, "holdMs": 5000'; T = '"count": 19, "holdMs": 31579'; W = 'config.scenarios[[]0[]].states[[]0[]].windows: 19 windows held 31579 ms each is 600001 ms of holding, more than 600000 in one state' }
    )
    foreach ($c in $cfgBad) {
        if (-not $cfgText.Contains($c.F)) { & $add "configuration: $($c.L) (the sample to change is gone)" $true $false; continue }
        $res = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson ($cfgText.Replace($c.F, $c.T)))
        & $add "configuration: $($c.L) is refused ($(@($res.Problems) -join ' | '))" $true (@($res.Problems).Count -eq ($c['N'] ?? 1) -and @($res.Problems | Where-Object { $_ -clike $c.W }).Count -eq 1)
    }
    foreach ($fine in '"compare": "repeat"', '"maxDiffDb": "report"') {
        $res = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson ($cfgText.Replace('"report": { "rec": { "blocksRealtime": { "value": 0 } } }', '"report": { "rec": { "blocksRealtime": { "value": 0 } } }, ' + $fine)))
        & $add "configuration: plugin reports go with a repeat that judges its residual, and with a residual reported against dry ($fine$(@($res.Problems | ForEach-Object { ": $_" }) -join ''))" $false (@($res.Problems).Count -eq 0)
    }
    # The schema refuses the empty objects the validator refuses, so that an editor does not pass what a run will not
    $schemaText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'schema/config.schema.json'))
    $agree = { param([string]$Json, [bool]$Accepted) $schemaOk = try { Test-Json -Json $Json -Schema $schemaText -ErrorAction Stop } catch { $false }; $schemaOk -eq $Accepted }
    & $add 'schema: Test-Json accepts the configuration with reports and windows (one held open), like the validator' $false ((& $agree $cfgText $true) -and (& $agree $tenMinutes $true))
    $overHold = $cfgText.Replace('"holdMs": 5000', '"holdMs": 60001')
    $overRes = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $overHold)
    & $add "schema: holdMs 60001 is refused by Test-Json, like the validator ($(@($overRes.Problems) -join ' | '))" $true (
        $overHold -cne $cfgText -and @($overRes.Problems).Count -eq 1 -and $overRes.Problems[0] -ceq 'config.scenarios[0].states[0].windows.holdMs: must be between 0 and 60000' -and (& $agree $overHold $false))
    & $add 'schema: Test-Json accepts shots, 8 in a state and 32 in a scenario, like the validator' $false ((& $agree $cfgText $true) -and (& $agree $thirtyTwo $true) -and $cfgText.Contains('"capture": [0, 300, 5000]'))
    $capStruct = @(
        @{ L = '9 offsets'; T = '[0, 1, 2, 3, 4, 5, 6, 7, 8]' }
        @{ L = 'an offset of 60001'; T = '[0, 60001]' }
        @{ L = 'an offset as text'; T = '["300"]' }
        @{ L = 'no offsets'; T = '[]' }
        @{ L = 'an offset twice'; T = '[300, 300]' }
    )
    foreach ($c in $capStruct) {
        $structJson = $cfgText.Replace('[0, 300, 5000]', $c.T)
        $res = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $structJson)
        & $add "schema: Test-Json refuses $($c.L) in capture, like the validator ($(@($res.Problems) -join ' | '))" $true (
            $structJson -cne $cfgText -and @($res.Problems).Count -eq 1 -and $res.Problems[0] -clike 'config.scenarios[[]0[]].states[[]0[]].windows.capture*' -and (& $agree $structJson $false))
    }
    $empties = @(
        @{ L = 'an empty range'; F = '{ "min": 1 }'; T = '{ }' }
        @{ L = 'an empty criterion'; F = '"editorOpens": { "delta": 20 }'; T = '"editorOpens": { }' }
        @{ L = 'an empty expectation of a state'; F = '"expect": { "report": { "rec": { "editorOpens": { "delta": 20 }, "blocksRealtime": { "delta": { "min": 1 } } } } }'; T = '"expect": { }' }
    )
    foreach ($c in $empties) {
        $emptyJson = $cfgText.Replace($c.F, $c.T)
        $res = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson $emptyJson)
        & $add "schema: Test-Json rejects $($c.L), like the validator ($(@($res.Problems) -join ' | '))" $true ($emptyJson -cne $cfgText -and @($res.Problems).Count -eq 1 -and (& $agree $emptyJson $false))
    }
    $cases
}

# ---------------------------------------------------------------- shots of a held window
function Get-CaptureCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $holds = { param([scriptblock]$Condition) try { [bool](& $Condition) } catch { $false } }
    $capRoot = Join-Path $Tmp 'capture cases'
    $null = New-Item -ItemType Directory -Path $capRoot
    $winOf = { param([int[]]$Offsets, [int]$hold = 5000) [pscustomobject]@{ Plugin = 'rec'; Count = 1; HoldMs = $hold; MaxBlockDiff = 4; Fx = 1; Capture = $Offsets } }
    $stateNamed = { param([string]$name, $Windows) [pscustomobject]@{ Name = $name; Transport = 'play'; Arm = $false; Monitor = 'off'; Samples = 4800; Windows = $Windows; Report = [ordered]@{}; Expect = $null } }
    $pngHead = {
        param([string]$Path, [int]$Width, [int]$Height)
        $b = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D, 0x49, 0x48, 0x44, 0x52) + [byte[]]::new(17)
        foreach ($pair in @(@(16, $Width), @(20, $Height))) { for ($i = 0; $i -lt 4; $i++) { $b[$pair[0] + $i] = [byte](($pair[1] -shr (24 - 8 * $i)) -band 0xFF) } }
        [IO.File]::WriteAllBytes($Path, $b)
    }
    $goodDone = "width=640`nheight=427`nview=0,27,640,400`ndpi=96`n"

    # The plan: the one builder of the shot files
    $planned = [pscustomobject]@{ id = 'shots'; states = @((& $stateNamed 'a-1' (& $winOf @(300))), (& $stateNamed 'plain' $null), (& $stateNamed 'a' (& $winOf @(1300, 2000)))) }
    $shotPlan = Get-HarnessCapturePlan -Scenario $planned -Work $capRoot
    $shotDir = [IO.Path]::GetFullPath((Join-Path $capRoot 'shots.shots'))
    & $add "shot plan: one entry a shot in state, then offset order, named <state>-<ms>.png, numbered from 1, its files full paths in <work>\<id>.shots ($(@($shotPlan.Shots | ForEach-Object { $_.Name }) -join ', '))" $false (& $holds {
            $shotPlan.Dir -ceq $shotDir -and (@($shotPlan.Shots | ForEach-Object { "$($_.State)/$($_.StateNo)/$($_.K)/$($_.At)/$($_.Name)" }) -join ',') -ceq 'a-1/1/1/300/a-1-300.png,a/3/1/1300/a-1300.png,a/3/2/2000/a-2000.png' -and
            $shotPlan.Shots[1].Png -ceq (Join-Path $shotDir 'a-1300.png') -and $shotPlan.Shots[1].Req -ceq (Join-Path $shotDir 'a-1300.req') -and $shotPlan.Shots[1].Done -ceq (Join-Path $shotDir 'a-1300.done') -and
            $shotPlan.Shots[1].Err -ceq (Join-Path $shotDir 'a-1300.err') })
    & $add 'shot plan: none for a scenario without shots, nor for one without states' $true (& $holds {
            $null -eq (Get-HarnessCapturePlan -Scenario ([pscustomobject]@{ id = 'x'; states = @((& $stateNamed 'p' $null), (& $stateNamed 'q' (& $winOf @()))) }) -Work $capRoot) -and
            $null -eq (Get-HarnessCapturePlan -Scenario ([pscustomobject]@{ id = 'x' }) -Work $capRoot) })

    # The answers, read strictly; an err's own text is never shown
    $ansDir = Join-Path $capRoot 'answers'
    $null = New-Item -ItemType Directory -Path $ansDir
    $answerOf = {
        param([string]$leaf, $Content, [string]$kind = 'done')
        $f = Join-Path $ansDir $leaf
        if ($Content -is [byte[]]) { [IO.File]::WriteAllBytes($f, $Content) } else { [IO.File]::WriteAllText($f, [string]$Content) }
        Read-HarnessShotAnswer -Path $f -Kind $kind
    }
    $good = & $answerOf 'good.done' $goodDone
    $noView = & $answerOf 'noview.done' "width=640`nheight=427`nview=none`ndpi=144`n"
    $justFits = & $answerOf 'fits.done' ($goodDone + ("`n" * (1024 - $goodDone.Length)))
    & $add 'shot answer: a done file gives the size, the view in image coordinates and the DPI; view=none is no view; 1024 bytes are read' $false (& $holds {
            $good.Width -eq 640 -and $good.Height -eq 427 -and $good.Dpi -eq 96 -and $good.View.x -eq 0 -and $good.View.y -eq 27 -and $good.View.w -eq 640 -and $good.View.h -eq 400 -and
            $null -eq $noView.View -and $noView.Dpi -eq 144 -and $justFits.Width -eq 640 })
    $doneBad = @(
        @{ L = 'a key missing'; C = "width=640`nheight=427`nview=none`n" }
        @{ L = 'a key too many'; C = $goodDone + "extra=1`n" }
        @{ L = 'a key twice'; C = "width=640`n" + $goodDone }
        @{ L = 'width 0'; C = $goodDone.Replace('width=640', 'width=0') }
        @{ L = 'width 4097'; C = $goodDone.Replace('width=640', 'width=4097') }
        @{ L = 'a DPI that is no number'; C = $goodDone.Replace('dpi=96', 'dpi=x') }
        @{ L = 'a view of three numbers'; C = $goodDone.Replace('view=0,27,640,400', 'view=1,2,3') }
        @{ L = '1025 bytes'; C = $goodDone + ("`n" * (1025 - $goodDone.Length)) }
        @{ L = 'a byte that is not ASCII'; C = [byte[]]([Text.Encoding]::ASCII.GetBytes($goodDone.Replace('view=0,27,640,400', 'view=none')) + [byte[]](0xE9, 0x0A)) }
    )
    foreach ($c in $doneBad) { & $add "shot answer: a done file with $($c.L) is not read" $true ($null -eq (& $answerOf 'bad.done' $c.C)) }
    $errWant = [ordered]@{
        nowindow = 'no plugin window of this REAPER was visible'; empty = 'the window had no client area'; toolarge = 'its client area is larger than 4096 x 4096'; printfailed = 'PrintWindow failed'
        exists = 'its file was there already and is never overwritten'
        'windows 2' = '2 plugin windows of this REAPER were visible: which one is meant cannot be told'; 'failed IOException' = 'the capture failed (IOException)'
    }
    $errGot = @(foreach ($k in $errWant.get_Keys()) { if ((& $answerOf 'one.err' "reason=$k`n" 'err') -cne $errWant[$k]) { $k } })
    & $add "shot answer: every reason of the table gives its own text ($($errGot -join ', '))" $false ($errGot.Count -eq 0)
    # link is no reason: the service writes nothing through a link, so an err that says link is no answer of its own
    $errOdd = @(@(foreach ($r in 'failed a/b', 'boom', 'windows 1', 'windows 1000', 'NOWINDOW', 'link') { & $answerOf 'odd.err' "reason=$r`n" 'err' }) | Where-Object { $null -ne $_ })
    & $add "shot answer: a reason not in the table is not read, so its text is never shown ($($errOdd -join ' | '))" $true ($errOdd.Count -eq 0 -and $null -eq (& $answerOf 'two.err' "reason=nowindow`nother=1`n" 'err'))

    # A state's shots as its facts list them, from the driver's word and the files
    $factDir = Join-Path $capRoot 'f.shots'
    $null = New-Item -ItemType Directory -Path $factDir
    $factScen = [pscustomobject]@{ id = 'f'; states = @(& $stateNamed 's' (& $winOf @(1, 2, 3, 4, 5, 6, 7, 8, 9, 10) 60000)) }
    $factPlan = Get-HarnessCapturePlan -Scenario $factScen -Work $capRoot
    $fp = { param([int]$k) $factPlan.Shots[$k - 1] }
    & $pngHead (& $fp 1).Png 640 427; [IO.File]::WriteAllText((& $fp 1).Done, $goodDone)
    & $pngHead (& $fp 2).Png 640 427
    & $pngHead (& $fp 3).Png 641 427; [IO.File]::WriteAllText((& $fp 3).Done, $goodDone)
    [IO.File]::WriteAllBytes((& $fp 4).Png, [byte[]]@()); [IO.File]::WriteAllText((& $fp 4).Done, $goodDone)
    [IO.File]::WriteAllText((& $fp 5).Err, "reason=nowindow`n")
    $driverSaid = @{ st1_shot1 = 'done'; st1_shot1_held = '302.4'; st1_shot1_wall = '310'; st1_shot2 = 'done'; st1_shot3 = 'done'; st1_shot4 = 'done'; st1_shot5 = 'err'; st1_shot6 = 'late'; st1_shot7 = 'gone'; st1_shot8 = 'none'; st1_shot10 = 'weird' }
    $facts = Get-HarnessShotFacts -Plan $factPlan -Facts $driverSaid -StateNo 1
    $first = $facts[0]
    & $add "shot facts: a done answer with a matching image is taken, with its size, view, DPI, the hold time and the wall-clock time; path, bytes and hash wait for the move ($($first.problem))" $false (& $holds {
            $first.taken -and $first.width -eq 640 -and $first.height -eq 427 -and $first.view.y -eq 27 -and $first.dpi -eq 96 -and $first.held -eq 302 -and $first.wallMs -eq 310 -and $first.at -eq 1 -and
            $first.name -ceq 's-1.png' -and $null -eq $first.path -and $null -eq $first.bytes -and $null -eq $first.sha256 -and $null -eq $first.problem -and
            (@($first.get_Keys()) -join ',') -ceq 'at,held,wallMs,name,taken,problem,path,bytes,sha256,width,height,view,dpi' })
    $factWant = @(
        @{ K = 2; W = 'the driver saw an answer, but there is no answer file' }; @{ K = 3; W = 'the image does not match its answer' }; @{ K = 4; W = 'the image does not match its answer' }
        @{ K = 5; W = 'no plugin window of this REAPER was visible' }; @{ K = 6; W = 'no answer within 10 s' }; @{ K = 7; W = 'the window was gone before the shot was taken' }
        @{ K = 8; W = 'it was never asked for: the window did not open, or the request could not be written' }; @{ K = 9; W = 'the driver reported nothing about it' }
        @{ K = 10; W = 'the driver reported an unknown state for it' }
    )
    foreach ($c in $factWant) {
        $one = $facts[$c.K - 1]
        & $add "shot facts: shot $($c.K) ($($driverSaid["st1_shot$($c.K)"] ?? 'nothing')) is not taken: $($c.W) ($($one.problem))" $true (& $holds {
                -not $one.taken -and $one.problem -ceq $c.W -and $null -eq $one.width -and $null -eq $one.dpi -and $one.problem -cnotlike '*weird*' })
    }
    $notStopped = Get-HarnessShotFacts -Plan $factPlan -Facts $driverSaid -StateNo 1 -Stopped $false
    & $add 'shot facts: a capture service that did not stop in time leaves every shot of the launch not taken' $true (@($notStopped | Where-Object { -not $_.taken -and $_.problem -ceq 'the capture service did not stop in time' }).Count -eq 10)
    $singleScen = [pscustomobject]@{ id = 'g'; states = @(& $stateNamed 's' (& $winOf @(300))) }
    $single = Get-HarnessShotFacts -Plan (Get-HarnessCapturePlan -Scenario $singleScen -Work $capRoot) -Facts @{ st1_shot1 = 'late' } -StateNo 1
    & $add 'shot facts: a state with one shot lists an array of one' $false (& $holds { $single -is [array] -and $single.Count -eq 1 -and (ConvertTo-HarnessJsonText ([ordered]@{ shots = $single })) -cmatch '^\{"shots":\[\{"at":300,' })

    # The rules the service and the watchdog share, and the service itself
    $hostModule = (Get-Command Invoke-HarnessHost).Module
    $watchRule = & $hostModule { $script:PluginWindow }
    $shotRule = & $hostModule { $script:PluginOnlyWindow }
    $shotRegex = [regex]::new($shotRule, [Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $shotYes = @('VST3: x', 'VST3i: x', 'VST: x', 'VSTi: x', 'CLAP: x', 'CLAPi: x', 'JS: x' | Where-Object { -not $shotRegex.IsMatch($_) })
    $shotNo = @('FX: Track 1', 'vst3: x', 'VST3:x', 'Fake VST3: x', 'FX: Master Track' | Where-Object { $shotRegex.IsMatch($_) })
    & $add "shot rule: the watchdog's window rule is unchanged; a shot is of a plugin's window only, never of a chain's (missed: $($shotYes -join ', '); wrongly: $($shotNo -join ', '))" $true (
        $watchRule -ceq '^(?:VST3i?|VSTi?|CLAPi?|JS|FX): ' -and $shotYes.Count -eq 0 -and $shotNo.Count -eq 0)
    $built = try { Initialize-HarnessCapture; Initialize-HarnessCapture; 'HarnessCapture' -as [type] } catch { $_.Exception.Message }
    & $add "capture service: it compiles here with the default references, and a second time is nothing ($built)" $false ($built -is [type])
    & $add 'capture service: its largest side is the one the answers are read with' $false (& $holds { [HarnessCapture]::MaxSide -eq (& (Get-Command Get-HarnessCapturePlan).Module { $script:ShotMaxSide }) -and [HarnessCapture]::MaxSide -eq 4096 })

    # Every launch's shot files: full paths inside the work directory, each once, all in one directory
    $launchWork = Join-Path $capRoot 'launch work'
    $in = { param([string]$leaf, [string]$Sub = 'w.shots') Join-Path $launchWork "$Sub\$leaf" }
    $entry = { param([string]$base, [string]$Sub = 'w.shots') [pscustomobject]@{ Req = (& $in "$base.req" $Sub); Png = (& $in "$base.png" $Sub); Done = (& $in "$base.done" $Sub); Err = (& $in "$base.err" $Sub) } }
    $with = { param([string]$part, [string]$Value) $e = & $entry 'a'; $e.$part = $Value; $e }
    & $add 'launch shots: shot files inside the work directory pass, and so does a launch without shots' $false (
        $null -eq (Test-HarnessLaunchCaptures @((& $entry 'a'), (& $entry 'b')) $launchWork) -and $null -eq (Test-HarnessLaunchCaptures @() $launchWork))
    $outsideWant = 'a shot file is not a path inside the work directory'
    $launchBad = @(
        @{ L = 'an image outside the work directory'; E = @(& $with 'Png' (Join-Path $Tmp 'outside.png')); W = $outsideWant }
        @{ L = 'a relative path'; E = @(& $with 'Done' 'w.shots\a.done'); W = $outsideWant }
        @{ L = 'the work directory itself'; E = @(& $with 'Err' $launchWork); W = $outsideWant }
        @{ L = 'a path that climbs out'; E = @(& $with 'Req' (Join-Path $launchWork '..\x.req')); W = $outsideWant }
        @{ L = 'an entry without its error file'; E = @([pscustomobject]@{ Req = (& $in 'a.req'); Png = (& $in 'a.png'); Done = (& $in 'a.done') }); W = 'a shot lacks one of its files' }
        @{ L = 'an empty image path'; E = @(& $with 'Png' ''); W = 'a shot lacks one of its files' }
        @{ L = 'an answer file that is the request'; E = @(& $with 'Done' (& $in 'a.req')); W = 'two shot files have the same path' }
        @{ L = 'two shots with the same image, differing in case'; E = @((& $entry 'a'), [pscustomobject]@{ Req = (& $in 'b.req'); Png = (& $in 'A.PNG'); Done = (& $in 'b.done'); Err = (& $in 'b.err') }); W = 'two shot files have the same path' }
        @{ L = 'shots in two directories'; E = @((& $entry 'a'), (& $entry 'b' 'v.shots')); W = 'the shot files are not all in one directory' }
    )
    foreach ($c in $launchBad) {
        $why = Test-HarnessLaunchCaptures $c.E $launchWork
        & $add "launch shots: $($c.L) is refused ($why)" $true ($why -ceq $c.W)
    }

    # The transport scenario with a hand-built context, the driver step stubbed: the shot directory, the work files, the
    # job and the launch come from the plan; a row that ends before its states are judged has no facts
    $scenarioModule = (Get-Command Test-HarnessLaunchCaptures).Module
    $sceneCfg = Test-HarnessConfigData -Raw (ConvertFrom-HarnessJson @'
{ "schema": 1, "name": "c", "plugins": { "rec": { "bundle": "R.vst3" } },
  "layouts": { "one": { "tracks": [ { "name": "Voice", "source": true, "fx": [ { "plugin": "rec" } ] } ] } },
  "scenarios": [ { "id": "t1", "kind": "transport", "layout": "one", "states": [
    { "name": "p", "transport": "play", "arm": false, "monitor": "off", "windows": { "plugin": "rec", "count": 1, "holdMs": 1000, "capture": [0, 500] } } ] } ] }
'@)
    $sceneOf = { param([string]$work) @{ Work = $work; ToolJsfx = @{ 'harness-block-probe' = @{ AddName = 'JS:p'; Ident = 'p' }; 'harness-feed' = @{ AddName = 'JS:f'; Ident = 'f' } }; Config = $sceneCfg.Config
            Files = [Collections.Generic.List[string]]::new(); Dirs = [Collections.Generic.List[string]]::new(); Limits = @{ luaTimeoutSec = 60 }; StillRunning = $null } }
    $luaSeen = @{}
    $luaStub = { param($ctx, $name, $step, $job, $timeoutSec, $reportEnv, $copies, $captures, $Outputs) $luaSeen.Captures = @($captures); $luaSeen.Outputs = @($Outputs); $luaSeen.Job = $job
        [pscustomobject]@{ Run = [pscustomobject]@{ Pid = 7 }; Result = @{}; Why = 'stopped by the case' } }.GetNewClosure()
    $runStub = { param($ctx, $name) [pscustomobject]@{ Project = (Join-Path $ctx.Work "$name.rpp") } }
    $runScene = { param($ctx) Invoke-WithModuleStub 'Test-HarnessLaunchCaptures' 'New-HarnessRun' $runStub { Invoke-WithModuleStub 'Test-HarnessLaunchCaptures' 'Invoke-HarnessLuaStep' $luaStub { & $scenarioModule { param($c, $s) Invoke-HarnessTransportScenario $c $s } $ctx $sceneCfg.Config.Scenarios[0] } } }
    $sceneWork = Join-Path $capRoot 'scene'
    $null = New-Item -ItemType Directory -Path $sceneWork
    $sceneCtx = & $sceneOf $sceneWork
    $scene = & $runScene $sceneCtx
    $sceneDir = [IO.Path]::GetFullPath((Join-Path $sceneWork 't1.shots'))
    $sceneFiles = @($sceneCtx.Files | Where-Object { $_ -clike "$sceneDir\*" } | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object)
    & $add "transport scenario: the shot directory is made empty and listed; requests and answers are work files, the images not; the launch gets the plan and the directory; a row that ends early has no facts ($($scene.Status): $($scene.Detail); $($sceneFiles -join ', '))" $false (& $holds {
            $scene.Status -ceq 'INCOMPLETE' -and $scene.Detail -ceq 'stopped by the case' -and $null -eq $scene.PSObject.Properties['Facts'] -and $sceneCtx.Dirs.Contains($sceneDir) -and
            @(Get-ChildItem -LiteralPath $sceneDir -Force).Count -eq 0 -and ($sceneFiles -join ',') -ceq 'p-0.done,p-0.err,p-0.req,p-500.done,p-500.err,p-500.req' -and
            (@($luaSeen.Captures | ForEach-Object { Split-Path -Leaf $_.Png }) -join ',') -ceq 'p-0.png,p-500.png' -and ($luaSeen.Outputs -join ',') -ceq $sceneDir -and
            @($luaSeen.Job.states[0].windows.capture).Count -eq 2 })
    $sceneAgain = & $runScene $sceneCtx
    & $add "transport scenario: a shot directory that is there already is not used again ($($sceneAgain.Detail))" $true ($sceneAgain.Status -ceq 'INCOMPLETE' -and $sceneAgain.Detail -ceq 'the shot directory t1.shots is there already')
    $longCtx = & $sceneOf (Join-Path $sceneWork ('w' * 240))
    $sceneLong = & $runScene $longCtx
    & $add "transport scenario: shot files with paths longer than 259 characters start nothing ($($sceneLong.Detail))" $true (
        $sceneLong.Status -ceq 'INCOMPLETE' -and $sceneLong.Detail -ceq 'the shot files would have paths longer than 259 characters, too long for REAPER to write them' -and $longCtx.Dirs.Count -eq 0)

    # Collection (Save-HarnessShots) with a hand-made Keep and Ctx: the images of the shots taken move out of the work
    # directory, nothing else does
    $saveRes = Join-Path $capRoot 'results'
    $null = New-Item -ItemType Directory -Path $saveRes
    $saveScen = [pscustomobject]@{ id = 'sv'; kind = 'transport'; states = @(& $stateNamed 's' (& $winOf @(0, 300))) }
    $made = {
        param([string]$WorkName)
        $w = Join-Path $capRoot $WorkName
        $null = New-Item -ItemType Directory -Path $w
        $c = @{ Work = $w; Dirs = [Collections.Generic.List[string]]::new(); Files = [Collections.Generic.List[string]]::new(); StillRunning = $null }
        $p = Get-HarnessCapturePlan -Scenario $saveScen -Work $w
        $null = New-Item -ItemType Directory -Path $p.Dir
        $c.Dirs.Add($p.Dir)
        & $pngHead $p.Shots[0].Png 640 427; [IO.File]::WriteAllText($p.Shots[0].Done, $goodDone)
        & $pngHead $p.Shots[1].Png 640 427; [IO.File]::WriteAllText($p.Shots[1].Err, "reason=nowindow`n")
        $judgedShots = Get-HarnessShotFacts -Plan $p -Facts @{ st1_shot1 = 'done'; st1_shot1_held = '2'; st1_shot2 = 'late' } -StateNo 1
        @{ Ctx = $c; Plan = $p; Seen = [ordered]@{ track = 'Voice'; states = @([ordered]@{ name = 's'; status = 'PASS'; shots = $judgedShots }) } }
    }
    $saved = { param($m, [string]$stamp, [string]$verdict = 'PASS', $given = 'given') Save-HarnessShots -Keep (New-HarnessKeep -ResultDir $saveRes -Stamp $stamp) -Ctx $m.Ctx -Scenario $saveScen -Round 1 -Status $verdict -Detail 'ok' -Seen (($given -ceq 'given') ? $m.Seen : $given) }
    # What a collection said, for a label: nothing is said when it gave nothing
    $toldBy = { param($r) try { "$($r.Status): $($r.Detail)" } catch { 'nothing' } }
    $m1 = & $made 'save1'
    $r1 = & $saved $m1 'c1'
    $kept1 = Join-Path $saveRes 'renders/c1/run1/sv.shots/s-0.png'
    $shot1 = try { $r1.Seen.states[0].shots[0] } catch { $null }
    & $add "shot collection: a shot taken moves to run1/<id>.shots/<name>, with the moved file's path, size and hash; one not taken stays ($(& $toldBy $r1))" $false (& $holds {
            $r1.Status -ceq 'PASS' -and $r1.Detail -ceq 'ok' -and (Test-Path -LiteralPath $kept1) -and -not (Test-Path -LiteralPath $m1.Plan.Shots[0].Png) -and
            $shot1.path -ceq 'renders/c1/run1/sv.shots/s-0.png' -and $shot1.sha256 -ceq (Get-HarnessSha256 $kept1) -and $shot1.bytes -eq ([IO.FileInfo]::new($kept1)).Length -and
            (Test-Path -LiteralPath $m1.Plan.Shots[1].Png) -and -not (Test-Path -LiteralPath (Join-Path $saveRes 'renders/c1/run1/sv.shots/s-300.png')) -and $null -eq $r1.Seen.states[0].shots[1].path })
    $m2 = & $made 'save2'
    $r2 = & $saved $m2 'c1'
    & $add "shot collection: a run directory another run claimed moves nothing ($(& $toldBy $r2))" $true (& $holds {
        $r2.Status -ceq 'INCOMPLETE' -and $r2.Detail -ceq 'ok; shots: not kept: renders/c1/manifest.jsonl is there already (a run started in the same second)' -and (Test-Path -LiteralPath $m2.Plan.Shots[0].Png) })
    $r2f = & $saved $m2 'c1' 'FAIL'
    & $add "shot collection: a FAIL stays FAIL, with the reason added ($(& $toldBy $r2f))" $true (& $holds { $r2f.Status -ceq 'FAIL' -and $r2f.Detail -clike 'ok; shots: not kept: *' })
    $m3 = & $made 'save3'
    $m3.Ctx.StillRunning = [pscustomobject]@{ Pid = 1; Label = 'x'; Lock = $null }
    $r3 = & $saved $m3 'c3'
    & $add "shot collection: with a REAPER of the round still running nothing is moved ($(& $toldBy $r3))" $true (& $holds {
        $r3.Status -ceq 'INCOMPLETE' -and $r3.Detail -ceq 'ok; shots: nothing collected: a REAPER of this round could not be ended' -and (Test-Path -LiteralPath $m3.Plan.Shots[0].Png) })
    # A shot taken and not moved says why in its own entry as well, whatever kept it from being moved; a shot not taken
    # keeps its own reason
    $why2 = try { $r2.Seen.states[0].shots[0].problem } catch { $null }
    $why3 = try { $r3.Seen.states[0].shots[0].problem } catch { $null }
    & $add "shot collection: a shot taken and not moved says why in its entry: a claimed run directory, a REAPER still running ($why2 | $why3)" $true (& $holds {
        $why2 -ceq 'could not be kept: renders/c1/manifest.jsonl is there already (a run started in the same second)' -and $why3 -ceq 'could not be kept: a REAPER of this round could not be ended' -and
        $r3.Seen.states[0].shots[0].taken -and $null -eq $r3.Seen.states[0].shots[0].path -and $r3.Seen.states[0].shots[1].problem -ceq 'no answer within 10 s' })
    $m4 = & $made 'save4'
    $taken4 = Join-Path $saveRes 'renders/c4/run1/sv.shots/s-0.png'
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $taken4)
    [IO.File]::WriteAllText($taken4, 'there first')
    $r4 = & $saved $m4 'c4'
    & $add "shot collection: a place already taken is never overwritten; that shot has no path and the row is INCOMPLETE ($(& $toldBy $r4))" $true (& $holds {
            $r4.Status -ceq 'INCOMPLETE' -and $r4.Detail -ceq 'ok; shots: not kept: s-0.png is there already and is never overwritten' -and [IO.File]::ReadAllText($taken4) -ceq 'there first' -and
            $null -eq $r4.Seen.states[0].shots[0].path -and $r4.Seen.states[0].shots[0].problem -ceq 'could not be kept: s-0.png is there already and is never overwritten' -and (Test-Path -LiteralPath $m4.Plan.Shots[0].Png) })
    $m5 = & $made 'save5'
    $big = [IO.File]::Open($m5.Plan.Shots[0].Png, [IO.FileMode]::Open); try { $big.SetLength(64MB + 1) } finally { $big.Dispose() }
    $r5 = & $saved $m5 'c5'
    & $add "shot collection: an image larger than 64 MiB is not moved ($(& $toldBy $r5))" $true (& $holds { $r5.Status -ceq 'INCOMPLETE' -and $r5.Detail -ceq "ok; shots: not kept: s-0.png is larger than $(64MB) bytes" -and (Test-Path -LiteralPath $m5.Plan.Shots[0].Png) })
    Remove-Item -LiteralPath $m5.Plan.Shots[0].Png -Force
    # The shot directory replaced by a junction to another directory with an image and an answer of its own
    $m6 = & $made 'save6'
    $elsewhere = Join-Path $capRoot 'elsewhere'
    $null = New-Item -ItemType Directory -Path $elsewhere
    Get-ChildItem -LiteralPath $m6.Plan.Dir -Force | Move-Item -Destination $elsewhere
    Remove-Item -LiteralPath $m6.Plan.Dir -Force
    $junctionMade = try { $null = New-Item -ItemType Junction -Path $m6.Plan.Dir -Target $elsewhere; $true } catch { $false }
    $r6 = & $saved $m6 'c6'
    & $add "shot collection: a shot directory replaced by a junction gives nothing, and the files behind it stay ($(& $toldBy $r6))" $true (& $holds {
        $junctionMade -and $r6.Status -ceq 'INCOMPLETE' -and $r6.Detail -ceq 'ok; shots: nothing collected: the shot directory was replaced by a link or junction' -and (Test-Path -LiteralPath (Join-Path $elsewhere 's-0.png')) -and
        -not (Test-Path -LiteralPath (Join-Path $saveRes 'renders/c6/run1')) })
    $why6 = try { $r6.Seen.states[0].shots[0].problem } catch { $null }
    & $add "shot collection: a shot taken in a directory replaced by a junction says why in its entry ($why6)" $true (& $holds {
        $junctionMade -and $why6 -ceq 'could not be kept: the shot directory was replaced by a link or junction' -and $null -eq $r6.Seen.states[0].shots[0].path -and
        $r6.Seen.states[0].shots[1].problem -ceq 'no answer within 10 s' })
    if ($junctionMade) { [IO.Directory]::Delete($m6.Plan.Dir) }
    # A launch that failed as a whole (no facts): every image whose answer checks out is moved and listed all the same
    $m7 = & $made 'save7'
    $r7 = & $saved $m7 'c7' 'INCOMPLETE' $null
    $shot7 = @(@(try { $r7.Seen.shots } catch { $null }) | Where-Object { $_ })
    & $add "shot collection: a launch without facts still has every image whose answer checks out moved and listed, without the driver's times ($(& $toldBy $r7))" $false (& $holds {
            $r7.Status -ceq 'INCOMPLETE' -and $r7.Detail -ceq 'ok' -and $shot7.Count -eq 1 -and $shot7[0].state -ceq 's' -and $shot7[0].name -ceq 's-0.png' -and $shot7[0].taken -and $null -eq $shot7[0].held -and
            $null -eq $shot7[0].wallMs -and $shot7[0].path -ceq 'renders/c7/run1/sv.shots/s-0.png' -and $shot7[0].width -eq 640 -and $shot7[0].view.y -eq 27 -and
            $shot7[0].sha256 -ceq (Get-HarnessSha256 (Join-Path $saveRes 'renders/c7/run1/sv.shots/s-0.png')) -and (Test-Path -LiteralPath $m7.Plan.Shots[1].Png) })
    $m8 = & $made 'save8'
    Remove-Item -LiteralPath $m8.Plan.Shots[0].Done -Force
    $r8 = & $saved $m8 'c8' 'INCOMPLETE' $null
    $m8.Ctx.Dirs.Clear()
    $r8b = & $saved $m8 'c8b' 'PASS'
    & $add 'shot collection: nothing to say without an image that checks out, for a directory this round did not make, or for a scenario without shots' $true (
        $null -eq $r8 -and $null -eq $r8b -and $null -eq (Save-HarnessShots -Keep (New-HarnessKeep -ResultDir $saveRes -Stamp 'c9') -Ctx $m8.Ctx -Scenario ([pscustomobject]@{ id = 'n'; states = @() }) -Status 'PASS'))
    # An image that is a symbolic link stays: moved, the link would go along and the hash be of the file it leads to. A
    # symbolic link needs a privilege most sessions do not have (runners do)
    $m10 = & $made 'save10'
    $outsideImage = Join-Path $capRoot 'outside10.png'
    & $pngHead $outsideImage 640 427
    Remove-Item -LiteralPath $m10.Plan.Shots[0].Png -Force
    $imageLinked = try { $null = New-Item -ItemType SymbolicLink -Path $m10.Plan.Shots[0].Png -Target $outsideImage -ErrorAction Stop; $true } catch { $false }
    $noImageLink = $imageLinked ? '' : ' (symbolic links cannot be made in this session; not run for real)'
    $r10 = & $saved $m10 'c10'
    & $add "shot collection: an image that is a symbolic link is not moved, and the file it leads to is never hashed$noImageLink ($(& $toldBy $r10))" $true ((-not $imageLinked) -or (& $holds {
                $r10.Status -ceq 'INCOMPLETE' -and $r10.Detail -ceq 'ok; shots: not kept: s-0.png is not a plain file' -and ([IO.File]::GetAttributes($m10.Plan.Shots[0].Png) -band [IO.FileAttributes]::ReparsePoint) -and
                -not (Test-Path -LiteralPath (Join-Path $saveRes 'renders/c10/run1/sv.shots/s-0.png')) -and $null -eq $r10.Seen.states[0].shots[0].sha256 -and $null -eq $r10.Seen.states[0].shots[0].path }))
    if ($imageLinked) { [IO.File]::Delete($m10.Plan.Shots[0].Png) }
    # A moved image that cannot be read for its hash (held open by another, sharing only its deletion): kept and listed
    # with its path and no hash, and the row is INCOMPLETE
    $m11 = & $made 'save11'
    $imageHeld = [IO.File]::Open($m11.Plan.Shots[0].Png, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Delete)
    try { $r11 = & $saved $m11 'c11' } finally { $imageHeld.Dispose() }
    $shot11 = try { $r11.Seen.states[0].shots[0] } catch { $null }
    & $add "shot collection: a moved image that cannot be read is kept and listed without its hash, and the row is INCOMPLETE ($(& $toldBy $r11))" $true (& $holds {
            $r11.Status -ceq 'INCOMPLETE' -and $r11.Detail -ceq 'ok; shots: not kept: s-0.png was kept, but it could not be read' -and (Test-Path -LiteralPath (Join-Path $saveRes 'renders/c11/run1/sv.shots/s-0.png')) -and
            $shot11.path -ceq 'renders/c11/run1/sv.shots/s-0.png' -and $null -eq $shot11.sha256 -and $null -eq $shot11.bytes -and $shot11.problem -clike 'kept, but it could not be read: *' })
    # Nothing is read from a directory whose capture service did not stop in time (Ctx.CaptureLeft, without regard to
    # case), not even for a launch without facts: the answer and the image that checks out stay where they are. Every
    # other collection case has a context without CaptureLeft, like one built by hand
    $m12 = & $made 'save12'
    $m12.Ctx.CaptureLeft = [Collections.Generic.List[string]]::new()
    $m12.Ctx.CaptureLeft.Add($m12.Plan.Dir.ToUpperInvariant())
    $r12 = & $saved $m12 'c12' 'INCOMPLETE' $null
    & $add "shot collection: nothing is read from a shot directory whose capture service did not stop in time, not even for a launch without facts ($(& $toldBy $r12))" $true (& $holds {
            $r12.Status -ceq 'INCOMPLETE' -and $r12.Detail -ceq 'ok; shots: nothing collected: the capture service did not stop in time' -and $null -eq $r12.Seen -and
            (Test-Path -LiteralPath $m12.Plan.Shots[0].Png) -and (Test-Path -LiteralPath $m12.Plan.Shots[0].Done) -and -not (Test-Path -LiteralPath (Join-Path $saveRes 'renders/c12')) })
    # A judged row whose shots were all late, its directory replaced by a junction: nothing to move, and it says why
    $m13 = & $made 'save13'
    $m13.Seen.states[0].shots = Get-HarnessShotFacts -Plan $m13.Plan -Facts @{ st1_shot1 = 'late'; st1_shot2 = 'late' } -StateNo 1
    $elsewhere13 = Join-Path $capRoot 'elsewhere13'
    $null = New-Item -ItemType Directory -Path $elsewhere13
    Get-ChildItem -LiteralPath $m13.Plan.Dir -Force | Move-Item -Destination $elsewhere13
    Remove-Item -LiteralPath $m13.Plan.Dir -Force
    $junction13 = try { $null = New-Item -ItemType Junction -Path $m13.Plan.Dir -Target $elsewhere13; $true } catch { $false }
    $r13 = & $saved $m13 'c13'
    & $add "shot collection: a shot directory replaced by a junction is named when no shot was taken as well ($(& $toldBy $r13))" $true (& $holds {
            $junction13 -and $r13.Status -ceq 'INCOMPLETE' -and $r13.Detail -ceq 'ok; shots: nothing collected: the shot directory was replaced by a link or junction' -and
            (Test-Path -LiteralPath (Join-Path $elsewhere13 's-0.png')) -and -not (Test-Path -LiteralPath (Join-Path $saveRes 'renders/c13')) })
    if ($junction13) { [IO.Directory]::Delete($m13.Plan.Dir) }
    $null = $RepoRoot
    $cases
}

# ---------------------------------------------------------------- wiring
# What a condition comes to off Windows, whatever else is in it: $true, $false, or $null when that depends on the rest.
# 'unsure' when $IsWindows is in it in another way than under -not, -and and -or; the opposite of that is no surer.
function Get-TruthOffWindows([System.Management.Automation.Language.Ast]$Condition) {
    $at = $Condition
    while ($true) {
        if ($at -is [System.Management.Automation.Language.PipelineAst] -and $at.PipelineElements.Count -eq 1) { $at = $at.PipelineElements[0] }
        elseif ($at -is [System.Management.Automation.Language.CommandExpressionAst]) { $at = $at.Expression }
        elseif ($at -is [System.Management.Automation.Language.ParenExpressionAst]) { $at = $at.Pipeline }
        else { break }
    }
    $isIt = { param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq 'IsWindows' }
    if (-not $at.Find($isIt, $true)) { return $null }
    if (& $isIt $at) { return $false }
    if ($at -is [System.Management.Automation.Language.UnaryExpressionAst] -and "$($at.TokenKind)" -in 'Not', 'Exclaim') {
        $negated = Get-TruthOffWindows $at.Child
        return $negated -is [bool] ? -not $negated : $negated
    }
    if ($at -is [System.Management.Automation.Language.BinaryExpressionAst] -and "$($at.Operator)" -in 'And', 'Or') {
        $sides = @((Get-TruthOffWindows $at.Left), (Get-TruthOffWindows $at.Right))
        $decides = "$($at.Operator)" -eq 'Or' # one side of this value settles it
        if (@($sides | Where-Object { $_ -is [bool] -and $_ -eq $decides }).Count) { return $decides }
        if (@($sides | Where-Object { $_ -is [string] }).Count) { return 'unsure' }
        return @($sides | Where-Object { $null -eq $_ }).Count ? $null : -not $decides
    }
    'unsure'
}

# The lines on which an if about $IsWindows adds a case on Windows only: elsewhere nobody would see that it is missing.
# Such a case goes through Get-WindowsCase. One added off Windows only is fine. Where the condition leaves it unsure, its
# branch and the ones after it count as Windows only: rather a case too many under suspicion.
function Find-WindowsOnlyCases([System.Management.Automation.Language.Ast]$GroupTree) {
    foreach ($choice in $GroupTree.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true)) {
        $restIsWindows = $false # after a branch that is always taken off Windows, or may be, the others are left to Windows
        $bodies = @(
            foreach ($clause in $choice.Clauses) {
                $truth = Get-TruthOffWindows $clause.Item1
                $unsure = $truth -is [string]
                if ($restIsWindows -or $unsure -or $truth -eq $false) { $clause.Item2 }
                if ($unsure -or $truth -eq $true) { $restIsWindows = $true }
            }
            if ($restIsWindows -and $choice.ElseClause) { $choice.ElseClause }
        )
        foreach ($body in $bodies) {
            foreach ($adds in $body.FindAll({ param($n) ($n -is [System.Management.Automation.Language.CommandAst] -and $n.CommandElements[0].Extent.Text -ceq '$add') -or
                        ($n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Expression.Extent.Text -ceq '$cases' -and $n.Member.Extent.Text -ceq 'Add') }, $true)) { $adds.Extent.StartLineNumber }
        }
    }
}

function Get-WiringCases([string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    # Commands called inside a function, from the syntax tree (not from text)
    $callsIn = {
        param($file, $functionName)
        $parsed = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
        $fn = $parsed.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName }, $true)
        @($fn.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { [pscustomobject]@{ Name = $_.GetCommandName(); At = $_.Extent.StartOffset } })
    }
    $at = { param($calls, $name) @($calls | Where-Object { $_.Name -eq $name } | ForEach-Object { $_.At }) }
    $suite = & $callsIn (Join-Path $RepoRoot 'src/Suite.psm1') 'Invoke-HarnessSuite'
    & $add 'wiring: Invoke-HarnessSuite judges negative rows through Invoke-HarnessNegativeRow (outcome and reason), never runs guards or compares outcomes itself' $false ('Invoke-HarnessNegativeRow' -in $suite.Name -and 'Invoke-HarnessGuardNegative' -notin $suite.Name -and 'Get-HarnessNegativeVerdict' -notin $suite.Name)
    & $add 'wiring: Invoke-HarnessSuite pins the configuration directory before anything else, and runs the preflight before installing plugins' $false ($suite[0].Name -eq 'Initialize-HarnessCfg' -and (& $at $suite 'Get-HarnessPreflight')[0] -lt (& $at $suite 'Install-HarnessPlugins')[0])
    & $add 'wiring: Invoke-HarnessSuite reads the states with the configuration and checks them against moduleinfo after the preflight, before installing anything' $false (
        (& $at $suite 'Read-HarnessStates')[0] -lt (& $at $suite 'Get-HarnessPreflight')[0] -and (& $at $suite 'Get-HarnessPreflight')[0] -lt (& $at $suite 'Assert-HarnessStateIdentity')[0] -and
        (& $at $suite 'Assert-HarnessStateIdentity')[0] -lt (& $at $suite 'Install-HarnessPlugins')[0] -and (& $at $suite 'Assert-HarnessStateIdentity')[0] -lt (& $at $suite 'Install-HarnessJsfx')[0])
    & $add 'wiring: Invoke-HarnessSuite lists the default resource directory before and after every round' $false (@(& $at $suite 'Get-HarnessDefaultCfgSnapshot').Count -eq 2 -and 'Compare-HarnessDefaultCfgSnapshot' -in $suite.Name)
    # The class listing launch runs within limits.learnTimeoutSec, as USAGE.md says (the stand-in REAPER keeps no time)
    $learnTree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Learn.psm1'), [ref]$null, [ref]$null)
    $classLaunch = @($learnTree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessClassListing' }, $true).FindAll(
            { param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-HarnessLuaStep' }, $true))
    $timeoutArg = @(foreach ($launchCall in $classLaunch) {
            $els = $launchCall.CommandElements
            for ($k = 0; $k -lt $els.Count - 1; $k++) { if ($els[$k] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$k].ParameterName -eq 'TimeoutSec') { $els[$k + 1].Extent.Text } }
        })
    & $add "wiring: the class listing launch runs within limits.learnTimeoutSec ($($timeoutArg -join ', '))" $false ($classLaunch.Count -eq 1 -and ($timeoutArg -join '|') -ceq '([double]$Ctx.Limits.learnTimeoutSec)')
    # A parameter listing is read in the one learn launch of a guarded round, and nowhere else: the listing and the
    # learn launch are called only by Invoke-HarnessSuite, between its two listings of the default resource directory;
    # run.ps1, doctor.ps1 and report.ps1 start nothing themselves
    $callers = { param([string[]]$Names) @(foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1') + @(Get-Item (Join-Path $RepoRoot 'run.ps1'), (Join-Path $RepoRoot 'doctor.ps1'), (Join-Path $RepoRoot 'report.ps1'), (Join-Path $RepoRoot 'luna.ps1'))) {
                $tree = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
                foreach ($c in $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in $Names }, $true)) {
                    $fn = $c.Parent
                    while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
                    "$($c.GetCommandName())<-$($f.Name):$($fn ? $fn.Name : 'top')"
                }
            }) }
    $listCallers = & $callers @('Get-HarnessParamListing', 'Invoke-HarnessLearn')
    $snaps = & $at $suite 'Get-HarnessDefaultCfgSnapshot'
    $inRound = @(foreach ($n in 'Get-HarnessParamListing', 'Invoke-HarnessLearn') { foreach ($pos in (& $at $suite $n)) { $pos -gt $snaps[0] -and $pos -lt $snaps[1] } })
    & $add "wiring: the listing and the learn launch are called only by Invoke-HarnessSuite, inside the round ($(@($listCallers | Sort-Object -Unique) -join ', '))" $false (
        (@($listCallers | Sort-Object -Unique) -join ',') -ceq 'Get-HarnessParamListing<-Suite.psm1:Invoke-HarnessSuite,Invoke-HarnessLearn<-Suite.psm1:Invoke-HarnessSuite' -and
        $snaps.Count -eq 2 -and $inRound.Count -eq 3 -and $inRound -notcontains $false)
    $classCallers = @(& $callers @('Invoke-HarnessClassListing', 'Get-HarnessClassListing', 'Read-HarnessClassListing') | Sort-Object -Unique)
    $classInRound = @(foreach ($n in 'Invoke-HarnessClassListing', 'Get-HarnessClassListing') { foreach ($pos in (& $at $suite $n)) { $pos -gt $snaps[0] -and $pos -lt $snaps[1] } })
    & $add "wiring: the class listing launch is started only by Invoke-HarnessSuite, inside the round ($($classCallers -join ', '))" $false (
        ($classCallers -join ',') -ceq 'Get-HarnessClassListing<-Learn.psm1:Invoke-HarnessClassListing,Get-HarnessClassListing<-Suite.psm1:Invoke-HarnessSuite,Invoke-HarnessClassListing<-Suite.psm1:Invoke-HarnessSuite,Read-HarnessClassListing<-Learn.psm1:Invoke-HarnessClassListing' -and
        $classInRound.Count -eq 2 -and $classInRound -notcontains $false)
    $suiteText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Suite.psm1'))
    & $add 'wiring: only a class listing lets a plugin without a known class through the preflight and the install (AnyClass)' $true (
        $suiteText -cmatch '\$classList = \$List -and \$List\.Kind -ceq ''classes''' -and $suiteText -cmatch 'Get-HarnessPreflight [^\r\n]*-AnyClass:\$classList\r?\n' -and
        $suiteText -cmatch 'Install-HarnessPlugins [^\r\n]*-AnyClass:\$classList\r?\n' -and @([regex]::Matches($suiteText, '-AnyClass\b')).Count -eq 2)
    # The block hash of a kept render's manifest and of a listing is computed in one place, so the two cannot drift apart
    $shaCallers = @(& $callers @('Get-HarnessBlockTextSha') | Sort-Object -Unique)
    $ownHash = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1' | Where-Object { $_.Name -cne 'Rpp.psm1' -and [IO.File]::ReadAllText($_.FullName) -cmatch 'HashData\([^\r\n]*Get-HarnessBlockText\b' } | ForEach-Object { $_.Name })
    & $add "wiring: a kept render's manifest and a listing take the block hash from one helper, Get-HarnessBlockTextSha ($($shaCallers -join ', '))" $false (
        ($shaCallers -join ',') -ceq 'Get-HarnessBlockTextSha<-Learn.psm1:Get-HarnessParamListing,Get-HarnessBlockTextSha<-Renders.psm1:Get-HarnessFxFacts' -and $ownHash.Count -eq 0)
    # Every launch the tool starts says which plugins it loads, for the module check (the class listing cannot know): a
    # wrong list, such as an empty one, would let a launch nobody looked into pass
    $pluginsGiven = @(foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1')) {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            foreach ($c in $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in 'Invoke-HarnessLuaStep', 'Invoke-HarnessLaunch', 'Invoke-HarnessLaunchOnce' }, $true)) {
                $fn = $c.Parent
                while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
                $els = $c.CommandElements
                $told = 'nothing'
                for ($k = 0; $k -lt $els.Count - 1; $k++) { if ($els[$k] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$k].ParameterName -eq 'Plugins') { $told = $els[$k + 1].Extent.Text } }
                "$($fn ? $fn.Name : 'top'): $told"
            }
        })
    $pluginsWant = 'Invoke-HarnessClassListing: nothing', 'Invoke-HarnessDeviceScenario: $Layout.Plugins', 'Invoke-HarnessHangScenario: @()', 'Invoke-HarnessInstancesScenario: $s.plugins', 'Invoke-HarnessLaunch: $Plugins', 'Invoke-HarnessLaunch: $Plugins',
        'Invoke-HarnessLearn: @($Variants | ForEach-Object { $_.Plugin } | Select-Object -Unique)', 'Invoke-HarnessLuaStep: $Plugins', 'Invoke-HarnessRender: (Get-HarnessProjectPlugins $Ctx $Project)', 'Invoke-HarnessReportRender: $Layout.Plugins',
        'Invoke-HarnessSaveReopenScenario: $Layout.Plugins', 'Invoke-HarnessTransportScenario: $Layout.Plugins'
    $pluginsOff = @(Compare-Object $pluginsWant $pluginsGiven -CaseSensitive | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" })
    & $add "wiring: every launch and driver step gives the plugins of its layout, scenario or project as -Plugins, a retry the same ones; only the class listing gives none ($($pluginsOff -join ', '))" $false ($pluginsOff.Count -eq 0)
    $scriptStarts = & $callers @('Invoke-HarnessLuaStep', 'Invoke-HarnessLaunch', 'Invoke-HarnessLaunchOnce', 'Invoke-HarnessHost', 'Invoke-HarnessLearn')
    & $add "wiring: run.ps1, doctor.ps1 and report.ps1 start no REAPER and no step themselves ($(@($scriptStarts | Where-Object { $_ -cmatch '<-(run|doctor|report)\.ps1:' }) -join ', '))" $false (
        @($scriptStarts | Where-Object { $_ -cmatch '<-(run|doctor|report)\.ps1:' }).Count -eq 0)
    $launch = & $callsIn (Join-Path $RepoRoot 'src/Scenarios.psm1') 'Invoke-HarnessLaunchOnce'
    & $add 'wiring: every launch takes the GUI locks before starting REAPER and checks the skip marker again while holding them' $false (
        (& $at $launch 'Enter-HarnessLocks')[0] -lt (& $at $launch 'Invoke-HarnessHost')[0] -and @(& $at $launch 'Get-HarnessSkipMarkerHit').Count -eq 2 -and (& $at $launch 'Get-HarnessSkipMarkerHit')[1] -lt (& $at $launch 'Invoke-HarnessHost')[0])
    # The retry of a launch goes through all of that again: it calls the guarded launch, never the host or the locks itself,
    # and no other code calls the guarded launch or the host
    $retry = & $callsIn (Join-Path $RepoRoot 'src/Scenarios.psm1') 'Invoke-HarnessLaunch'
    $hostCallers = @(foreach ($m in (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1')) {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($m.FullName, [ref]$null, [ref]$null)
            foreach ($c in $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in 'Invoke-HarnessHost', 'Invoke-HarnessLaunchOnce' }, $true)) {
                $fn = $c.Parent
                while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
                "$($c.GetCommandName())<-$($fn ? $fn.Name : 'top')"
            }
        })
    & $add "wiring: a retried launch starts REAPER only through the guarded launch, at most twice; nothing else calls it or the host ($($hostCallers -join ', '))" $false (
        @(& $at $retry 'Invoke-HarnessLaunchOnce').Count -eq 2 -and 'Invoke-HarnessHost' -notin $retry.Name -and 'Enter-HarnessLocks' -notin $retry.Name -and
        (@($hostCallers | Sort-Object) -join ',') -ceq 'Invoke-HarnessHost<-Invoke-HarnessLaunchOnce,Invoke-HarnessLaunchOnce<-Invoke-HarnessLaunch,Invoke-HarnessLaunchOnce<-Invoke-HarnessLaunch')
    # Probe variables reach only the scenario's own render: exactly these three calls give -ProbeEnv (by name, one by one)
    $probeEnvCalls = @(foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1') + @(Get-Item (Join-Path $RepoRoot 'run.ps1'), (Join-Path $RepoRoot 'doctor.ps1'), (Join-Path $RepoRoot 'report.ps1'), (Join-Path $RepoRoot 'luna.ps1'))) {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            $given = $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and
                    @($node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'ProbeEnv' }).Count }, $true)
            foreach ($c in $given) {
                $fn = $c.Parent
                while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
                $what = ($c.GetCommandName() -ceq 'Invoke-HarnessRender') ? "Invoke-HarnessRender($($c.CommandElements[2].Extent.Text))" : $c.GetCommandName()
                "$what<-$($fn ? $fn.Name : 'top')"
            }
        })
    $probeEnvWant = 'Invoke-HarnessLuaStep<-Invoke-HarnessReportRender', 'Invoke-HarnessRender($r.Project)<-Invoke-HarnessRenderScenario', 'Invoke-HarnessReportRender<-Invoke-HarnessRenderScenario'
    & $add "wiring: -ProbeEnv is given by exactly three calls: the test render (-renderproject of `$r.Project), the report render, and its driver step ($(@($probeEnvCalls | Sort-Object) -join ', '))" $false (
        (@($probeEnvCalls | Sort-Object) -join '|') -ceq ($probeEnvWant -join '|'))
    # No code of the harness changes its own environment (a variable set there would reach every launch)
    $envWrites = {
        param([System.Management.Automation.Language.Ast]$SyntaxTree)
        $isEnvPath = { param($el) $el -isnot [System.Management.Automation.Language.CommandParameterAst] -and $el.Extent.Text -imatch '\A[''"]?env:' }
        @($SyntaxTree.FindAll({ param($node)
                    ($node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.DriveName -ieq 'env') -or
                    ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -ieq 'SetEnvironmentVariable') -or
                    ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in 'Set-Item', 'New-Item', 'Set-Content', 'Remove-Item', 'Clear-Item', 'Add-Content', 'si', 'ni', 'sc', 'ri', 'rm', 'del', 'cli' -and
                        @($node.CommandElements | Select-Object -Skip 1 | Where-Object { & $isEnvPath $_ }).Count)
                }, $true) | ForEach-Object { $_.Extent.Text })
    }
    $envWriteOf = { param([string]$Code) @(& $envWrites ([System.Management.Automation.Language.Parser]::ParseInput($Code, [ref]$null, [ref]$null))).Count }
    $writeSamples = '$env:X_ONE = 1', '$env:X_ONE += ''a''', '[Environment]::SetEnvironmentVariable(''X_ONE'', ''1'')', 'Set-Item Env:X_ONE 1', 'New-Item -Path Env:X_ONE -Value 1', 'Set-Content env:X_ONE 1',
        'Remove-Item Env:\X_ONE', 'Clear-Item -LiteralPath ''Env:X_ONE''', 'function f { $env:X_ONE = 2 }'
    $missed = @($writeSamples | Where-Object { (& $envWriteOf $_) -eq 0 })
    & $add "wiring: the rule finds every way of setting a variable of the process environment (missed: $($missed -join ', '))" $true ($missed.Count -eq 0 -and (& $envWriteOf '$p = $env:PATH; Get-Item Env:PATH; Remove-Item -LiteralPath $envFile') -eq 0)
    $ownWrites = @(foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1') + @(Get-Item (Join-Path $RepoRoot 'run.ps1'), (Join-Path $RepoRoot 'doctor.ps1'), (Join-Path $RepoRoot 'report.ps1'), (Join-Path $RepoRoot 'luna.ps1'))) {
            foreach ($w in (& $envWrites ([System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)))) { "$($f.Name): $w" }
        })
    & $add "wiring: no file of src/ and no entry script sets a variable of its own environment ($($ownWrites -join ', '))" $false ($ownWrites.Count -eq 0)
    # Every launch checks the environment it is given before it takes anything, and takes the plugin variables out of what it inherits
    $onceAst = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Scenarios.psm1'), [ref]$null, [ref]$null)).Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessLaunchOnce' }, $true)
    $unsetGiven = @($onceAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true) | Where-Object {
            @($_.KeyValuePairs | Where-Object { $_.Item1.Extent.Text -ceq 'Unset' -and $_.Item2.Extent.Text -clike '*PluginEnvNames*' }).Count })
    $envCheck = @(& $at $launch 'Test-HarnessLaunchEnvironment')
    & $add "wiring: Invoke-HarnessLaunchOnce checks the environment first (before the skip marker, the locks and the host), and gives the host the names to unset ($($envCheck -join ','); $(@($launch | ForEach-Object { $_.Name }) -join ','))" $false (
        $envCheck.Count -eq 1 -and $envCheck[0] -lt (& $at $launch 'Get-HarnessSkipMarkerHit')[0] -and $envCheck[0] -lt (& $at $launch 'Enter-HarnessLocks')[0] -and $envCheck[0] -lt (& $at $launch 'Invoke-HarnessHost')[0] -and
        $unsetGiven.Count -eq 1)
    # Shots of a held window: the service is made, started and stopped by the host alone, around the process it started
    $hostFnText = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Host.psm1'), [ref]$null, [ref]$null)).Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessHost' }, $true).Extent.Text
    $procAt = $hostFnText.IndexOf('$proc = $Launcher ?')
    $watchAt = $hostFnText.LastIndexOf("`n    try {", [Math]::Max(0, $procAt))
    $newAt = $hostFnText.IndexOf('[HarnessCapture]::new(')
    $startAt = $hostFnText.IndexOf('$service.Start()')
    $killAt = $hostFnText.IndexOf('$stillRunning = -not $proc.WaitForExit(5000)')
    $stopAt = $hostFnText.IndexOf('$captureStopped = $service.Stop(5000)')
    $doneAt = $hostFnText.IndexOf('CaptureStopped = $captureStopped')
    $ownFiles = @(@(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1') + @(Get-Item (Join-Path $RepoRoot 'run.ps1'), (Join-Path $RepoRoot 'doctor.ps1'), (Join-Path $RepoRoot 'report.ps1'), (Join-Path $RepoRoot 'luna.ps1')))
    $printers = @($ownFiles | Where-Object { $_.Name -cne 'Capture.psm1' -and [IO.File]::ReadAllText($_.FullName).Contains('PrintWindow(') } | ForEach-Object { $_.Name })
    $makers = @($ownFiles | Where-Object { $_.Name -cne 'Capture.psm1' -and [IO.File]::ReadAllText($_.FullName) -cmatch '\[HarnessCapture\]::new|\.Start\(\)' } | ForEach-Object { $_.Name })
    & $add "wiring: the capture service is made and started only by Invoke-HarnessHost, after the process start, which is inside the watch as well, and stopped in a finally after the kill, before the result; nothing else calls PrintWindow ($($makers -join ', '); $($printers -join ', '))" $true (
        $watchAt -gt 0 -and $watchAt -lt $procAt -and $hostFnText.IndexOf("`n    }", $watchAt) -gt $newAt -and $procAt -lt $newAt -and $newAt -lt $startAt -and $startAt -lt $killAt -and $killAt -lt $stopAt -and $stopAt -lt $doneAt -and
        $hostFnText.Substring($killAt, $stopAt - $killAt) -cmatch '\} finally \{' -and @([regex]::Matches($hostFnText, '\[HarnessCapture\]::new\(')).Count -eq 1 -and
        ($makers -join ',') -ceq 'Host.psm1' -and $printers.Count -eq 0)
    $serviceArgs = '[HarnessCapture]::new([uint32]$ownPid, [long]($startUtc ? $startUtc.ToFileTimeUtc() : 0), $script:PluginOnlyWindow, [string[]]@($Captures.Req), [string[]]@($Captures.Png),' +
        ' [string[]]@($Captures.Done), [string[]]@($Captures.Err), [int](($TimeoutSec + 30) * 1000))'
    & $add "wiring: the host hands the service the PID it started and that process's start time, the shot rule (a plugin's window, never a chain's), the plan's files and the launch's time limit plus 30 s" $true (
        ($hostFnText -replace '\s+', ' ').Contains($serviceArgs))
    $captureGiven = @(foreach ($f in $ownFiles) {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            foreach ($c in $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and @($node.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Captures' }).Count }, $true)) {
                $fn = $c.Parent
                while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
                "$($c.GetCommandName())<-$($fn ? $fn.Name : 'top')"
            }
        })
    $luaStepText = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Scenarios.psm1'), [ref]$null, [ref]$null)).Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessLuaStep' }, $true).Extent.Text
    & $add "wiring: -Captures is given by exactly one call, the transport scenario's driver step, which hands it to the host as HostArgs.Captures only when there are shots ($($captureGiven -join ', '))" $true (
        ($captureGiven -join ',') -ceq 'Invoke-HarnessLuaStep<-Invoke-HarnessTransportScenario' -and $luaStepText -cmatch '\n\s*if \(\$Captures\.Count\) \{ \$launchHost\.Captures = \$Captures \}\n' -and
        @([regex]::Matches($luaStepText, '\$Captures\b')).Count -eq 3 -and $luaStepText -cmatch '-HostArgs \$launchHost\b')
    $compileAt = @(& $at $launch 'Initialize-HarnessCapture')
    $shotCheckAt = @(& $at $launch 'Test-HarnessLaunchCaptures')
    & $add "wiring: every launch checks its shot files and builds the capture service before the skip marker, the locks and the host ($($shotCheckAt -join ','); $($compileAt -join ','))" $true (
        $shotCheckAt.Count -eq 1 -and $compileAt.Count -eq 1 -and $envCheck[0] -lt $shotCheckAt[0] -and $shotCheckAt[0] -lt $compileAt[0] -and $compileAt[0] -lt (& $at $launch 'Get-HarnessSkipMarkerHit')[0] -and
        $compileAt[0] -lt (& $at $launch 'Enter-HarnessLocks')[0] -and $compileAt[0] -lt (& $at $launch 'Invoke-HarnessHost')[0])
    # A capture service that did not stop in time may still write: the launch names its shot directory for collection,
    # which then reads nothing there; only then, and only once the host has returned. Every round's context has the list
    $onceFlat = $onceAst.Extent.Text -replace '\s+', ' '
    $leftAdd = 'if ($shotDir -and $null -ne $Ctx[''CaptureLeft''] -and $Run.PSObject.Properties[''CaptureStopped''] -and $false -eq $Run.CaptureStopped) { $Ctx.CaptureLeft.Add($shotDir) }'
    # A host that throws counts as a service that did not stop, and the error goes on to the caller
    $leftThrow = 'try { $Run = Invoke-HarnessHost -ReaperExe $Ctx.Exe -WorkDir $Ctx.Work -Lock $lock @HostArgs @extra } catch { if ($shotDir -and $null -ne $Ctx[''CaptureLeft'']) { $Ctx.CaptureLeft.Add($shotDir) }; throw }'
    $shotDirSet = '$shotDir = $shotFiles.Count ? [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath([string]$shotFiles[0].Png)) : $null'
    $ctxText = $onceAst.Parent.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'New-HarnessContext' }, $true).Extent.Text
    $hostAt = $onceFlat.IndexOf('$Run = Invoke-HarnessHost ')
    & $add "wiring: a launch whose capture service did not stop in time, or whose host threw, names its shot directory in Ctx.CaptureLeft, only then and after the host call, and a host's error goes on; every round's context has that list" $true (
        $hostAt -gt 0 -and $onceFlat.IndexOf($leftAdd) -gt $hostAt -and @([regex]::Matches($onceFlat, 'CaptureLeft')).Count -eq 4 -and $onceFlat.Contains($leftThrow) -and
        $onceFlat.IndexOf($shotDirSet) -gt 0 -and $onceFlat.IndexOf($shotDirSet) -lt $hostAt -and @([regex]::Matches($onceFlat, '\$shotDir\b')).Count -eq 5 -and
        $ctxText -cmatch '\n *CaptureLeft = \[Collections\.Generic\.List\[string\]\]::new\(\) #')
    # The facts of a scenario go into its row through the one function that puts the key of a feed back: as judged, and with the shots
    $factCalls = @([regex]::Matches([IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Suite.psm1')), '\$row\.facts = (\S+ \S+ \$(?:o\.Facts|shotDone\.Seen)|Hide-HarnessFacts \$\S+) \}') | ForEach-Object { $_.Groups[1].Value })
    & $add "wiring: the facts of a scenario are masked for its row by ConvertTo-HarnessRowFacts, with its kind, at both places ($($factCalls -join ', '))" $true (
        ($factCalls -join '|') -ceq 'ConvertTo-HarnessRowFacts $s.kind $o.Facts|ConvertTo-HarnessRowFacts $s.kind $shotDone.Seen')
    $shotCallers = @(& $callers @('Save-HarnessShots', 'Get-HarnessCapturePlan', 'Get-HarnessShotFacts') | Sort-Object)
    & $add "wiring: shots are planned by the transport scenario and collection only, judged by the scenario, collected by the suite alone, after the probe files ($($shotCallers -join ', '))" $true (
        ($shotCallers -join ',') -ceq 'Get-HarnessCapturePlan<-Renders.psm1:Save-HarnessShots,Get-HarnessCapturePlan<-Scenarios.psm1:Invoke-HarnessTransportScenario,Get-HarnessShotFacts<-Scenarios.psm1:Invoke-HarnessTransportScenario,Save-HarnessShots<-Suite.psm1:Invoke-HarnessSuite' -and
        (& $at $suite 'Save-HarnessProbeFiles')[0] -lt (& $at $suite 'Save-HarnessShots')[0])
    # The C# of the service: the calls it may make, and the rules only a real window shows
    $cs = & (Get-Command Get-HarnessCapturePlan).Module { $script:ServiceSource }
    $imported = @([regex]::Matches($cs, '\[DllImport\("(?:user32|kernel32|gdi32)"(?:, CharSet = CharSet\.Unicode)?\)\] static extern \w+ (\w+)\(') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
    $allowed = @('CloseHandle', 'CreateCompatibleDC', 'CreateDIBSection', 'DeleteDC', 'DeleteObject', 'EnumChildWindows', 'EnumWindows', 'GdiFlush', 'GetClassName', 'GetClientRect', 'GetDpiForWindow', 'GetProcessTimes', 'GetWindowRect',
        'GetWindowText', 'GetWindowThreadProcessId', 'IsWindow', 'IsWindowVisible', 'OpenProcess', 'PrintWindow', 'ScreenToClient', 'SelectObject', 'SetThreadDpiAwarenessContext', 'WaitForSingleObject' | Sort-Object)
    $denied = @('BitBlt', 'GetDC(', 'GetWindowDC', 'GetDesktopWindow', 'CopyFromScreen', 'SetForegroundWindow', 'ShowWindow', 'MoveWindow', 'SetWindowPos', 'SendMessage', 'PostMessage', 'System.Drawing', 'SetFocus', 'BringWindowToTop' | Where-Object { $cs.Contains($_) })
    & $add "capture service: it imports exactly the window, process and GDI calls it needs, prints the client area with flag 3 once, from a memory DC of its own, and calls nothing that touches a window ($(@($imported) -join ','); denied: $($denied -join ', '))" $true (
        ($imported -join ',') -ceq ($allowed -join ',') -and @([regex]::Matches($cs, 'DllImport')).Count -eq $allowed.Count -and $denied.Count -eq 0 -and @([regex]::Matches($cs, 'PrintWindow\(')).Count -eq 2 -and
        $cs -cmatch '\(!PrintWindow\(hwnd, dc, 3\)\) return null; // PW_CLIENTONLY \| PW_RENDERFULLCONTENT' -and @([regex]::Matches($cs, 'CreateCompatibleDC\(')).Count -eq 2 -and $cs.Contains('CreateCompatibleDC(IntPtr.Zero)') -and
        $cs.Contains('IsBackground = true'))
    $csPins = [ordered]@{
        'the PID is tested first among top-level windows'   = $cs -cmatch 'EnumWindows\(\(h, l\) =>\s*\{\s*uint owner;\s*GetWindowThreadProcessId\(h, out owner\);\s*if \(owner != pid \|\| !IsWindowVisible\(h\)\) return true;\s*text\.Clear\(\); GetClassName'
        'the PID is tested first among child windows'       = $cs -cmatch 'EnumChildWindows\(top, \(h, l\) =>\s*\{\s*uint owner;\s*GetWindowThreadProcessId\(h, out owner\);\s*if \(owner != pid\) return true;\s*text\.Clear\(\); GetClassName'
        'the first view found ends the search'              = $cs -cmatch 'if \(text\.ToString\(\) != ViewClass\) return true;\s*hit = h;\s*return false;'
        'the window is checked again right before the shot' = $cs -cmatch 'GetWindowThreadProcessId\(hwnd, out owner\);\s*if \(!IsWindow\(hwnd\) \|\| owner != pid\) return null;\s*if \(!PrintWindow\('
        'nothing escapes the thread'                        = $cs -cmatch 'void Run\(\)\s*\{\s*//[^\n]*\n\s*try\s*\{' -and $cs -cmatch 'finally \{ CloseHandle\(process\); \}\s*\}\s*catch \(Exception\) \{ \}\s*\}\s*void Answer'
        'an answer that throws is failed <Type>'            = $cs -cmatch 'try \{ reason = Shoot\(i\); \}\s*catch \(Exception e\) \{ reason = "failed " \+ e\.GetType\(\)\.Name; \}'
        'an err that cannot be written is no answer'        = $cs -cmatch 'try \{ Put\(err\[i\], [^\n]*\); \} catch \(Exception\) \{ \}'
        'every file through .part, never over another'      = $cs -cmatch 'string part = path \+ "\.part";\s*using \(var fs = new FileStream\(part, FileMode\.CreateNew, FileAccess\.Write, FileShare\.None\)\)[^\n]*\n\s*File\.Move\(part, path, false\);' -and
            @([regex]::Matches($cs, 'FileStream\(|File\.Write|File\.Create|File\.Move')).Count -eq 2
        'every file looks at its directory first'          = $cs -cmatch 'static void Put\(string path, byte\[\] data\)\s*\{\s*if \(\(File\.GetAttributes\(Path\.GetDirectoryName\(path\)\) & FileAttributes\.ReparsePoint\) != 0\) throw new IOException\([^
]*\);\s*string part = path \+ "\.part";'
        'the image before its answer'                       = $cs.IndexOf('Put(png[i], ') -gt 0 -and $cs.IndexOf('Put(png[i], ') -lt $cs.IndexOf('Put(done[i], ') -and @([regex]::Matches($cs, 'Put\((png|done|err)\[i\]')).Count -eq 3
        'only the process the host started'                 = $cs -cmatch '\|\| Math\.Abs\(created - started\) > 10000\) return;' -and $cs -cmatch 'WaitForSingleObject\(process, 0\) == 258\)'
    }
    $csMissing = @($csPins.get_Keys() | Where-Object { -not $csPins[$_] })
    & $add "capture service: its rules are as pinned (not as pinned: $($csMissing -join ' | '))" $true ($csMissing.Count -eq 0)
    # The probe run is made after every reference render, right before the scenario's own render; collection is the suite's
    $renderSc = & $callsIn (Join-Path $RepoRoot 'src/Scenarios.psm1') 'Invoke-HarnessRenderScenario'
    $runAt = @(& $at $renderSc 'New-HarnessProbeRun')
    $probeCallers = @(& $callers @('New-HarnessProbeRun', 'Save-HarnessProbeFiles') | Sort-Object)
    $firstRun = $runAt.Count ? $runAt[0] : -1
    $refsBefore = @(@(& $at $renderSc 'New-HarnessRun') + @(& $at $renderSc 'Get-HarnessReference') | Where-Object { $_ -gt $firstRun })
    & $add "wiring: New-HarnessProbeRun is called once, by Invoke-HarnessRenderScenario after every run it makes and every reference render; Save-HarnessProbeFiles only by Invoke-HarnessSuite ($($probeCallers -join ', '))" $false (
        ($probeCallers -join ',') -ceq 'New-HarnessProbeRun<-Scenarios.psm1:Invoke-HarnessRenderScenario,Save-HarnessProbeFiles<-Suite.psm1:Invoke-HarnessSuite' -and $runAt.Count -eq 1 -and $refsBefore.Count -eq 0 -and
        @(& $at $renderSc 'Invoke-HarnessRender' | Where-Object { $_ -gt $firstRun }).Count -eq 1 -and @(& $at $renderSc 'Invoke-HarnessRender' | Where-Object { $_ -lt $firstRun }).Count -eq 2 -and
        (& $at $renderSc 'Invoke-HarnessReportRender')[0] -gt $firstRun)
    & $add 'wiring: the suite collects before it keeps, so the manifest line has the status after collection' $false ((& $at $suite 'Save-HarnessProbeFiles')[0] -lt (& $at $suite 'Save-HarnessKeptRender')[0])
    # The learn project and the check of what REAPER saved must agree on the track names, so both get the same list
    $learnAst = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Learn.psm1'), [ref]$null, [ref]$null)).Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-HarnessLearn' }, $true)
    $namesArg = {
        param([string]$Command)
        @($learnAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq $Command }, $true) | ForEach-Object {
                $el = $_.CommandElements
                for ($i = 1; $i -lt $el.Count - 1; $i++) { if ($el[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and $el[$i].ParameterName -eq 'TrackNames') { [string]$el[$i + 1].Extent.Text } }
            })
    }
    $learnCalls = & $callsIn (Join-Path $RepoRoot 'src/Learn.psm1') 'Invoke-HarnessLearn'
    & $add 'wiring: Invoke-HarnessLearn names the learn tracks once and gives the same names to the learn project and to the check of the saved one' $false (
        @(& $at $learnCalls 'Get-HarnessLearnTrackNames').Count -eq 1 -and (& $at $learnCalls 'Get-HarnessLearnTrackNames')[0] -lt (& $at $learnCalls 'New-HarnessLearnProjectText')[0] -and
        ((& $namesArg 'New-HarnessLearnProjectText') -join ',') -ceq '$learnNames' -and ((& $namesArg 'Test-HarnessLearnReport') -join ',') -ceq '$learnNames')
    # expectPdc is an integer or the word "report", and its type says which: an equality with the word would only hold
    # because PowerShell takes a word that does not convert to an integer as unequal, so no source compares with it.
    # The one exception is maxDiffDb: criteria built by hand (an extension's Judge) are not validated, so only the exact
    # word may mean a reported residual, and Test-HarnessResidualReported compares it, after testing its type
    $wordHelper = 'Test-HarnessResidualReported'
    $reportWord = @(foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1')) {
            $fileAst = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
            $fileAst.FindAll({
                    param($node)
                    ($node -is [System.Management.Automation.Language.BinaryExpressionAst] -and [string]$node.Operator -cin 'Ieq', 'Ceq', 'Ine', 'Cne' -and
                        @(@($node.Left, $node.Right) | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.Value -ceq 'report' }).Count -gt 0) -or
                    ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and $node.Member.Extent.Text -ceq 'Equals' -and
                        @($node.Arguments | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.Value -ceq 'report' }).Count -gt 0)
                }, $true) | Where-Object {
                    $up = $_.Parent
                    while ($up -and $up -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $up = $up.Parent }
                    -not ($f.Name -ceq 'Config.psm1' -and $up -and $up.Name -ceq $wordHelper)
                } | ForEach-Object { "$($f.Name): $($_.Extent.Text)" }
        })
    $fxReportAst = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Scenarios.psm1'), [ref]$null, [ref]$null)).Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Test-HarnessFxReport' }, $true)
    $typeTests = @($fxReportAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.BinaryExpressionAst] -and [string]$node.Operator -cin 'Is', 'IsNot' -and $node.Right.Extent.Text -ceq '[string]' }, $true))
    $wordAst = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Config.psm1'), [ref]$null, [ref]$null)).Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $wordHelper }, $true)
    $wordBody = $wordAst ? $wordAst.Body.Extent.Text : ''
    & $add "wiring: whether a latency is only reported is told by the type of expectPdc (Test-HarnessFxReport tests it); no source compares with the word 'report' but $wordHelper, which tests the type first and then the exact word ($($reportWord -join ' | '))" $false (
        $reportWord.Count -eq 0 -and $typeTests.Count -eq 1 -and $wordBody -cmatch "^\{ \`$\w+\.maxDiffDb -is \[string\] -and \[string\]::Equals\(\`$\w+\.maxDiffDb, 'report', \[StringComparison\]::Ordinal\) \}`$")
    $hostCalls = & $callsIn (Join-Path $RepoRoot 'src/Host.psm1') 'Invoke-HarnessHost'
    & $add 'wiring: Invoke-HarnessHost builds the command line from Get-HarnessCfgArgument (which checks the directory again)' $false ('Get-HarnessCfgArgument' -in $hostCalls.Name)
    # REAPER cannot run here, so only the text of the driver can be looked at: the sampler waits for this mark, and with
    # warmup 0 the loop never gets to write it
    $driverText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'lua/driver.lua'))
    & $add 'wiring: with warmup 0 the driver writes the warm-up mark before the first cycle' $true ($driverText -cmatch '(?s)if job\.warmup == 0 then[^\n]*\n\s*touch\(job\.warmMark\).*?for i = 1, job\.cycles do')
    & $add 'wiring: with warm-up cycles the driver writes the mark after the last of them' $true ($driverText -cmatch '(?s)for i = 1, job\.cycles do.*?if i == job\.warmup then\s*touch\(job\.warmMark\)')
    # The transport step may toggle arming, monitoring and the transport, and must never record
    $actions = @([regex]::Matches($driverText, 'Main_OnCommand\w*\s*\(\s*(\w+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    & $add "driver: the only actions it calls are File: Quit (40004), File: New project (40023) and Render with the project's settings, auto-close (42230) ($($actions -join ', '))" $true (($actions -join ',') -ceq '40004,40023,42230')
    & $add 'driver: the render action is called in the render step only, between the two readings' $true ($driverText -cmatch '(?s)function steps\.render\(\).*readReports\(1, true\)\s+reaper\.Main_OnCommand\(42230, 0\)\s+readReports\(2\)\s+end' -and @([regex]::Matches($driverText, '42230, 0')).Count -eq 1)
    & $add 'driver: the render step reports the preference, and takes its first reading after run FX after stopping is over' $true ($driverText -cmatch '(?s)function steps\.render\(\).*put\("cfg_vstfullstate", config\("vstfullstate"\)\)\s+wait\(\(\(tonumber\(config\("runafterstop"\)\) or 4000\) \+ 500\) / 1000\)\s+readReports\(1, true\)')
    & $add 'driver: a reading ends with a change, or after four write periods without one; a turn counts at most 100 ms; 30 s is the limit; settled, a change starts the four periods again' $true (
        $driverText -cmatch 'loop - since\[j\] >= 4 \* r\.period' -and $driverText -cmatch 'math\.min\(now - last, 0\.1\)' -and $driverText -cmatch 'local deadline = last \+ 30\b' -and
        $driverText -cmatch 'if settled then base\[j\], since\[j\], moved\[j\] = \{ t, s \}, loop, true else got\[j\] = \{ t, s, "changed" \} end')
    & $add 'driver: a turn in which a report that was there is missing (being replaced) is skipped before either way of reading looks at it' $true (
        $driverText -cmatch 'local t, s = readCapped\(r\.path\)\s+if s == "missing" and base\[j\]\[2\] == "ok" then\s+--[^\n]*\n\s+elseif t ~= base\[j\]\[1\] or s ~= base\[j\]\[2\] then\s+if settled then')
    $readBody = [regex]::Match($driverText, '(?s)\nlocal function readReports\(k, settled, check\)\r?\n.*?\r?\nend\r?\n').Value
    & $add 'driver: a reading runs the check it is handed after every turn of the message loop' $true (
        $readBody -cmatch 'coroutine\.yield\(\)\r?\n\s*if check then check\(\) end\r?\n' -and @([regex]::Matches($readBody, 'coroutine\.yield\(\)')).Count -eq 1)
    & $add 'driver: a window opens and closes as often as asked, the editor gets ten turns of the message loop, and every wait for it checks the record bit' $true (
        $driverText -cmatch 'for _ = 1, w\.count do' -and $driverText -cmatch 'for _ = 1, 10 do coroutine\.yield\(\) noRecord\(\) end' -and $driverText -cmatch 'noRecord\(\)\s+if reaper\.time_precise\(\) > limit then return false end')
    # A hold (windows.hold) decides PASS or FAIL and only real REAPER runs it, so its rules are pinned in the text: it
    # starts once the window is seen and lasts while the window is shown, at least ten turns and until hold ms of the
    # message loop have counted, a turn at most 100 ms; the shortest hold of the windows that opened (0 when none did) is
    # sent rounded to the nearest ms, and only for a state with a hold; without a hold the editor gets ten turns as before
    $driverLf = $driverText.Replace("`r`n", "`n")
    $winBody = [regex]::Match($driverLf, '(?s)\n( *)local function windows\(w\)\n.*?\n\1end\n').Value
    $holdAt = [regex]::Match($winBody, '(?s)\n *if until10\(shown\) then\n *opened = opened \+ 1\n( *)if w\.hold then\n(.*?)\n\1else\n(.*?)\n\1end\n *reaper\.TrackFX_Show\(tested, w\.fx, 2\)\n')
    $holdText = $holdAt.Groups[2].Value
    $holdPins = [ordered]@{
        'it lasts while shown, ten turns and hold ms'      = $holdText -cmatch '^ *local shots = \(opened == 1 and w\.capture\) and \{ list = w\.capture, k = 1, at = \{\}, wall = \{\}, got = \{\}, seen = reaper\.time_precise\(\) \} or nil\n *local more = shots ~= nil\n *local turns, loop, last = 0, 0, reaper\.time_precise\(\)\n *while \(turns < 10 or loop \* 1000 < w\.hold or more\) and shown\(\) do\n'
        'a turn checks the record bit and counts <= 100 ms' = $holdText -cmatch ' do\n *if shots then more = shoot\(shots, loop \* 1000, w\) end\n *coroutine\.yield\(\)\n *noRecord\(\)\n *turns = turns \+ 1\n *local now = reaper\.time_precise\(\)\n *loop = loop \+ math\.min\(now - last, 0\.1\)\n *last = now\n *end\n' -and @([regex]::Matches($holdText, 'coroutine\.yield\(\)')).Count -eq 1
        'the shortest hold is kept'                         = $holdText -cmatch '\n *end\n *held = math\.min\(held or math\.huge, loop \* 1000\)\n *if shots then\n(?: *--[^\n]*\n)+ *if shots\.since then shoot\(shots, 0, w\) end\n *for k = shots\.k, #shots\.list do shots\.got\[k\] = "gone" end\n *cap = shots\n *end$'
        'ten turns without a hold'                          = $holdAt.Groups[3].Value -cmatch '^ *for _ = 1, 10 do coroutine\.yield\(\) noRecord\(\) end$'
        '0 when none opened'                                = $winBody -cmatch '\n *local opened, closed, held, cap = 0, 0, nil, nil\n' -and $winBody -cmatch '\n *return opened, closed, held or 0, cap\n'
        'sent only with a hold, rounded'                    = $driverLf -cmatch '\n *local o, c, h, cap = windows\(st\.windows\)\n *put\(p \.\. "win_open", o\)\n *put\(p \.\. "win_closed", c\)\n *if st\.windows\.hold then put\(p \.\. "win_held", int\(h\)\) end\n' -and
            $driverLf -cmatch '\n *local function int\(x\) return math\.floor\(x \+ 0\.5\) end\n' -and @([regex]::Matches($driverLf, 'function int\b')).Count -eq 1
    }
    $holdMissing = @($holdPins.get_Keys() | Where-Object { -not $holdPins[$_] })
    & $add "driver: a window is held while it is shown, at least ten turns and until hold ms of the message loop have counted (a turn at most 100 ms); the shortest hold of the windows that opened, 0 when none did, is sent rounded and only for a state with a hold; without a hold the editor gets ten turns as before (found the hold: $($holdAt.Success); not as pinned: $($holdMissing -join ' | '))" $true (
        $holdAt.Success -and $holdMissing.Count -eq 0)
    # The shots of a held window (windows.capture) only real REAPER takes, so the driver's part is pinned in the text as
    # well: in the first window that opened, a request when the hold time reaches its offset (never later than the hold),
    # one at a time, answered by the done or the err file within 10 s of wall-clock time, the hold running on meanwhile
    $shootBody = [regex]::Match($driverLf, '(?s)\n( *)local function shoot\(cap, ms, w\)\n.*?\n\1end\n').Value
    $existsBody = [regex]::Match($driverLf, '(?s)\n( *)local function exists\(path\)\n.*?\n\1end\n').Value
    $shotPins = [ordered]@{
        'shots only in the first window that opened'        = $holdText -cmatch 'local shots = \(opened == 1 and w\.capture\) and '
        'an answer is a file that opens for reading'         = $existsBody -cmatch '\n *local f = io\.open\(path, "rb"\)\n *if f then f:close\(\) return true end\n *return false\n'
        'one at a time: a pending request is answered first' = $shootBody -cmatch '\n *local s = cap\.list\[cap\.k\]\n *if not s then return false end\n *if cap\.since then\n'
        'the done or the err file, or late after 10 s'       = $shootBody -cmatch '\n *if exists\(s\.done\) then cap\.got\[cap\.k\] = "done"\n *elseif exists\(s\.err\) then cap\.got\[cap\.k\] = "err"\n *elseif reaper\.time_precise\(\) - cap\.since > 10 then cap\.got\[cap\.k\] = "late"\n *else return true end\n *cap\.k, cap\.since = cap\.k \+ 1, nil\n *return cap\.list\[cap\.k\] ~= nil\n *end\n'
        'a request when the hold reaches it, never later'   = $shootBody -cmatch '\n *end\n *if ms >= math\.min\(s\.at, w\.hold\) then\n'
        'a request that cannot be written is skipped'       = $shootBody -cmatch '\n *local f = io\.open\(s\.req, "w"\)\n *if not f then cap\.k = cap\.k \+ 1 return cap\.list\[cap\.k\] ~= nil end\n *f:write\("1"\)\n *f:close\(\)\n' -and $shootBody -cnotmatch 'assert'
        'the hold and the wall clock at the request'         = $shootBody -cmatch '\n *local now = reaper\.time_precise\(\)\n *cap\.at\[cap\.k\], cap\.wall\[cap\.k\], cap\.since = int\(ms\), int\(\(now - cap\.seen\) \* 1000\), now\n *end\n *return true\n *end\n$'
        'the hold runs on while a shot is pending or to come' = $holdText -cmatch 'while \(turns < 10 or loop \* 1000 < w\.hold or more\) and shown\(\) do'
        'a pending shot answered when the window went counts, the rest is gone' = $holdText -cmatch '\n *if shots\.since then shoot\(shots, 0, w\) end\n *for k = shots\.k, #shots\.list do shots\.got\[k\] = "gone" end\n' -and
            @([regex]::Matches($holdText, 'shoot\(')).Count -eq 2
        'every shot is put, none when never asked'          = $driverLf -cmatch 'if st\.windows\.hold then put\(p \.\. "win_held", int\(h\)\) end\n *for k in ipairs\(st\.windows\.capture or \{\}\) do\n *put\(p \.\. "shot" \.\. k, cap and cap\.got\[k\] or "none"\)\n *if cap and cap\.at\[k\] then put\(p \.\. "shot" \.\. k \.\. "_held", cap\.at\[k\]\) end\n *if cap and cap\.wall\[k\] then put\(p \.\. "shot" \.\. k \.\. "_wall", cap\.wall\[k\]\) end\n *end\n'
    }
    $shotMissing = @($shotPins.get_Keys() | Where-Object { -not $shotPins[$_] })
    & $add "driver: shots are taken in the first window that opened, one at a time when the hold time reaches each offset, never past the hold, answered within 10 s of wall-clock time, a pending one whose answer is there when the window goes counts, and each is reported (not as pinned: $($shotMissing -join ' | '))" $true (
        $shootBody.Length -gt 0 -and $shotMissing.Count -eq 0)
    # Every project with plugins and every read-back carries the preference: a scenario cannot lose it on the way (the
    # dry reference has no plugin to tell)
    $scenarioTree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Scenarios.psm1'), [ref]$null, [ref]$null)
    $hostCalls = { param($name) @($scenarioTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq $name }, $true)) }
    $hasPreference = { param($call) @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ceq 'InformOfflineState' }).Count -eq 1 }
    $projects = & $hostCalls 'New-HarnessRun'
    $readBacks = & $hostCalls 'Test-HarnessHostReadback'
    & $add "wiring: every project with plugins and every read-back passes the offline-state preference ($($projects.Count) and $($readBacks.Count))" $true (
        $projects.Count -ge 7 -and @($projects | Where-Object { $_.Extent.Text -cnotlike '* -NoFx*' -and -not (& $hasPreference $_) }).Count -eq 0 -and $readBacks.Count -ge 3 -and @($readBacks | Where-Object { -not (& $hasPreference $_) }).Count -eq 0)
    & $add 'driver: every report reading of a state is taken: 2n-1 after the settle time, 2n after the window' $true ($driverText -cmatch '(?s)put\(p \.\. "settled".*?readReports\(2 \* n - 1, false, noRecord\).*?local c0, t0, f0 = snap.*?local c1, t1, f1 = snap.*?readReports\(2 \* n, false, noRecord\)')
    & $add 'driver: a window is checked with TrackFX_GetFloatingWindow, opened with 3 and closed with 2, and closed once more at the end' $true (
        $driverText -cmatch 'TrackFX_GetFloatingWindow\(tested, w\.fx\) ~= nil' -and $driverText -cmatch 'TrackFX_Show\(tested, w\.fx, 3\)' -and @([regex]::Matches($driverText, 'TrackFX_Show\(tested, w\.fx, 2\)')).Count -eq 2)
    & $add 'driver: a report is read with a cap of 64 KiB, the same as the module''s' $true ($driverText -cmatch 'REPORT_MAX = 65536\b' -and $driverText -cmatch 'f:read\(REPORT_MAX \+ 1\)' -and ([IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Report.psm1'))) -cmatch 'MaxBytes = 65536\b')
    & $add 'driver: no record call of any kind, and no action looked up by name' $true ($driverText -cnotmatch 'OnRecord|CSurf_|Main_OnCommandEx|NamedCommandLookup|Record\w*Button')
    # The transport step alone: it ends at the first "end" that is not indented
    $transportStep = [regex]::Match($driverText, '(?s)(?<=\n)function steps\.transport\(\)\r?\n.*?\r?\nend\r?\n').Value
    # The body of waitSamples alone (it ends at the first "end" of its own indentation): a later wait that checks the
    # record bit must not stand in for it
    $waitBody = [regex]::Match($transportStep, '(?s)\n( *)local function waitSamples\(n\)\r?\n.*?\r?\n\1end\r?\n').Value
    # Every loop of the transport step that gives up a turn checks the record bit in lines of its own (the lines of a loop
    # inside it are that loop's), no turn is given up outside a loop, and every reading the step takes gets the check
    $stepLines = $transportStep -split '\r?\n'
    $loops = [Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $stepLines.Count; $i++) {
        $m = [regex]::Match($stepLines[$i], '^( *)(?:for|while)\b.*\bdo\b(.*)$')
        if (-not $m.Success) { continue }
        $to = $i
        if ($m.Groups[2].Value -cnotmatch '\bend\s*$') { $to = $i + 1; while ($to -lt $stepLines.Count -and $stepLines[$to] -cne "$($m.Groups[1].Value)end") { $to++ } }
        $loops.Add([pscustomobject]@{ From = $i; To = $to })
    }
    $ownText = { param($l) @(for ($i = $l.From; $i -le $l.To; $i++) { if (-not @($loops | Where-Object { $_.From -gt $l.From -and $_.To -le $l.To -and $i -ge $_.From -and $i -le $_.To }).Count) { $stepLines[$i] } }) -join "`n" }
    $yielding = @($loops | Where-Object { (& $ownText $_).Contains('coroutine.yield()') })
    $unchecked = @($yielding | Where-Object { -not (& $ownText $_).Contains('noRecord()') } | ForEach-Object { $stepLines[$_.From].Trim() })
    $loose = @(for ($i = 0; $i -lt $stepLines.Count; $i++) { if ($stepLines[$i].Contains('coroutine.yield()') -and -not @($loops | Where-Object { $i -ge $_.From -and $i -le $_.To }).Count) { $stepLines[$i].Trim() } })
    & $add "driver: every loop of the transport step that gives up a turn checks the record bit in its own lines ($($yielding.Count) loops; unchecked: $($unchecked -join ' | '); outside a loop: $($loose -join ' | '))" $true (
        $yielding.Count -ge 4 -and $unchecked.Count -eq 0 -and $loose.Count -eq 0 -and $transportStep -cnotmatch '\brepeat\b')
    $stepReads = @([regex]::Matches($transportStep, 'readReports\(([^()]*)\)') | ForEach-Object { $_.Groups[1].Value })
    & $add "driver: every reading the transport step takes is handed the record check ($($stepReads -join ' | '))" $true ($stepReads.Count -eq 2 -and @($stepReads | Where-Object { $_ -cnotmatch ', noRecord$' }).Count -eq 0)
    $recModes = @([regex]::Matches($driverText, '"I_RECMODE",\s*(-?\d+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    & $add "driver: the transport step disables recording on its tracks (record mode 2 only: $($recModes -join ', ')), sets the record path before it arms anything, and every wait checks the record bit" $true (
        $transportStep.StartsWith('function steps.transport()', [StringComparison]::Ordinal) -and ($recModes -join ',') -ceq '2' -and
        $transportStep.IndexOf('"RECORD_PATH", job.recordDir, true') -gt 0 -and $transportStep.IndexOf('"RECORD_PATH", job.recordDir, true') -lt $transportStep.IndexOf('"I_RECARM"') -and
        $waitBody -cmatch 'while [^\n]*\n\s*noRecord\(\)' -and $transportStep -cmatch 'GetPlayState\(\) & 4 ~= 0')
    $pathStop = $transportStep.IndexOf('if not pathOk then error(')
    & $add 'driver: a record path that does not read back is reported and stops the step before anything is armed or the transport is touched' $true (
        $transportStep -cmatch 'local pathOk = setOk and path == job\.recordDir\r?\n\s*put\("record_path", pathOk and "ok" or "failed"\)' -and
        $pathStop -gt $transportStep.IndexOf('put("record_path"') -and $pathStop -lt $transportStep.IndexOf('"I_RECARM"') -and $pathStop -lt $transportStep.IndexOf('OnPlayButton') -and
        $pathStop -lt $transportStep.IndexOf('InsertTrackAtIndex'))
    # The tool JSFX and the driver agree on the shared memory and on the feed file the harness installs
    $probeText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'jsfx/harness-block-probe.jsfx'))
    $feedText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'jsfx/harness-feed.jsfx'))
    $pluginsText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Plugins.psm1'))
    & $add 'tool JSFX: the probe, the feed and the driver share gmem ReaperHarness, 16 values a slot (clock 0, tested track 1, feed 2)' $false (
        $probeText -cmatch '(?m)^options:gmem=ReaperHarness\r?$' -and $feedText -cmatch '(?m)^options:gmem=ReaperHarness\r?$' -and $probeText -cmatch 'base = floor\(slider1 \+ 0\.5\) \* 16;' -and $feedText -cmatch 'base = floor\(slider1 \+ 0\.5\) \* 16;' -and
        $transportStep -cmatch 'gmem_attach\("ReaperHarness"\)' -and $transportStep -cmatch 'local CLOCK, TESTED, FEED = 0, 16, 32')
    $transportCalls = & $callsIn (Join-Path $RepoRoot 'src/Scenarios.psm1') 'Invoke-HarnessTransportScenario'
    & $add 'wiring: the transport scenario gives the Lua step the time Get-HarnessTransportTimeout works out' $true (
        'Get-HarnessTransportTimeout' -in $transportCalls.Name -and ([IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Scenarios.psm1'))) -cmatch 'Step transport -Job \$Job -TimeoutSec \(Get-HarnessTransportTimeout ')
    & $add 'wiring: the transport scenario reads the shortest hold only for windows held open, through Get-HarnessTransportHoldMs (windows without HoldMs: 0)' $true (
        'Get-HarnessTransportHoldMs' -in $transportCalls.Name -and ([IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Scenarios.psm1'))) -cmatch '-Held:\(\(Get-HarnessTransportHoldMs \$st\.Windows\) -gt 0\)' -and
        (Get-HarnessTransportHoldMs ([pscustomobject]@{ Count = 1 })) -eq 0 -and (Get-HarnessTransportHoldMs $null) -eq 0 -and (Get-HarnessTransportHoldMs ([pscustomobject]@{ HoldMs = 5000 })) -eq 5000)
    & $add 'driver: every state reports the blocks and frames the feed played in its window' $true (
        $transportStep -cmatch 'f0 = snap\(CLOCK\), snap\(TESTED\), snap\(FEED\)' -and $transportStep -cmatch 'f1 = snap\(CLOCK\), snap\(TESTED\), snap\(FEED\)' -and
        $transportStep -cmatch 'put\(p \.\. "fed", int\(f1\[0\] - f0\[0\]\)\)' -and $transportStep -cmatch 'put\(p \.\. "fed_samples", int\(f1\[1\] - f0\[1\]\)\)')
    & $add 'tool JSFX: the feed starts its file over as often as a block needs (a file can be shorter than a block), and a read that yields less than a frame ends that' $true (
        $feedText -cmatch '(?s)more = nch;\s*while \(frames < samplesblock && more >= nch\) \(\s*file_rewind\(h\);\s*file_riff\(h, nch, fsr\);\s*more = file_mem\(')
    # A generation around the counts: the driver takes them only when no write was under way (the block itself cannot run here)
    $genStep = 'gen \+= 1;\s*gmem\[base \+ 10\] = gen;\s*'
    & $add 'tool JSFX: the block probe writes all its counts inside a generation (slot value 10, odd meanwhile)' $true (
        $probeText -cmatch "(?s)i === n \? \(\s*$($genStep)gmem\[base \+ 0\] \+= 1;.*gmem\[base \+ 2\] \+= 1;\s*\);\s*$($genStep)\);\s*`$" -and $probeText -cmatch '(?m)^gen = 0;\r?$')
    & $add 'tool JSFX: the feed writes its blocks and frames inside a generation (slot value 10, odd meanwhile)' $true (
        $feedText -cmatch "$($genStep)gmem\[base \+ 0\] \+= 1;\s*gmem\[base \+ 1\] \+= frames;\s*$genStep" -and $feedText -cmatch '(?m)^gen = 0;\r?$')
    & $add 'driver: a reading counts only with an even generation, the same before and after, and the tries are bounded' $true (
        $transportStep -cmatch 'local SNAP_TRIES = \d{1,4} ' -and
        $transportStep -cmatch '(?s)local function snap\(base\)\s*for _ = 1, SNAP_TRIES do\s*local g = reaper\.gmem_read\(base \+ 10\)\s*if g % 2 == 0 then\s*local v = \{\}\s*for i = 0, 15 do v\[i\] = reaper\.gmem_read\(base \+ i\) end\s*if reaper\.gmem_read\(base \+ 10\) == g then return v end\s*end\s*end\s*end')
    & $add 'driver: a state without a clean reading of all three slots, before and after, reports none of its counts' $true (
        $transportStep -cmatch '(?s)if c0 and t0 and f0 and c1 and t1 and f1 then\s*put\(p \.\. "clock", .*?put\(p \.\. "fed_samples", [^\n]*\n\s*end\s*put\(p \.\. "playstate"')
    $probeSampleAt = $probeText.IndexOf('@sample')
    $probeBlockAt = $probeText.IndexOf('@block')
    & $add 'tool JSFX: the block probe counts a block when its last sample has gone through, together with its silent and signal counts' $true (
        $probeBlockAt -gt 0 -and $probeSampleAt -gt $probeBlockAt -and $probeText.Substring($probeBlockAt, $probeSampleAt - $probeBlockAt) -cnotmatch 'gmem\[base \+ [0-6]\]' -and
        $probeText.Substring($probeSampleAt) -cmatch 'i === n \? \(\s*gen \+= 1;\s*gmem\[base \+ 10\] = gen;\s*gmem\[base \+ 0\] \+= 1;\s*gmem\[base \+ 1\] \+= n;\s*lsig \|\| rsig \? \(')
    & $add 'tool JSFX: the file the feed opens is the one the harness installs (Data/reaper-harness/feed.wav of the private directory)' $false (
        $feedText -cmatch 'file_open\("reaper-harness/feed\.wav"\)' -and $pluginsText -cmatch "Get-HarnessPrivateSubdir 'Data/reaper-harness'\) 'feed\.wav'")
    & $add 'wiring: Invoke-HarnessSuite reads the feed files with the states, before the preflight and before installing anything' $false (
        'Read-HarnessFeeds' -in $suite.Name -and 'Install-HarnessToolJsfx' -in $suite.Name -and (& $at $suite 'Read-HarnessFeeds')[0] -gt (& $at $suite 'Read-HarnessStates')[0] -and (& $at $suite 'Read-HarnessFeeds')[0] -lt (& $at $suite 'Get-HarnessPreflight')[0] -and
        (& $at $suite 'Install-HarnessToolJsfx')[0] -gt (& $at $suite 'Assert-HarnessStateIdentity')[0])
    $sourcesAt = @(& $at $suite 'Read-HarnessSourceFiles')
    & $add 'wiring: Invoke-HarnessSuite reads the source files once, after picking the scenarios and reading the feeds, before the preflight, the plugin install and the scan shield' $false (
        $sourcesAt.Count -eq 1 -and $sourcesAt[0] -gt (& $at $suite 'Select-HarnessScenarios')[0] -and $sourcesAt[0] -gt (& $at $suite 'Read-HarnessFeeds')[0] -and
        $sourcesAt[0] -lt (& $at $suite 'Get-HarnessPreflight')[0] -and $sourcesAt[0] -lt (& $at $suite 'Install-HarnessPlugins')[0] -and $sourcesAt[0] -lt (& $at $suite 'Update-HarnessScanCache')[0])
    $suiteText = [IO.File]::ReadAllText((Join-Path $RepoRoot 'src/Suite.psm1'))
    & $add 'wiring: the manifest names the configuration by the hash of the bytes Read-HarnessConfig parsed; Invoke-HarnessSuite hashes no file of its own' $false (
        'Get-HarnessSha256' -notin $suite.Name -and $suiteText -cmatch 'config = \[ordered\]@\{ name = \(Split-Path -Leaf \$Config\); sha256 = \$conf\.FileSha256 \}')
    $runPath = Join-Path $RepoRoot 'run.ps1'
    $runTree = [System.Management.Automation.Language.Parser]::ParseFile($runPath, [ref]$null, [ref]$null)
    $runText = [IO.File]::ReadAllText($runPath)
    $runFullPaths = @($runTree.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static -and
            $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -ceq 'GetFullPath'
        }, $true))
    $oneArgFullPaths = @($runFullPaths | Where-Object { $_.Arguments.Count -eq 1 })
    $twoArgVars = @($runFullPaths | Where-Object { $_.Arguments.Count -eq 2 } | ForEach-Object { $_.Arguments[0].Extent.Text } | Sort-Object -Unique)
    & $add 'wiring: run.ps1 resolves -Config, -PluginDir and -ResultDir with two-argument GetFullPath against the FileSystem location' $false (
        $oneArgFullPaths.Count -eq 0 -and ($twoArgVars -join ',') -ceq '$Config,$PluginDir,$ResultDir' -and
        $runText.Contains('(Get-Location -PSProvider FileSystem).ProviderPath'))
    $runTry = @($runTree.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.TryStatementAst] -and
            @($node.Body.FindAll({ param($childNode) $childNode -is [System.Management.Automation.Language.CommandAst] -and $childNode.GetCommandName() -ceq 'Complete-HarnessRun' }, $true)).Count -gt 0
        }, $true) | Sort-Object { $_.Extent.Text.Length } | Select-Object -First 1) # the one right around it
    $tryBody = $runTry.Count -eq 1 ? $runTry[0].Body : $null
    $tryCalls = $tryBody ? @($tryBody.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) : @()
    $invokeCall = @($tryCalls | Where-Object { $_.GetCommandName() -ceq 'Invoke-HarnessSuite' })
    $completeCall = @($tryCalls | Where-Object { $_.GetCommandName() -ceq 'Complete-HarnessRun' })
    $saveCall = @($tryCalls | Where-Object { $_.GetCommandName() -ceq 'Save-HarnessRerunState' })
    $earlyExit = @(@($tryBody ? $tryBody.FindAll({ param($node) $node -is [System.Management.Automation.Language.ExitStatementAst] }, $true) : @()) + @($tryCalls | Where-Object { $_.GetCommandName() -ceq 'Exit-Script' }))
    & $add 'wiring: run.ps1 calls Save-HarnessRerunState after Complete-HarnessRun in the same try block, which has no exit' $false (
        $runTry.Count -eq 1 -and $invokeCall.Count -eq 1 -and $completeCall.Count -eq 1 -and $saveCall.Count -eq 1 -and $earlyExit.Count -eq 0 -and
        ($saveCall[0].Extent.Text -replace '\s+', ' ') -ceq 'Save-HarnessRerunState -Outcome $outcome -ConfigPath $params.Config' -and
        $invokeCall[0].Extent.StartOffset -lt $completeCall[0].Extent.StartOffset -and
        $completeCall[0].Extent.StartOffset -lt $saveCall[0].Extent.StartOffset)
    $saveSuiteTree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'src/Suite.psm1'), [ref]$null, [ref]$null)
    $saveFn = @($saveSuiteTree.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Save-HarnessRerunState'
        }, $true))
    $saveTry = $saveFn.Count -eq 1 ? @($saveFn[0].Body.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.TryStatementAst] -and
            @($node.Body.FindAll({ param($childNode) $childNode -is [System.Management.Automation.Language.CommandAst] -and $childNode.GetCommandName() -ceq 'Enter-HarnessLocks' }, $true)).Count -gt 0
        }, $true)) : @()
    $saveTryCalls = $saveTry.Count -eq 1 ? @($saveTry[0].Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) : @()
    $saveLockCalls = @($saveTryCalls | Where-Object { $_.GetCommandName() -ceq 'Enter-HarnessLocks' })
    $savePathCalls = @($saveTryCalls | Where-Object { $_.GetCommandName() -ceq 'Get-HarnessRerunPath' })
    $saveReadCalls = @($saveTryCalls | Where-Object { $_.GetCommandName() -ceq 'Read-HarnessRerunState' })
    & $add 'wiring: Save-HarnessRerunState re-checks Get-HarnessRerunPath after Enter-HarnessLocks before reading' $false (
        $saveFn.Count -eq 1 -and $saveTry.Count -eq 1 -and $saveLockCalls.Count -eq 1 -and $saveReadCalls.Count -eq 1 -and
        @($savePathCalls | Where-Object { $_.Extent.StartOffset -gt $saveLockCalls[0].Extent.StartOffset -and $_.Extent.StartOffset -lt $saveReadCalls[0].Extent.StartOffset }).Count -ge 1)
    # Below 7.4 the real path resolution meets members that do not exist; every entry point says so up front
    foreach ($script in 'run.ps1', 'doctor.ps1', 'report.ps1', 'luna.ps1') {
        $wanted = ([System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $script), [ref]$null, [ref]$null)).ScriptRequirements.RequiredPSVersion
        & $add "wiring: $script requires PowerShell 7.4 (the minimum the README states)" $false ($wanted -eq [version]'7.4')
    }
    $self = & $callsIn (Join-Path $PSScriptRoot 'SelfTest.psm1') 'Invoke-HarnessSelfTest'
    $clearAt = @(& $at $self 'Clear-HarnessSelftestSubst')
    $makeAt = @(& $at $self 'New-SelfTestScratch')
    $askAt = @(& $at $self 'Assert-SelfTestTemp')
    & $add 'wiring: the self-test looks at the temporary directory, then clears subst residue, and only then creates its scratch directory' $false (
        $askAt.Count -eq 1 -and $clearAt.Count -eq 1 -and $makeAt.Count -eq 1 -and $askAt[0] -lt $clearAt[0] -and $clearAt[0] -lt $makeAt[0])
    # The self-test itself: no group is left out of the run, and none of its cases out of the count
    $testTree = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'SelfTest.psm1'), [ref]$null, [ref]$null)
    $testCalls = @($testTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
    $testFunctions = @(@($testTree) + @($script:CaseFiles | ForEach-Object { [System.Management.Automation.Language.Parser]::ParseFile($_, [ref]$null, [ref]$null) }) |
            ForEach-Object { $_.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) })
    $uncalled = @($testFunctions.Name | Where-Object { $_ -clike 'Get-*Cases' -and $_ -cnotin $testCalls })
    $runner = @($testFunctions | Where-Object { $_.Name -ceq 'Invoke-HarnessSelfTest' })[0].Extent.Text
    & $add "wiring: the self-test runs every group of cases there is, and keeps what Invoke-CaseGroups returns for them with the numbers of the portable ones ($($uncalled -join ', '))" $true (
        $uncalled.Count -eq 0 -and $runner.Contains('foreach ($c in (Invoke-CaseGroups $groups $script:PortableGroups $PortableOnly)) { $cases.Add($c) }'))
    $onlyWindows = @($testFunctions | Where-Object { $script:PortableGroups.Contains($_.Name) } | ForEach-Object { $fnName = $_.Name; Find-WindowsOnlyCases $_ | ForEach-Object { "$fnName line $_" } })
    & $add "wiring: no portable group adds a case under an if on Windows only, where nobody would miss it elsewhere ($($onlyWindows -join ', '))" $false ($onlyWindows.Count -eq 0)
    $linesOf = { param([string]$CodeText) @(Find-WindowsOnlyCases ([System.Management.Automation.Language.Parser]::ParseInput($CodeText, [ref]$null, [ref]$null))) -join ',' }
    & $add 'wiring: a case added in an if on Windows, or in what an if off Windows leaves to it, is found; one added off Windows, everywhere or by Get-WindowsCase is not' $true (
        (& $linesOf "if (`$IsWindows) {`n & `$add 'a' `$true `$true }") -ceq '2' -and (& $linesOf "if (-not `$IsWindows) { `$b = 1 }`nelse { `$cases.Add(`$b) }") -ceq '2' -and
        (& $linesOf "if (-not `$IsWindows) { & `$add 'a' `$true `$true }; if (`$IsWindows) { `$b = 1 } else { & `$add 'c' `$true `$true }; & `$add 'd' `$true `$true; `$cases.Add((Get-WindowsCase 'e' `$true { `$true }))") -ceq '')
    $flaggedIn = { param([string[]]$Heads) @(foreach ($head in $Heads) { "$((& $linesOf "$head {`n & `$add 'a' `$true `$true }") -ceq '2')" }) -join ',' }
    & $add 'wiring: that check sees through brackets, both spellings of not, -and with something else, elseif, and is wary of other comparisons' $true ('True,True,True,True,True,True,True,True,True,True,True' -ceq (& $flaggedIn @(
                'if (($IsWindows))', 'if ($made -and $IsWindows)', 'if (-not (-not $IsWindows))', 'if (!$IsWindows) { $b = 1 } else', 'if (-not $IsWindows -or $made) { $b = 1 } elseif ($made)',
                'if ($made) { $b = 1 } elseif ($IsWindows -and $made)', 'if ($IsWindows -eq $true)',
                'if ($IsWindows -eq $false) { $b = 1 } else', 'if (-not ($IsWindows -eq $false))', 'if (-not ($IsWindows -eq $true)) { $b = 1 } else',
                'if ($made -and ($IsWindows -eq $true))')))
    & $add 'wiring: that check leaves alone what can be added off Windows as well' $false ('False,False,False,False,False,False,False,False' -ceq (& $flaggedIn @(
                'if ($made)', 'if ($IsWindows -or $made)', 'if (-not $IsWindows -and $made)', 'if (-not $IsWindows -and $made) { $b = 1 } else', 'if ($made) { $b = 1 } else',
                'if (!$IsWindows)', 'if (-not ($made -and -not $IsWindows)) { $b = 1 } else', 'if (-not $IsWindows -or ($IsWindows -eq $made))')))
    # Nothing of the REAPER side reaches LUNA, and the LUNA preview reaches it only as luna-tools does by itself: no address of
    # its own, and no command but the three the runner lets through
    $lunaIn = { param([string]$CodeText) @([regex]::Matches(($CodeText -creplace '(?m)^\$script:OwnModules =.*$', ''), '(?i)luna')).Count }
    $reaperSide = @(@(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1' | Where-Object Name -CNotLike 'Luna*') + @(Get-Item (Join-Path $RepoRoot 'run.ps1'), (Join-Path $RepoRoot 'doctor.ps1'), (Join-Path $RepoRoot 'report.ps1')) |
            Where-Object { & $lunaIn ([IO.File]::ReadAllText($_.FullName)) } | ForEach-Object Name)
    & $add "wiring: run.ps1, doctor.ps1, report.ps1 and the modules of the REAPER side do not know LUNA ($($reaperSide -join ', '))" $true ($reaperSide.Count -eq 0 -and (& $lunaIn "Import-Module LunaSuite") -eq 1 -and (& $lunaIn "`n`$script:OwnModules ='LunaSuite'`n") -eq 0)
    $addressIn = { param([string]$CodeText) $CodeText -cmatch '--url|wss?:|\b4718\b|WebSocket|TcpClient|HttpClient|Invoke-(?:WebRequest|RestMethod)' }
    $lunaSide = @(@(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter 'Luna*.psm1') + @(Get-Item (Join-Path $RepoRoot 'luna.ps1')))
    & $add 'wiring: the LUNA preview names no address and opens no connection of its own' $true ($lunaSide.Count -eq 5 -and -not @($lunaSide | Where-Object { & $addressIn ([IO.File]::ReadAllText($_.FullName)) }) -and (& $addressIn "'--url', 'x'") -and (& $addressIn '[Net.WebSockets.ClientWebSocket]::new()'))
    # Calls of the LUNA side, each with the function it stands in: a command by its name, without a directory, a module or .exe
    # in front of it or behind it, a method by a dot and its name
    $callsIn = { param([string]$CodeText, [string]$Searched)
        @([System.Management.Automation.Language.Parser]::ParseInput($CodeText, [ref]$null, [ref]$null).FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -or $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) | ForEach-Object {
                $called = ($_ -is [System.Management.Automation.Language.CommandAst]) ? ([string]$_.GetCommandName() -replace '\A.*[\\/]' -replace '\.exe\z') : ".$(($_.Member -is [System.Management.Automation.Language.StringConstantExpressionAst]) ? $_.Member.Value : '?')"
                if ($called -match "\A(?:$Searched)\z") { for ($up = $_.Parent; $up -and $up -isnot [System.Management.Automation.Language.FunctionDefinitionAst]; $up = $up.Parent) { }; "$($up ? $up.Name : 'no function'): $called" } }) }
    $inLuna = { param([string]$Searched) @($lunaSide | ForEach-Object { & $callsIn ([IO.File]::ReadAllText($_.FullName)) $Searched } | Sort-Object) -join ', ' }
    $programCalls = & $inLuna 'New-HarnessLunaTool|Get-LunaProgram|Assert-HarnessLunaTools|Invoke-HarnessLunaTool'
    & $add "wiring: a run has one program, whose files Get-LunaProgram checked, and one place that calls it, where they are checked again ($programCalls)" $true (
        $programCalls -ceq 'Get-LunaProgram: Assert-HarnessLunaTools, Invoke-HarnessLunaSuite: Get-LunaProgram, Invoke-HarnessLunaSuite: New-HarnessLunaTool, Invoke-HarnessLunaTool: Assert-HarnessLunaTools, Invoke-LunaCall: Invoke-HarnessLunaTool')
    # A program can also be called by its bare name, or by what a variable or a text holds. So every command has to be a function
    # of the harness or a cmdlet, and the blocks that are called by their variable are pinned
    $ours = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($f in Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'src') -Filter '*.psm1') { foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '(?m)^\s*function ([\w-]+)')) { $null = $ours.Add($m.Groups[1].Value) } }
    $foreignIn = { param([string]$CodeText)
        @([System.Management.Automation.Language.Parser]::ParseInput($CodeText, [ref]$null, [ref]$null).FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object {
                $called = [string]$_.GetCommandName()
                if (-not $called) { "$($_.InvocationOperator -eq 'Dot' ? '.' : '&') $($_.CommandElements[0].Extent.Text)" }
                elseif (-not $ours.Contains($called) -and -not (Get-Command -Name ([WildcardPattern]::Escape($called)) -CommandType Cmdlet -ErrorAction Ignore)) { $called } }) }
    $foreign = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal) # the same order on every platform
    foreach ($f in $lunaSide) { foreach ($called in & $foreignIn ([IO.File]::ReadAllText($f.FullName))) { $null = $foreign.Add($called) } }
    $foreign = @($foreign) -join ', '
    & $add "wiring: the LUNA preview calls functions of the harness, cmdlets and its own blocks, and nothing else ($foreign)" $true ($foreign -ceq '& $equal, & $given, & $no, & $none, & $real, . $end')
    $programs = "& 'LUNA.exe'", 'LUNA.exe', '& "$env:ProgramFiles/x/LUNA.exe"', '& $exe', '. $exe', '& $Tool.Node clean', 'node bin/luna-tools.mjs clean', '& C:/Windows/System32/taskkill.exe /IM LUNA.exe'
    & $add 'wiring: that check sees a program called by its name, its path or a variable, and leaves cmdlets and functions alone' $true (-not @($programs | Where-Object { @(& $foreignIn $_).Count -ne 1 }).Count -and -not @(& $foreignIn 'Get-Item x | Where-Object Name; Enter-HarnessLocks a').Count)
    # LUNA is never started, closed, ended or clicked. All that has to do with processes is pinned with its place: Node is asked
    # for its version, luna-tools is started and ended when it hangs, and the process of LUNA is only read for its start time
    $touching = '(?:Stop|Start|Debug|Wait)-Process|Get-Process|kill|spps|saps|start|gps|ps|Start-(?:Job|ThreadJob)|sajb|Invoke-(?:Item|Command|CimMethod|WmiMethod|HarnessHost)|ii|icm|Get-(?:Cim|Wmi)\w+|Remove-(?:Cim|Wmi)\w+|gcim|icim|rcim|gwmi|iwmi|rwmi|Add-Type|New-Object|(?:taskkill|tskill|wmic|cmd|explorer|powershell|pwsh)(?:\.exe)?|' +
        '\.(?:Start|Kill|CloseMainWindow|GetProcess\w*|ShellExecute|Terminate|SendKeys|SendWait|AppActivate|GetDelegateForFunctionPointer|\?)'
    $touched = & $inLuna $touching
    & $add "wiring: the LUNA preview never starts, closes, ends or clicks LUNA ($touched)" $true ($touched -ceq 'Get-LunaNodeVersion: .Kill, Get-LunaNodeVersion: .Start, Get-LunaStartUtc: Get-Process, Invoke-HarnessLunaTool: .Start, Stop-LunaProcess: .Kill')
    $harm = 'Get-Process -Name LUNA | Stop-Process -Force', 'Start-Process LUNA.exe', 'kill -Name LUNA', 'saps LUNA.exe', 'taskkill /IM LUNA.exe', '& taskkill.exe /IM LUNA.exe', '$p.Kill()', '$p.CloseMainWindow()', '[Diagnostics.Process]::GetProcessesByName("LUNA")',
        '[Diagnostics.Process]::Start("LUNA.exe")', '$p.$way()', 'Get-CimInstance Win32_Process', 'Invoke-CimMethod -MethodName Terminate', 'Add-Type -Name Window', 'New-Object -ComObject WScript.Shell', '[Windows.Forms.SendKeys]::SendWait("x")', 'Invoke-Item LUNA.exe', 'cmd /c LUNA.exe',
    'C:/Windows/System32/taskkill.exe /IM LUNA.exe', 'Microsoft.PowerShell.Management\Stop-Process -Name LUNA'
    $unseen = @($harm | Where-Object { -not (& $callsIn "function Close-It { $_ }" $touching) })
    & $add "wiring: that check sees each way to do it, and leaves other calls alone ($($unseen -join '; '))" $true (-not $unseen.Count -and (& $callsIn 'function Close-It { $p.Kill() }' $touching) -ceq 'Close-It: .Kill' -and -not (& $callsIn 'Start-Sleep 1; $a.Add(1); Get-ProcessName; $p.WaitForExit()' $touching))
    # Every source file starts with the licence identifier
    $noSpdx = @(Get-ChildItem -LiteralPath $RepoRoot -Recurse -File -Include '*.ps1', '*.psm1', '*.lua' | Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' -and -not (@(Get-Content -LiteralPath $_.FullName -TotalCount 5) -match 'SPDX-License-Identifier: MIT') } | ForEach-Object { $_.Name })
    & $add "licence: every script names its SPDX licence in its first lines ($($noSpdx -join ', '))" $false ($noSpdx.Count -eq 0)
    $cases
}

# ---------------------------------------------------------------- child process
function Get-ChildCases([string]$Tmp, [string]$RepoRoot, [string[]]$ExtraGuiLock) {
    # A space in the pinned directory, and a space and an apostrophe in the work directory: real paths have them, and the
    # command lines of the launch and of the stand-ins have to survive them
    $cfgA = Join-Path $Tmp 'child cfg a'; $cfgB = Join-Path $Tmp 'child-cfg-b'
    $null = New-HarnessCfgDir $cfgA; $null = New-HarnessCfgDir $cfgB
    $work = Join-Path $Tmp "child work o'brien"; $null = New-Item -ItemType Directory -Path $work
    $run = Invoke-Native -Exe (Get-Process -Id $PID).Path -Arguments @('-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'SelfTestChild.ps1'),
        '-RepoRoot', $RepoRoot, '-CfgA', $cfgA, '-CfgB', $cfgB, '-Work', $work, '-ExtraLocks', ($ExtraGuiLock -join ';'))
    $cases = New-CaseList
    foreach ($line in ($run.Out -split "`r?`n")) {
        $f = $line -split "`t", 4
        if ($f.Count -eq 4 -and $f[0] -eq 'RESULT') { $cases.Add([pscustomobject]@{ Label = $f[3]; Bad = ($f[1] -eq '1'); Passed = ($f[2] -eq '1') }) }
    }
    if ($run.Exit -ne 0 -or $cases.Count -eq 0) { $cases.Add([pscustomobject]@{ Label = "the child self-test failed (exit code $($run.Exit)): $(($run.Err + $run.Out).Trim() -replace '\s+', ' ')"; Bad = $false; Passed = $false }) }
    # A child that stops early with exit code 0 (an exit in the wrong place) must not look green: its last statement
    # prints a case, and the parent has to see it, with or without a desktop.
    $reachedEnd = @($cases | Where-Object { $_.Label -ceq 'child: reached its last statement' }).Count
    $cases.Add([pscustomobject]@{ Label = "child: the child process ran to its last statement (seen: $reachedEnd)"; Bad = $false; Passed = ($reachedEnd -eq 1) })
    # The real message box cases may only be missing where this session really has no desktop, and then the child has
    # to say so: a run that left them out by mistake must not look green
    $dialogs = @($cases | Where-Object { $_.Label -like 'dialog:*' }).Count
    $skipLines = @($cases | Where-Object { $_.Label -clike '(no interactive desktop in this session: the real message box cases*' }).Count
    $desktop = [Environment]::UserInteractive
    $cases.Add([pscustomobject]@{ Label = "child: the real message box cases ran whenever this session has a desktop; without one the child said they did not run (desktop: $desktop, cases: $dialogs, skip lines: $skipLines)"; Bad = $false; Passed = ($desktop ? $dialogs -ge 5 : $skipLines -eq 1) })
    # The real capture cases likewise
    $shotCases = @($cases | Where-Object { $_.Label -clike 'capture:*' }).Count
    $shotSkips = @($cases | Where-Object { $_.Label -clike '(no interactive desktop in this session: the real capture cases*' }).Count
    $cases.Add([pscustomobject]@{ Label = "child: the real capture cases ran whenever this session has a desktop; without one the child said they did not run (desktop: $desktop, cases: $shotCases, skip lines: $shotSkips)"; Bad = $false; Passed = ($desktop ? $shotCases -ge 10 : $shotSkips -eq 1) })
    $cases
}

# ---------------------------------------------------------------- acceptance report (report.ps1, src/Summary.psm1)
# PNG files for the decoder, made with a CRC and filters of their own: neither the decoder's nor the harness encoder's.
$script:AcceptanceCrcTable = $null
function Get-AcceptanceCrc([byte[]]$Octets) {
    if (-not $script:AcceptanceCrcTable) {
        $script:AcceptanceCrcTable = [long[]]::new(256)
        for ($n = 0; $n -lt 256; $n++) {
            $crcBits = [long]$n
            for ($k = 0; $k -lt 8; $k++) { $crcBits = ($crcBits -band 1) ? (0xEDB88320L -bxor ($crcBits -shr 1)) : ($crcBits -shr 1) }
            $script:AcceptanceCrcTable[$n] = $crcBits
        }
    }
    $crc = 0xFFFFFFFFL
    foreach ($octet in $Octets) { $crc = $script:AcceptanceCrcTable[($crc -bxor $octet) -band 0xFF] -bxor ($crc -shr 8) }
    $crc -bxor 0xFFFFFFFFL
}
function ConvertTo-AcceptanceBigEndian([long]$Number) { [byte[]]@((($Number -shr 24) -band 255), (($Number -shr 16) -band 255), (($Number -shr 8) -band 255), ($Number -band 255)) }
function ConvertTo-AcceptanceChunk([string]$Type, [byte[]]$Data, [switch]$BadCrc) {
    $body = [byte[]]([Text.Encoding]::ASCII.GetBytes($Type) + $Data)
    $crc = (Get-AcceptanceCrc $body) -bxor ($BadCrc ? 1 : 0)
    [byte[]]((ConvertTo-AcceptanceBigEndian $Data.Length) + $body + (ConvertTo-AcceptanceBigEndian $crc))
}
# Pixels: Width x Height x 3 bytes (colour type 2) or x 4 (colour type 6); Filters: the filter type of each row, in turn
function New-AcceptancePng {
    param([int]$Width, [int]$Height, [byte[]]$Pixels = @(), [int]$ColorType = 2, [int[]]$Filters = @(0), [int]$Depth = 8, [int]$Interlace = 0, [switch]$BadCrc, [int]$CutIdat = 0,
        [byte[]]$MoreData = @(), [int]$DropRows = 0, [switch]$NoEnd, [byte[]]$Trailing = @(), [switch]$HeaderOnly)
    $bpp = $ColorType -eq 6 ? 4 : 3
    $stride = $Width * $bpp
    $raw = [Collections.Generic.List[byte]]::new()
    for ($y = 0; -not $HeaderOnly -and $y -lt $Height - $DropRows; $y++) {
        $kind = $Filters[$y % $Filters.Count]
        $raw.Add([byte]$kind)
        for ($i = 0; $i -lt $stride; $i++) {
            $cur = [int]$Pixels[$y * $stride + $i]
            $left = $i -ge $bpp ? [int]$Pixels[$y * $stride + $i - $bpp] : 0
            $up = $y -gt 0 ? [int]$Pixels[($y - 1) * $stride + $i] : 0
            $both = ($y -gt 0 -and $i -ge $bpp) ? [int]$Pixels[($y - 1) * $stride + $i - $bpp] : 0
            $guess = switch ($kind) {
                1 { $left }
                2 { $up }
                3 { [int][Math]::Floor(($left + $up) / 2) }
                4 { $est = $left + $up - $both; $da = [Math]::Abs($est - $left); $db = [Math]::Abs($est - $up); $dc = [Math]::Abs($est - $both); ($da -le $db -and $da -le $dc) ? $left : (($db -le $dc) ? $up : $both) }
                default { 0 }
            }
            $raw.Add([byte](($cur - $guess) -band 255))
        }
    }
    foreach ($addon in $MoreData) { $raw.Add($addon) }
    $packed = [IO.MemoryStream]::new()
    $zip = [IO.Compression.ZLibStream]::new($packed, [IO.Compression.CompressionLevel]::Fastest, $true)
    $zip.Write($raw.ToArray(), 0, $raw.Count); $zip.Dispose()
    $idat = $HeaderOnly ? [byte[]]@(0) : $packed.ToArray()
    if ($CutIdat) { $idat = [byte[]]$idat[0..($idat.Length - 1 - $CutIdat)] }
    $ihdr = [byte[]]((ConvertTo-AcceptanceBigEndian $Width) + (ConvertTo-AcceptanceBigEndian $Height) + @([byte]$Depth, [byte]$ColorType, [byte]0, [byte]0, [byte]$Interlace))
    $file = [Collections.Generic.List[byte]]::new()
    $file.AddRange([byte[]]@(137, 80, 78, 71, 13, 10, 26, 10))
    $file.AddRange([byte[]](ConvertTo-AcceptanceChunk 'IHDR' $ihdr))
    $file.AddRange([byte[]](ConvertTo-AcceptanceChunk 'IDAT' $idat -BadCrc:$BadCrc))
    if (-not $NoEnd) { $file.AddRange([byte[]](ConvertTo-AcceptanceChunk 'IEND' ([byte[]]@()))) }
    $file.AddRange($Trailing)
    , $file.ToArray()
}
function Get-AcceptancePixels([int]$Count, [int]$Seed = 1) { $made = [byte[]]::new($Count); for ($i = 0; $i -lt $Count; $i++) { $made[$i] = ($i * 37 + 11 * $Seed) % 251 }; , $made }
function ConvertTo-AcceptanceBgra([byte[]]$Pixels, [int]$ColorType) {
    $bpp = $ColorType -eq 6 ? 4 : 3
    $made = [Collections.Generic.List[byte]]::new()
    for ($i = 0; $i -lt $Pixels.Length; $i += $bpp) { $made.Add($Pixels[$i + 2]); $made.Add($Pixels[$i + 1]); $made.Add($Pixels[$i]); $made.Add($bpp -eq 4 ? $Pixels[$i + 3] : [byte]255) }
    , $made.ToArray()
}

function Get-AcceptanceCases([string]$Tmp, [string]$RepoRoot) {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $work = Join-Path $Tmp 'acceptance'
    $null = New-Item -ItemType Directory -Force -Path $work
    $defaultDir = Get-HarnessDefaultCfgDir
    $dot = [string][char]0x00B7; $ellipsis = [string][char]0x2026
    # --- builders: a result file as the harness writes it (round trip through the JSON reader, so the types are the reader's)
    $rowOf = {
        param([string]$Scn, [string]$Status = 'PASS', [string]$RowDetail = 'fine', $RowEvidence = $null, [string]$RowKind = 'render')
        $made = [ordered]@{ id = $Scn; kind = $RowKind; status = $Status; seconds = 1.5; detail = $RowDetail }
        if ($null -ne $RowEvidence) { $made.facts = $RowEvidence }
        $made
    }
    $roundOf = {
        param([int]$Index, $Rows, [string]$ModuleWord = 'PASS')
        [ordered]@{ index = $Index; seconds = 10.0; verdict = 'PASS'; launches = 2; counts = [ordered]@{ PASS = 1; FAIL = 0; INCOMPLETE = 0; SKIPPED = 0 }
            defaultCfgDir = [ordered]@{ unchanged = $true; entries = 3; changed = @(); unreadable = @() }; reaperProcessesLeft = 0; stillRunning = $false; retries = @()
            moduleCheck = [ordered]@{ status = $ModuleWord; detail = 'every tested binary came from the private copy'; launches = 2; foreign = @(); otherPlugins = 0 }; scenarios = @($Rows) }
    }
    $selOf = { param([string[]]$Ids, [int]$Repeat = 1) [ordered]@{ only = $null; tags = @(); rerun = $null; noNegative = $false; repeat = $Repeat; scenarios = @($Ids) } }
    $resultOf = {
        param($Runs, $Selection = $null, [string]$Overall = 'PASS')
        $made = [ordered]@{ schema = 1; tool = 'reaper-harness'; toolVersion = '0.2.1'; toolCommit = '0123456789abcdef0123456789abcdef01234567'; config = 'demo'
            buildLabel = 'b1'; startedUtc = '2026-11-01T09:12:44.1234567Z'; reaper = '7.82'; verdict = $Overall; launches = 2 * @($Runs).Count; skipReasons = @(); locks = @(); extensions = @()
            plugins = @(); states = @(); sources = @(); manifest = $null; runs = @($Runs); error = $null; listing = $null }
        if ($null -ne $Selection) { $made.selection = $Selection }
        $made
    }
    $parse = { param($Doc) ConvertFrom-HarnessJson (ConvertTo-HarnessJsonText -Value $Doc) }
    $one1 = { param($OneRow, [string]$Overall = 'PASS', $Selection = $null) & $resultOf @((& $roundOf 1 @($OneRow))) $Selection $Overall } # a one-row, one-round result
    $reduce = { param($Doc, [string[]]$Expect = @()) Get-HarnessSummaryEntries -Result (& $parse $Doc) -Expect $Expect }
    $entryOf = { param($Digested, [string]$Scn) @($Digested.Entries | Where-Object { $_.Id -ceq $Scn })[0] }
    $codeOf = { param([string]$Overall, [string[]]$Statuses = @(), [bool]$BaselineBad = $false) (Get-HarnessSummaryVerdict -Verdict $Overall -Statuses $Statuses -BaselineFailed $BaselineBad).ExitCode }
    $none = [pscustomobject]@{ Header = '0 in the result, not compared with a baseline'; Lines = @() }
    $report = { # the whole report of a result without screenshots, as report.ps1 composes it
        param($Doc, [string[]]$Expect = @(), [int]$Max = 40, $Shots = $none, $Update = $null)
        $parsed = & $parse $Doc
        $digest = Get-HarnessSummaryEntries -Result $parsed -Expect $Expect
        $all = @($digest.Entries | ForEach-Object { $_.Status }) + @($digest.RoundProblems | ForEach-Object { $_.Status })
        $ver = Get-HarnessSummaryVerdict -Verdict ([string]$parsed['verdict']) -Statuses $all -BaselineFailed ($null -ne $Update -and -not $Update.Ok)
        Format-HarnessSummary -Result $parsed -Reduced $digest -Verdict $ver -Shots $Shots -Update $Update -ResultName 'r.json' -MaxLines $Max
    }
    # --- reduction: one entry per id over the rounds
    $rounds3 = & $resultOf @(
        (& $roundOf 1 @((& $rowOf 'a'), (& $rowOf 'b')))
        (& $roundOf 2 @((& $rowOf 'a' 'FAIL' 'second round'), (& $rowOf 'b')))
        (& $roundOf 3 @((& $rowOf 'a' 'INCOMPLETE' 'third round'), (& $rowOf 'b')))) (& $selOf @('a', 'b') 3) 'FAIL'
    $digest = & $reduce $rounds3
    & $add 'report: an id is the worst status of its rounds, its problem is that of the first row with that status, and the line names the rounds that were not PASS' $false (
        (& $entryOf $digest 'a').Line -ceq '- a FAIL (runs 2, 3 of 3): second round' -and (& $entryOf $digest 'a').Status -ceq 'FAIL' -and (& $entryOf $digest 'b').Status -ceq 'PASS' -and $null -eq (& $entryOf $digest 'b').Line)
    $late = & $resultOf @((& $roundOf 1 @((& $rowOf 'a'))), (& $roundOf 2 @((& $rowOf 'a' 'FAIL' 'only the second')))) (& $selOf @('a') 2) 'FAIL'
    & $add 'report: one round that was not PASS of several says (run 2 of 2)' $false ((& $entryOf (& $reduce $late) 'a').Line -ceq '- a FAIL (run 2 of 2): only the second')
    & $add 'report: with one round the line has no rounds note' $false ((& $entryOf (& $reduce (& $one1 (& $rowOf 'a' 'FAIL' 'broke') 'FAIL')) 'a').Line -ceq '- a FAIL: broke')
    $states = [ordered]@{ states = @([ordered]@{ name = 'armed'; problems = @('p1', 'p2') }, [ordered]@{ name = 'idle'; problems = @('p3') }, [ordered]@{ name = 'quiet'; problems = @() }); problems = @('x1') }
    & $add 'report: the problem text is the states'' problems with the state name, then the row''s own problems; the detail only when neither gave any' $false (
        (& $entryOf (& $reduce (& $one1 (& $rowOf 'a' 'FAIL' 'the detail' $states) 'FAIL')) 'a').Line -ceq '- a FAIL: armed: p1; armed: p2; idle: p3; x1' -and
        (& $entryOf (& $reduce (& $one1 (& $rowOf 'a' 'FAIL' 'the detail' ([ordered]@{ states = @() })) 'FAIL')) 'a').Line -ceq '- a FAIL: the detail' -and
        (& $entryOf (& $reduce (& $one1 (& $rowOf 'a' 'FAIL' 'the detail' ([ordered]@{ problems = @('only this') })) 'FAIL')) 'a').Line -ceq '- a FAIL: only this')
    $dirty = "one`r`ntwo`tthree `e[1;31mfour`e[0m `e]0;title`a five`nsix"
    & $add 'report: line breaks, tabs and escape sequences are gone from the text of a problem' $false ((& $entryOf (& $reduce (& $one1 (& $rowOf 'a' 'FAIL' $dirty) 'FAIL')) 'a').Line -ceq '- a FAIL: one two three four  five six')
    $cutOf = { param([int]$Length) @(& $report (& $one1 (& $rowOf 'a' 'FAIL' ('x' * $Length)) 'FAIL'))[-1] }
    & $add 'report: a line of 300 characters stays as it is, one of 301 is cut to 299 and an ellipsis' $false ((& $cutOf 290).Length -eq 300 -and (& $cutOf 290) -cnotlike "*$ellipsis" -and (& $cutOf 291).Length -eq 300 -and (& $cutOf 291) -ceq ((& $cutOf 291).Substring(0, 299) + $ellipsis) -and (& $cutOf 5000).Length -eq 300)
    $pair = [string][char]0xD83D + [char]0xDE00
    foreach ($pairAt in 299, 300) {
        $pairPad = 'x' * ($pairAt - 1 - '- a FAIL: '.Length)
        $pairLine = @(& $report (& $one1 (& $rowOf 'a' 'FAIL' ($pairPad + $pair + 'tail')) 'FAIL'))[-1]
        & $add "report: a surrogate pair starting at character $pairAt is cut as a unit" $false (
            $pairLine.Length -eq $pairAt -and [string]::Equals($pairLine, "- a FAIL: $pairPad$ellipsis", [StringComparison]::Ordinal))
    }
    $maskedRow = & $rowOf 'a' 'FAIL' "file C:\sample\clip.png`nnext line survived"
    & $add 'report: masking a path on one line preserves the next line' $false (
        (& $entryOf (& $reduce (& $one1 $maskedRow 'FAIL')) 'a').Line -ceq '- a FAIL: file <path> next line survived')
    $strange = & $resultOf @((& $roundOf 1 @((& $rowOf 'a' 'SKIPPED'), (& $rowOf 'b' 'weird'), (& $rowOf 'c' ''), (& $rowOf 'd' 'PASS')))) (& $selOf @('a', 'b', 'c', 'd')) 'FAIL'
    $digest = & $reduce $strange
    & $add 'report: a status other than PASS, FAIL and INCOMPLETE (SKIPPED, unknown, empty) counts as INCOMPLETE' $false (@('a', 'b', 'c' | Where-Object { (& $entryOf $digest $_).Status -ceq 'INCOMPLETE' }).Count -eq 3 -and (& $entryOf $digest 'd').Status -ceq 'PASS')
    $learn = & $resultOf @((& $roundOf 1 @((& $rowOf 'learn' 'INCOMPLETE' 'the learn launch failed' $null 'learn'), (& $rowOf 'a')))) (& $selOf @('a')) 'INCOMPLETE'
    $digest = & $reduce $learn
    & $add 'report: a learn row that is not PASS is listed and counted like a row; one that passed is not counted' $false (
        (& $entryOf $digest 'learn').Line -ceq '- learn INCOMPLETE: the learn launch failed' -and @($digest.Entries | Where-Object { $_.Counted }).Count -eq 2 -and
        @((& $report (& $one1 (& $rowOf 'learn' 'PASS' 'ok' $null 'learn') 'PASS' (& $selOf @())))[1] -cmatch '0 PASS, 0 FAIL, 0 INCOMPLETE').Count -eq 1)
    $clash = & $resultOf @((& $roundOf 1 @((& $rowOf 'params' 'FAIL' 'the learn row' $null 'learn'), (& $rowOf 'params' 'PASS' 'a scenario with that id' $null 'render')))) (& $selOf @('params')) 'FAIL'
    & $add 'report: a learn row and a scenario of the same id are two entries' $false (@((& $reduce $clash).Entries).Count -eq 2)
    # --- missing rows
    $partial = & $resultOf @((& $roundOf 1 @((& $rowOf 'a')))) (& $selOf @('a', 'b')) 'PASS'
    $digest = & $reduce $partial
    & $add 'report: an id of selection.scenarios with no row is INCOMPLETE, with the problem no result row (run 1)' $true ((& $entryOf $digest 'b').Line -ceq '- b INCOMPLETE: no result row (run 1)' -and (& $entryOf $digest 'a').Status -ceq 'PASS')
    $digest = & $reduce $partial @('a', 'c', 'c')
    & $add 'report: an id of -Expect with no row is INCOMPLETE too, once however often it is named' $true ((& $entryOf $digest 'c').Status -ceq 'INCOMPLETE' -and @($digest.Entries | Where-Object { $_.Id -ceq 'c' }).Count -eq 1 -and (& $entryOf $digest 'a').Status -ceq 'PASS')
    $gap = & $resultOf @((& $roundOf 1 @((& $rowOf 'a'))), (& $roundOf 2 @((& $rowOf 'a')))) (& $selOf @('a') 3) 'PASS' # the third round was never written
    $digest = & $reduce $gap
    & $add 'report: a row is looked for in every round up to selection.repeat, each round alone' $true ((& $entryOf $digest 'a').Line -ceq '- a INCOMPLETE (run 3 of 3): no result row (run 3)' -and $digest.Rounds -eq 3)
    $noSel = & $resultOf @((& $roundOf 1 @((& $rowOf 'a'))), (& $roundOf 2 @((& $rowOf 'a')))) $null 'PASS'
    $digest = & $reduce $noSel @('a', 'z')
    & $add 'report: a result without selection looks only for -Expect, in the rounds that are there' $true ((& $entryOf $digest 'z').Line -ceq '- z INCOMPLETE (runs 1, 2 of 2): no result row (run 1)' -and (& $entryOf $digest 'a').Status -ceq 'PASS' -and @($digest.Entries).Count -eq 2 -and (& $reduce $noSel).Entries.Count -eq 1)
    $missingFirst = & $resultOf @(
        (& $roundOf 1 @())
        (& $roundOf 2 @((& $rowOf 'a' 'INCOMPLETE' 'present in round two')))
        (& $roundOf 3 @())
    ) (& $selOf @('a') 3)
    & $add 'report: missing rounds are ordered with present rows before choosing the first worst problem' $true (
        (& $entryOf (& $reduce $missingFirst) 'a').Line -ceq '- a INCOMPLETE (runs 1, 2, 3 of 3): no result row (run 1)')
    $overCap = & $reduce (& $one1 (& $rowOf 'a') 'PASS' (& $selOf @('a') 1001))
    & $add 'report: a nonempty selection with repeat 1001 expects at most 1000 rounds and reports the cap' $true (
        $overCap.Rounds -eq 1000 -and $overCap.RoundProblems.Line -ceq '- rounds above 1000 were not checked' -and
        (& $entryOf $overCap 'a').Line -clike '- a INCOMPLETE (runs 2, * 1000 of 1000): no result row (run 2)')
    # --- round problems
    $roundLine = { param([string]$ModuleWord, $Mutate = $null) $r = & $roundOf 1 @((& $rowOf 'a')) $ModuleWord; if ($Mutate) { & $Mutate $r }; (& $reduce (& $resultOf @($r) (& $selOf @('a')) 'PASS')).RoundProblems }
    $mod = @(& $roundLine 'INCOMPLETE'); $modFail = @(& $roundLine 'FAIL')
    & $add 'report: a round whose module check is INCOMPLETE or FAIL gets a line of its own with that status' $true (
        $mod.Count -eq 1 -and $mod[0].Status -ceq 'INCOMPLETE' -and $mod[0].Line -clike '- round 1 INCOMPLETE: module check INCOMPLETE: every tested binary*' -and
        $modFail.Count -eq 1 -and $modFail[0].Line -clike '- round 1 FAIL: module check FAIL: every tested binary*')
    $failRow = & $resultOf @((& $roundOf 1 @((& $rowOf 'a' 'FAIL' 'broke')))) (& $selOf @('a')) 'FAIL'
    & $add 'report: a FAIL row alone makes no round line, and a round that passed none' $false (@((& $reduce $failRow).RoundProblems).Count -eq 0 -and @(& $roundLine 'PASS').Count -eq 0)
    $checks = @(
        @{ L = 'a changed default resource directory'; M = { param($r) $r.defaultCfgDir.changed = @('changed:Data\x') }; S = 'FAIL'; W = '*the default resource directory changed: changed:Data\x*' }
        @{ L = 'an unreadable default resource directory'; M = { param($r) $r.defaultCfgDir.unreadable = @('Data') }; S = 'INCOMPLETE'; W = '*could not be listed in full: Data*' }
        @{ L = 'a process left behind'; M = { param($r) $r.reaperProcessesLeft = 2 }; S = 'FAIL'; W = '*2 REAPER process(es) of this round left*' }
        @{ L = 'a process that could not be ended'; M = { param($r) $r.stillRunning = $true }; S = 'INCOMPLETE'; W = '*could not be ended*' }
        @{ L = 'a stop with a reason'; M = { param($r) $r.stoppedBecause = 'the round stopped on an unexpected error' }; S = 'INCOMPLETE'; W = '*no further round: the round stopped on an unexpected error*' }
        @{ L = 'a round without its checks in the result'; M = { param($r) $r.Remove('defaultCfgDir') }; S = 'INCOMPLETE'; W = '*missing or unreadable in the result*' }
        @{ L = 'a round with a damaged process count'; M = { param($r) $r.reaperProcessesLeft = 'none' }; S = 'INCOMPLETE'; W = '*missing or unreadable in the result*' }
    )
    foreach ($check in $checks) {
        $got = @(& $roundLine 'PASS' $check.M)
        & $add "report: $($check.L) makes a round line $($check.S)" $true ($got.Count -eq 1 -and $got[0].Status -ceq $check.S -and $got[0].Line -clike "- round 1 $($check.S): *" -and $got[0].Line -clike $check.W)
    }
    foreach ($badCheck in @(
        @{ Field = 'reaperProcessesLeft'; Value = -1 }, @{ Field = 'reaperProcessesLeft'; Value = '0' },
        @{ Field = 'reaperProcessesLeft'; Value = 0.25 }, @{ Field = 'stoppedBecause'; Value = $false }
    )) {
        $roundBad = @(& $roundLine 'PASS' { param($r) $r[$badCheck.Field] = $badCheck.Value })
        & $add "report: malformed $($badCheck.Field) ($($badCheck.Value)) makes the round INCOMPLETE" $true (
            $roundBad.Count -eq 1 -and $roundBad[0].Status -ceq 'INCOMPLETE' -and $roundBad[0].Line -clike '*missing or unreadable*')
    }
    $heldRound = @(& $roundLine 'PASS' { param($r) $r.reaperProcessesLeft = 1; $r.stillRunning = $true })
    $extraRound = @(& $roundLine 'PASS' { param($r) $r.reaperProcessesLeft = 2; $r.stillRunning = $true })
    & $add 'report: the still-running PID alone is INCOMPLETE and an additional process makes the round FAIL' $true (
        $heldRound.Count -eq 1 -and $heldRound[0].Status -ceq 'INCOMPLETE' -and $extraRound.Count -eq 1 -and $extraRound[0].Status -ceq 'FAIL')
    $wrongStill = @(& $roundLine 'PASS' { param($r) $r.stillRunning = 'false' })
    & $add 'report: a non-boolean stillRunning makes the round INCOMPLETE with the unreadable checks reason' $true (
        $wrongStill.Count -eq 1 -and $wrongStill[0].Status -ceq 'INCOMPLETE' -and
        $wrongStill[0].Line -ceq '- round 1 INCOMPLETE: the checks of this round are missing or unreadable in the result')
    # --- the header
    $mix = & $resultOf @(
        (& $roundOf 1 @((& $rowOf 'a'), (& $rowOf 'b'), (& $rowOf 'c')))
        (& $roundOf 2 @((& $rowOf 'a'), (& $rowOf 'b' 'FAIL' 'broke'), (& $rowOf 'c')))) (& $selOf @('a', 'b', 'c', 'd') 2) 'FAIL'
    $lines = @(& $report $mix)
    & $add 'report: the header names the verdict, the configuration, the build and counts the ids, not the rows, missing ones included' $false (
        $lines[0] -ceq "# reaper-harness FAIL $dot demo $dot build b1" -and $lines[1] -ceq "- scenarios: 2 PASS, 1 FAIL, 1 INCOMPLETE $dot 2 rounds $dot 20 s $dot REAPER started 4 times" -and
        $lines[2] -ceq "- tool 0.2.1 0123456789ab $dot started 2026-11-01T09:12:44.1234567Z $dot r.json" -and $lines[3] -clike '- screenshots: *')
    $sel = [ordered]@{ only = '^ui-'; tags = @('ui', 'smoke'); rerun = 'failed'; noNegative = $false; repeat = 1; scenarios = @('a') }
    $pickedBy = { param($Selection) @((& $report (& $one1 (& $rowOf 'a') 'PASS' $Selection)) -clike '- picked: *') }
    $picked = @(& $pickedBy $sel)
    $pickedTags = @(& $pickedBy ([ordered]@{ only = $null; tags = @('x'); rerun = $null; repeat = 1; scenarios = @('a') }))
    & $add 'report: the picked line names -Only, -Tags and the rerun, joined, and only the parts that apply' $false (
        $picked.Count -eq 1 -and $picked[0] -ceq "- picked: -Only ^ui- $dot -Tags ui,smoke $dot rerun of the scenarios that failed last time" -and
        $pickedTags.Count -eq 1 -and $pickedTags[0] -ceq '- picked: -Tags x' -and @(& $pickedBy (& $selOf @('a'))).Count -eq 0 -and @(& $pickedBy $null).Count -eq 0)
    $unknownCommit = & $one1 (& $rowOf 'a'); $unknownCommit.toolCommit = $null
    & $add 'report: a result without a commit says unknown commit' $false ((@(& $report $unknownCommit))[2] -clike "- tool 0.2.1 unknown commit $dot started *")
    $skipped = & $resultOf @() (& $selOf @('a', 'b')) 'SKIPPED'; $skipped.skipReasons = @('a REAPER is running', 'a skip marker is there')
    $lines = @(& $report $skipped)
    & $add 'report: a SKIPPED result says so in the header, with its reasons' $false ($lines[0] -clike '# reaper-harness SKIPPED *' -and $lines -ccontains '- skipped: a REAPER is running; a skip marker is there')
    $broke = & $one1 (& $rowOf 'a') 'INCOMPLETE'; $broke.error = 'the run stopped: disk full'
    & $add 'report: a run that stopped on an error says so in the header' $false (@(& $report $broke) -ccontains '- stopped on an unexpected error: the run stopped: disk full')
    $longHeader = & $one1 (& $rowOf 'a')
    $longHeader.config = 'c' * 500; $longHeader.toolVersion = 'v' * 500
    $longReport = @(& $report $longHeader @() 40 @{ Header = 'h' * 500; Lines = @('s' * 500) })
    & $add 'report: the title, tool line, screenshots header and screenshot line are all capped at 300 characters' $false (
        @($longReport | Where-Object { $_.Length -eq 300 -and $_.EndsWith($ellipsis) }).Count -eq 4 -and
        @($longReport | Where-Object Length -gt 300).Count -eq 0)
    # --- the line budget
    $many = & $resultOf @((& $roundOf 1 @(1..12 | ForEach-Object { & $rowOf ('f{0:d2}' -f $_) 'FAIL' "problem $_" })))  (& $selOf @(1..12 | ForEach-Object { 'f{0:d2}' -f $_ })) 'FAIL'
    $twelve = [pscustomobject]@{ Header = '12 compared with baseline g1, 12 changed over 5% (tolerance 24)'; Lines = @(1..12 | ForEach-Object { "- ``s/shot-$_.png`` $dot 50.00%" }) }
    $full = @(& $report $many @() 1000 $twelve)
    & $add "report: with room for everything the output has every line and no more ($($full.Count))" $false ($full.Count -eq 32 -and $full -ccontains '' -and @($full -clike '*more*').Count -eq 0)
    $capped = @(foreach ($cap in 33, 32, 31, 20, 10) { , @(& $report $many @() $cap $twelve) })
    & $add 'report: -MaxLines is a hard cap, hit exactly when the output is longer and not reached when it is not' $false (
        $capped[0].Count -eq 32 -and $capped[1].Count -eq 32 -and $capped[2].Count -eq 31 -and $capped[3].Count -eq 20 -and $capped[4].Count -eq 10 -and @($capped[1] -clike '*more*').Count -eq 0 -and @($capped[2] -clike '*(1 more*').Count -eq 1)
    & $add 'report: a cut section says how many lines are not shown, each in its own words, and the shared lines go round by round' $false (
        $capped[3] -ccontains '## Not passed (12) (6 more in the result file)' -and $capped[3] -ccontains '## Screenshots to look at (12) (6 more not shown)' -and
        @($capped[3] -clike '- f*').Count -eq 6 -and @($capped[3] -clike '- ``s/*').Count -eq 6 -and $capped[3][0] -clike '# reaper-harness FAIL*')
    $few = & $resultOf @((& $roundOf 1 @((& $rowOf 'f1' 'FAIL' 'one'), (& $rowOf 'f2' 'FAIL' 'two')))) (& $selOf @('f1', 'f2')) 'FAIL'
    $forty = [pscustomobject]@{ Header = '40 compared'; Lines = @(1..40 | ForEach-Object { "- ``s/shot-$_.png``" }) }
    $shared = @(& $report $few @() 20 $forty)
    & $add 'report: a short section gives back what it does not use: the other one gets the lines left over' $false (
        $shared.Count -eq 20 -and $shared -ccontains '## Not passed (2)' -and $shared -ccontains '## Screenshots to look at (40) (30 more not shown)' -and @($shared -clike '- ``s/*').Count -eq 10)
    $crowded = & $parse $many
    $crowded['verdict'] = 'SKIPPED'; $crowded['skipReasons'] = @('a REAPER is running'); $crowded['error'] = 'it broke'; $crowded['selection']['only'] = 'f'
    $crowdedFirst = @(Format-HarnessSummary -Result $crowded -Reduced (Get-HarnessSummaryEntries -Result $crowded) -Verdict ([pscustomobject]@{ Verdict = 'FAIL'; ExitCode = 1 }) -Shots $twelve -Update ([pscustomobject]@{ Ok = $false; Generation = $null; Reason = 'no room' }) -ResultName 'r.json' -MaxLines 10)
    $thin = @(& $report $many @() 10 $twelve)
    & $add 'report: the header counts first: when it leaves room for one heading only, the first section has it and the other is left out' $false (
        $crowdedFirst.Count -eq 10 -and $crowdedFirst -ccontains '- baseline update FAILED: no room' -and @($crowdedFirst -clike '## *').Count -eq 1 -and $crowdedFirst[-1] -ceq '## Not passed (12) (12 more in the result file)' -and
        $thin.Count -eq 10 -and @($thin -clike '## *').Count -eq 2)
    # --- exit codes
    $table = @(
        @('PASS', @(), $false, 0), @('FAIL', @(), $false, 1), @('INCOMPLETE', @(), $false, 2), @('SKIPPED', @(), $false, 3), @('weird', @(), $false, 2), @('', @(), $false, 2),
        @('PASS', @('PASS', 'PASS'), $false, 0), @('PASS', @('PASS', 'FAIL'), $false, 1), @('PASS', @('INCOMPLETE'), $false, 2), @('PASS', @('unknown'), $false, 2), @('PASS', @('SKIPPED'), $false, 2),
        @('FAIL', @('INCOMPLETE'), $false, 1), @('INCOMPLETE', @('FAIL'), $false, 1), @('INCOMPLETE', @('PASS'), $false, 2), @('SKIPPED', @('INCOMPLETE'), $false, 3), @('SKIPPED', @('FAIL'), $false, 1),
        @('PASS', @('PASS'), $true, 2), @('FAIL', @('FAIL'), $true, 1), @('INCOMPLETE', @(), $true, 2)
    )
    $wrong = @($table | Where-Object { (& $codeOf $_[0] $_[1] $_[2]) -ne $_[3] } | ForEach-Object { "$($_[0])/$($_[1] -join '+')/$($_[2])" })
    & $add "report: exit codes for result verdicts, row statuses and baseline failures, including SKIPPED unless a row failed ($($wrong -join ', '))" $true ($wrong.Count -eq 0)
    & $add 'report: a skipped run stays SKIPPED in the header, unless something failed' $false (
        (Get-HarnessSummaryVerdict -Verdict 'SKIPPED' -Statuses @('INCOMPLETE')).Verdict -ceq 'SKIPPED' -and (Get-HarnessSummaryVerdict -Verdict 'SKIPPED' -Statuses @('FAIL')).Verdict -ceq 'FAIL' -and (Get-HarnessSummaryVerdict -Verdict 'PASS' -Statuses @('INCOMPLETE')).Verdict -ceq 'INCOMPLETE')
    # --- no path in the report
    $leaky = & $resultOf @((& $roundOf 1 @((& $rowOf 'a' 'FAIL' 'could not open C:\clips\a.wav for reading'), (& $rowOf 'b' 'INCOMPLETE' 'see D:/render/x.png'),
                (& $rowOf 'c' 'INCOMPLETE' 'detail' ([ordered]@{ problems = @('\\server\share\a.wav missing') })))))  (& $selOf @('a', 'b', 'c')) 'FAIL'
    $leaky.config = 'E:\cfg\demo'; $leaky.buildLabel = 'F:\build'; $leaky.skipReasons = @('G:\marker exists'); $leaky.error = 'H:\temp\x failed'; $leaky.selection.only = 'I:\only'; $leaky.runs[0].stoppedBecause = 'J:\stop'; $leaky.runs[0].moduleCheck.status = 'FAIL'; $leaky.runs[0].moduleCheck.detail = 'loaded from K:\other\x.vst3'; $leaky.verdict = 'SKIPPED'
    $text = (@(& $report $leaky) -join "`n")
    & $add 'report: no drive or UNC path is anywhere in the report, whatever the result holds' $true ($text -cnotmatch '[A-Za-z]:[\\/]|\\\\' -and $text -cmatch '<path>' -and $text -clike '*see <path>*')

    # --- the PNG decoder
    $images = Join-Path $work 'images'
    $null = New-Item -ItemType Directory -Force -Path $images
    $saveAs = { param([string]$Stem, [byte[]]$Octets) $to = Join-Path $images $Stem; $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to); [IO.File]::WriteAllBytes($to, $Octets); $to }
    $decodes = { param([string]$Stem, [byte[]]$Octets, [int]$ColorType, [byte[]]$Pixels, [int]$Width, [int]$Height) $img = Read-HarnessSummaryImage (& $saveAs $Stem $Octets); $img.Width -eq $Width -and $img.Height -eq $Height -and [Convert]::ToHexString($img.Bgra) -ceq [Convert]::ToHexString((ConvertTo-AcceptanceBgra $Pixels $ColorType)) }
    $px3 = Get-AcceptancePixels (4 * 6 * 3) 1; $px4 = Get-AcceptancePixels (4 * 6 * 4) 2
    foreach ($f in 0..4) {
        $name = @('None', 'Sub', 'Up', 'Average', 'Paeth')[$f]
        & $add "png: filter type $f ($name) decodes to the exact pixels, RGB and RGBA" $false ((& $decodes "f$f-rgb.png" (New-AcceptancePng 4 6 $px3 2 @($f)) 2 $px3 4 6) -and (& $decodes "f$f-rgba.png" (New-AcceptancePng 4 6 $px4 6 @($f)) 6 $px4 4 6))
    }
    & $add 'png: every filter type in one image, row after row, decodes to the exact pixels (RGB and RGBA); an RGB image gets alpha 255' $false (
        (& $decodes 'mixed-rgb.png' (New-AcceptancePng 4 6 $px3 2 @(4, 3, 2, 1, 0, 4)) 2 $px3 4 6) -and (& $decodes 'mixed-rgba.png' (New-AcceptancePng 4 6 $px4 6 @(1, 4, 3, 0, 2, 1)) 6 $px4 4 6) -and
        (Read-HarnessSummaryImage (Join-Path $images 'mixed-rgb.png')).Bgra[3] -eq 255)
    Initialize-HarnessCapture
    $bgrx = Get-AcceptancePixels (7 * 5 * 4) 3
    $made = [HarnessCapture].GetMethod('Png', [Reflection.BindingFlags]'NonPublic,Static').Invoke($null, @([byte[]]$bgrx, 7, 5))
    $expected = [byte[]]::new(7 * 5 * 4); for ($i = 0; $i -lt 35; $i++) { $expected[4 * $i] = $bgrx[4 * $i]; $expected[4 * $i + 1] = $bgrx[4 * $i + 1]; $expected[4 * $i + 2] = $bgrx[4 * $i + 2]; $expected[4 * $i + 3] = 255 }
    $fromHarness = Read-HarnessSummaryImage (& $saveAs 'harness.png' $made)
    & $add 'png: an image the harness itself wrote (HarnessCapture) decodes to the exact pixels' $false ($fromHarness.Width -eq 7 -and $fromHarness.Height -eq 5 -and [Convert]::ToHexString($fromHarness.Bgra) -ceq [Convert]::ToHexString($expected))
    $good3 = Get-AcceptancePixels (3 * 3 * 3) 4
    $layoutPng = New-AcceptancePng 3 3 $good3
    $pngStart = $layoutPng[0..7]; $pngHeader = $layoutPng[8..32]; $pngEnd = $layoutPng[($layoutPng.Length - 12)..($layoutPng.Length - 1)]
    $packedIdat = [byte[]]$layoutPng[41..($layoutPng.Length - 17)]
    $firstIdat = ConvertTo-AcceptanceChunk 'IDAT' $packedIdat[0..2]
    $nextIdat = ConvertTo-AcceptanceChunk 'IDAT' $packedIdat[3..($packedIdat.Length - 1)]
    $ancillary = ConvertTo-AcceptanceChunk 'tEXt' ([byte[]]@(97, 0, 98))
    $critical = ConvertTo-AcceptanceChunk 'ABCD' ([byte[]]@())
    $fdict = [byte[]]$packedIdat.Clone()
    # 0x78 0x20 has a valid FCHECK and signals a preset dictionary.
    $fdict[0] = 0x78; $fdict[1] = 0x20
    $refuses = {
        param([string]$Stem, [byte[]]$Octets, [string]$Like)
        try { $null = Read-HarnessSummaryImage (& $saveAs "$Stem.png" $Octets); $false } catch { $_.Exception.Message -clike $Like }
    }
    $badImages = @(
        @{ N = 'interlaced'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -Interlace 1); W = '*interlaced*' }
        @{ N = 'palette'; B = (New-AcceptancePng 3 3 $good3 3 @(0)); W = '*colour type 3*' }
        @{ N = 'grey'; B = (New-AcceptancePng 3 3 $good3 0 @(0)); W = '*colour type 0*' }
        @{ N = '16-bit'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -Depth 16); W = '*bit depth 16*' }
        @{ N = 'a bad CRC'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -BadCrc); W = '*wrong CRC*' }
        @{ N = 'a truncated IDAT'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -CutIdat 6); W = '*image data*' }
        @{ N = 'a missing zlib trailer with a valid chunk CRC'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -CutIdat 4); W = '*Adler-32 trailer*' }
        @{ N = 'a zlib preset dictionary'; B = ($pngStart + $pngHeader + (ConvertTo-AcceptanceChunk 'IDAT' $fdict) + $pngEnd); W = '*invalid zlib header*' }
        @{ N = 'an implausibly short IDAT for the declared size'; B = (New-AcceptancePng 1024 1024 -HeaderOnly); W = '*compressed data is too short for the declared size*' }
        @{ N = 'nonconsecutive IDAT chunks'; B = ($pngStart + $pngHeader + $firstIdat + $ancillary + $nextIdat + $pngEnd); W = '*IDAT chunks are not consecutive*' }
        @{ N = 'an unknown critical chunk'; B = ($pngStart + $pngHeader + $critical + $firstIdat + $nextIdat + $pngEnd); W = '*unknown critical chunk*' }
        @{ N = 'IHDR after an ancillary chunk'; B = ($pngStart + $ancillary + $pngHeader + $firstIdat + $nextIdat + $pngEnd); W = '*first chunk is not IHDR*' }
        @{ N = 'image data that is short'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -DropRows 1); W = '*image data is short*' }
        @{ N = 'image data that is long'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -MoreData ([byte[]]@(1, 2, 3))); W = '*image data is long*' }
        @{ N = 'too many pixels'; B = (New-AcceptancePng 10000 5001 -HeaderOnly); W = '*more than 50000000 pixels*' }
        @{ N = 'a width of 0'; B = (New-AcceptancePng 0 3 -HeaderOnly); W = '*width or the height is 0*' }
        @{ N = 'a height of 0'; B = (New-AcceptancePng 3 0 -HeaderOnly); W = '*width or the height is 0*' }
        @{ N = 'no end'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -NoEnd); W = '*cut off*' }
        @{ N = 'data after the end'; B = (New-AcceptancePng 3 3 $good3 2 @(0) -Trailing ([byte[]]@(0, 0))); W = '*after the IEND*' }
        @{ N = 'not a PNG'; B = [byte[]]@(1..40); W = '*not a PNG*' }
        @{ N = 'an empty file'; B = [byte[]]@(); W = '*not a PNG*' }
    )
    foreach ($culprit in $badImages) { & $add "png: $($culprit.N) is refused with its reason" $true (& $refuses ($culprit.N -replace '\W', '-') $culprit.B $culprit.W) }
    & $add 'png: 50000000 pixels exactly are not too many (the check is on the header)' $true (-not (& $refuses 'edge' (New-AcceptancePng 10000 5000 -HeaderOnly) '*more than 50000000 pixels*'))
    & $add 'png: consecutive IDAT chunks form one stream' $false (
        & $decodes 'split.png' ($pngStart + $pngHeader + $firstIdat + $nextIdat + $pngEnd) 2 $good3 3 3)
    $plteChunk = ConvertTo-AcceptanceChunk 'PLTE' ([byte[]]@(17, 23, 42))
    $pltePng = $pngStart + $pngHeader + $plteChunk + $firstIdat + $nextIdat + $pngEnd
    $rgbWithPalette = try { & $decodes 'rgb-with-plte.png' $pltePng 2 $good3 3 3 } catch { $false }
    & $add 'png: an RGB image with a PLTE chunk decodes to the exact pixels' $false $rgbWithPalette
    & $add 'png: a second IHDR is refused as a bad IHDR chunk' $true (
        & $refuses 'duplicate-ihdr' ($pngStart + $pngHeader + $pngHeader + $firstIdat + $nextIdat + $pngEnd) '*bad IHDR chunk*')

    $wrongCheck = [byte[]]$packedIdat.Clone()
    $wrongCheck[1] = $wrongCheck[1] -bxor 1 # change FCHECK only, leaving FDICT clear
    $wrongMethod = [byte[]]$packedIdat.Clone()
    # 0x79 0x18 has valid FCHECK, no FDICT and an unsupported CM of 9.
    $wrongMethod[0] = 0x79; $wrongMethod[1] = 0x18
    foreach ($zlib in @(
        @{ Name = 'bad-FCHECK'; Bytes = $wrongCheck }
        @{ Name = 'bad-compression-method'; Bytes = $wrongMethod }
        @{ Name = 'short-zlib'; Bytes = [byte[]]@(0x78, 0x01, 0x00, 0x00, 0x00) }
    )) {
        $zlibPng = $pngStart + $pngHeader + (ConvertTo-AcceptanceChunk 'IDAT' $zlib.Bytes) + $pngEnd
        & $add "png: $($zlib.Name) is refused as an invalid zlib header" $true (
            & $refuses $zlib.Name $zlibPng '*the image data has an invalid zlib header*')
    }
    # --- comparing two images
    $flat = { param([int]$Wide, [int]$Tall, [byte[]]$Colour) $made = [byte[]]::new($Wide * $Tall * $Colour.Count); for ($i = 0; $i -lt $made.Length; $i++) { $made[$i] = $Colour[$i % $Colour.Count] }; , $made }
    $bumped = { param([byte[]]$Pixels, [int]$PerPixel, [int[]]$Which, [int]$Channel, [int]$By) $copy = [byte[]]$Pixels.Clone(); foreach ($w in $Which) { $at = $w * $PerPixel + $Channel; $copy[$at] = [byte](($copy[$at] + $By) -band 255) }; , $copy }
    $base10 = & $flat 10 10 @(100, 100, 100)
    $imgBase = & $saveAs 'cmp/base.png' (New-AcceptancePng 10 10 $base10)
    $compareTo = { param([string]$Stem, [byte[]]$Pixels, [int]$Tol = 24) Compare-HarnessSummaryImages -Current (& $saveAs "cmp/$Stem.png" (New-AcceptancePng 10 10 $Pixels)) -Reference $imgBase -Tolerance $Tol }
    $same = Compare-HarnessSummaryImages -Current (& $saveAs 'cmp/copy.png' (New-AcceptancePng 10 10 $base10)) -Reference $imgBase
    & $add 'compare: files with the same SHA-256 are 0 % with no note' $false ($same.Percent -eq 0.0 -and $null -eq $same.Note)
    $at24 = & $compareTo 'at24' (& $bumped $base10 3 @(5) 0 24); $at25 = & $compareTo 'at25' (& $bumped $base10 3 @(5) 0 25)
    & $add 'compare: a channel that differs by the tolerance is no change, by one more it is (default 24)' $false ($at24.Percent -eq 0.0 -and $at25.Percent -eq 1.0 -and (& $compareTo 'tol0' (& $bumped $base10 3 @(5) 0 1) 0).Percent -eq 1.0 -and (& $compareTo 'tol1' (& $bumped $base10 3 @(5) 0 1) 1).Percent -eq 0.0)
    $down = & $compareTo 'down' (& $bumped $base10 3 @(5) 2 (-25 -band 255))
    & $add 'compare: a difference downwards counts as much as one upwards, in any of the three colour channels' $false ($down.Percent -eq 1.0 -and (& $compareTo 'green' (& $bumped $base10 3 @(1) 1 30)).Percent -eq 1.0 -and (& $compareTo 'blue' (& $bumped $base10 3 @(1) 2 30)).Percent -eq 1.0)
    $seven = & $compareTo 'seven' (& $bumped $base10 3 @(0, 1, 2, 3, 4, 5, 6) 0 60)
    & $add 'compare: the percent is the share of pixels that changed, a pixel counted once however many channels differ' $false ($seven.Percent -eq 7.0 -and (& $compareTo 'many' (& $bumped (& $bumped (& $bumped $base10 3 @(3) 0 60) 3 @(3) 1 60) 3 @(3) 2 60)).Percent -eq 1.0)
    $rgbaBase = & $flat 10 10 @(100, 100, 100, 200)
    $rgbaRef = & $saveAs 'cmp/rgba-base.png' (New-AcceptancePng 10 10 $rgbaBase 6)
    $alphaOf = { param([string]$Stem, [int]$By) (Compare-HarnessSummaryImages -Current (& $saveAs "cmp/$Stem.png" (New-AcceptancePng 10 10 (& $bumped $rgbaBase 4 @(7) 3 $By) 6)) -Reference $rgbaRef).Percent }
    & $add 'compare: the alpha channel counts, with the same tolerance' $false ((& $alphaOf 'alpha24' 24) -eq 0.0 -and (& $alphaOf 'alpha25' 25) -eq 1.0)
    $wider = Compare-HarnessSummaryImages -Current (& $saveAs 'cmp/wide.png' (New-AcceptancePng 12 10 (& $flat 12 10 @(100, 100, 100)))) -Reference $imgBase
    & $add 'compare: images of another size are 100 % with a note that says both sizes, the current one first' $false ($wider.Percent -eq 100.0 -and $wider.Note -ceq 'size 12x10 was 10x10')
    $noBase = Compare-HarnessSummaryImages -Current $imgBase -Reference (Join-Path $images 'cmp/none.png')
    & $add 'compare: no baseline image is 100 % with a note' $true ($noBase.Percent -eq 100.0 -and $noBase.Note -ceq 'no baseline image')
    $broken = Compare-HarnessSummaryImages -Current (& $saveAs 'cmp/junk.png' ([byte[]]@(1..40))) -Reference $imgBase
    $brokenRef = Compare-HarnessSummaryImages -Current $imgBase -Reference (& $saveAs 'cmp/junk2.png' (New-AcceptancePng 10 10 $base10 2 @(0) -BadCrc))
    $invalidA = & $saveAs 'cmp/invalid-a.png' ([byte[]]@(1, 2, 3))
    $invalidB = & $saveAs 'cmp/invalid-b.png' ([byte[]]@(1, 2, 3))
    $equalInvalid = Compare-HarnessSummaryImages -Current $invalidA -Reference $invalidB
    & $add 'screenshots: identical files are unchanged even when decoding would fail' $false ($equalInvalid.Percent -eq 0 -and $null -eq $equalInvalid.Note)
    & $add 'compare: an image that cannot be decoded, in either place, has no percent and says why' $true ($null -eq $broken.Percent -and $broken.Note -clike 'could not be compared: *not a PNG*' -and $null -eq $brokenRef.Percent -and $brokenRef.Note -clike 'could not be compared: *wrong CRC*')

    # --- the screenshots of a result, against the baseline and between rounds
    $shotsDir = Join-Path $work 'shots'
    $shotResult = { # Specs: Id, Name and one PNG per round ($null: no shot in that round); the files are written under Dir as the harness keeps them
        param([string]$ShotHome, $Specs, [int]$Rounds = 1)
        $allRounds = for ($k = 1; $k -le $Rounds; $k++) {
            $built = foreach ($spec in $Specs) {
                $facts = $null
                if ($null -ne $spec.Images[$k - 1]) {
                    $rel = "renders/20261101-091244/run$k/$($spec.Id).shots/$($spec.Name)"
                    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent (Join-Path $ShotHome $rel))
                    [IO.File]::WriteAllBytes((Join-Path $ShotHome $rel), [byte[]]$spec.Images[$k - 1])
                    $sha = (Get-FileHash -LiteralPath (Join-Path $ShotHome $rel) -Algorithm SHA256).Hash.ToLowerInvariant()
                    $facts = [ordered]@{ states = @([ordered]@{ name = 'armed'; status = 'PASS'; problems = @(); shots = @([ordered]@{ at = 0; name = $spec.Name; taken = $true; problem = $null; path = $rel; bytes = 1; sha256 = $sha; width = 10; height = 10 }) }) }
                }
                & $rowOf $spec.Id 'PASS' 'fine' $facts 'transport'
            }
            & $roundOf $k @($built)
        }
        & $parse (& $resultOf $allRounds (& $selOf @($Specs | ForEach-Object { $_.Id }) $Rounds))
    }
    $baseRoot = Join-Path $work 'baseline-a'
    $makeBase = { param([string]$BlRoot, [string]$GenName, $Files) foreach ($rel in @($Files.get_Keys())) { $null = & $saveAs "../baseline-x/$rel" $Files[$rel]; Copy-Item -LiteralPath (Join-Path $images "../baseline-x/$rel") -Destination (New-Item -ItemType Directory -Force -Path (Split-Path -Parent (Join-Path (Join-Path $BlRoot $GenName) $rel))).FullName -Force }; [IO.File]::WriteAllText((Join-Path $BlRoot 'current.txt'), "$GenName`n"); Resolve-HarnessSummaryBaseline $BlRoot }
    $png = { param([byte[]]$Pixels) , (New-AcceptancePng 10 10 $Pixels) }
    $shotLines = { param($Result, $ShotHome, $Baseline = $null, [double]$Threshold = 5) Get-HarnessSummaryShots -Result $Result -ResultDir $ShotHome -Baseline $Baseline -Threshold $Threshold }
    $dirA = Join-Path $shotsDir 'a'
    $one = & $shotResult $dirA @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, (& $png $base10)) })
    $bl = & $makeBase $baseRoot 'g1' @{ 'scn-a/armed-0.png' = (& $png $base10) }
    $got = & $shotLines $one $dirA $bl
    & $add 'screenshots: an image equal to the baseline is compared and not listed; the header counts it' $false ($got.Lines.Count -eq 0 -and $got.Header -ceq '1 compared with baseline g1, 0 changed over 5% (tolerance 24)')
    $px5 = & $png (& $bumped $base10 3 @(0, 1, 2, 3, 4) 0 50); $px6 = & $png (& $bumped $base10 3 @(0, 1, 2, 3, 4, 5) 0 50)
    $at5 = & $shotLines (& $shotResult $dirA @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, $px5) })) $dirA $bl
    $at6 = & $shotLines (& $shotResult $dirA @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, $px6) })) $dirA $bl
    & $add 'screenshots: the threshold is strictly greater: 5 % is not listed at 5, 6 % is, and the line has the key, percent, current path and baseline' $false (
        $at5.Lines.Count -eq 0 -and $at6.Lines.Count -eq 1 -and $at6.Lines[0] -ceq "- ``scn-a/armed-0.png`` $dot 6.00% $dot now renders/20261101-091244/run1/scn-a.shots/armed-0.png $dot baseline g1/scn-a/armed-0.png" -and
        (& $shotLines (& $shotResult $dirA @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, $px5) })) $dirA $bl 4.99).Lines.Count -eq 1)
    & $add 'screenshots: the changed count excludes the exact threshold and includes the next percent' $false (
        $at5.Header -ceq '1 compared with baseline g1, 0 changed over 5% (tolerance 24)' -and
        $at6.Header -ceq '1 compared with baseline g1, 1 changed over 5% (tolerance 24)')
    $newKey = & $shotLines (& $shotResult $dirA @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, (& $png $base10)) }, @{ Id = 'scn-n'; Name = 'fresh.png'; Images = @(, (& $png $base10)) })) $dirA $bl
    & $add 'screenshots: a missing baseline image is listed at 100 % and counted as uncompared' $true (
        $newKey.Lines.Count -eq 1 -and $newKey.Lines[0] -clike "- ````scn-n/fresh.png```` $dot 100.00% no baseline image $dot now *" -and
        $newKey.Header -ceq '1 compared with baseline g1, 0 changed over 5% (tolerance 24), 1 could not be compared')
    $sizeBase = & $makeBase (Join-Path $work 'baseline-b') 'g1' @{ 'scn-a/armed-0.png' = (New-AcceptancePng 12 10 (& $flat 12 10 @(100, 100, 100))) }
    $sized = & $shotLines $one $dirA $sizeBase
    & $add 'screenshots: another size than the baseline is listed at 100 % with both sizes' $true ($sized.Lines.Count -eq 1 -and $sized.Lines[0] -clike "*100.00% size 10x10 was 12x10*")
    $junkBase = & $makeBase (Join-Path $work 'baseline-c') 'g1' @{ 'scn-a/armed-0.png' = [byte[]]@(1..30) }
    $undecoded = & $shotLines $one $dirA $junkBase
    & $add 'screenshots: an undecodable image is listed with its reason and counts only as uncompared' $true (
        $undecoded.Lines.Count -eq 1 -and $undecoded.Lines[0] -clike "- ````scn-a/armed-0.png```` $dot could not be compared: *not a PNG* $dot now *" -and
        $undecoded.Lines[0] -cnotmatch '\d%' -and $undecoded.Header -ceq '0 compared with baseline g1, 0 changed over 5% (tolerance 24), 1 could not be compared')
    $noBaseYet = & $shotLines $one $dirA ([pscustomobject]@{ Dir = $null; Generation = $null })
    $notCompared = & $shotLines $one $dirA $null
    & $add 'screenshots: with no baseline yet, or none asked for, nothing is compared and nothing listed; the header says which' $false ($noBaseYet.Lines.Count -eq 0 -and $noBaseYet.Header -ceq '1 in the result, no baseline yet' -and $notCompared.Lines.Count -eq 0 -and $notCompared.Header -ceq '1 in the result, not compared with a baseline')
    # rounds
    $dirR = Join-Path $shotsDir 'r'
    $diffRounds = & $shotResult $dirR @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @((& $png $base10), (& $png (& $bumped $base10 3 (0..30) 0 80))) }) 2
    $stable = & $shotResult (Join-Path $shotsDir 's') @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @((& $png $base10), (& $png $base10)) }) 2
    $withBl = & $shotLines $diffRounds $dirR $bl
    & $add 'screenshots: with several rounds each shows its percent, round 2 is also compared with round 1 and the key says rounds differ' $false (
        $withBl.Lines.Count -eq 1 -and $withBl.Lines[0] -clike "- ````scn-a/armed-0.png```` $dot 0.00% (run 1), 31.00% (run 2) $dot rounds differ $dot now renders/20261101-091244/run2/scn-a.shots/armed-0.png $dot baseline g1/scn-a/armed-0.png")
    $noBl = & $shotLines $diffRounds $dirR $null
    & $add 'screenshots: rounds that differ are listed with no baseline at all, and rounds that do not are not' $false (
        $noBl.Lines.Count -eq 1 -and $noBl.Lines[0] -ceq "- ``scn-a/armed-0.png`` $dot rounds differ $dot now renders/20261101-091244/run2/scn-a.shots/armed-0.png" -and (& $shotLines $stable (Join-Path $shotsDir 's') $null).Lines.Count -eq 0 -and (& $shotLines $stable (Join-Path $shotsDir 's') $bl).Lines.Count -eq 0)
    $edgeRoundsHome = Join-Path $shotsDir 'round-threshold'
    $edgeRounds = & $shotResult $edgeRoundsHome @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @((& $png $base10), $px5) }) 2
    $roundsAt5 = & $shotLines $edgeRounds $edgeRoundsHome $null 5
    $roundsOver = & $shotLines $edgeRounds $edgeRoundsHome $null 4.99
    & $add 'screenshots: rounds at the exact threshold are quiet and rounds just above it differ' $false (
        $roundsAt5.Lines.Count -eq 0 -and $roundsOver.Lines.Count -eq 1 -and $roundsOver.Lines[0] -clike '*rounds differ*')
    $badRoundHome = Join-Path $shotsDir 'bad-round-image'
    $badRoundShots = & $shotResult $badRoundHome @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @((& $png $base10), [byte[]]@(1, 2, 3)) }) 2
    $badRoundPics = & $shotLines $badRoundShots $badRoundHome
    & $add 'screenshots: with no baseline an undecodable later round counts as a key that could not be compared' $true (
        $badRoundPics.Header -ceq '1 in the result, not compared with a baseline, 1 could not be compared' -and
        $badRoundPics.Lines.Count -eq 1 -and $badRoundPics.Lines[0] -clike '*rounds could not be compared: not a PNG file*')
    $left = & $bumped $base10 3 (0..3) 0 50; $rightPx = & $bumped $base10 3 (4..7) 0 50
    $closeBl = & $makeBase (Join-Path $work 'baseline-d') 'g1' @{ 'scn-a/armed-0.png' = (& $png $base10) }
    $within = & $shotResult (Join-Path $shotsDir 'w') @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @((& $png $left), (& $png $rightPx)) }) 2
    $nearby = & $shotLines $within (Join-Path $shotsDir 'w') $closeBl
    & $add 'screenshots: a key whose rounds differ is listed but counts as unchanged when both rounds are within threshold' $false (
        $nearby.Lines.Count -eq 1 -and $nearby.Lines[0] -clike '*4.00% (run 1), 4.00% (run 2)*rounds differ*' -and
        $nearby.Header -ceq '1 compared with baseline g1, 0 changed over 5% (tolerance 24)')
    $lateHome = Join-Path $shotsDir 'late'
    $lateShots = & $shotResult $lateHome @(
        @{ Id = 'scn-a'; Name = 'first.png'; Images = @((& $png $base10), $null, $null) }
        @{ Id = 'scn-b'; Name = 'late.png'; Images = @($null, $px5, (& $png $rightPx)) }
    ) 3
    $latePics = & $shotLines $lateShots $lateHome
    $lateRoot = Join-Path $work 'late-base'
    $lateUpdate = Update-HarnessSummaryBaseline $lateRoot (Resolve-HarnessSummaryBaseline $lateRoot) $latePics
    & $add 'screenshots: an image first seen in run 2 is listed as not in run 1, never a round reference or an update image' $false (
        $latePics.Lines.Count -eq 1 -and $latePics.Lines[0] -clike '*scn-b/late.png*not in run 1*' -and $latePics.Lines[0] -cnotlike '*rounds differ*' -and
        $lateUpdate.Ok -and (Test-Path -LiteralPath (Join-Path $lateRoot "$($lateUpdate.Generation)/scn-a/first.png")) -and
        -not (Test-Path -LiteralPath (Join-Path $lateRoot "$($lateUpdate.Generation)/scn-b/late.png")))
    # the file of the result
    $dirC = Join-Path $shotsDir 'c'
    $lostFiles = & $shotResult $dirC @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, (& $png $base10)) }, @{ Id = 'scn-b'; Name = 'gone.png'; Images = @(, (& $png $base10)) }, @{ Id = 'scn-c'; Name = 'edited.png'; Images = @(, (& $png $base10)) })
    Remove-Item -LiteralPath (Join-Path $dirC 'renders/20261101-091244/run1/scn-b.shots/gone.png')
    [IO.File]::WriteAllBytes((Join-Path $dirC 'renders/20261101-091244/run1/scn-c.shots/edited.png'), $px6)
    $checked = & $shotLines $lostFiles $dirC $bl
    & $add 'screenshots: a file that is missing, or that is not the one the result recorded, is listed as that and not compared' $true (
        $checked.Lines.Count -eq 2 -and $checked.Lines[0] -clike "- ````scn-b/gone.png```` $dot missing $dot now *" -and $checked.Lines[1] -clike "- ````scn-c/edited.png```` $dot changed since the run $dot now *" -and $checked.Lines[1] -cnotmatch '\d%')
    $traversal = & $parse $one
    $traversal.runs[0].scenarios[0].facts.states[0].shots[0].path = 'renders/x/run1/../../../outside.png'
    $odd = & $shotLines $traversal $dirA $bl
    & $add 'screenshots: a path in the result that is not renders/<stamp>/run<k>/<id>.shots/<file> is listed as unusable and never read' $true ($odd.Lines.Count -eq 1 -and $odd.Lines[0] -ceq "- ``scn-a/?`` $dot unusable path in the result" -and $null -eq $odd.Items['scn-a/?'][0].Full)
    $changedExit = & $reduce (& $one1 (& $rowOf 'scn-a'))
    & $add 'screenshots: changed screenshots never change the exit code' $false (
        $at6.Lines.Count -eq 1 -and $sized.Lines.Count -eq 1 -and (& $codeOf 'PASS' @($changedExit.Entries | ForEach-Object { $_.Status })) -eq 0)

    # --- the baseline root and its pointer
    $rootOf = { param([string]$Stem) Join-Path $work "root-$Stem" }
    $none1 = Resolve-HarnessSummaryBaseline (& $rootOf 'missing')
    $null = New-Item -ItemType Directory -Force -Path (& $rootOf 'empty')
    $none2 = Resolve-HarnessSummaryBaseline (& $rootOf 'empty')
    & $add 'baseline: a root that is not there, or one with no current.txt, is no baseline yet: not an error' $false ($null -eq $none1.Generation -and $null -eq $none1.Dir -and $null -eq $none2.Generation -and -not (Test-Path -LiteralPath (& $rootOf 'missing')))
    $pointer = { param([string]$Stem, $Content, [switch]$MakeGeneration) $r = & $rootOf $Stem; $null = New-Item -ItemType Directory -Force -Path $r; if ($MakeGeneration) { $null = New-Item -ItemType Directory -Force -Path (Join-Path $r 'g1') }; [IO.File]::WriteAllBytes((Join-Path $r 'current.txt'), [Text.UTF8Encoding]::new($false).GetBytes($Content)); $r }
    $okRoot = Resolve-HarnessSummaryBaseline (& $pointer 'ok' "g1`r`n" -MakeGeneration)
    $okPlain = Resolve-HarnessSummaryBaseline (& $pointer 'ok-plain' 'g1' -MakeGeneration)
    & $add 'baseline: current.txt names the generation, with or without a line end' $false ($okRoot.Generation -ceq 'g1' -and $okRoot.Dir -ceq (Join-Path (& $rootOf 'ok') 'g1') -and $okPlain.Generation -ceq 'g1')
    $badPointers = @('', "g1`ng2`n", '../g1', 'a/b', 'a\b', '.hidden', ' g1', 'g1 ', ('g' * 81), "g1`n`n", 'g:1')
    $badNamed = @($badPointers | ForEach-Object { $i = [array]::IndexOf($badPointers, $_); if (-not (Test-Usage { Resolve-HarnessSummaryBaseline (& $pointer "bad-$i" $_ -MakeGeneration) } '*current.txt*')) { "[$_]" } })
    & $add "baseline: a current.txt that is not one generation name is a usage error ($($badNamed -join ' '))" $true ($badNamed.Count -eq 0)
    $longRoot = & $pointer 'long2' ('g' * 80); $null = New-Item -ItemType Directory -Force -Path (Join-Path $longRoot ('g' * 80))
    & $add 'baseline: a pointer to a generation that is not a directory of the root is a usage error, one of 80 characters is fine' $true (
        (Resolve-HarnessSummaryBaseline $longRoot).Generation.Length -eq 80 -and (Test-Usage { Resolve-HarnessSummaryBaseline (& $pointer 'nodir' 'g1') } '*not a plain directory*') -and
        (Test-Usage { $r = & $pointer 'file' 'g1'; [IO.File]::WriteAllText((Join-Path $r 'g1'), 'x'); Resolve-HarnessSummaryBaseline $r } '*not a plain directory*'))
    $target = Join-Path $work 'junction-target'; $null = New-Item -ItemType Directory -Force -Path $target
    $viaJunction = & $pointer 'gen-junction' 'g1'
    $null = New-Item -ItemType Junction -Path (Join-Path $viaJunction 'g1') -Target $target
    try { & $add 'baseline: a generation that is a junction is a usage error' $true (Test-Usage { Resolve-HarnessSummaryBaseline $viaJunction } '*not a plain directory*') }
    finally { [IO.Directory]::Delete((Join-Path $viaJunction 'g1')) }
    $linkRoot = & $rootOf 'link'
    $null = New-Item -ItemType Junction -Path $linkRoot -Target $target
    try { & $add 'baseline: a root that is a junction is refused' $true (Test-Refused { Resolve-HarnessSummaryBaseline $linkRoot } '*-Baseline is a link or junction*') }
    finally { [IO.Directory]::Delete($linkRoot) }
    $asFile = & $rootOf 'plain-file'; [IO.File]::WriteAllText($asFile, 'x')
    & $add 'baseline: a root that is a file is a usage error' $true (Test-Usage { Resolve-HarnessSummaryBaseline $asFile } '*is a file*')
    $pointerDir = & $rootOf 'pointer-dir'; $null = New-Item -ItemType Directory -Force -Path (Join-Path $pointerDir 'current.txt')
    & $add 'baseline: a current.txt that is a directory is a usage error' $true (Test-Usage { Resolve-HarnessSummaryBaseline $pointerDir } '*current.txt*')
    # guards
    $gitRoot = Join-Path $work 'in-git'; $null = New-Item -ItemType Directory -Force -Path (Join-Path $gitRoot '.git')
    $gitFile = Join-Path $work 'in-worktree'; $null = New-Item -ItemType Directory -Force -Path $gitFile; [IO.File]::WriteAllText((Join-Path $gitFile '.git'), 'gitdir: elsewhere')
    $viaLink = Join-Path $work 'via-link'; $null = New-Item -ItemType Junction -Path $viaLink -Target $gitRoot
    try {
        $gitWord = '*-Baseline is inside a git working tree*'
        & $add 'baseline guard: a root below a directory that holds .git is refused, whether it exists or not' $true ((Test-Refused { Resolve-HarnessSummaryBaseline (Join-Path $gitRoot 'a/b/c') } $gitWord) -and (Test-Refused { Resolve-HarnessSummaryBaseline (Join-Path $gitRoot 'shots') } $gitWord))
        & $add 'baseline guard: the root itself holding .git is refused, and so is a .git file (a worktree)' $true ((Test-Refused { Resolve-HarnessSummaryBaseline $gitRoot } $gitWord) -and (Test-Refused { Resolve-HarnessSummaryBaseline (Join-Path $gitFile 'x') } $gitWord))
        & $add 'baseline guard: a root that reaches a git working tree through a link in its path is refused' $true (Test-Refused { Resolve-HarnessSummaryBaseline (Join-Path $viaLink 'baseline') } $gitWord)
    } finally { [IO.Directory]::Delete($viaLink) }
    $usedVolumes = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
    $driveLetter = $script:SubstLetters | Where-Object { $_ -notin $usedVolumes } | Select-Object -First 1
    $mappedDir = Join-Path $gitRoot 'below-git'; $null = [IO.Directory]::CreateDirectory($mappedDir)
    $mapped = $false
    if ($driveLetter) { & subst.exe "${driveLetter}:" $mappedDir 2>&1 | Out-Null; $mapped = $LASTEXITCODE -eq 0 }
    if ($mapped) {
        try {
            & $add 'baseline guard: walks above a subst drive root for both an existing and an absent path' $true (
                (Test-Refused { Resolve-HarnessSummaryBaseline "${driveLetter}:\" } $gitWord) -and
                (Test-Refused { Resolve-HarnessSummaryBaseline "${driveLetter}:\not-yet\baseline" } $gitWord))
        } finally {
            & subst.exe "${driveLetter}:" /d 2>&1 | Out-Null
            & $add 'baseline guard: removed the subst drive used by the case' $false ($LASTEXITCODE -eq 0)
        }
    } else { & $add '(no subst drive could be made: baseline alias cases did not run for real)' $false $true }
    & $add 'baseline guard: an unreadable final path is refused even when the spelling looks safe' $true (
        Invoke-WithModuleStub 'Resolve-HarnessSummaryBaseline' 'Get-SummaryFinalPath' { $null } {
            Test-Refused { Resolve-HarnessSummaryBaseline (& $rootOf 'empty') } '*cannot be proven that the root is outside every git working tree*'
        })
    $probeParent = Join-Path $work 'unreadable-git-probe'
    $null = [IO.Directory]::CreateDirectory($probeParent)
    $unreadableGit = Join-Path $probeParent '.git'
    $gitProbe = {
        param($Path)
        if ($Path -ceq $unreadableGit) { throw [UnauthorizedAccessException]::new('the .git attributes are unreadable') }
        try { [IO.File]::GetAttributes($Path) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $null }
    }.GetNewClosure()
    & $add 'baseline guard: a failed .git probe in a parent refuses the root with the probe reason' $true (
        Invoke-WithModuleStub 'Resolve-HarnessSummaryBaseline' 'Get-SummaryAttributes' $gitProbe {
            Test-Refused { Resolve-HarnessSummaryBaseline (Join-Path $probeParent 'baseline') } '*a .git entry cannot be looked for above -Baseline*'
        })
    $defaultWord = '*-Baseline is the default REAPER resource directory, or below it, or points there: that directory is never touched*'
    & $add 'baseline guard: the default REAPER resource directory, or anything below it, is refused as the root, naming -Baseline' $true ((Test-Refused { Resolve-HarnessSummaryBaseline $defaultDir } $defaultWord) -and (Test-Refused { Resolve-HarnessSummaryBaseline (Join-Path $defaultDir 'Data\shots') } $defaultWord))
    & $add 'baseline guard: the option name is a parameter of the shared guard, and -ResultDir keeps its own words' $true (
        (Test-Refused { Assert-HarnessResultDir $defaultDir } '*-ResultDir is the default REAPER resource directory, or below it, or points there: that directory is never touched') -and
        (Test-Refused { Assert-HarnessResultDir $defaultDir -OptionName '-Out' } '*-Out is the default REAPER resource directory*never touched'))

    # --- updating the baseline
    $upResult = Join-Path $work 'update'
    $imgNew = & $png (& $bumped $base10 3 (0..40) 0 90)
    $mkUpdate = {
        param([string]$Stem, [switch]$KeepBoth)
        $dir = Join-Path $upResult $Stem
        $res = & $shotResult $dir @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, $imgNew) }, @{ Id = 'scn-b'; Name = 'old.png'; Images = @(, $null) })
        $res.selection.scenarios = @('scn-a', 'scn-b')
        $root = Join-Path $work "up-$Stem"
        $prev = & $makeBase $root 'g0' @{ 'scn-a/armed-0.png' = (& $png $base10); 'scn-b/old.png' = (& $png $base10); 'scn-c/x.png' = $px6; 'scn-c/y.png' = $px5 }
        [pscustomobject]@{ Dir = $dir; Result = $res; Root = $root; Prev = $prev }
    }
    $treeOf = { param([string]$BlRoot) @(Get-ChildItem -LiteralPath $BlRoot -Recurse -File | Where-Object Name -cne 'update.lock' | ForEach-Object { "$($_.FullName.Substring($BlRoot.Length + 1))=$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)" } | Sort-Object) -join '|' }
    $u = & $mkUpdate 'a'
    $pics = Get-HarnessSummaryShots -Result $u.Result -ResultDir $u.Dir -Baseline $u.Prev
    $digest = Get-HarnessSummaryEntries -Result $u.Result
    $oldTree = & $treeOf (Join-Path $u.Root 'g0')
    $done = Update-HarnessSummaryBaseline -Root $u.Root -Previous $u.Prev -Shots $pics -Picked $digest.Picked
    $newDir = Join-Path $u.Root $done.Generation
    & $add 'update: a new generation named by the time is made, current.txt names it and the old generation is untouched' $false (
        $done.Ok -and $done.Generation -cmatch '^\d{8}-\d{6}-\d{3}$' -and [IO.File]::ReadAllText((Join-Path $u.Root 'current.txt')) -ceq "$($done.Generation)`n" -and (& $treeOf (Join-Path $u.Root 'g0')) -ceq $oldTree -and
        (Get-FileHash -LiteralPath (Join-Path $newDir 'scn-a/armed-0.png')).Hash -ceq (Get-FileHash -LiteralPath (Join-Path $u.Dir 'renders/20261101-091244/run1/scn-a.shots/armed-0.png')).Hash)
    & $add 'update: the images of ids this run did not pick are carried over; a picked id keeps only this run''s images' $false (
        (Test-Path -LiteralPath (Join-Path $newDir 'scn-c/x.png')) -and (Test-Path -LiteralPath (Join-Path $newDir 'scn-c/y.png')) -and -not (Test-Path -LiteralPath (Join-Path $newDir 'scn-b')) -and
        (Get-FileHash -LiteralPath (Join-Path $newDir 'scn-c/x.png')).Hash -ceq (Get-FileHash -LiteralPath (Join-Path $u.Root 'g0/scn-c/x.png')).Hash)
    & $add 'update: no temporary file is left in the root, and the next report reads the new generation' $false (
        @(Get-ChildItem -LiteralPath $u.Root -Force | Where-Object Name -like '*.tmp').Count -eq 0 -and (Resolve-HarnessSummaryBaseline $u.Root).Generation -ceq $done.Generation)
    $next = Get-HarnessSummaryShots -Result $u.Result -ResultDir $u.Dir -Baseline (Resolve-HarnessSummaryBaseline $u.Root)
    & $add 'update: the run that made the baseline reads 0 changed against it' $false ($next.Lines.Count -eq 0 -and $next.Header -clike '1 compared with baseline *, 0 changed over 5%*')
    $withoutSel = & $parse $u.Result; $withoutSel.Remove('selection')
    & $add 'update: without selection the ids that have rows are the ones picked' $false ((@((Get-HarnessSummaryEntries -Result $withoutSel).Picked) -join ',') -ceq 'scn-a,scn-b' -and (@($digest.Picked) -join ',') -ceq 'scn-a,scn-b')
    # a hash that does not match
    $m = & $mkUpdate 'mismatch'
    [IO.File]::WriteAllBytes((Join-Path $m.Dir 'renders/20261101-091244/run1/scn-a.shots/armed-0.png'), $px6)
    $mPics = Get-HarnessSummaryShots -Result $m.Result -ResultDir $m.Dir -Baseline $m.Prev
    $mTree = & $treeOf $m.Root; $mPointer = [IO.File]::ReadAllText((Join-Path $m.Root 'current.txt'))
    $failed = Update-HarnessSummaryBaseline -Root $m.Root -Previous $m.Prev -Shots $mPics -Picked @('scn-a', 'scn-b')
    & $add 'update: an image that is not the one the result recorded fails the update, removes the new directory and leaves current.txt' $true (
        -not $failed.Ok -and $failed.Reason -clike '*scn-a/armed-0.png does not match the hash the result recorded*' -and (& $treeOf $m.Root) -ceq $mTree -and [IO.File]::ReadAllText((Join-Path $m.Root 'current.txt')) -ceq $mPointer -and
        @(Get-ChildItem -LiteralPath $m.Root -Directory).Count -eq 1)
    & $add 'update: a failed update is exit code 2 (FAIL stays 1) and the header says baseline update FAILED' $true (
        (& $codeOf 'PASS' @('PASS') $true) -eq 2 -and (& $codeOf 'FAIL' @('FAIL') $true) -eq 1 -and @(& $report (& $one1 (& $rowOf 'a')) @() 40 $none $failed) -clike '- baseline update FAILED: *does not match the hash*')
    $snapshot = & $mkUpdate 'snapshot'
    $snapshotFile = Join-Path $snapshot.Dir 'renders/20261101-091244/run1/scn-a.shots/armed-0.png'
    $snapshotPics = Get-HarnessSummaryShots -Result $snapshot.Result -ResultDir $snapshot.Dir -Baseline $snapshot.Prev
    [IO.File]::WriteAllBytes($snapshotFile, $px6)
    $shotSnapshot = Update-HarnessSummaryBaseline $snapshot.Root $snapshot.Prev $snapshotPics -Picked @('scn-a', 'scn-b')
    & $add 'update: publication uses the verified shot bytes even if its source changes after comparison' $false (
        $shotSnapshot.Ok -and [Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $snapshot.Root "$($shotSnapshot.Generation)/scn-a/armed-0.png"))) -ceq [Convert]::ToHexString($imgNew))
    $verifyRoot = Join-Path $work 'up-read-back'
    $badWrite = Invoke-WithModuleStub 'Update-HarnessSummaryBaseline' 'Read-SummaryImageBytes' { @{ Hash = 'different' } } {
        Update-HarnessSummaryBaseline $verifyRoot (Resolve-HarnessSummaryBaseline $verifyRoot) $snapshotPics
    }
    & $add 'update: a mismatched read-back hash fails verification before publication' $true (
        -not $badWrite.Ok -and $badWrite.Reason -clike '*differs from the original*' -and -not (Test-Path -LiteralPath (Join-Path $verifyRoot 'current.txt')) -and
        @(Get-ChildItem -LiteralPath $verifyRoot -Directory -Force).Count -eq 0)
    $carrySnapshot = & $mkUpdate 'carry-snapshot'
    $carryPics = Get-HarnessSummaryShots -Result $carrySnapshot.Result -ResultDir $carrySnapshot.Dir -Baseline $carrySnapshot.Prev
    # Drop the shot after it was compared so the same key is now only a carry-over.
    $carryPics.Items.Remove('scn-a/armed-0.png')
    [IO.File]::WriteAllBytes((Join-Path $carrySnapshot.Prev.Dir 'scn-a/armed-0.png'), $px5)
    $savedCarry = Update-HarnessSummaryBaseline $carrySnapshot.Root $carrySnapshot.Prev $carryPics -Picked @('scn-b')
    & $add 'update: carry-over reuses baseline bytes already read for comparison' $false (
        $savedCarry.Ok -and [Convert]::ToHexString([IO.File]::ReadAllBytes((Join-Path $carrySnapshot.Root "$($savedCarry.Generation)/scn-a/armed-0.png"))) -ceq [Convert]::ToHexString((& $png $base10)))
    # nothing to take
    $nothing = & $one1 (& $rowOf 'scn-a' 'PASS' 'fine' $null 'transport') 'PASS' (& $selOf @('scn-a'))
    $nPics = Get-HarnessSummaryShots -Result $nothing -ResultDir (Join-Path $work 'nowhere') -Baseline $null
    $nRoot = Join-Path $work 'up-nothing'
    $fresh = Update-HarnessSummaryBaseline -Root $nRoot -Previous (Resolve-HarnessSummaryBaseline $nRoot) -Shots $nPics -Picked @('scn-a')
    $noPublication = { param($BaselineRoot) -not (Test-Path -LiteralPath $BaselineRoot) -or @(Get-ChildItem -LiteralPath $BaselineRoot -Force | Where-Object Name -cne 'update.lock').Count -eq 0 }
    & $add 'update: no image to take leaves no pointer, generation or temporary artifact' $true (
        -not $fresh.Ok -and $fresh.Reason -clike '*no image to take*' -and (& $noPublication $nRoot))
    $carryOnly = & $mkUpdate 'carry'
    $cPics = Get-HarnessSummaryShots -Result (& $one1 (& $rowOf 'scn-a' 'PASS' 'fine' $null 'transport') 'PASS' (& $selOf @('scn-a'))) -ResultDir $carryOnly.Dir -Baseline $null
    $carried = Update-HarnessSummaryBaseline -Root $carryOnly.Root -Previous $carryOnly.Prev -Shots $cPics -Picked @('scn-a')
    & $add 'update: a run with no image still succeeds when there are images of other ids to carry over' $false ($carried.Ok -and (Test-Path -LiteralPath (Join-Path $carryOnly.Root "$($carried.Generation)/scn-c/x.png")) -and -not (Test-Path -LiteralPath (Join-Path $carryOnly.Root "$($carried.Generation)/scn-a")))
    $created = Join-Path $work 'up-created/deeper'
    $c = & $mkUpdate 'created'
    $first = Update-HarnessSummaryBaseline -Root $created -Previous ([pscustomobject]@{ Root = $created; Generation = $null; Dir = $null }) -Shots (Get-HarnessSummaryShots -Result $c.Result -ResultDir $c.Dir -Baseline $null) -Picked @('scn-a', 'scn-b')
    & $add 'update: a root that is not there is made (after the guards), and the first generation has this run''s images' $false ($first.Ok -and (Test-Path -LiteralPath (Join-Path $created "$($first.Generation)/scn-a/armed-0.png")) -and (Resolve-HarnessSummaryBaseline $created).Generation -ceq $first.Generation)
    $guardedRoot = Join-Path $gitRoot 'direct-update'
    $directShots = Get-HarnessSummaryShots -Result $c.Result -ResultDir $c.Dir
    $guardedUpdate = Update-HarnessSummaryBaseline $guardedRoot @{ Generation = $null } $directShots
    & $add 'update: calling the updater directly refuses a git tree before creating the root' $true (
        -not $guardedUpdate.Ok -and $guardedUpdate.Reason -clike $gitWord -and -not [IO.Directory]::Exists($guardedRoot))

    $newGitRoot = Join-Path $work 'git-after-create'
    $newGit = Join-Path $newGitRoot '.git'
    $gitAfterCreate = {
        param($Path)
        if ($Path -ceq $newGit -and [IO.Directory]::Exists($newGitRoot)) { return [IO.FileAttributes]::Directory }
        try { [IO.File]::GetAttributes($Path) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $null }
    }.GetNewClosure()
    $lateRefusal = Invoke-WithModuleStub 'Update-HarnessSummaryBaseline' 'Get-SummaryAttributes' $gitAfterCreate {
        Update-HarnessSummaryBaseline $newGitRoot @{ Generation = $null } $directShots
    }
    & $add 'update: a .git entry seen only after creating the root blocks the lock and publication' $true (
        -not $lateRefusal.Ok -and $lateRefusal.Reason -clike $gitWord -and [IO.Directory]::Exists($newGitRoot) -and
        @(Get-ChildItem -LiteralPath $newGitRoot -Force).Count -eq 0)

    $collisionRoot = Join-Path $work 'up-there'
    $there = Invoke-WithModuleStub 'Update-HarnessSummaryBaseline' 'Write-SummaryBaselineImage' {
        param($Path, $Image)
        $stage = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Path))
        $namedStage = [regex]::Match([IO.Path]::GetFileName($stage), '^\.(\d{8}-\d{6}-\d{3})\.[a-f0-9]{32}\.tmp$')
        if (-not $namedStage.Success) { throw 'the image was written outside the staging directory' }
        $parentDir = [IO.Path]::GetDirectoryName($stage)
        $occupied = [IO.Directory]::CreateDirectory((Join-Path $parentDir $namedStage.Groups[1].Value))
        [IO.File]::WriteAllText((Join-Path $occupied.FullName 'sentinel.txt'), 'other generation')
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
        [IO.File]::WriteAllBytes($Path, $Image.Bytes)
    } {
        Update-HarnessSummaryBaseline $collisionRoot (Resolve-HarnessSummaryBaseline $collisionRoot) (Get-HarnessSummaryShots -Result $c.Result -ResultDir $c.Dir)
    }
    $occupiedDirs = @(Get-ChildItem -LiteralPath $collisionRoot -Directory -Force)
    & $add 'update: a generation collision at publication leaves the other directory untouched and removes only the staged one' $true (
        -not $there.Ok -and $occupiedDirs.Count -eq 1 -and -not (Test-Path -LiteralPath (Join-Path $collisionRoot 'current.txt')) -and
        [IO.File]::ReadAllText((Join-Path $occupiedDirs[0].FullName 'sentinel.txt')) -ceq 'other generation')
    $waiting = & $mkUpdate 'locked'
    $waitingPics = Get-HarnessSummaryShots -Result $waiting.Result -ResultDir $waiting.Dir -Baseline $waiting.Prev
    $heldLock = [IO.File]::Open((Join-Path $waiting.Root 'update.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    try { $contended = Update-HarnessSummaryBaseline $waiting.Root $waiting.Prev $waitingPics } finally { $heldLock.Dispose() }
    & $add 'update: an exclusive lock is retried for up to 10 seconds and a contending update publishes nothing' $true (
        -not $contended.Ok -and $contended.Reason -ceq 'another baseline update is running' -and $elapsed.ElapsedMilliseconds -ge 9900 -and
        @(Get-ChildItem -LiteralPath $waiting.Root -Directory -Force).Count -eq 1)
    $summaryModule = (Get-Command Update-HarnessSummaryBaseline).Module
    $shareLock = & $summaryModule { param($LockRoot) Open-SummaryBaselineLock $LockRoot } $waiting.Root
    try {
        $readable = @(foreach ($share in (0..7 + 16..23)) {
            try {
                $reader = [IO.File]::Open((Join-Path $waiting.Root 'update.lock'), 'Open', 'Read', [IO.FileShare]$share)
                try { $share } finally { $reader.Dispose() }
            } catch [IO.IOException] {
                if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -ne 32) { $share }
            }
        })
        & $add 'update: the held baseline lock denies a reader under every sharing mode' $false ($readable.Count -eq 0)
    } finally { $shareLock.Dispose() }

    if (-not ('HarnessAcceptanceLockRelease' -as [type])) {
        Add-Type -TypeDefinition @'
using System.IO;
using System.Threading;

public static class HarnessAcceptanceLockRelease
{
    public static Timer AfterTwoSeconds(FileStream stream)
    {
        return new Timer(_ => stream.Dispose(), null, 2000, Timeout.Infinite);
    }
}
'@
    }
    $release = & $mkUpdate 'lock-then-release'
    $releasePics = Get-HarnessSummaryShots -Result $release.Result -ResultDir $release.Dir -Baseline $release.Prev
    $releaseLock = [IO.File]::Open((Join-Path $release.Root 'update.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
    $releaseTimer = $null
    try {
        $releaseElapsed = [Diagnostics.Stopwatch]::StartNew()
        $releaseTimer = [HarnessAcceptanceLockRelease]::AfterTwoSeconds($releaseLock)
        $retried = Update-HarnessSummaryBaseline $release.Root $release.Prev $releasePics -Picked @('scn-a', 'scn-b')
        $releaseElapsed.Stop()
    } finally {
        if ($releaseTimer) { $null = $releaseTimer.DisposeAsync().AsTask().GetAwaiter().GetResult() }
        $releaseLock.Dispose()
    }
    & $add 'update: a contender succeeds when the held lock is released after two seconds' $false (
        $retried.Ok -and $releaseElapsed.ElapsedMilliseconds -lt 15000 -and
        (Resolve-HarnessSummaryBaseline $release.Root).Generation -ceq $retried.Generation)

    foreach ($lockKind in 'Directory', 'Junction') {
        $blockedLockRoot = Join-Path $work "lock-$lockKind"
        $null = [IO.Directory]::CreateDirectory($blockedLockRoot)
        $blockedLockPath = Join-Path $blockedLockRoot 'update.lock'
        $lockArgs = @{ ItemType = $lockKind; Path = $blockedLockPath }
        if ($lockKind -ceq 'Junction') { $lockArgs.Target = $target }
        $null = New-Item @lockArgs
        try {
            $badLock = Update-HarnessSummaryBaseline $blockedLockRoot @{ Generation = $null } $directShots
            & $add "update: an update.lock $lockKind reports that the lock is not a plain file and publishes nothing" $true (
                -not $badLock.Ok -and $badLock.Reason -ceq 'update.lock is not a plain file' -and
                (& $noPublication $blockedLockRoot) -and @(Get-ChildItem -LiteralPath $target -Force).Count -eq 0)
        } finally { [IO.Directory]::Delete($blockedLockPath) }
    }

    $waitingPointer = Join-Path $waiting.Root 'current.txt'
    $null = [IO.Directory]::CreateDirectory((Join-Path $waiting.Root 'g1'))
    [IO.File]::WriteAllText($waitingPointer, "g1`n")
    $stale = Update-HarnessSummaryBaseline $waiting.Root $waiting.Prev $waitingPics
    & $add 'update: a stale comparison cannot move a newer baseline pointer' $true (
        -not $stale.Ok -and $stale.Reason -ceq 'the baseline changed while this report ran; run the report again' -and
        [IO.File]::ReadAllText($waitingPointer) -ceq "g1`n" -and @(Get-ChildItem -LiteralPath $waiting.Root -Directory -Force).Count -eq 2)
    $oldWaiting = Resolve-HarnessSummaryBaseline $waiting.Root
    $heldPointer = [IO.File]::Open($waitingPointer, 'Open', 'Read', 'Read')
    try { $unpublished = Update-HarnessSummaryBaseline $waiting.Root $oldWaiting $waitingPics } finally { $heldPointer.Dispose() }
    & $add 'update: when the pointer move fails, the moved generation and temporary artifacts are removed' $true (
        -not $unpublished.Ok -and [IO.File]::ReadAllText($waitingPointer) -ceq "g1`n" -and
        @(Get-ChildItem -LiteralPath $waiting.Root -Directory -Force).Count -eq 2 -and
        @(Get-ChildItem -LiteralPath $waiting.Root -Force | Where-Object Name -like '*.tmp').Count -eq 0)
    $linked = & $mkUpdate 'link'
    $linkTarget = Join-Path $work 'link-target'; $null = New-Item -ItemType Directory -Force -Path $linkTarget
    $null = New-Item -ItemType Junction -Path (Join-Path $linked.Root 'g0/scn-d') -Target $linkTarget
    try {
        $viaLinkUp = Update-HarnessSummaryBaseline -Root $linked.Root -Previous $linked.Prev -Shots (Get-HarnessSummaryShots -Result $linked.Result -ResultDir $linked.Dir -Baseline $null) -Picked @('scn-a', 'scn-b')
        & $add 'update: a link in the previous generation fails the update and is never followed' $true (-not $viaLinkUp.Ok -and $viaLinkUp.Reason -clike '*holds a link*' -and @(Get-ChildItem -LiteralPath $linked.Root -Directory).Count -eq 1)
    } finally { [IO.Directory]::Delete((Join-Path $linked.Root 'g0/scn-d')) }

    # --- the options of report.ps1
    $resultFile = Join-Path $work 'opts-result.json'; [IO.File]::WriteAllText($resultFile, (ConvertTo-HarnessJsonText -Value (& $one1 (& $rowOf 'a'))))
    $optOf = { param($Extra = @{}) ConvertTo-HarnessSummaryOptions (@{ Result = $resultFile } + $Extra) }
    $defaults = & $optOf
    & $add 'options: the defaults are 40 lines, threshold 5, tolerance 24, no baseline, no -Out' $false ($defaults.Result -ceq $resultFile -and $defaults.MaxLines -eq 40 -and $defaults.Threshold -eq 5.0 -and $defaults.Tolerance -eq 24 -and $null -eq $defaults.Baseline -and $null -eq $defaults.Out -and -not $defaults.Update -and @($defaults.Expect).Count -eq 0)
    $badOpts = @(
        @{ L = 'no -Result'; B = @{}; Drop = 'Result'; W = '*-Result is required*' }
        @{ L = 'an empty -Result'; B = @{ Result = ' ' }; W = '*-Result needs a value*' }
        @{ L = '-MaxLines 9'; B = @{ MaxLines = '9' }; W = '*-MaxLines*10 to 1000*' }
        @{ L = '-MaxLines 1001'; B = @{ MaxLines = '1001' }; W = '*-MaxLines*10 to 1000*' }
        @{ L = '-MaxLines ten'; B = @{ MaxLines = 'ten' }; W = '*-MaxLines*' }
        @{ L = '-MaxLines 10.5'; B = @{ MaxLines = '10.5' }; W = '*-MaxLines*' }
        @{ L = '-Threshold 100.5'; B = @{ Threshold = '100.5' }; W = '*-Threshold*0 to 100*' }
        @{ L = '-Threshold -1'; B = @{ Threshold = '-1' }; W = '*-Threshold*' }
        @{ L = '-Threshold 5,5'; B = @{ Threshold = '5,5' }; W = '*-Threshold*' }
        @{ L = '-Tolerance 256'; B = @{ Tolerance = '256' }; W = '*-Tolerance*0 to 255*' }
        @{ L = '-Tolerance 1.5'; B = @{ Tolerance = '1.5' }; W = '*-Tolerance*' }
        @{ L = '-Expect with an id that is no id'; B = @{ Expect = 'ok,Not Ok' }; W = "*-Expect: 'Not'*" }
        @{ L = '-Expect with an upper case id'; B = @{ Expect = 'Upper' }; W = '*-Expect*Upper*' }
        @{ L = '-Expect with an id of 61 characters'; B = @{ Expect = ('a' * 61) }; W = '*-Expect*' }
        @{ L = '-Expect with only separators'; B = @{ Expect = ' , ' }; W = '*-Expect needs a value*' }
        @{ L = '-UpdateBaseline without -Baseline'; B = @{ UpdateBaseline = $true }; W = '*-UpdateBaseline needs -Baseline*' }
        @{ L = 'an option report.ps1 does not have'; B = @{ Unexpected = @('-Bogus', '5') }; W = '*unexpected argument: -Bogus*' }
        @{ L = 'a stray value'; B = @{ Unexpected = @('stray.json') }; W = '*unexpected argument: stray.json*' }
        @{ L = '-Out that is a directory'; B = @{ Out = $work }; W = '*-Out is a directory*' }
        @{ L = '-Out in a directory that is not there'; B = @{ Out = (Join-Path $work 'no/such/dir/out.md') }; W = '*-Out: the directory it would be in does not exist*' }
        @{ L = '-Out without a Markdown extension'; B = @{ Out = $resultFile }; W = '*-Out must end in .md*' }
        @{ L = '-Out inside -Baseline'; B = @{ Out = (Join-Path $work 'nested.md'); Baseline = $work }; W = '*-Out must be outside -Baseline*' }
        @{ L = '-Threshold with an exponent'; B = @{ Threshold = '1e1' }; W = '*-Threshold*' }
        @{ L = '-Threshold with a sign'; B = @{ Threshold = '+5' }; W = '*-Threshold*' }
        @{ L = '-Threshold just above 100'; B = @{ Threshold = '100.00000000000000000001' }; W = '*-Threshold*' }
        @{ L = '-Tolerance with an exponent'; B = @{ Tolerance = '1e1' }; W = '*-Tolerance*' }
        @{ L = '-Tolerance with a sign'; B = @{ Tolerance = '+24' }; W = '*-Tolerance*' }
    )
    foreach ($culprit in $badOpts) {
        $bound = @{ Result = $resultFile }
        foreach ($name in @($culprit.B.get_Keys())) { $bound[$name] = $culprit.B[$name] }
        if ($culprit.ContainsKey('Drop')) { $bound.Remove($culprit.Drop) }
        & $add "options: $($culprit.L) is a usage error" $true (Test-Usage { $null = ConvertTo-HarnessSummaryOptions $bound } $culprit.W)
    }
    & $add 'options: -Result is required, with the others given or not' $true (Test-Usage { $null = ConvertTo-HarnessSummaryOptions @{ MaxLines = '20' } } '*-Result is required*')
    $goodOpts = & $optOf @{ MaxLines = '10'; Threshold = '0'; Tolerance = '0'; Expect = 'a, b c,a'; Out = (Join-Path $work 'new-out.md'); Baseline = (Join-Path $work 'some-baseline'); UpdateBaseline = $true }
    & $add 'options: the edges are fine (10 lines, threshold 0, tolerance 0, 60-character id), -Expect splits on commas and blanks, and a full path is made of each path' $false (
        $goodOpts.MaxLines -eq 10 -and $goodOpts.Threshold -eq 0.0 -and $goodOpts.Tolerance -eq 0 -and (@($goodOpts.Expect) -join ',') -ceq 'a,b,c' -and $goodOpts.Update -and $goodOpts.Out -ceq (Join-Path $work 'new-out.md') -and
        (& $optOf @{ MaxLines = '1000'; Threshold = '100'; Tolerance = '255'; Expect = ('a' * 60) }).Threshold -eq 100.0)
    & $add 'options: threshold accepts a leading dot, a trailing dot and more than six decimal places; tolerance accepts leading zeros' $false (
        (& $optOf @{ Threshold = '.5' }).Threshold -eq 0.5 -and (& $optOf @{ Threshold = '5.' }).Threshold -eq 5 -and
        (& $optOf @{ Threshold = '5.0000001'; Tolerance = '000255'; Out = (Join-Path $work 'report.MD') }).Threshold -eq 5.0000001 -and
        (& $optOf @{ Tolerance = '000255' }).Tolerance -eq 255)
    $rawConfig = ConvertFrom-HarnessJson ([IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/fixtures/config.json')))
    $badScenarioId = 'a' * 61
    $rawConfig['scenarios'][0]['id'] = $badScenarioId
    $validatorProblems = (Test-HarnessConfigData -Raw $rawConfig).Problems
    & $add 'options: -Expect rejects a scenario id rejected by the configuration validator' $true (
        @($validatorProblems -clike "config.scenarios*'$badScenarioId'*does not match*").Count -gt 0 -and
        (Test-Usage { $null = & $optOf @{ Expect = $badScenarioId } } '*-Expect*not a scenario id*'))
    Push-Location $work
    try { $relative = & $optOf @{ Out = 'rel-out.md'; Baseline = 'rel-base' } } finally { Pop-Location }
    & $add 'options: a relative path is taken from the current directory' $false ([string]::Equals($relative.Out, (Join-Path $work 'rel-out.md'), [StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($relative.Baseline, (Join-Path $work 'rel-base'), [StringComparison]::OrdinalIgnoreCase))
    $badPath = Test-Usage { $null = ConvertTo-HarnessSummaryOptions @{ Result = "bad`0path" } } '*-Result*'
    & $add 'options: a path that is not a path is a usage error' $true $badPath
    & $add 'options: -Out inside the default REAPER resource directory is refused, naming -Out, and nothing is written there' $true (
        (Test-Refused { $null = Invoke-HarnessSummary -Bound @{ Result = $resultFile; Out = (Join-Path $defaultDir 'report.md') } } '*-Out is the default REAPER resource directory*never touched*') -and -not (Test-Path -LiteralPath (Join-Path $defaultDir 'report.md')))

    # --- what report.ps1 does, without a process: Invoke-HarnessSummary with its console text caught
    $script:AcceptanceSaid = [Collections.Generic.List[string]]::new()
    $runReport = {
        param($AskedFor)
        $script:AcceptanceSaid.Clear()
        $exitNum = Invoke-WithModuleStub 'Invoke-HarnessSummary' 'Write-SummaryText' { param([string]$Shown) $script:AcceptanceSaid.Add($Shown) } { Invoke-HarnessSummary -Bound $AskedFor }
        [pscustomobject]@{ Code = $exitNum; Text = ($script:AcceptanceSaid -join '') }
    }
    $invDir = Join-Path $work 'invoke'
    $null = New-Item -ItemType Directory -Force -Path $invDir
    $fileOf = { param([string]$FileLeaf, $Doc) $to = Join-Path $invDir $FileLeaf; [IO.File]::WriteAllText($to, (ConvertTo-HarnessJsonText -Value $Doc), [Text.UTF8Encoding]::new($false)); $to }
    $okFile = & $fileOf 'ok.json' (& $one1 (& $rowOf 'a'))
    $failFile = & $fileOf 'fail.json' (& $one1 (& $rowOf 'a' 'FAIL' 'broke') 'FAIL')
    $incFile = & $fileOf 'inc.json' (& $one1 (& $rowOf 'a' 'INCOMPLETE' 'no evidence') 'INCOMPLETE')
    $skipFile = & $fileOf 'skip.json' $skipped
    $brokeFile = & $fileOf 'broke.json' $broke
    $missingFile = & $fileOf 'missing.json' $partial
    $codes = @($okFile, $failFile, $incFile, $skipFile, $brokeFile, $missingFile | ForEach-Object { (& $runReport @{ Result = $_ }).Code })
    & $add "report.ps1: the exit code of PASS, FAIL, INCOMPLETE, SKIPPED, an error of the run and a scenario with no row is 0, 1, 2, 3, 2, 2 ($($codes -join ','))" $true ([string]::Equals(($codes -join ','), '0,1,2,3,2,2', [StringComparison]::Ordinal))
    $withExpect = & $runReport @{ Result = $okFile; Expect = 'a, zz' }
    & $add 'report.ps1: -Expect names an id the result has no row of: INCOMPLETE, exit 2, and the line says so' $true ($withExpect.Code -eq 2 -and $withExpect.Text -clike '*- zz INCOMPLETE: no result row (run 1)*' -and (& $runReport @{ Result = $okFile; Expect = 'a' }).Code -eq 0)
    $plain = & $runReport @{ Result = $failFile }
    & $add 'report.ps1: the report goes to the console as LF lines with one at the end, and says the problem' $false (
        $plain.Text -clike "# reaper-harness FAIL $dot demo $dot build b1`n*" -and $plain.Text -cnotmatch "`r" -and $plain.Text.EndsWith("`n") -and -not $plain.Text.EndsWith("`n`n") -and $plain.Text -clike "*## Not passed (1)`n- a FAIL: broke`n")
    $before = (Get-FileHash -LiteralPath $failFile -Algorithm SHA256).Hash
    $outFile = Join-Path $invDir 'report.md'
    $written = & $runReport @{ Result = $failFile; Out = $outFile }
    $reportBytes = [IO.File]::ReadAllBytes($outFile)
    & $add 'report.ps1: -Out has the same report as UTF-8 with no BOM and LF; the console gets the first line and the exit code only' $false (
        $reportBytes.Length -gt 3 -and $reportBytes[0] -ne 0xEF -and $reportBytes -notcontains [byte]13 -and $reportBytes[-1] -eq 10 -and [Text.Encoding]::UTF8.GetString($reportBytes) -ceq $plain.Text -and
        $written.Text -ceq "# reaper-harness FAIL $dot demo $dot build b1 (exit 1)`n" -and $written.Code -eq 1)
    $second = & $runReport @{ Result = $okFile; Out = $outFile }
    & $add 'report.ps1: -Out replaces an earlier file, leaves no temporary file, and the result file is never changed' $false (
        [IO.File]::ReadAllText($outFile) -clike "# reaper-harness PASS*" -and $second.Code -eq 0 -and @(Get-ChildItem -LiteralPath $invDir -File | Where-Object { $_.Name -clike '*.tmp' }).Count -eq 0 -and (Get-FileHash -LiteralPath $failFile -Algorithm SHA256).Hash -ceq $before)
    $wideTitle = & $one1 (& $rowOf 'a' 'FAIL' 'broke') 'FAIL'
    $titleWithEmptyConfig = "# reaper-harness FAIL $dot  $dot build b1"
    $wideTitle.config = 'c' * (298 - $titleWithEmptyConfig.Length)
    $wideOut = Join-Path $invDir 'long-title.md'
    $wideReport = & $runReport @{ Result = (& $fileOf 'long-title.json' $wideTitle); Out = $wideOut }
    $consoleTitle = $wideReport.Text.TrimEnd("`n")
    & $add 'report.ps1: the -Out console title fits 300 characters including its exit suffix' $false (
        $wideReport.Code -eq 1 -and ([IO.File]::ReadLines($wideOut) | Select-Object -First 1).Length -eq 298 -and
        $consoleTitle.Length -le 300 -and $consoleTitle -cnotmatch '[\r\n]' -and
        $consoleTitle.EndsWith(' (exit 1)', [StringComparison]::Ordinal))

    $sameOutput = & $fileOf 'x.md' (& $one1 (& $rowOf 'a'))
    $sameOutputHash = (Get-FileHash -LiteralPath $sameOutput).Hash
    & $add 'report.ps1: using the same Markdown file for -Result and -Out is a usage error' $true (
        (Test-Usage { $null = & $runReport @{ Result = $sameOutput; Out = $sameOutput } } '*-Out is the result file itself*') -and
        (Get-FileHash -LiteralPath $sameOutput).Hash -ceq $sameOutputHash)

    $unreadableOut = Join-Path $invDir 'unreadable-out.md'
    foreach ($parentOption in '-Out', '-Result') {
        $guardArgs = @{ Result = $okFile }
        if ($parentOption -ceq '-Out') { $guardArgs.Out = $unreadableOut }
        & $add "report.ps1: an unreadable volume path for the $parentOption parent is a refusal (exit 64)" $true (
            Invoke-WithModuleStub 'Invoke-HarnessSummary' 'Get-SummaryFinalPath' { $null } {
                (Test-Refused { $null = & $runReport $guardArgs } "*$parentOption cannot be proven to be outside the default REAPER resource directory*") -and
                -not [IO.File]::Exists($unreadableOut)
            })
    }

    $notes = @(
        @{ L = 'a file that is not there'; F = (Join-Path $invDir 'nope.json'); W = '*-Result must be an existing file*' }
        @{ L = 'a directory'; F = $invDir; W = '*-Result must be an existing file*' }
        @{ L = 'text that is not JSON'; F = (& { $to = Join-Path $invDir 'text.json'; [IO.File]::WriteAllText($to, 'this is not json'); $to }); W = '*-Result is not valid JSON*' }
        @{ L = 'bytes that are not UTF-8'; F = (& { $to = Join-Path $invDir 'latin.json'; [IO.File]::WriteAllBytes($to, [byte[]]@(123, 34, 97, 34, 58, 34, 233, 34, 125)); $to }); W = '*-Result is not valid JSON*' }
        @{ L = 'JSON of another tool'; F = (& $fileOf 'other.json' ([ordered]@{ schema = 1; tool = 'something-else'; runs = @() })); W = '*not a result file of reaper-harness*' }
        @{ L = 'JSON of another schema'; F = (& $fileOf 'schema2.json' ([ordered]@{ schema = 2; tool = 'reaper-harness'; runs = @() })); W = '*not a result file of reaper-harness*' }
        @{ L = 'a result of the LUNA preview'; F = (& $fileOf 'luna.json' ([ordered]@{ schema = 'luna-preview-1'; toolVersion = '0'; verdict = 'PASS'; exitCode = 0; rows = @() })); W = '*not a result file of reaper-harness*' }
        @{ L = 'a listing'; F = (& { $tweaked = & $one1 (& $rowOf 'a'); $tweaked.listing = [ordered]@{ scenarios = @() }; & $fileOf 'listing.json' $tweaked }); W = '*is a listing*' }
        @{ L = 'a result with a row that has no id'; F = (& { $tweaked = & $one1 (& $rowOf 'a'); $tweaked.runs[0].scenarios[0].Remove('id'); & $fileOf 'noid.json' $tweaked }); W = '*no readable runs*' }
        @{ L = 'a marker with a culturally ignorable character'; F = (& { $tweaked = & $one1 (& $rowOf 'a'); $tweaked.tool = "reaper$([char]0x00AD)-harness"; & $fileOf 'marker.json' $tweaked }); W = '*not a result file of reaper-harness*' }
    )
    foreach ($note in $notes) { & $add "report.ps1: $($note.L) as -Result is a usage error" $true (Test-Usage { $null = & $runReport @{ Result = $note.F } } $note.W) }
    $evidenceCases = @(
        @{ Name = 'no runs'; Edit = { param($d) $d.Remove('runs') }; Line = '- the result has no round' }
        @{ Name = 'runs is a dictionary'; Edit = { param($d) $d.runs = @{ index = 1 } }; Line = '- the result has no round' }
        @{ Name = 'runs is empty'; Edit = { param($d) $d.runs = @() }; Line = '- the result has no round' }
        @{ Name = 'selection is null'; Edit = { param($d) $d.selection = $null }; Line = '- selection in the result is malformed' }
        @{ Name = 'scenarios is a string'; Edit = { param($d) $d.selection.scenarios = 'a' }; Line = '- selection in the result is malformed' }
        @{ Name = 'scenarios contains a non-string'; Edit = { param($d) $d.selection.scenarios = @('absent', 12) }; Line = '- selection in the result is malformed' }
        @{ Name = 'repeat is not an integer'; Edit = { param($d) $d.selection.repeat = '1' }; Line = '- selection in the result is malformed' }
        @{ Name = 'repeat is zero'; Edit = { param($d) $d.selection.repeat = 0 }; Line = '- selection in the result is malformed' }
        @{ Name = 'repeat exceeds the cap'; Edit = { param($d) $d.selection.repeat = 1001; $d.selection.scenarios = @() }; Line = '- rounds above 1000 were not checked' }
        @{ Name = 'duplicate index'; Edit = { param($d) $d.runs += @((& $roundOf 1 @((& $rowOf 'a')))) }; Line = '- round numbering in the result is broken' }
        @{ Name = 'missing index'; Edit = { param($d) $d.runs[0].Remove('index') }; Line = '- round numbering in the result is broken' }
        @{ Name = 'string index'; Edit = { param($d) $d.runs[0].index = '1' }; Line = '- round numbering in the result is broken' }
        @{ Name = 'out of range index'; Edit = { param($d) $d.runs[0].index = 2 }; Line = '- round numbering in the result is broken' }
        @{ Name = 'non-string error'; Edit = { param($d) $d.error = $false }; Line = '- error: (not readable)' }
        @{ Name = 'empty array error'; Edit = { param($d) $d.error = @() }; Line = '- error: (not readable)' }
        @{ Name = 'empty string error'; Edit = { param($d) $d.error = '' }; Line = $null }
    )
    $evidenceNo = 0
    foreach ($badEvidence in $evidenceCases) {
        $evidenceDoc = & $one1 (& $rowOf 'a') 'PASS' (& $selOf @())
        & $badEvidence.Edit $evidenceDoc
        $observed = & $runReport @{ Result = (& $fileOf "evidence-$evidenceNo.json" $evidenceDoc) }
        $evidenceNo++
        & $add "report.ps1: evidence when $($badEvidence.Name)" ([bool]$badEvidence.Line) (
            $badEvidence.Line ? ($observed.Code -eq 2 -and ($observed.Text -split "`n") -ccontains $badEvidence.Line -and $observed.Text -cnotlike '*no result row*') : ($observed.Code -eq 0 -and $observed.Text -cnotlike '*error:*'))
    }
    $badSelection = & $one1 (& $rowOf 'a') 'PASS' (& $selOf @('absent'))
    $badSelection.selection.repeat = -1
    & $add 'report: a malformed selection falls back to picking the ids with rows for carry-over' $true (
        ((& $reduce $badSelection).Picked -join ',') -ceq 'a')
    $brokenOrder = & $resultOf @(
        (& $roundOf 1 @((& $rowOf 'a')))
        (& $roundOf 1 @((& $rowOf 'a' 'FAIL' 'second array entry')))
    ) (& $selOf @('a') 2)
    $orderReport = & $runReport @{ Result = (& $fileOf 'broken-order.json' $brokenOrder) }
    & $add 'report: broken round numbering leaves rows in array order and FAIL still wins' $true (
        $orderReport.Code -eq 1 -and $orderReport.Text -clike '*- a FAIL (run 2 of 2): second array entry*' -and
        $orderReport.Text -clike '*- round numbering in the result is broken*')
    $withBom = Join-Path $invDir 'bom.json'; [IO.File]::WriteAllBytes($withBom, [byte[]]@(239, 187, 191) + [IO.File]::ReadAllBytes($okFile))
    & $add 'report.ps1: a result file with a BOM is read' $false ((& $runReport @{ Result = $withBom }).Code -eq 0)
    $locked = [IO.File]::Open($okFile, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { $lockedCode = try { (& $runReport @{ Result = $okFile }).Code } catch { $_.Exception.Message -like 'USAGE:*' ? 'usage' : 'unexpected' } } finally { $locked.Dispose() }
    & $add 'report.ps1: a result file that is locked is no usage error: it is thrown as it is, and report.ps1 turns it into exit 2' $true ($lockedCode -eq 'unexpected')
    # screenshots and the baseline through the whole run
    $sceneDir = Join-Path $invDir 'scene'
    $scene = & $shotResult $sceneDir @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, (& $png $base10)) })
    $sceneFile = Join-Path $sceneDir 'result.json'; [IO.File]::WriteAllText($sceneFile, (ConvertTo-HarnessJsonText -Value $scene), [Text.UTF8Encoding]::new($false))
    $changedDir = Join-Path $invDir 'scene-changed'
    $moved = & $shotResult $changedDir @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, $imgNew) })
    $changedFile = Join-Path $changedDir 'result.json'; [IO.File]::WriteAllText($changedFile, (ConvertTo-HarnessJsonText -Value $moved), [Text.UTF8Encoding]::new($false))
    $roundReadFile = Join-Path $edgeRoundsHome 'read-once.json'
    [IO.File]::WriteAllText($roundReadFile, (ConvertTo-HarnessJsonText -Value $edgeRounds))
    $readCounts = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::OrdinalIgnoreCase)
    $originalImageRead = & $summaryModule { (Get-Item function:Read-SummaryImageBytes).ScriptBlock }
    $countImageRead = {
        param($Path)
        $fullImage = [IO.Path]::GetFullPath($Path)
        if (-not $readCounts.ContainsKey($fullImage)) { $readCounts.Add($fullImage, 0) }
        $readCounts[$fullImage]++
        & $originalImageRead $Path
    }.GetNewClosure()
    $readReport = Invoke-WithModuleStub 'Invoke-HarnessSummary' 'Read-SummaryImageBytes' $countImageRead {
        & $runReport @{ Result = $roundReadFile; Baseline = $bl.Root; Threshold = '4' }
    }
    $expectedReads = @(
        (Join-Path $bl.Dir 'scn-a/armed-0.png')
        (Join-Path $edgeRoundsHome 'renders/20261101-091244/run1/scn-a.shots/armed-0.png')
        (Join-Path $edgeRoundsHome 'renders/20261101-091244/run2/scn-a.shots/armed-0.png')
    )
    & $add 'screenshots: a report reads each shot and its shared baseline image exactly once' $false (
        $readReport.Code -eq 0 -and $readReport.Text -clike '*1 compared with baseline g1, 1 changed over 4%*rounds differ*' -and
        $readCounts.Count -eq $expectedReads.Count -and
        @($expectedReads | Where-Object {
            $fullImage = [IO.Path]::GetFullPath($_)
            $readCounts.ContainsKey($fullImage) -and $readCounts[$fullImage] -eq 1
        }).Count -eq $expectedReads.Count)

    # Even with a name check removed, these fixtures must never open a Windows device.
    $avoidDevice = {
        param($Path)
        if ([IO.Path]::GetFileName($Path) -cin 'con', 'nul.x', 'nul.png', 'com1.png') { return $null }
        try { [IO.File]::GetAttributes($Path) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $null }
    }
    $badNames = @(
        @{ Id = '..'; Leaf = 'armed-0.png' }
        @{ Id = 'a.'; Leaf = 'armed-0.png' }
        @{ Id = 'a b'; Leaf = 'armed-0.png' }
        @{ Id = 'con'; Leaf = 'armed-0.png'; NoSource = $true }
        @{ Id = 'nul.x'; Leaf = 'armed-0.png'; NoSource = $true }
        @{ Id = 'scn-a'; Leaf = 'nul.png' }
        @{ Id = 'scn-a'; Leaf = 'com1.png' }
    )
    for ($badNameIndex = 0; $badNameIndex -lt $badNames.Count; $badNameIndex++) {
        $badName = $badNames[$badNameIndex]
        $badNameHome = Join-Path $work "unsafe-shot-$badNameIndex"
        $badNameResultDir = Join-Path $badNameHome 'result'
        $badNameDoc = & $shotResult $badNameResultDir @(@{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, (& $png $base10)) })
        $badNameRow = $badNameDoc.runs[0].scenarios[0]
        $badNameRow.id = $badName.Id
        $badNameDoc.selection.scenarios = @($badName.Id)
        $badNameShot = $badNameRow.facts.states[0].shots[0]
        if ($badName['NoSource']) { [IO.File]::Delete((Join-Path $badNameResultDir $badNameShot.path)) }
        $badNameShot.path = "renders/20261101-091244/run1/scn-a.shots/$($badName.Leaf)"
        $badNameFile = Join-Path $badNameResultDir 'result.json'
        [IO.File]::WriteAllText($badNameFile, (ConvertTo-HarnessJsonText -Value $badNameDoc))
        $badNameRoot = Join-Path $badNameHome 'baseline'
        $null = [IO.Directory]::CreateDirectory((Join-Path $badNameRoot 'g0'))
        $badNamePointer = Join-Path $badNameRoot 'current.txt'
        [IO.File]::WriteAllText($badNamePointer, "g0`n")
        $beforeBadName = & $treeOf $badNameHome
        $beforeBadNameDirs = @(Get-ChildItem -LiteralPath $badNameHome -Directory -Recurse -Force).Count
        $badNameReport = Invoke-WithModuleStub 'Invoke-HarnessSummary' 'Get-SummaryAttributes' $avoidDevice {
            & $runReport @{ Result = $badNameFile; Baseline = $badNameRoot; UpdateBaseline = $true }
        }
        & $add "screenshots: id '$($badName.Id)' and leaf '$($badName.Leaf)' give an unusable path and publish nothing" $true (
            $badNameReport.Code -eq 2 -and $badNameReport.Text -clike '*- baseline update FAILED:*has no usable image (unusable path in the result)*' -and
            ($badNameReport.Text -split "`n") -ccontains "- ``$($badName.Id)/?`` $dot unusable path in the result" -and
            (& $treeOf $badNameHome) -ceq $beforeBadName -and
            @(Get-ChildItem -LiteralPath $badNameHome -Directory -Recurse -Force).Count -eq $beforeBadNameDirs -and
            @(Get-ChildItem -LiteralPath $badNameRoot -Force | Where-Object Name -cne 'update.lock').Count -eq 2 -and
            [IO.File]::ReadAllText($badNamePointer) -ceq "g0`n")
    }

    $bothSources = & $mkUpdate 'same-destination'
    $bothShots = & $shotResult $bothSources.Dir @(
        @{ Id = 'scn-a'; Name = 'armed-0.png'; Images = @(, $imgNew) }
        @{ Id = 'scn-c'; Name = 'x.png'; Images = @(, $px5) }
    )
    $bothShots.selection.scenarios = @('scn-a')
    $bothSourcesFile = Join-Path $bothSources.Dir 'result.json'
    [IO.File]::WriteAllText($bothSourcesFile, (ConvertTo-HarnessJsonText -Value $bothShots))
    $bothBefore = & $treeOf $bothSources.Root
    $bothUpdate = & $runReport @{ Result = $bothSourcesFile; Baseline = $bothSources.Root; UpdateBaseline = $true }
    & $add 'update: a shot and a carried-over image with the same destination block publication' $true (
        $bothUpdate.Code -eq 2 -and $bothUpdate.Text -clike '*baseline update FAILED: two baseline images have the same destination*' -and
        (& $treeOf $bothSources.Root) -ceq $bothBefore -and
        @(Get-ChildItem -LiteralPath $bothSources.Root -Force | Where-Object Name -cne 'update.lock').Count -eq 2 -and
        (Resolve-HarnessSummaryBaseline $bothSources.Root).Generation -ceq 'g0')

    $guardLink = & $rootOf 'update-link'
    $null = New-Item -ItemType Junction -Path $guardLink -Target $target
    try {
        $gitUpdate = Join-Path $gitRoot 'no-update'; $defaultUpdate = Join-Path $defaultDir 'no-update'
        & $add 'baseline guard: real updates to a git tree, a junction and the fake default directory create nothing' $true (
            (Test-Refused { $null = & $runReport @{ Result = $sceneFile; Baseline = $gitUpdate; UpdateBaseline = $true } } $gitWord) -and
            (Test-Refused { $null = & $runReport @{ Result = $sceneFile; Baseline = $guardLink; UpdateBaseline = $true } } '*-Baseline is a link or junction*') -and
            (Test-Refused { $null = & $runReport @{ Result = $sceneFile; Baseline = $defaultUpdate; UpdateBaseline = $true } } $defaultWord) -and
            -not (Test-Path -LiteralPath $gitUpdate) -and -not (Test-Path -LiteralPath $defaultUpdate) -and
            @(Get-ChildItem -LiteralPath $target -Force).Count -eq 0)
    } finally { [IO.Directory]::Delete($guardLink) }
    & $add 'report.ps1: a result inside the fake default directory is refused, even before checking whether the file exists' $true (
        Test-Refused { $null = & $runReport @{ Result = (Join-Path $defaultDir 'result.json') } } '*-Result is the default REAPER resource directory*')
    $defaultResultDir = Join-Path $defaultDir 'result-alias-target'
    $null = [IO.Directory]::CreateDirectory($defaultResultDir)
    [IO.File]::Copy($okFile, (Join-Path $defaultResultDir 'result.json'))
    $resultAlias = Join-Path $work 'result-alias'
    $null = New-Item -ItemType Junction -Path $resultAlias -Target $defaultResultDir
    try {
        $aliasResult = Join-Path $resultAlias 'result.json'
        # The shared guard also resolves the original parent. Let it through so the explicit real-parent guard is reached.
        $originalParentGuard = & $summaryModule { (Get-Item function:Assert-SummaryResultParent).ScriptBlock }
        $skipAliasParent = {
            param($ParentPath, $OptionName)
            if ($ParentPath -cne $resultAlias) { & $originalParentGuard $ParentPath $OptionName }
        }.GetNewClosure()
        & $add 'report.ps1: the resolved parent of a junction result is refused inside the fake default directory' $true (
            Invoke-WithModuleStub 'Read-HarnessSummaryResult' 'Assert-SummaryResultParent' $skipAliasParent {
                Test-Refused { $null = & $runReport @{ Result = $aliasResult } } '*-Result is the default REAPER resource directory*'
            })
        & $add 'report.ps1: the resolved file of a junction result is refused inside the fake default directory' $true (
            Invoke-WithModuleStub 'Read-HarnessSummaryResult' 'Assert-SummaryResultParent' { } {
                Test-Refused { $null = & $runReport @{ Result = $aliasResult } } '*-Result points into the default REAPER resource directory*'
            })
    } finally {
        [IO.Directory]::Delete($resultAlias)
        [IO.File]::Delete((Join-Path $defaultResultDir 'result.json'))
        [IO.Directory]::Delete($defaultResultDir)
    }

    $outputAlias = Join-Path $work 'output-alias'
    $null = New-Item -ItemType Junction -Path $outputAlias -Target $baseRoot
    try {
        & $add 'report.ps1: -Out cannot write inside the baseline through a directory alias' $true (
            (Test-Usage { $null = & $runReport @{ Result = $sceneFile; Baseline = $baseRoot; Out = (Join-Path $outputAlias 'outside.md') } } '*-Out must be outside -Baseline*') -and
            -not (Test-Path -LiteralPath (Join-Path $baseRoot 'outside.md')))
    } finally { [IO.Directory]::Delete($outputAlias) }
    $outLink = Join-Path $work 'report-link.md'
    $null = New-Item -ItemType Junction -Path $outLink -Target $target
    try {
        & $add 'report.ps1: the output path itself cannot be a link' $true (
            Test-Refused { $null = & $runReport @{ Result = $sceneFile; Out = $outLink } } '*-Out is a link or junction*')
    } finally { [IO.Directory]::Delete($outLink) }
    foreach ($part in @('', 'renders', 'renders/20261101-091244', 'renders/20261101-091244/run1', 'renders/20261101-091244/run1/scn-a.shots')) {
        $junction = if ($part) { Join-Path $sceneDir $part } else { $sceneDir }
        $detached = "$junction-target"
        [IO.Directory]::Move($junction, $detached)
        try {
            $null = New-Item -ItemType Junction -Path $junction -Target $detached
            try {
                $linkShot = & $shotLines $scene $sceneDir $bl
                & $add "screenshots: a junction at the result root or component '$part' makes that shot unusable" $true (
                    $linkShot.Lines.Count -eq 1 -and $linkShot.Lines[0] -clike '*unusable path in the result*' -and
                    $linkShot.Header -clike '0 compared*, 1 could not be compared')
            } finally { [IO.Directory]::Delete($junction) }
        } finally { [IO.Directory]::Move($detached, $junction) }
    }
    $linkedBase = & $makeBase (Join-Path $work 'compared-link-base') 'g0' @{ 'scn-a/armed-0.png' = (& $png $base10) }
    $linkedId = Join-Path $linkedBase.Dir 'scn-a'
    $realId = Join-Path $work 'compared-link-target'
    [IO.Directory]::Move($linkedId, $realId)
    $null = New-Item -ItemType Junction -Path $linkedId -Target $realId
    try {
        $linkComparison = & $runReport @{ Result = $sceneFile; Baseline = $linkedBase.Root; UpdateBaseline = $true }
        & $add 'screenshots: a link in a picked baseline id is listed and prevents publication' $true (
            $linkComparison.Code -eq 2 -and $linkComparison.Text -clike '*could not be compared: the baseline holds a link*' -and
            (Resolve-HarnessSummaryBaseline $linkedBase.Root).Generation -ceq 'g0')
    } finally { [IO.Directory]::Delete($linkedId); [IO.Directory]::Move($realId, $linkedId) }
    # Simulate file-level reparse points even on runners without permission to create file symlinks.
    foreach ($relativeSide in 'baseline', 'shot') {
        $asLink = if ($relativeSide -ceq 'baseline') { Join-Path $linkedId 'armed-0.png' }
        else { Join-Path $sceneDir 'renders/20261101-091244/run1/scn-a.shots/armed-0.png' }
        $stubAttr = {
            param($Path)
            if ([string]::Equals([IO.Path]::GetFullPath($Path), [IO.Path]::GetFullPath($asLink), [StringComparison]::OrdinalIgnoreCase)) {
                return [IO.FileAttributes]::ReparsePoint
            }
            try { [IO.File]::GetAttributes($Path) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $null }
        }.GetNewClosure()
        $fileLink = Invoke-WithModuleStub 'Get-HarnessSummaryShots' 'Get-SummaryAttributes' $stubAttr {
            & $shotLines $scene $sceneDir $linkedBase
        }
        $linkReason = $relativeSide -ceq 'baseline' ? 'could not be compared: the baseline holds a link' : 'unusable path in the result'
        & $add "screenshots: an image that is itself a link is rejected on the $relativeSide side" $true (
            $fileLink.Lines.Count -eq 1 -and $fileLink.Lines[0] -clike "*$linkReason*" -and $fileLink.Header -clike '0 compared*')
    }
    $big = {
        param([string]$Path)
        $empty = [IO.File]::Open($Path, 'Create', 'Write', 'None')
        try { $empty.SetLength(64MB + 1) } finally { $empty.Dispose() }
    }
    $tooBigResult = Join-Path $invDir 'oversized.json'
    & $big $tooBigResult
    $denyBigRead = [IO.File]::Open($tooBigResult, 'Open', 'Read', 'None')
    try {
        & $add 'report.ps1: -Result over 64 MiB is refused by size before opening it for read' $true (
            Test-Usage { $null = & $runReport @{ Result = $tooBigResult } } '*-Result is larger than 64 MiB*')
    } finally { $denyBigRead.Dispose() }

    $sizeUpdate = & $mkUpdate 'over-limit'
    $sizeResult = Join-Path $sizeUpdate.Dir 'result.json'
    [IO.File]::WriteAllText($sizeResult, (ConvertTo-HarnessJsonText -Value $sizeUpdate.Result))
    $oversizeShot = Join-Path $sizeUpdate.Dir 'renders/20261101-091244/run1/scn-a.shots/armed-0.png'
    & $big $oversizeShot
    $shotTooBig = & $runReport @{ Result = $sizeResult; Baseline = $sizeUpdate.Root; UpdateBaseline = $true }
    [IO.File]::WriteAllBytes($oversizeShot, $imgNew)
    $oversizeReference = Join-Path $sizeUpdate.Prev.Dir 'scn-a/armed-0.png'
    & $big $oversizeReference
    $refTooBig = & $runReport @{ Result = $sizeResult; Baseline = $sizeUpdate.Root; UpdateBaseline = $true }
    [IO.File]::WriteAllBytes($oversizeReference, $px5)
    & $big (Join-Path $sizeUpdate.Prev.Dir 'scn-c/x.png')
    $carryTooBig = & $runReport @{ Result = $sizeResult; Baseline = $sizeUpdate.Root; UpdateBaseline = $true }
    & $add 'screenshots: shots and compared baseline files over 64 MiB are listed and block the update' $true (
        $shotTooBig.Code -eq 2 -and $shotTooBig.Text -clike '*could not be compared: file over 64 MiB*' -and
        $refTooBig.Code -eq 2 -and $refTooBig.Text -clike '*could not be compared: file over 64 MiB*')
    & $add 'update: a carry-over file over 64 MiB is refused without publishing a generation' $true (
        $carryTooBig.Code -eq 2 -and $carryTooBig.Text -clike '*baseline update FAILED:*scn-c/x.png: file over 64 MiB*' -and
        (Resolve-HarnessSummaryBaseline $sizeUpdate.Root).Generation -ceq 'g0' -and @(Get-ChildItem -LiteralPath $sizeUpdate.Root -Directory -Force).Count -eq 1)
    $root = Join-Path $invDir 'baseline-root'
    $first = & $runReport @{ Result = $sceneFile; Baseline = $root }
    & $add 'report.ps1: -Baseline of a root that is not there says no baseline yet, makes nothing and exits 0' $false ($first.Code -eq 0 -and $first.Text -clike '*- screenshots: 1 in the result, no baseline yet*' -and -not (Test-Path -LiteralPath $root))
    $made = & $runReport @{ Result = $sceneFile; Baseline = $root; UpdateBaseline = $true }
    $generation = (Get-Content -LiteralPath (Join-Path $root 'current.txt') -Raw).Trim()
    & $add 'report.ps1: -UpdateBaseline makes the root, a generation and current.txt, and the report says which' $false (
        $made.Code -eq 0 -and $made.Text -clike "*- baseline updated: $generation`n*" -and (Test-Path -LiteralPath (Join-Path $root "$generation/scn-a/armed-0.png")))
    $again = & $runReport @{ Result = $sceneFile; Baseline = $root }
    & $add 'report.ps1: the next report against that baseline has 0 changed and no screenshots section' $false ($again.Code -eq 0 -and $again.Text -clike "*- screenshots: 1 compared with baseline $generation, 0 changed over 5% (tolerance 24)*" -and $again.Text -cnotlike '*## Screenshots*')
    $pointerBefore = [IO.File]::ReadAllText((Join-Path $root 'current.txt'))
    $diff = & $runReport @{ Result = $changedFile; Baseline = $root }
    & $add 'report.ps1: a changed screenshot is listed with its percent, now and baseline, and the exit code stays 0; the baseline is not touched' $false (
        $diff.Code -eq 0 -and $diff.Text -clike '*## Screenshots to look at (1)*' -and $diff.Text -clike '*41.00%*' -and $diff.Text -clike "*baseline $generation/scn-a/armed-0.png*" -and [IO.File]::ReadAllText((Join-Path $root 'current.txt')) -ceq $pointerBefore -and
        @(Get-ChildItem -LiteralPath $root -Directory).Count -eq 1)
    $loose = & $runReport @{ Result = $changedFile; Baseline = $root; Threshold = '50' }
    $strict = & $runReport @{ Result = $changedFile; Baseline = $root; Tolerance = '255' }
    & $add 'report.ps1: -Threshold above the change, or -Tolerance 255, lists nothing' $false ($loose.Text -cnotlike '*## Screenshots*' -and $strict.Text -cnotlike '*## Screenshots*' -and $loose.Code -eq 0 -and $strict.Code -eq 0)
    $newer = & $runReport @{ Result = $changedFile; Baseline = $root; UpdateBaseline = $true }
    $generations = @(Get-ChildItem -LiteralPath $root -Directory | ForEach-Object { $_.Name })
    & $add 'report.ps1: a second -UpdateBaseline makes a second generation and keeps the first' $false ($newer.Code -eq 0 -and $generations.Count -eq 2 -and $generations -ccontains $generation -and (Get-Content -LiteralPath (Join-Path $root 'current.txt') -Raw).Trim() -cne $generation)
    [IO.File]::WriteAllBytes((Join-Path $changedDir 'renders/20261101-091244/run1/scn-a.shots/armed-0.png'), $px6)
    $broken = & $runReport @{ Result = $changedFile; Baseline = $root; UpdateBaseline = $true }
    & $add 'report.ps1: a failed -UpdateBaseline exits 2 and says so in the header' $true ($broken.Code -eq 2 -and $broken.Text -clike '*- baseline update FAILED: *' -and @(Get-ChildItem -LiteralPath $root -Directory).Count -eq 2)
    $failedRoot = Join-Path $invDir 'baseline-fail'
    $failedUpdate = & $runReport @{ Result = $failFile; Baseline = $failedRoot; UpdateBaseline = $true }
    & $add 'report.ps1: a FAIL holds the update and leaves the baseline root absent' $true (
        $failedUpdate.Code -eq 1 -and
        [string]::Equals(($failedUpdate.Text -split "`n" | Where-Object { $_.StartsWith('- baseline ', [StringComparison]::Ordinal) }), '- baseline not updated: the report is FAIL, not PASS', [StringComparison]::Ordinal) -and
        -not (Test-Path -LiteralPath $failedRoot))
    & $add 'report.ps1: a -Baseline in the default REAPER resource directory is refused before the result is read, and nothing is made there' $true (
        (Test-Refused { $null = & $runReport @{ Result = (Join-Path $invDir 'nope.json'); Baseline = (Join-Path $defaultDir 'baseline') } } '*-Baseline is the default REAPER resource directory*never touched*') -and -not (Test-Path -LiteralPath (Join-Path $defaultDir 'baseline')))
    $cases
}

# ---------------------------------------------------------------- summary
# A case whose precondition this machine lacks says so in its label with these words, which makes it countable: the
# summary line gives the number, and on GitHub Actions a warning annotation repeats it, so a green run that proved less
# than usual shows on the run's page and not only deep in its log.
$script:NotRunWords = 'run for real'
function Get-NotRunCount([object[]]$CaseList) { @($CaseList | Where-Object { $_.Label -clike "*$($script:NotRunWords)*" }).Count }
function Get-NotRunWarning([int]$NotRun, [string]$ActionsFlag, [bool]$OnlyPortable) {
    # Off Windows the cases about Windows never run: that is no news on every run, and the last line has their number
    if ($NotRun -lt 1 -or -not $ActionsFlag -or $OnlyPortable) { return $null }
    "::warning::reaper-harness self-test: $NotRun case line(s) did not $($script:NotRunWords) on this runner; search the log for '$($script:NotRunWords)'"
}

# The groups that run on every platform, each with how many of its cases have to run for real there. A group that is gone,
# that threw, or whose cases became lines that did not run is red, in the full self-test too: a green run off Windows
# must not come from less and less being run. Raise a number with the cases it counts; lower it only on purpose.
$script:PortableGroups = [ordered]@{
    'Get-IniCases' = 10; 'Get-LintCases' = 27; 'Get-PathCases' = 45; 'Get-HostCases' = 200; 'Get-LockCases' = 20; 'Get-WavCases' = 75; 'Get-VerdictCases' = 67; 'Get-ConfigCases' = 289; 'Get-ProjectCases' = 36; 'Get-SourceCases' = 38
    'Get-RenderCases' = 37; 'Get-PluginCases' = 58; 'Get-LearnCases' = 42; 'Get-VariantCases' = 48; 'Get-ListingCases' = 104; 'Get-StateCases' = 32; 'Get-ExtensionCases' = 34; 'Get-TransportCases' = 116
    'Get-ReportCases' = 155; 'Get-ProbeCases' = 54; 'Get-ExampleCases' = 11; 'Get-WiringCases' = 86; 'Get-SummaryCases' = 13; 'Get-StopCases' = 15
    'Get-MacFileCases' = ($IsWindows ? 2 : 25) # Windows has none of what most of them look at; root is refused nothing and has one less
    'Get-MacProcessCases' = ($IsWindows ? 17 : 50) # nor a process list or programs like these
    'Get-MacPluginCases' = ($IsWindows ? 20 : 23); 'Get-MacScanCases' = ($IsWindows ? 4 : 21); 'Get-MacRunCases' = ($IsWindows ? 10 : 25)
    'Get-LunaConfigCases' = 62; 'Get-LunaToolsCases' = 67; 'Get-LunaJudgeCases' = 97; 'Get-LunaSuiteCases' = 153
}

# What a run is short of: a line for each pinned group with fewer cases run for real than its number. OfGroup holds the
# cases of each group by the name of its function; a group that threw has none.
function Get-PortableShortfall([Collections.IDictionary]$OfGroup, [Collections.IDictionary]$Pinned) {
    if (-not $Pinned.get_Count()) { 'no group is listed' }
    foreach ($name in $Pinned.get_Keys()) {
        $held = @($OfGroup.Contains($name) ? $OfGroup[$name] : @())
        $real = $held.Count - (Get-NotRunCount $held)
        if ($real -lt $Pinned[$name]) { "$name ran $real, at least $($Pinned[$name]) have to" }
    }
}

# Runs the groups and returns their cases. One that throws is a red case; the last case is red when a pinned group came
# short. A group goes by the name of the function it calls; with OnlyPinned the others are left out.
function Invoke-CaseGroups([scriptblock[]]$GroupList, [Collections.IDictionary]$Pinned, [bool]$OnlyPinned) {
    $ran = @{}
    foreach ($group in $GroupList) {
        $groupName = "$group".Trim().Split(' ')[0]
        if ($OnlyPinned -and -not $Pinned.Contains($groupName)) { continue }
        try { $ran[$groupName] = @(& $group); $ran[$groupName] }
        catch { [pscustomobject]@{ Label = "a group of cases threw ($group): $($_.Exception.Message -replace '\s+', ' ') at $($_.InvocationInfo.PositionMessage -replace '\s+', ' ')"; Bad = $false; Passed = $false } }
    }
    $short = @(Get-PortableShortfall $ran $Pinned)
    [pscustomobject]@{ Label = "portable groups: each of the $($Pinned.get_Count()) ran at least the cases listed for it ($($short -join '; '))"; Bad = $false; Passed = ($short.Count -eq 0) }
}

# The last line. It names the platform and the part that ran: a portable run must not read like the full self-test.
function Get-SummaryLine([object[]]$CaseList, [bool]$OnlyPortable, [string]$Os, [double]$Seconds) {
    $red = @($CaseList | Where-Object { -not $_.Passed }).Count
    $negative = @($CaseList | Where-Object { $_.Bad }).Count
    $skipped = Get-NotRunCount $CaseList
    'reaper-harness self-test{0} on {1}: {2} ({3} cases ran, {4} failed, {5} not run for real on this platform; {6} negative, {7} positive, {8:N0} s)' -f
    ($OnlyPortable ? ', portable part,' : ''), $Os, ($red -eq 0 ? 'passed' : 'FAILED'), ($CaseList.Count - $skipped), $red, $skipped, $negative, ($CaseList.Count - $negative), $Seconds
}

# Prints the cases. A label may quote what a call answered, and that can name a directory of this machine, with the name of
# whoever runs it in the path: such a line goes out with its paths masked. Paths that were made up for a case stay.
function Write-CaseLines([object[]]$CaseList, [string]$ScratchHere, [string]$RepoRoot) {
    $here = @($ScratchHere, $RepoRoot, [Environment]::GetFolderPath('UserProfile') | Where-Object { $_ })
    foreach ($c in $CaseList) {
        $printedLabel = ($here | Where-Object { $c.Label.Contains($_, [StringComparison]::OrdinalIgnoreCase) }) ? (Hide-HarnessPaths $c.Label) : $c.Label
        Write-Host ('  [{0}] {1}{2}' -f ($c.Passed ? 'PASS' : 'FAIL'), ($c.Bad ? 'negative: ' : ''), $printedLabel)
    }
}

function Get-SummaryCases {
    $cases = New-CaseList
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = $Label; Bad = $Bad; Passed = [bool]$Passed }) }
    $sample = @(
        [pscustomobject]@{ Label = "first (this volume has no 8.3 short names; not $($script:NotRunWords))" }
        [pscustomobject]@{ Label = "(no subst drive could be made: the cases did not $($script:NotRunWords))" }
        [pscustomobject]@{ Label = 'an ordinary case that ran' }
    )
    & $add 'summary: only the cases whose label says they did not really run are counted' $false ((Get-NotRunCount $sample) -eq 2 -and (Get-NotRunCount @()) -eq 0)
    & $add 'summary: on GitHub Actions the count also goes out as a warning annotation, at the start of its line' $false ((Get-NotRunWarning -NotRun 2 -ActionsFlag 'true') -cmatch '^::warning::.* 2 case line')
    $about = @((Get-WindowsCase 'one' $true { $false } $true), (Get-WindowsCase 'one' $true { $true } $true), (Get-WindowsCase 'one' $true { throw 'ran' } $false))
    & $add 'summary: a case about Windows is decided by its test there; elsewhere the test does not run, and its line is kept and counted' $true (
        -not $about[0].Passed -and $about[1].Passed -and $about[1].Label -ceq 'one' -and $about[2].Passed -and $about[2].Bad -and (Get-NotRunCount $about) -eq 1 -and (Get-NotRunCount $about[2]) -eq 1)
    $pinnedTwo = [ordered]@{ a = 2; b = 1 }
    & $add 'portable groups: with every group at its number or above nothing is short' $false (@(Get-PortableShortfall @{ a = $sample[2], $sample[2], $sample[0]; b = @($sample[2]); c = @() } $pinnedTwo).Count -eq 0)
    & $add 'portable groups: a group that is gone, one with a case less and one whose case has a line but did not run are short, and so is an empty list' $true (
        (@(Get-PortableShortfall @{ a = $sample[2], $sample[2] } $pinnedTwo) -join '|') -ceq 'b ran 0, at least 1 have to' -and
        (@(Get-PortableShortfall @{ a = @($sample[2]); b = @($sample[1]) } $pinnedTwo) -join '|') -ceq 'a ran 1, at least 2 have to|b ran 0, at least 1 have to' -and @(Get-PortableShortfall @{} @{}).Count -eq 1)
    # Stand-in groups, run as the real ones are: what they return is kept, and coming short is a red case, not a silence
    $green = [pscustomobject]@{ Label = 'ran'; Bad = $false; Passed = $true }
    function Get-OneRan { $green }
    function Get-ThreeRan { $green, $green, $green }
    function Get-Thrown { $green; throw 'stop' }
    $redOf = { param([scriptblock[]]$StandIns, [Collections.IDictionary]$Numbers, [bool]$PinnedOnly) $held = @(Invoke-CaseGroups $StandIns $Numbers $PinnedOnly); "$($held.Count): $(@($held | Where-Object { -not $_.Passed } | ForEach-Object { $_.Label -creplace '^portable groups: .*\((.*)\)$', '$1' -creplace '(: stop) at .*$', '$1' }) -join '|')" }
    & $add 'portable groups: with each at its number the run returns all their cases and no red one, and a portable run leaves the other groups out' $false (
        (& $redOf ({ Get-OneRan }, { Get-ThreeRan }) @{ 'Get-OneRan' = 1; 'Get-ThreeRan' = 3 } $false) -ceq '5: ' -and (& $redOf ({ Get-OneRan }, { Get-Thrown }) @{ 'Get-OneRan' = 1 } $true) -ceq '2: ')
    & $add 'portable groups: a group a case short, one that is not run and one that throws each make the run red, in the full self-test too' $true (
        (& $redOf ({ Get-OneRan }, { Get-ThreeRan }) @{ 'Get-ThreeRan' = 4 } $false) -ceq '5: Get-ThreeRan ran 3, at least 4 have to' -and
        (& $redOf @({ Get-OneRan }) @{ 'Get-ThreeRan' = 3 } $true) -ceq '1: Get-ThreeRan ran 0, at least 3 have to' -and
        (& $redOf @({ Get-Thrown }) @{ 'Get-Thrown' = 1 } $true) -ceq '2: a group of cases threw ( Get-Thrown ): stop|Get-Thrown ran 0, at least 1 have to')
    $lines = @($about[1], $about[2], $sample[2] | ForEach-Object { [pscustomobject]@{ Label = $_.Label; Bad = $false; Passed = $true } })
    & $add 'summary line: how many ran, failed and did not run here, the platform, and that it was only the portable part' $false (
        (Get-SummaryLine $lines $true 'Linux' 7) -ceq 'reaper-harness self-test, portable part, on Linux: passed (2 cases ran, 0 failed, 1 not run for real on this platform; 0 negative, 3 positive, 7 s)' -and
        (Get-SummaryLine $lines $false 'Windows' 7) -clike 'reaper-harness self-test on Windows: passed (*')
    & $add 'summary line: one red case makes it FAILED and is counted' $true ((Get-SummaryLine @($about[0], $lines[2]) $false 'Windows' 7) -clike '*: FAILED (2 cases ran, 1 failed, 0 not run*; 1 negative, 1 positive, *')
    $printed = @(foreach ($told in "it said 'X/a/b.wav'", 'at x/a/b.wav', 'Y/c.txt', "$([Environment]::GetFolderPath('UserProfile'))/d", "'/tmp/made up'") {
            Write-CaseLines @([pscustomobject]@{ Label = $told.Replace('X/', "$PSScriptRoot/one/").Replace('x/', "$("$PSScriptRoot".ToUpperInvariant())/one/").Replace('Y/', "$PSScriptRoot/two/"); Bad = $true; Passed = $false }) "$PSScriptRoot/one" "$PSScriptRoot/two" 6>&1 })
    & $add 'case lines: one that names the scratch directory, the repository or the home directory is printed without the path' $true (($printed[0..3] -join '|') -ceq "  [FAIL] negative: it said '<path>'|  [FAIL] negative: at <path>|  [FAIL] negative: <path>|  [FAIL] negative: <path>")
    & $add 'case lines: any other is printed as it is' $false ("$($printed[4])" -ceq "  [FAIL] negative: '/tmp/made up'")
    & $add 'summary: no warning outside GitHub Actions, and none when everything ran' $true ($null -eq (Get-NotRunWarning -NotRun 2 -ActionsFlag '') -and $null -eq (Get-NotRunWarning -NotRun 0 -ActionsFlag 'true'))
    & $add 'summary: no warning from the portable part, where the cases about Windows are expected not to run' $true ($null -eq (Get-NotRunWarning -NotRun 2 -ActionsFlag 'true' -OnlyPortable $true))
    $cases
}

function Invoke-HarnessSelfTest {
    param([Parameter(Mandatory)][string]$RepoRoot, [string]$CollisionSample = '', [string[]]$ExtraGuiLock = @(), [switch]$PortableOnly)
    $null = Get-HarnessGuiLockSet -Extra $ExtraGuiLock # a bad name is a usage error before anything starts
    Assert-SelfTestTemp
    $before = $PortableOnly ? $null : (Get-HarnessDefaultCfgSnapshot) # the full self-test is refused off Windows here
    # A self-test ended hard leaves subst letters pointing at deleted scratch directories: cleaned first (only those
    # pointing at scratch directories of the self-test; any other mapping is left alone), reported on the console
    foreach ($stale in ($PortableOnly ? @() : (Clear-HarnessSelftestSubst))) {
        Write-Host ('  cleared a subst mapping left by an earlier self-test {0}: -> {1}{2}' -f $stale.Letter, (Hide-HarnessPaths $stale.Target), ($stale.Cleared ? '' : ' (could not be cleared)'))
    }
    $scratch = New-SelfTestScratch
    & (Get-Command Enter-HarnessLocks).Module { param($FileDir) $script:FileFolder = $FileDir } (Join-Path $scratch 'locks') # off Windows: not in the home directory
    if ($IsMacOS) { foreach ($user in 'Install-HarnessPlugins', 'Get-HarnessPreflight') { & (Get-Command $user).Module { Set-Item function:script:Test-HarnessMac { $false } } } } # the made-up plugins are bundles for Windows, and the made-up REAPER is no app
    $savedRoaming = $env:APPDATA
    $cases = New-CaseList
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ($IsWindows) { # elsewhere there is no such variable, and nothing that runs there may need it
            $fakeRoam = Join-Path $scratch 'Roaming-Fake-AppData'
            $null = New-Item -ItemType Directory -Path (Join-Path $fakeRoam 'REAPER')
            $env:APPDATA = $fakeRoam # from here on every "default resource directory" is the fake one; the child inherits it
        }
        $groups = @(
            { Get-GuardCases $scratch $RepoRoot }, { Get-SubstResidueCases $scratch }, { Get-IniCases }, { Get-SnapshotCases $scratch }, { Get-LintCases $scratch $RepoRoot $CollisionSample }, { Get-PathCases $scratch $RepoRoot },
            { Get-HostCases }, { Get-LockCases $scratch }, { Get-WavCases $scratch }, { Get-VerdictCases $scratch $RepoRoot }, { Get-ConfigCases $scratch $RepoRoot }, { Get-ProjectCases $scratch $RepoRoot }, { Get-SourceCases $scratch }, { Get-RenderCases $scratch $RepoRoot },
            { Get-PluginCases $scratch $RepoRoot }, { Get-LearnCases $scratch $RepoRoot }, { Get-VariantCases $scratch $RepoRoot }, { Get-ListingCases $scratch $RepoRoot }, { Get-StateCases $scratch $RepoRoot }, { Get-ExtensionCases $scratch $RepoRoot }, { Get-TransportCases $scratch $RepoRoot }, { Get-ReportCases $scratch $RepoRoot }, { Get-CaptureCases $scratch $RepoRoot }, { Get-ProbeCases $scratch $RepoRoot }, { Get-ExampleCases $RepoRoot }, { Get-WiringCases $RepoRoot }, { Get-AcceptanceCases $scratch $RepoRoot }, { Get-SummaryCases },
            { Get-LunaConfigCases $scratch }, { Get-LunaToolsCases $scratch }, { Get-LunaJudgeCases $scratch }, { Get-LunaSuiteCases $scratch $RepoRoot }, { Get-StopCases $scratch $RepoRoot }, { Get-MacFileCases $scratch }, { Get-MacProcessCases $scratch }, { Get-MacPluginCases $scratch }, { Get-MacScanCases $scratch }, { Get-MacRunCases $scratch },
            { Get-ChildCases $scratch $RepoRoot $ExtraGuiLock }
        )
        foreach ($c in (Invoke-CaseGroups $groups $script:PortableGroups $PortableOnly)) { $cases.Add($c) }
    } finally {
        $env:APPDATA = $savedRoaming
        & (Get-Command Enter-HarnessLocks).Module { $script:FileFolder = '' }
        $why = Remove-HarnessTempDir -Path $scratch -WaitSeconds 10
        if ($why) { Write-Host "  the scratch directory was not removed: $(Hide-HarnessPaths $why)" }
    }
    if (-not $PortableOnly) {
        $after = Get-HarnessDefaultCfgSnapshot
        $cmp = Compare-HarnessDefaultCfgSnapshot -Before $before -After $after
        $cases.Add([pscustomobject]@{ Label = "the real default resource directory is unchanged after the self-test ($($cmp.Count) entries, $($cmp.Unreadable.Count) unreadable)"; Bad = $false; Passed = $cmp.Same })
    }
    Write-CaseLines $cases $scratch $RepoRoot
    Write-Host (Get-SummaryLine $cases $PortableOnly ($IsWindows ? 'Windows' : $IsMacOS ? 'macOS' : 'Linux') $sw.Elapsed.TotalSeconds)
    $warning = Get-NotRunWarning -NotRun (Get-NotRunCount $cases) -ActionsFlag $env:GITHUB_ACTIONS -OnlyPortable $PortableOnly.IsPresent
    if ($warning) { Write-Host $warning }
    @($cases | Where-Object { -not $_.Passed }).Count -eq 0 ? 0 : 1
}

Export-ModuleMember -Function Invoke-HarnessSelfTest, Clear-HarnessSelftestSubst
