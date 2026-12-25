# SPDX-License-Identifier: MIT
#
# What macOS says about files and places, for the guards in Guard.psm1, which decide what to make of it. It only looks:
# nothing here writes or starts REAPER, and only Get-HarnessAccountHome refuses anything by itself. Everything goes by the
# entry PowerShell reads from the system (UnixStat), so it works on Linux too, where the self-test runs it. No run gets
# here yet: Assert-HarnessPlatform (Guard.psm1) still refuses every platform but Windows.
#   Get-HarnessPosixIdentity    which file or directory a path leads to: the same one has the same identity, however it is
#                               spelled ($null: there is none; 'ERROR:<why>': there is something that cannot be looked at)
#   Get-HarnessPosixDevice      the volume it is on, in the same three answers
#   Get-HarnessPosixLinkCount / Get-HarnessPosixChangeUtc
#                               how many names a file has, and when it was last changed in any way; a link is not followed
#   Get-HarnessAccountHome      the home directory macOS has for this account; refused when it cannot be read, or when the
#                               environment names another one
#   Get-HarnessMacPlaces        REAPER's default resource directory, and the directories a private one must stay out of
#   Get-HarnessModuleName / Get-HarnessIdentPath
#                               what a loaded plugin file goes by, and the path REAPER has for it: on Windows its file name
#                               and its path, on macOS both of the bundle it is in
#   Test-HarnessMac             whether this is macOS, a function so that the self-test can say otherwise

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# The entry of a path, or $null where there is none. Everything else throws: Test-Path and [IO.File]::Exists say no to a
# path they may not look at as well, and that is not the same. Without the separator at its end, or a link is followed.
function Get-PosixEntry([string]$Path) {
    try { Get-Item -LiteralPath ([IO.Path]::TrimEndingDirectorySeparator($Path)) -Force -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { $null }
}

function Get-PosixFact([string]$Path, [scriptblock]$Fact) {
    try {
        $entry = Get-PosixEntry $Path
        if ($entry -and ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $entry = Get-PosixEntry $entry.ResolveLinkTarget($true).FullName }
        if ($entry) { & $Fact $entry.UnixStat }
    } catch { "ERROR:$($_.Exception.GetBaseException().GetType().Name)" }
}
function Get-HarnessPosixIdentity([string]$Path) { Get-PosixFact $Path { param($Stat) "$($Stat.DeviceId):$($Stat.Inode)" } }
function Get-HarnessPosixDevice([string]$Path) { Get-PosixFact $Path { param($Stat) "$($Stat.DeviceId)" } }

# -1 when it cannot be read, as on Windows
function Get-HarnessPosixLinkCount([string]$Path) { try { [long](Get-PosixEntry $Path).UnixStat.HardlinkCount } catch { -1 } }

# To the second, which is all PowerShell has of it. $null when it cannot be read, as on Windows
function Get-HarnessPosixChangeUtc([string]$Path) { try { (Get-PosixEntry $Path).UnixStat.StatusChangeTime.ToUniversalTime() } catch { $null } }

# The line macOS has for this account. A function of its own so that the self-test can stand in for it.
function Get-AccountLine {
    $line = & /usr/bin/id -P
    if ($LASTEXITCODE -ne 0) { throw "id ended with exit code $LASTEXITCODE" }
    $line
}

# A program can go by HOME or, where it asks CoreFoundation, by CFFIXED_USER_HOME, both of which open hands on to what it
# starts, or ask the system. Which one REAPER takes for its default resource directory is not known here, and the guards
# can only watch one: so all of them have to lead to the same directory.
function Get-HarnessAccountHome {
    $fields = @(try { "$(Get-AccountLine)".Trim().Split(':') } catch { }) # name:password:uid:gid:class:change:expire:full name:home:shell
    $own = ($fields.Count -eq 10) ? $fields[8] : ''
    $id = $own.StartsWith('/') ? (Get-HarnessPosixIdentity $own) : $null
    if (-not $id -or $id.StartsWith('ERROR:')) { throw [System.InvalidOperationException]::new('REFUSED: the home directory of this account cannot be read from the system, so the default REAPER resource directory cannot be told') }
    foreach ($named in @([Environment]::GetFolderPath('UserProfile')) + @($env:CFFIXED_USER_HOME | Where-Object { $_ })) {
        if ((Get-HarnessPosixIdentity $named) -cne $id) { throw [System.InvalidOperationException]::new('REFUSED: HOME or CFFIXED_USER_HOME is not the home directory macOS has for this account, so it cannot be told which of them REAPER would use') }
    }
    $own
}

# Default: where REAPER keeps its configuration unless told otherwise. Closed: ~/Library as a whole, which has that
# directory, those of other programs and iCloud Drive in it; and the three directories macOS asks the user about before a
# program may read them: a REAPER that is not let in does not find the private configuration and uses the default one.
function Get-HarnessMacPlaces([string]$AccountHome) {
    [pscustomobject]@{
        Default = [IO.Path]::Join($AccountHome, 'Library/Application Support/REAPER')
        Closed  = @('Library', 'Desktop', 'Documents', 'Downloads' | ForEach-Object { [IO.Path]::Join($AccountHome, $_) })
    }
}

function Test-HarnessMac { $IsMacOS }

# On macOS the file loaded from a plugin is Contents/MacOS/<program> in its bundle. The program has no extension, and the
# AU of the same product can have one of the same name, so it goes by the bundle too: <Name>.vst3/Contents/MacOS/<program>.
# REAPER names the bundle alone (fx_ident). Both are pure, and for every other path they give what counts on Windows: the
# file name, and the path as it is.
function Get-BundleMatch([string]$Path) { [regex]::Match($Path, '(?is)\A(.*?([^/]+\.(?:vst3|clap)))/Contents/MacOS/[^/]+\z') }
function Get-HarnessModuleName([string]$Path) {
    $m = Get-BundleMatch $Path
    $m.Success ? $Path.Substring($m.Groups[2].Index) : [IO.Path]::GetFileName($Path)
}
function Get-HarnessIdentPath([string]$Path) {
    $m = Get-BundleMatch $Path
    $m.Success ? $m.Groups[1].Value : $Path
}

Export-ModuleMember -Function Test-HarnessMac, Get-HarnessModuleName, Get-HarnessIdentPath, Get-HarnessPosixIdentity, Get-HarnessPosixDevice, Get-HarnessPosixLinkCount, Get-HarnessPosixChangeUtc, Get-HarnessAccountHome, Get-HarnessMacPlaces
