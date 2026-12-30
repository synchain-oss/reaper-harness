# SPDX-License-Identifier: MIT
#
# Plugins under test, and keeping every other plugin on the machine out of the test process.
#   Read-HarnessModuleInfo -Bundle <dir>
#       the Audio Module Classes (audio processors) of the bundle's Contents\Resources\moduleinfo.json: Name, Vendor,
#       Version, Cid each; $null without that file; throws "PLUGIN: ..." when it is unreadable or a class is incomplete
#   Get-HarnessBundleBinary -Bundle <dir>
#       Contents\x86_64-win\<name>.vst3 inside the bundle (the file Windows actually loads); on macOS Contents/MacOS/ and
#       the name its Info.plist gives, thrown as "PLUGIN: ..." when that cannot be told
#   Select-HarnessPluginClass / Get-HarnessPluginEntry
#       the class a plugin is tested as (moduleinfo.json and the configured class), and a configured plugin as it is in
#       -PluginDir: a bundle directory or a single .vst3 file, its binary and class, or why it cannot be used
#   Get-HarnessTreeScan / Get-HarnessResourceCheck
#       what a file or directory holds without following links, and why a resource cannot go beside the plugins
#   Install-HarnessPlugins -Plugins <config plugins> -PluginDir <dir>
#       copies each configured bundle or file, and its resources, into the private configuration directory
#       (plugins\), replacing an older copy, and returns one row per plugin (paths, sha256 of the binary, class)
#   Get-HarnessJsfxInfo / Install-HarnessJsfx / Install-HarnessToolJsfx
#       the JSFX shipped in jsfx/ (name REAPER shows, how to add it, its path under Effects), copied into the
#       private configuration directory (Effects\reaper-harness\) for the plugins configured with "jsfx", and the
#       block probe and the feed of the transport kind
#   Install-HarnessFeedWav -Source <wav>
#       the file the feed JSFX plays, copied to Data\reaper-harness\feed.wav of the private configuration
#   Update-HarnessScanCache -Keep <bundle names>
#       the scan shield, see below
#   Set-HarnessPluginPath
#       vstpath64 of the private ini with the private plugins directory last (see Get-HarnessPluginPathValue); this name
#       and that of the cache are those of Windows, see Get-ScanPlaces for macOS
#
# Why the scan shield: REAPER appends the system VST3 directories to the plugin path itself, whatever the private
# reaper.ini says, and on startup it loads every plugin file it has no up-to-date cache entry for. On a machine with
# many plugins that means third-party code runs inside the test process: a newly installed plugin can show an
# activation dialog or hang the scan for minutes, and a release build of the plugin under test in a system directory
# shares the file name (and the class ID) with the private copy. The cache (reaper-vstplugins64.ini, keyed by file
# name; the value starts with the binary's last write time) is what REAPER trusts, so before the first round each file
# REAPER would scan outside the private plugins directory gets an entry that says "scanned, nothing here" when it
# has no current one. REAPER then never loads them. The entries of the configured bundles are removed instead, so
# REAPER scans the private copies afresh. Only the private configuration directory is written; the plugins
# themselves and the system directories are only listed.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Guard.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'MacFiles.psm1') -ErrorAction Stop

function Stop-Plugin([string]$Why) { throw [System.InvalidOperationException]::new("PLUGIN: $Why") }

# A property list that is not kept as text, as text. What the tool says when it cannot has the full path in it.
function Get-PlistTool { '/usr/bin/plutil' }
function Get-PropertyListText([string]$listFile) {
    $converted = & (Get-PlistTool) -convert xml1 -o - -- $listFile 2>$null
    if ($LASTEXITCODE -ne 0) { throw "plutil ended with exit code $LASTEXITCODE" }
    $converted -join "`n"
}

# A property list as an XmlDocument. The file comes with a plugin, so nothing it refers to is read.
function Read-PropertyList([string]$listFile) {
    $bytes = [IO.File]::ReadAllBytes($listFile)
    if ([Text.Encoding]::Latin1.GetString($bytes).StartsWith('bplist', [StringComparison]::Ordinal)) { $bytes = [Text.Encoding]::UTF8.GetBytes((Get-PropertyListText $listFile)) }
    $rules = [Xml.XmlReaderSettings]::new(); $rules.DtdProcessing = 'Ignore'; $rules.XmlResolver = $null
    $list = [Xml.XmlDocument]::new(); $list.XmlResolver = $null
    $list.Load([Xml.XmlReader]::Create([IO.MemoryStream]::new($bytes), $rules))
    , $list
}

# The text the outermost dictionary of a property list has for a key; an empty one when it has none, two of them or something
# else there
function Get-PropertyText([Xml.XmlDocument]$list, [string]$Named) {
    $given = @($list.SelectNodes("/plist/dict/key[.='$Named']/following-sibling::*[1][self::string]"))
    ($given.Count -eq 1) ? $given[0].InnerText : ''
}

# What Contents/Info.plist of a bundle says its program is called (CFBundleExecutable of the outermost dictionary). The
# name has to be one of a file in Contents/MacOS.
function Get-MacProgramName([string]$Bundle) {
    $leaf = Split-Path -Leaf $Bundle
    $listFile = [IO.Path]::Join($Bundle, 'Contents/Info.plist')
    if (-not [IO.File]::Exists($listFile)) { Stop-Plugin "$leaf has no Contents/Info.plist, so it is no bundle for macOS" }
    try { $program = Get-PropertyText (Read-PropertyList $listFile) 'CFBundleExecutable' }
    catch { Stop-Plugin "$leaf Contents/Info.plist cannot be read: $($_.Exception.GetBaseException().Message)" }
    if (-not $program -or $program -in '.', '..' -or $program -match '[/\\\p{Cc}]') { Stop-Plugin "$leaf Contents/Info.plist does not name its program (CFBundleExecutable)" }
    $program
}

# The version of REAPER.app, as its Info.plist tells it. Refused: something that is no app, and an app whose program is not
# called REAPER, because a REAPER that is already running is found by that name.
function Get-HarnessMacReaperVersion([Parameter(Mandatory)][string]$App) {
    $appDir = Remove-HarnessEndSeparator $App
    if (-not $appDir.EndsWith('.app', [StringComparison]::OrdinalIgnoreCase) -or -not [IO.Directory]::Exists($appDir)) { Stop-Plugin 'REAPER.app not found (on macOS -ReaperExe is the app, not the program in it)' }
    $program = Get-MacProgramName $appDir
    if ($program -cne 'REAPER' -or -not [IO.File]::Exists([IO.Path]::Join($appDir, 'Contents/MacOS', $program))) { Stop-Plugin "$(Split-Path -Leaf $appDir) is not REAPER: it has no program of that name" }
    $list = Read-PropertyList ([IO.Path]::Join($appDir, 'Contents/Info.plist'))
    $version = 'CFBundleShortVersionString', 'CFBundleVersion' | ForEach-Object { Get-PropertyText $list $_ } | Where-Object { $_ } | Select-Object -First 1
    if (-not $version) { Stop-Plugin "$(Split-Path -Leaf $appDir) does not tell its version" }
    $version
}

function Get-HarnessBundleBinary([Parameter(Mandatory)][string]$Bundle) {
    if (Test-HarnessMac) { return [IO.Path]::Join($Bundle, 'Contents/MacOS', (Get-MacProgramName $Bundle)) }
    $leaf = Split-Path -Leaf $Bundle
    Join-Path $Bundle (Join-Path 'Contents/x86_64-win' $leaf)
}

function Read-HarnessModuleInfo([Parameter(Mandatory)][string]$Bundle) {
    $leaf = Split-Path -Leaf $Bundle
    $file = Join-Path $Bundle 'Contents/Resources/moduleinfo.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
    try { $info = ConvertFrom-HarnessJson ([IO.File]::ReadAllText($file)) -Lenient } catch { Stop-Plugin "$leaf moduleinfo.json cannot be read: $($_.Exception.Message)" }
    if ($info -isnot [System.Collections.IDictionary] -or $info['Classes'] -isnot [object[]]) { return , @() }
    $factory = $info['Factory Info']
    , @(foreach ($c in @($info['Classes'] | Where-Object { $_ -is [System.Collections.IDictionary] -and $_['Category'] -ceq 'Audio Module Class' })) {
            $cid = [string]$c['CID']
            if ($cid -notmatch '^[0-9A-Fa-f]{32}$') { Stop-Plugin "$leaf moduleinfo.json has no valid CID for an Audio Module Class" }
            $vendor = [string]($c['Vendor'] ?? ($factory -is [System.Collections.IDictionary] ? $factory['Vendor'] : ''))
            $className = [string]($c['Name'] ?? $info['Name'])
            if (-not $className -or -not $vendor) { Stop-Plugin "$leaf moduleinfo.json has no Name or Vendor for an Audio Module Class" }
            [pscustomobject]@{ Name = $className; Vendor = $vendor; Version = [string]($c['Version'] ?? $info['Version'] ?? ''); Cid = $cid.ToUpperInvariant(); From = 'moduleinfo' }
        })
}

# Where the class in use (InUse, a plugin's Info) came from: 'moduleinfo' (moduleinfo.json) or 'config' (the configured class of a plugin
# without moduleinfo.json); and how a message that compares with it names it.
function Get-HarnessClassFrom($InUse) { ($InUse.PSObject.Properties['From'] -and $InUse.From -ceq 'config') ? 'config' : 'moduleinfo' }
function Get-HarnessClassSays($InUse) { ((Get-HarnessClassFrom $InUse) -ceq 'config') ? 'the configured class says' : 'moduleinfo.json says' }

# Pure function: the class a VST3 plugin is tested as. Classes: the Audio Module Classes of its moduleinfo.json ($null:
# it has none); Class: the configured class (Name, Vendor, Cid upper-case; $null when not given); Shown names the plugin.
# Returns @{ Info (Name, Vendor, Version, Cid, From; $null when refused); Why ('' or why not); NoClass (refused only
# for want of a configured class, which run.ps1 -List classes does not need) }.
function Select-HarnessPluginClass($Classes, $Class, [string]$Shown) {
    $out = { param($Picked, [string]$Why = '', [bool]$NoClass = $false) [pscustomobject]@{ Info = $Picked; Why = $Why; NoClass = $NoClass } }
    if ($null -eq $Classes) {
        if ($Class) { return & $out ([pscustomobject]@{ Name = $Class.Name; Vendor = $Class.Vendor; Version = $null; Cid = $Class.Cid; From = 'config' }) }
        return & $out $null "$Shown has no Contents\Resources\moduleinfo.json, so its class must be configured (run.ps1 -List classes lists the classes REAPER shows)" $true
    }
    $cids = $Classes.Count ? (@($Classes | ForEach-Object { $_.Cid }) -join ', ') : 'none'
    if (-not $Class) {
        if ($Classes.Count -eq 1) { return & $out $Classes[0] }
        return & $out $null "$Shown moduleinfo.json lists $($Classes.Count) Audio Module Classes ($cids): configure the class to test" $true
    }
    $hit = @($Classes | Where-Object { $_.Cid -ceq $Class.Cid })
    if (-not $hit.Count) { return & $out $null "$Shown class.cid $($Class.Cid) is not an Audio Module Class of moduleinfo.json (it lists $cids)" }
    foreach ($f in 'Name', 'Vendor') {
        if ($hit[0].$f -cne $Class.$f) { return & $out $null "$Shown class.$($f.ToLowerInvariant()) '$($Class.$f)' differs from moduleinfo.json's '$($hit[0].$f)' (it lists $cids)" }
    }
    & $out $hit[0]
}

# What a file or directory holds, links not followed: Link (the first link or junction, Path itself included; '' when
# none), Unreadable (the first directory that could not be listed; '' when none) and Loadable (the first entry REAPER
# would load as a plugin: *.dll, *.vst3, *.clap, on macOS *.vst and *.dylib too, any case; '' when none), as paths from Path's own name on; Files
# (sorted ordinally: path relative to the directory with '/', or the file's own name -> FileInfo) and Bytes; FileCount
# and DirCount, the files and directories found so far (a file Path is one file; a directory Path is not counted). The
# walk stops as soon as more than MaxFiles files or more than MaxDirs directories are found, in the middle of listing a
# directory too, so a stopped scan holds part of the tree only. LinkOnly: stops at the first link or unreadable
# directory and keeps no files.
function Get-HarnessTreeScan([Parameter(Mandatory)][string]$Path, [int]$MaxFiles = [int]::MaxValue, [int]$MaxDirs = [int]::MaxValue, [switch]$LinkOnly) {
    $root = Get-Item -LiteralPath $Path -Force
    $isDir = $root -is [IO.DirectoryInfo]
    $loadable = (Test-HarnessMac) ? '(?i)\.(dll|vst3|clap|vst|dylib)$' : '(?i)\.(dll|vst3|clap)$'
    $parent = $isDir ? $root.Parent.FullName : $root.DirectoryName
    $out = [pscustomobject]@{ Link = ''; Unreadable = ''; Loadable = ''; Files = [Collections.Generic.SortedDictionary[string, IO.FileInfo]]::new([StringComparer]::Ordinal); Bytes = [long]0; FileCount = [int](-not $isDir); DirCount = 0 }
    $todo = [Collections.Generic.Stack[IO.FileSystemInfo]]::new()
    $todo.Push($root)
    while ($todo.Count -and $out.FileCount -le $MaxFiles -and $out.DirCount -le $MaxDirs -and -not ($LinkOnly -and ($out.Link -or $out.Unreadable))) {
        $i = $todo.Pop()
        $rel = [IO.Path]::GetRelativePath($parent, $i.FullName).Replace([IO.Path]::DirectorySeparatorChar, [char]'/')
        if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { if (-not $out.Link) { $out.Link = $rel }; continue }
        if (-not $out.Loadable -and $i.Name -match $loadable) { $out.Loadable = $rel }
        if ($i -is [IO.DirectoryInfo]) {
            try {
                foreach ($c in $i.EnumerateFileSystemInfos()) {
                    $todo.Push($c)
                    if ($c -is [IO.DirectoryInfo] ? (++$out.DirCount -gt $MaxDirs) : (++$out.FileCount -gt $MaxFiles)) { break }
                }
            } catch { if (-not $out.Unreadable) { $out.Unreadable = $rel } }
            continue
        }
        if ($LinkOnly) { continue }
        $out.Files[($isDir ? $rel.Substring($root.Name.Length + 1) : $root.Name)] = $i
        $out.Bytes += $i.Length
    }
    $out
}

# Pure over a scan (Tree): SHA-256 of the UTF-8 text of the lines "<path>`t<sha256 of the file>`n" in the order of Files.
function Get-HarnessResourceHash($Tree) {
    $listing = -join @(foreach ($k in $Tree.Files.get_Keys()) { "$k`t$(Get-HarnessSha256 $Tree.Files[$k].FullName)`n" })
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.UTF8Encoding]::new($false).GetBytes($listing))).ToLowerInvariant()
}

# Whether Within holds an entry of exactly the name EntryName (case aside, as Windows compares names). Windows reads
# some names as others ('x.dll.' and 'x.dll ' as 'x.dll', '...' as Within itself, an 8.3 short name as the long one),
# and what is found by such a name is not what its name says.
function Test-HarnessEntryName([string]$Within, [string]$EntryName) {
    $EntryName -and $EntryName -notmatch '[\\/]' -and [bool]@([IO.DirectoryInfo]::new($Within).EnumerateFileSystemInfos() | Where-Object { [string]::Equals($_.Name, $EntryName, [StringComparison]::OrdinalIgnoreCase) }).Count
}

# Why a resource (a file or directory of -PluginDir) cannot go beside the private copies: it is missing, it is no entry
# of exactly its name, it is or holds a link, it holds what REAPER would load as a plugin (REAPER scans the private
# plugins directory and would run it), a directory in it cannot be listed, or more than 2000 files, more than 2000
# directories or 256 MiB (the walk stops as soon as a count is past its limit). Returns @{ Why ('' when it can); Scan }.
function Get-HarnessResourceCheck([Parameter(Mandatory)][string]$Source) {
    $leaf = Split-Path -Leaf $Source
    $no = { param([string]$Why) [pscustomobject]@{ Why = $Why; Scan = $null } }
    if (-not (Get-Item -LiteralPath $Source -Force -ErrorAction SilentlyContinue)) { return & $no "resource $leaf not found in the plugin directory" }
    if (-not (Test-HarnessEntryName (Split-Path -Parent $Source) $leaf)) { return & $no "resource '$leaf' is no entry of that exact name in the plugin directory (Windows reads the name as another)" }
    $scan = Get-HarnessTreeScan $Source -MaxFiles 2000 -MaxDirs 2000
    $refusal = if ($scan.Link) { "resource $leaf is or holds a link or junction ($($scan.Link))" }
    elseif ($scan.Unreadable) { "resource $leaf holds $($scan.Unreadable), which cannot be listed" }
    elseif ($scan.Loadable) { "resource $leaf holds $($scan.Loadable), which REAPER would load as a plugin from the private plugins directory" }
    elseif ($scan.FileCount -gt 2000) { "resource $leaf holds more than 2000 files" }
    elseif ($scan.DirCount -gt 2000) { "resource $leaf holds more than 2000 directories" }
    elseif ($scan.Bytes -gt 256MB) { "resource $leaf holds more than 256 MiB" }
    else { '' }
    [pscustomobject]@{ Why = $refusal; Scan = $scan }
}

# A configured VST3 plugin as it is in PluginDir (nothing is written): Layout 'bundle' (a directory) or 'file' (a
# single .vst3 file, its own binary; not on macOS), Source, Binary, and its class (Select-HarnessPluginClass): Info, Why ('' or why it
# cannot be used), NoClass. A link or junction, the entry itself or anything in it, is refused as for any input.
function Get-HarnessPluginEntry([Parameter(Mandatory)][string]$PluginDir, [Parameter(Mandatory)]$Plugin) {
    $src = Join-Path $PluginDir $Plugin.Bundle
    $entry = [pscustomobject]@{ Layout = ''; Source = $src; Binary = ''; Info = $null; Why = ''; NoClass = $false }
    $no = { param([string]$Why) $entry.Why = $Why; $entry }
    $item = Get-Item -LiteralPath $src -Force -ErrorAction SilentlyContinue
    if (-not $item) { return & $no "bundle $($Plugin.Bundle) not found in the plugin directory" }
    $walk = Get-HarnessTreeScan $src -LinkOnly
    if ($walk.Link) { return & $no "$($Plugin.Bundle) is or holds a link or junction ($($walk.Link)); copy the files themselves" }
    if ($walk.Unreadable) { return & $no "$($Plugin.Bundle) holds $($walk.Unreadable), which cannot be listed" }
    $isDir = $item -is [IO.DirectoryInfo]
    $entry.Layout = $isDir ? 'bundle' : 'file'
    $mac = Test-HarnessMac
    if ($mac -and -not $isDir) { return & $no "$($Plugin.Bundle) is a single file; on macOS a VST3 plugin is a bundle, which is a directory" }
    try { $entry.Binary = $isDir ? (Get-HarnessBundleBinary $src) : $src } catch { return & $no ($_.Exception.Message -replace '^PLUGIN: ', '') }
    $isThere = Test-Path -LiteralPath $entry.Binary -PathType Leaf
    if ($mac -and -not $isThere) { return & $no "$($Plugin.Bundle) has no macOS program (Contents/MacOS/$(Split-Path -Leaf $entry.Binary))" }
    if (-not $isThere) { return & $no "$($Plugin.Bundle) has no Windows binary (Contents\x86_64-win\$($Plugin.Bundle))" }
    try { $found = $isDir ? (Read-HarnessModuleInfo $src) : $null } catch { return & $no ($_.Exception.Message -replace '^PLUGIN: ', '') }
    $sel = Select-HarnessPluginClass $found ($Plugin.PSObject.Properties['Class'] ? $Plugin.Class : $null) $Plugin.Bundle
    $entry.Info = $sel.Info; $entry.Why = $sel.Why; $entry.NoClass = $sel.NoClass
    $entry
}

function Get-HarnessSha256([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }

# Removes Into\Name of the private plugins directory Into when it is there; returns that path. Refused unless Windows
# reads the path as an entry of Into itself: an empty name, one with a separator, or one Windows reads as another
# ('x.dll.', '..', '...' and the like, which can lead to Into itself or above it).
function Remove-HarnessPrivateEntry([string]$Into, [string]$Name) {
    $dst = Join-Path $Into $Name
    $exact = $Name -and $Name -notmatch '[\\/]' -and [IO.Path]::GetFullPath($dst) -ceq [IO.Path]::Join([IO.Path]::GetFullPath($Into), $Name)
    if (-not $exact) { throw "refusing to replace '${Name}': not a name of an entry inside the private plugins directory" }
    if (Test-Path -LiteralPath $dst) { Remove-Item -LiteralPath $dst -Recurse -Force }
    $dst
}

# Copies Source into the private plugins directory Into as Name, replacing an older copy there; returns the copy.
function Copy-HarnessPrivate([string]$Source, [string]$Into, [string]$Name) {
    $dst = Remove-HarnessPrivateEntry $Into $Name
    Copy-Item -LiteralPath $Source -Destination $dst -Recurse
    $dst
}

# Copies a resource of PluginDir beside the private copies and checks the copy against its source by its hash. Returns
# its evidence: name, files, bytes, sha256 (Get-HarnessResourceHash).
function Copy-HarnessResource([string]$PluginDir, [string]$Into, [string]$Name) {
    $src = Join-Path $PluginDir $Name
    $check = Get-HarnessResourceCheck $src
    if ($check.Why) { Stop-Plugin $check.Why }
    $sha = Get-HarnessResourceHash $check.Scan
    $dst = Copy-HarnessPrivate $src $Into $Name
    if ((Get-HarnessResourceHash (Get-HarnessTreeScan $dst)) -cne $sha) { Stop-Plugin "resource $Name changed while it was being copied" }
    [ordered]@{ name = $Name; files = $check.Scan.Files.Count; bytes = $check.Scan.Bytes; sha256 = $sha }
}

# Plugins: the Plugins table of a normalised configuration (id -> @{ Id; Kind; Bundle; Class; Resources; ... }); JSFX
# are left to Install-HarnessJsfx. AnyClass: a plugin refused only for want of a configured class is installed too,
# with Info $null (run.ps1 -List classes). Returns rows with Id, Bundle, Layout ('bundle' or 'file'), Source, Private
# (the copy in the private plugins directory), Binary (private binary), BinaryLeaf (its Get-HarnessModuleName), Sha256
# (of the binary, full), Info
# (the class in use) and Resources (the evidence of each resource; one listed by several plugins is copied once).
# The resources an earlier install copied (their names are kept in Data\reaper-harness\resources.txt) are removed
# first, so a plugin never finds a resource beside it that this configuration does not list.
function Install-HarnessPlugins {
    param([Parameter(Mandatory)]$Plugins, [Parameter(Mandatory)][string]$PluginDir, [switch]$AnyClass)
    $cfgDir = Get-HarnessPinnedCfgDir
    $target = Join-Path $cfgDir 'plugins'
    if (-not (Test-HarnessUnder $target $cfgDir -Required)) { throw "the private plugins directory is not inside the configuration directory" }
    $null = New-Item -ItemType Directory -Force -Path $target
    $vst3 = @($Plugins.get_Values() | Where-Object { $_.Kind -ne 'jsfx' })
    $kept = Join-Path (Get-HarnessPrivateSubdir 'Data/reaper-harness') 'resources.txt'
    if (Test-Path -LiteralPath $kept -PathType Leaf) { foreach ($n in @([IO.File]::ReadAllLines($kept) | Where-Object { $_ })) { $null = Remove-HarnessPrivateEntry $target $n } }
    $names = @($vst3 | ForEach-Object { @($_.PSObject.Properties['Resources'] ? $_.Resources : @()) } | Sort-Object -Unique)
    [IO.File]::WriteAllLines($kept, [string[]]$names, [Text.UTF8Encoding]::new($false))
    $copied = @{} # resource name, lower case -> its evidence
    $rows = foreach ($p in $vst3) {
        $e = Get-HarnessPluginEntry $PluginDir $p
        if ($e.Why -and -not ($AnyClass -and $e.NoClass)) { Stop-Plugin $e.Why }
        $dst = Copy-HarnessPrivate $e.Source $target $p.Bundle
        $privateBin = ($e.Layout -ceq 'bundle') ? (Get-HarnessBundleBinary $dst) : $dst
        $sha = Get-HarnessSha256 $privateBin
        if ($sha -cne (Get-HarnessSha256 $e.Binary)) { Stop-Plugin "$($p.Bundle) changed while it was being copied" }
        $res = @(foreach ($n in @($p.PSObject.Properties['Resources'] ? $p.Resources : @())) {
                $key = $n.ToLowerInvariant()
                if (-not $copied.ContainsKey($key)) { $copied[$key] = Copy-HarnessResource $PluginDir $target $n }
                $copied[$key]
            })
        [pscustomobject]@{ Id = $p.Id; Bundle = $p.Bundle; Layout = $e.Layout; Source = $e.Source; Private = $dst; Binary = $privateBin; BinaryLeaf = (Get-HarnessModuleName $privateBin); Sha256 = $sha; Info = $e.Info; Resources = $res }
    }
    , @($rows)
}

$script:JsfxDir = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../jsfx'))

# A JSFX shipped with the tool (jsfx/<name>.jsfx): the name REAPER shows ("JS: " and its desc line), the name to add
# it by, and its path under the Effects directory as fx_ident and the saved block give it.
function Get-HarnessJsfxInfo([Parameter(Mandatory)][string]$Name) {
    $file = Join-Path $script:JsfxDir "$Name.jsfx"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Stop-Plugin "the JSFX $Name.jsfx is missing from the tool's jsfx directory" }
    $desc = @([IO.File]::ReadAllLines($file) | Where-Object { $_ -match '^desc:' } | Select-Object -First 1)
    if (-not $desc.Count) { Stop-Plugin "$Name.jsfx has no desc line" }
    $rel = "reaper-harness/$Name.jsfx"
    [pscustomobject]@{ Name = 'JS: ' + ($desc[0] -replace '^desc:', '').Trim(); AddName = "JS:$rel"; Ident = $rel; Source = $file; Sha256 = (Get-HarnessSha256 $file) }
}

# A directory of the pinned private configuration (Effects\reaper-harness, Data\reaper-harness), created when missing.
function Get-HarnessPrivateSubdir([Parameter(Mandatory)][string]$Relative) {
    $cfgDir = Get-HarnessPinnedCfgDir
    $target = Join-Path $cfgDir $Relative
    if (-not (Test-HarnessUnder $target $cfgDir -Required)) { throw "the private $Relative directory is not inside the configuration directory" }
    $null = New-Item -ItemType Directory -Force -Path $target
    $target
}

# Copies one JSFX of the tool into Effects\reaper-harness\ of the private configuration directory; returns its info.
function Copy-HarnessJsfx([Parameter(Mandatory)][string]$Name) {
    $info = Get-HarnessJsfxInfo $Name
    $dst = Join-Path (Get-HarnessPrivateSubdir 'Effects/reaper-harness') "$Name.jsfx"
    Copy-Item -LiteralPath $info.Source -Destination $dst -Force
    if ((Get-HarnessSha256 $dst) -cne $info.Sha256) { Stop-Plugin "$Name.jsfx changed while it was being copied" }
    $info
}

# Copies the JSFX of the plugins configured with "jsfx" into the private configuration directory. Returns one row per
# such plugin: Id, Jsfx, Name, AddName, Ident, Sha256.
function Install-HarnessJsfx {
    param([Parameter(Mandatory)]$Plugins)
    $rows = foreach ($p in @($Plugins.get_Values() | Where-Object { $_.Kind -eq 'jsfx' })) {
        $info = Copy-HarnessJsfx $p.Jsfx
        [pscustomobject]@{ Id = $p.Id; Jsfx = $p.Jsfx; Name = $info.Name; AddName = $info.AddName; Ident = $info.Ident; Sha256 = $info.Sha256 }
    }
    , @($rows)
}

# The JSFX the transport kind observes and feeds with (no plugins under test, and they cannot be configured as such).
# Returns name -> info (Name, AddName, Ident, Sha256).
$script:ToolJsfx = 'harness-block-probe', 'harness-feed'
function Install-HarnessToolJsfx {
    $out = @{}
    foreach ($n in $script:ToolJsfx) { $out[$n] = Copy-HarnessJsfx $n }
    $out
}

# What the feed JSFX plays: Data\reaper-harness\feed.wav of the private configuration. The JSFX opens it by that name
# (relative to the Data directory; measured on REAPER 7.82), so the JSFX file and its hash never change. Replaced
# before every transport launch.
function Install-HarnessFeedWav([Parameter(Mandatory)][string]$Source) {
    $dst = Join-Path (Get-HarnessPrivateSubdir 'Data/reaper-harness') 'feed.wav'
    $sha = Get-HarnessSha256 $Source
    Copy-Item -LiteralPath $Source -Destination $dst -Force
    if ((Get-HarnessSha256 $dst) -cne $sha) { throw 'the feed source changed while it was being copied' }
}

# REAPER's cache key for a plugin file: the file name with every character other than ASCII letters, digits and '.'
# replaced by '_' (checked against the cache REAPER writes). Returns $null for names with non-ASCII characters,
# whose mapping is not known; those are reported as not shielded.
function Get-HarnessCacheKey([Parameter(Mandatory)][string]$Name) {
    if ($Name -match '[^\x20-\x7e]') { return $null }
    $Name -replace '[^A-Za-z0-9.]', '_'
}

# The time stamp REAPER stores: the FILETIME of the binary's last write, as 16 hex digits in little-endian byte order.
function ConvertTo-HarnessCacheStamp([datetime]$LastWriteUtc) {
    -join ([BitConverter]::GetBytes($LastWriteUtc.ToFileTimeUtc()) | ForEach-Object { $_.ToString('X2') })
}

# Pure function (the self-test drives it directly). Text: the cache file. Items: what REAPER would scan, in its order,
# each @{ Key; Stamp } (several items can share a key). Keep: keys of the configured bundles. Every [vstcache] line of
# a kept key is removed. For any other key whose cached stamp matches none of its items (or that has no line), its
# lines (including "key<n=" sub-entries of shell plugins) are replaced by one "key=<stamp of the first item>".
# Everything else stays byte for byte. Returns @{ Text; Added; Replaced; Removed }.
function Update-HarnessScanCacheText {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [object[]]$Items = @(), [string[]]$Keep = @())
    $eol = $Text.Contains("`r`n") ? "`r`n" : "`n"
    $lines = [Collections.Generic.List[string]]::new([string[]]($Text -split '\r?\n'))
    if ($lines.Count -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }
    $head = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i].Trim() -ieq '[vstcache]') { $head = $i; break } }
    if ($head -lt 0) { $lines.Insert(0, '[vstcache]'); $head = 0 }
    $end = $head + 1
    while ($end -lt $lines.Count -and -not $lines[$end].TrimStart().StartsWith('[')) { $end++ }
    $keyOf = {
        param([string]$Line)
        $eq = $Line.IndexOf('='); if ($eq -lt 1) { return $null }
        $k = $Line.Substring(0, $eq); $lt = $k.IndexOf('<')
        ($lt -ge 0) ? $k.Substring(0, $lt) : $k
    }
    $stamps = @{}
    for ($i = $head + 1; $i -lt $end; $i++) {
        $eq = $lines[$i].IndexOf('=')
        if ($eq -lt 1 -or $lines[$i].Substring(0, $eq).Contains('<')) { continue }
        $stamps[$lines[$i].Substring(0, $eq)] = $lines[$i].Substring($eq + 1).Split(',')[0]
    }
    $want = [ordered]@{}
    foreach ($it in $Items) {
        if ($it.Key -cin $Keep) { continue }
        if (-not $want.Contains($it.Key)) { $want[$it.Key] = [Collections.Generic.List[string]]::new() }
        $want[$it.Key].Add($it.Stamp)
    }
    $drop = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($k in $Keep) { $null = $drop.Add($k) }
    $write = [Collections.Generic.List[string]]::new()
    $added = 0; $replaced = 0
    foreach ($k in $want.get_Keys()) {
        if ($stamps.ContainsKey($k) -and $want[$k] -ccontains $stamps[$k]) { continue }
        if ($stamps.ContainsKey($k)) { $replaced++ } else { $added++ }
        $null = $drop.Add($k)
        $write.Add("$k=$($want[$k][0])")
    }
    $removed = 0
    $out = [Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($i -gt $head -and $i -lt $end) {
            $k = & $keyOf $lines[$i]
            if ($null -ne $k -and $drop.Contains($k)) { if ($k -cin $Keep) { $removed++ }; continue }
        }
        $out.Add($lines[$i])
        if ($i -eq $head) { $out.AddRange($write) }
    }
    [pscustomobject]@{ Text = ($out -join $eol) + $eol; Added = $added; Replaced = $replaced; Removed = $removed }
}

# That of the Mac, also for a PowerShell that runs under Rosetta: .NET asks for that
function Get-MacArchitecture { [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture }

# The two Library directories a Mac has plugins in: that of the machine and that of the account
function Get-MacLibraries { '/Library', [IO.Path]::Join((Get-HarnessAccountHome), 'Library') }

# What REAPER has for its scan on this platform: PathKey (the plugin path in reaper.ini), Cache (the file), System (the
# directories it scans whatever the path says, written before the private one), Also (more that are shielded, in case
# it scans them) and Units (where the Audio Units are). On macOS it keeps both by architecture; only the names on Apple
# silicon have been seen.
function Get-ScanPlaces {
    if (-not (Test-HarnessMac)) { return [pscustomobject]@{ PathKey = 'vstpath64'; Cache = 'reaper-vstplugins64.ini'; System = $script:SystemVst3Dirs; Also = @(); Units = @() } }
    if ((Get-MacArchitecture) -cne 'Arm64') { Stop-Plugin 'this Mac has no Apple silicon: what REAPER calls its plugin path and its cache there is not known, so other plugins could not be kept out' }
    $roots = @(Get-MacLibraries)
    [pscustomobject]@{
        PathKey = 'vstpath_arm64'; Cache = 'reaper-vstplugins_arm64.ini'
        System = @($roots | ForEach-Object { "$_/Audio/Plug-Ins/VST3" }); Also = @($roots | ForEach-Object { "$_/Audio/Plug-Ins/VST" })
        Units = @($roots | ForEach-Object { "$_/Audio/Plug-Ins/Components" })
    }
}

# Pure function: the vstpath64 value with the private plugins directory last. REAPER keeps one plugin per file name
# and the directory scanned last wins (measured on REAPER 7: with the private directory first, a release build of the
# same name in the system VST3 directory was loaded instead of the private copy). REAPER appends its two system VST3
# directories when they are missing, so they (System) are written explicitly before the private directory.
function Get-HarnessPluginPathValue {
    param([AllowEmptyString()][string]$Current = '', [Parameter(Mandatory)][string]$Private, [string[]]$System = $script:SystemVst3Dirs)
    $same = { param($a, $b) [string]::Equals($a.TrimEnd([IO.Path]::DirectorySeparatorChar), $b.TrimEnd([IO.Path]::DirectorySeparatorChar), [StringComparison]::OrdinalIgnoreCase) }
    $parts = [Collections.Generic.List[string]]::new()
    foreach ($p in @($Current -split ';' | ForEach-Object { $_.Trim($script:IniBlanks) } | Where-Object { $_ })) {
        if (& $same ([Environment]::ExpandEnvironmentVariables($p)) $Private) { continue }
        if (-not ($parts | Where-Object { & $same $_ $p })) { $parts.Add($p) }
    }
    foreach ($d in $System) { if (-not ($parts | Where-Object { & $same $_ $d })) { $parts.Add($d) } }
    $parts.Add($Private)
    $parts -join ';'
}

$script:SystemVst3Dirs = '%COMMONPROGRAMFILES%\VST3', '%LOCALAPPDATA%\Programs\Common\VST3'

$script:IniBlanks = [char[]]" `t`r"

# The plugin path as the pinned private ini has it. The ini is read and written one character per byte, so that every byte
# of it stays. A path in it is UTF-8 (seen with REAPER 7.82 on Windows, taken to be so on macOS) and has to be made out of those
# bytes, or a directory with an accent in its name is not found and what is in it not shielded; Set-HarnessPluginPath does
# the opposite before it writes. What REAPER makes of other bytes is not known, so those stop the run.
function Get-IniPluginPath([string]$PathKey) {
    $ini = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes((Join-Path (Get-HarnessPinnedCfgDir) 'reaper.ini')))
    $m = [regex]::Match($ini, "(?im)^$PathKey=(.*)`$")
    $kept = $m.Success ? $m.Groups[1].Value : ''
    try { $kept = [Text.UTF8Encoding]::new($false, $true).GetString([Text.Encoding]::Latin1.GetBytes($kept)) }
    catch { Stop-Plugin "$PathKey in the private reaper.ini is not UTF-8, so the directories in it cannot be told: write it again in UTF-8, or take the line out" }
    $kept.Trim($script:IniBlanks) # after it, and of these only: any other space is part of a name, or the last byte of a letter
}

# Writes that order into the pinned private ini. Returns whether the ini changed.
function Set-HarnessPluginPath {
    $places = Get-ScanPlaces
    $value = Get-HarnessPluginPathValue -Current (Get-IniPluginPath $places.PathKey) -Private (Join-Path (Get-HarnessPinnedCfgDir) 'plugins') -System $places.System
    Set-HarnessIniValue -Section REAPER -Key $places.PathKey -Value ([Text.Encoding]::Latin1.GetString([Text.Encoding]::UTF8.GetBytes($value)))
}

# The directories REAPER scans for VST plugins: the vstpath64 of the private ini plus the two system VST3 directories
# REAPER always appends. The private plugins directory is excluded (its bundles are the ones under test). The root of a
# drive, written D:\ or D:, is that root and never the current directory there. On macOS ~/ is the home directory.
function Get-HarnessForeignScanDirs {
    $cfgDir = Get-HarnessPinnedCfgDir
    $privateDir = Join-Path $cfgDir 'plugins'
    $places = Get-ScanPlaces
    $listed = @((Get-IniPluginPath $places.PathKey) -split ';' | Where-Object { $_ })
    $found = [Collections.Generic.List[string]]::new()
    foreach ($d in @($listed) + $places.System + $places.Also) {
        $x = [Environment]::ExpandEnvironmentVariables($d)
        if ((Test-HarnessMac) -and $x -cmatch '\A~(?=/|\z)') { $x = (Get-HarnessAccountHome) + $x.Substring(1) }
        if (-not [IO.Path]::IsPathRooted($x)) { continue }
        if ($x -match '^[A-Za-z]:$') { $x += [IO.Path]::DirectorySeparatorChar }
        $x = Remove-HarnessEndSeparator ([IO.Path]::GetFullPath($x))
        if ([string]::Equals($x, [IO.Path]::GetFullPath($privateDir), [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not ($found | Where-Object { [string]::Equals($_, $x, [StringComparison]::OrdinalIgnoreCase) })) { $found.Add($x) }
    }
    , $found.ToArray()
}

# Files REAPER would scan under Dirs: *.vst3 bundles and files and *.dll files, recursively, but nothing inside a
# .vst3 bundle. Stamp: the last write time of the binary (inside a bundle: Contents\x86_64-win\<name>). Bundles
# without a Windows binary are skipped (REAPER cannot load them). Returns @{ Items; Files (how many); Unshielded (count
# of names without a known key) }.
function Get-HarnessScanItems([string[]]$Dirs) {
    if (Test-HarnessMac) { return Get-MacScanItems $Dirs }
    $scanned = [Collections.Generic.List[object]]::new()
    $unshielded = 0
    foreach ($d in $Dirs) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        $queue = [Collections.Generic.Queue[string]]::new(); $queue.Enqueue($d)
        while ($queue.Count) {
            $dir = $queue.Dequeue()
            $children = try { @([IO.DirectoryInfo]::new($dir).GetFileSystemInfos() | Sort-Object Name) } catch { @() }
            foreach ($c in $children) {
                $isDir = $c -is [IO.DirectoryInfo]
                if ($c.Name -match '\.vst3$') {
                    $bin = $isDir ? (Get-HarnessBundleBinary $c.FullName) : $c.FullName
                    if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) { continue }
                } elseif (-not $isDir -and $c.Name -match '\.dll$') {
                    $bin = $c.FullName
                } else {
                    if ($isDir -and -not ($c.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $queue.Enqueue($c.FullName) }
                    continue
                }
                $key = Get-HarnessCacheKey $c.Name
                if ($null -eq $key) { $unshielded++; continue }
                $scanned.Add([pscustomobject]@{ Key = $key; Stamp = (ConvertTo-HarnessCacheStamp ([IO.File]::GetLastWriteTimeUtc($bin))) })
            }
        }
    }
    [pscustomobject]@{ Items = $scanned.ToArray(); Files = $scanned.Count; Unshielded = $unshielded }
}

# What has a name of that pattern in the directories and below, { Name; Real }: Real is the thing itself, or what a link
# leads to. A directory that is a link is followed, each real one once. What is in a bundle is not looked at. A directory
# that is there and cannot be listed has an entry without Real: macOS decides per program what may be read, so REAPER may
# well see what is in it.
function Get-MacEntries([string[]]$Dirs, [string]$Pattern) {
    $been = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $queue = [Collections.Generic.Queue[string]]::new([string[]]$Dirs)
    while ($queue.Count) {
        $dir = $queue.Dequeue()
        try {
            if (-not $been.Add((Resolve-HarnessRealPath $dir))) { continue }
            $children = @([IO.DirectoryInfo]::new($dir).GetFileSystemInfos() | Sort-Object Name)
        } catch [IO.DirectoryNotFoundException] { continue } catch { [pscustomobject]@{ Name = $dir; Real = $null }; continue }
        foreach ($c in $children) {
            $real = $c
            if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { $real = try { $c.ResolveLinkTarget($true) } catch { $null } }
            if (-not $real -or -not $real.Exists) { continue }
            if ($c.Name -match $Pattern) { [pscustomobject]@{ Name = $c.Name; Real = $real } } elseif ($real -is [IO.DirectoryInfo]) { $queue.Enqueue($c.FullName) }
        }
    }
}

# The same on macOS: *.vst3 and *.vst, which are directories there, and *.dylib. Not even whether there is a program in a
# bundle is looked at: one entry too many does no harm. Stamp: the time of the bundle itself, in whole seconds. The
# seconds are seen in files REAPER wrote, and on one Mac REAPER left every plugin alone that had such an entry, with the
# time of the bundle (docs/validation/2026-12-25-reaper-on-macos.md, also for what is below). Every file has a line for each way
# its name can be spelled; unshielded is what may be in a directory that cannot be listed, counted as one.
function Get-MacScanItems([string[]]$Dirs) {
    $seenThere = @(Get-MacEntries $Dirs '(?i)\.(vst3|vst|dylib)$')
    $found = @($seenThere | Where-Object { $_.Real })
    $scanned = foreach ($entry in $found) {
        $written = $entry.Real.LastWriteTimeUtc
        $stamp = ConvertTo-HarnessCacheStamp $written.AddTicks(-($written.Ticks % [TimeSpan]::TicksPerSecond))
        foreach ($key in (Get-MacCacheKeys $entry.Name)) { [pscustomobject]@{ Key = $key; Stamp = $stamp } }
    }
    [pscustomobject]@{ Items = @($scanned); Files = $found.Count; Unshielded = $seenThere.Count - $found.Count }
}

# The Audio Units of the *.component bundles there, by what their Info.plist says (AudioComponents): @{ Units; Unshielded }.
# A unit: Main and Rest, its line in each of the two files REAPER keeps them in (Update-MacUnitCache). Unshielded: how
# many directories, bundles or units have no line, because they cannot be read or a line cannot hold what they say.
function Get-MacUnits([string[]]$Dirs) {
    $unshielded = 0
    $units = foreach ($entry in (Get-MacEntries $Dirs '(?i)\.component$')) {
        if (-not $entry.Real) { $unshielded++; continue }
        $rows = @(try { (Read-PropertyList ([IO.Path]::Join($entry.Real.FullName, 'Contents/Info.plist'))).SelectNodes("/plist/dict/key[.='AudioComponents']/following-sibling::*[1][self::array]/dict") } catch { })
        if (-not $rows.Count) { $unshielded++ }
        foreach ($row in $rows) {
            $says = @{}
            foreach ($field in 'name', 'type', 'subtype', 'manufacturer') { $says[$field] = (@($row.SelectNodes("key[.='$field']/following-sibling::*[1][self::string]")) | ForEach-Object { $_.InnerText }) -join "`n" }
            $codes = foreach ($field in 'type', 'subtype', 'manufacturer') { if ($says[$field] -cmatch '^[ -~]{4}\z') { [Buffers.Binary.BinaryPrimitives]::ReadUInt32BigEndian([Text.Encoding]::ASCII.GetBytes($says[$field])) } }
            $called = $says.name.Trim()
            if (@($codes).Count -ne 3 -or $called -notmatch '^[^\p{Cc}="\[;][^\p{Cc}="]*\z') { $unshielded++; continue }
            $quoted = ($called -match '\s') ? "`"$called`"" : $called
            [pscustomobject]@{ Main = "$called=$(($says.type -ceq 'aumu') ? '<inst>' : '<!inst>')"; Rest = "AU $quoted $quoted $($codes[0]) 8 $($codes -join ' ')" }
        }
    }
    [pscustomobject]@{ Units = @($units); Unshielded = $unshielded }
}

# The scan shield for Audio Units. REAPER for macOS loads each one it has no lines for, whatever a run is about: one in
# reaper-auplugins_arm64.ini (is it an instrument), one in reaper-auplugins_arm64-bc.ini (its codes, as numbers). With
# both it left 19 of others alone on one Mac. What REAPER wrote there itself stays. Those of the plugin under test are
# shielded too: what is tested here is its VST3. Returns @{ Dirs; Scanned; Added; Unshielded }.
function Update-MacUnitCache([string]$cfgDir) {
    $unitDirs = @((Get-ScanPlaces).Units)
    $known = Get-MacUnits $unitDirs
    $enc = [Text.Encoding]::Latin1
    $asBytes = { param([string]$Shown) $enc.GetString([Text.Encoding]::UTF8.GetBytes($Shown)) }
    $added = 0
    foreach ($part in @{ File = 'reaper-auplugins_arm64.ini'; Field = 'Main'; Head = '[auplugins]' }, @{ File = 'reaper-auplugins_arm64-bc.ini'; Field = 'Rest'; Head = '' }) {
        $cache = [IO.Path]::Join($cfgDir, $part.File)
        $old = [IO.File]::Exists($cache) ? $enc.GetString([IO.File]::ReadAllBytes($cache)) : ''
        $lines = [Collections.Generic.List[string]]::new([string[]]@($old -split '\r?\n' | Where-Object { $_ }))
        $has = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $keyOf = { param([string]$each) $part.Head ? ($each -split '=', 2)[0] : $each } # of an ini the key counts: REAPER may have written another value
        $headless = $part.Head -and -not $lines.Contains($part.Head)
        $counts = $headless -or -not $part.Head # a line of another section says nothing about this one; without the head the first ones come under it
        foreach ($held in $lines) { if ($part.Head -and $held.StartsWith('[')) { $counts = $held -ceq $part.Head } elseif ($counts) { $null = $has.Add((& $keyOf $held)) } }
        $new = @($known.Units | ForEach-Object { & $asBytes $_.($part.Field) } | Where-Object { $has.Add((& $keyOf $_)) })
        if (-not $new.Count -and -not ($headless -and $has.get_Count())) { continue }
        $added += $new.Count
        if ($headless) { $lines.Insert(0, $part.Head) }
        $lines.InsertRange($lines.IndexOf($part.Head) + 1, [string[]]$new) # without a head at the top
        [IO.File]::WriteAllBytes($cache, $enc.GetBytes(($lines -join "`n") + "`n"))
    }
    [pscustomobject]@{ Dirs = $unitDirs.Count; Scanned = $known.Units.Count; Added = $added; Unshielded = $known.Unshielded }
}

# How REAPER spells a file name in its cache on macOS has been seen for ASCII names only. So a name gets every spelling
# it could have: with a _ for each other character, for each byte of it, or only for what an ini cannot hold; as it is
# and in both forms Unicode has for an accent. As the bytes of UTF-8, one character each, which is how the cache is kept here.
function Get-MacCacheKeys([string]$Name) {
    $asBytes = { param([string]$Shown) [Text.Encoding]::Latin1.GetString([Text.Encoding]::UTF8.GetBytes($Shown)) }
    $spelled = foreach ($form in $Name, $Name.Normalize('FormC'), $Name.Normalize('FormD')) {
        ($form -creplace '[^A-Za-z0-9.]', '_'), ((& $asBytes $form) -creplace '[^A-Za-z0-9.]', '_'), ((& $asBytes $form) -creplace '[\x00-\x20\x7F=\[\];<]', '_')
    }
    [Linq.Enumerable]::Distinct([string[]]$spelled, [StringComparer]::Ordinal)
}

# The scan shield for the pinned private configuration, on macOS with the Audio Units. Keep: bundle directory names of the
# configured plugins. Returns @{ Dirs; Scanned; Added; Replaced; Removed; Unshielded }.
function Update-HarnessScanCache {
    param([string[]]$Keep = @())
    $cfgDir = Get-HarnessPinnedCfgDir
    $mac = Test-HarnessMac
    $cache = Join-Path $cfgDir (Get-ScanPlaces).Cache
    $scanDirs = Get-HarnessForeignScanDirs
    $scan = Get-HarnessScanItems $scanDirs
    $enc = [Text.Encoding]::Latin1
    $old = (Test-Path -LiteralPath $cache -PathType Leaf) ? $enc.GetString([IO.File]::ReadAllBytes($cache)) : ($mac ? "[vstcache]`n" : "[vstcache]`r`n")
    $keys = @($Keep | ForEach-Object { $mac ? (Get-MacCacheKeys $_) : (Get-HarnessCacheKey $_) } | Where-Object { $_ })
    $r = Update-HarnessScanCacheText -Text $old -Items $scan.Items -Keep $keys
    if ($r.Text -cne $old) { [IO.File]::WriteAllBytes($cache, $enc.GetBytes($r.Text)) }
    $units = $mac ? (Update-MacUnitCache $cfgDir) : [pscustomobject]@{ Dirs = 0; Scanned = 0; Added = 0; Unshielded = 0 }
    [pscustomobject]@{
        Dirs = $scanDirs.Count + $units.Dirs; Scanned = $scan.Files + $units.Scanned; Added = $r.Added + $units.Added; Replaced = $r.Replaced; Removed = $r.Removed
        Unshielded = $scan.Unshielded + $units.Unshielded
    }
}

Export-ModuleMember -Function Get-HarnessPrivateSubdir, Read-HarnessModuleInfo, Get-HarnessBundleBinary, Get-HarnessMacReaperVersion, Get-HarnessClassFrom, Get-HarnessClassSays, Select-HarnessPluginClass, Get-HarnessTreeScan,
    Get-HarnessResourceHash, Get-HarnessResourceCheck, Get-HarnessPluginEntry, Install-HarnessPlugins, Get-HarnessJsfxInfo, Install-HarnessJsfx, Install-HarnessToolJsfx, Install-HarnessFeedWav, Get-HarnessCacheKey, ConvertTo-HarnessCacheStamp, Update-HarnessScanCacheText,
    Get-HarnessForeignScanDirs, Get-HarnessScanItems, Update-HarnessScanCache, Get-HarnessSha256, Get-HarnessPluginPathValue, Set-HarnessPluginPath
