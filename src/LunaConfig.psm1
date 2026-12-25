# SPDX-License-Identifier: MIT
#
# The configuration of the LUNA preview (schema "luna-preview-1"): strict reading, validation, defaults.
#   Read-HarnessLunaConfig -Path <file>
#       returns the configuration with its defaults filled in. Any problem throws "USAGE: config ..." listing every
#       problem: the caller exits with 64 before LUNA is touched.
#   Test-HarnessLunaConfigData -Raw <parsed data> -ConfigDir <dir>   the checks alone: { Problems; Config }
# What is returned: ConfigDir; FileSha256 (of the bytes that were parsed); Source { Seconds; File: '' for the generated
# signal, else the real path; Sha256 of that file as it was then }; Plugins (id -> { Id; LunaId; Bundle }, in order); Checks (a list of { Id; Plugins: ids;
# Expect: the one key of the file and its value, and silent = true if the check has it, as LunaJudge.psm1 reads it;
# RepeatIdentical; Realtime; RealtimeHeadSec }).

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Json', 'Config', 'Extensions', 'Wav', 'Plugins') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -ErrorAction Stop }

$script:Schema = 'luna-preview-1'
$script:IdPattern = '\A[a-z0-9][a-z0-9-]{0,62}\z'
$script:BundlePattern = '\A[^\\/:*?"<>|\u0000-\u001f]{1,120}\.vst3\z'
# LUNA's own name for a plugin. It becomes an argument of luna-tools, which reads one that starts with a dash as an option
$script:LunaIdPattern = '\A(?!-)\P{Cc}{1,200}\z'
$script:SourceFormats = 'pcm16', 'pcm24', 'pcm32', 'float32' # what luna-tools takes: our own reader knows float64 too
$script:MaxFileSeconds = 600 # as for a source file of a REAPER suite; every export is as long, and is read into memory whole

function Test-LunaNumber($Value, [double]$Low, [double]$High) { ($Value -is [long] -or $Value -is [double]) -and $Value -ge $Low -and $Value -le $High }
function Test-LunaText($Value, [string]$Pattern) { $Value -is [string] -and $Value -cmatch $Pattern }

# Whether Value is an object; adds a problem when it is none, for every key nobody knows and for every one that is missing
function Test-LunaObject($Value, [string]$At, [string[]]$Needed, [string[]]$Optional, [Collections.Generic.List[string]]$Problems) {
    if ($Value -isnot [Collections.IDictionary]) { $Problems.Add("${At}: must be an object"); return $false }
    # Ordinal, as every look-up of a key is: -cnotin takes a name with an invisible character in it for the name without it
    foreach ($k in $Value.get_Keys()) { if ([Array]::IndexOf([string[]]($Needed + $Optional), [string]$k) -lt 0) { $Problems.Add("${At}: unknown key '$k'") } }
    foreach ($k in $Needed) { if (-not $Value.Contains($k)) { $Problems.Add("${At}: missing '$k'") } }
    $true
}

# Whether every part of a WAV file ends within it. Our own reader stops at the samples; luna-tools reads on and refuses a
# file with a part behind them that was cut off, or with something else there that is no part of a WAV file at all.
function Test-LunaWavEnd([string]$Path) {
    $file = [IO.File]::OpenRead($Path)
    try {
        $reader = [IO.BinaryReader]::new($file)
        for ($start = 12L; $start + 8 -le $file.Length; $start += 8 + $size + $size % 2) {
            $file.Position = $start + 4
            $size = [long]$reader.ReadUInt32()
            if ($start + 8 + $size -gt $file.Length) { return $false }
        }
        $true
    } finally { $file.Dispose() }
}

function Get-LunaSource($Node, [string]$ConfigDir, [Collections.Generic.List[string]]$Problems) {
    if (-not (Test-LunaObject $Node 'config.source' @() @('seconds', 'file') $Problems)) { return }
    if ($Node.Contains('seconds') -eq $Node.Contains('file')) { $Problems.Add("config.source: needs exactly one of 'seconds' and 'file'"); return }
    if ($Node.Contains('seconds')) {
        if (Test-LunaNumber $Node['seconds'] 1 120) { return [pscustomobject]@{ Seconds = [double]$Node['seconds']; File = ''; Sha256 = $null } }
        $Problems.Add('config.source.seconds: must be a number from 1 to 120'); return
    }
    if (-not (Test-LunaText $Node['file'] '\A[^\u0000-\u001f]{1,260}\z')) { $Problems.Add('config.source.file: must be a path relative to the configuration file'); return }
    try { $real = Resolve-HarnessExtensionPath -ConfigDir $ConfigDir -Relative $Node['file'] -What 'source' }
    catch { $Problems.Add('config.source.file: ' + ($_.Exception.Message -clike 'USAGE: *' ? $_.Exception.Message.Substring(7) : 'is no path that can be resolved')); return }
    $header = try { Read-HarnessWavHeader $real } catch { $null }
    if ($null -eq $header -or $header.Frames -lt 1) { $Problems.Add('config.source.file: is not a WAV file with samples in it'); return }
    if ($header.Format -cnotin $script:SourceFormats) { $Problems.Add("config.source.file: is $($header.Format), and has to be 16, 24 or 32 bit integer or 32 bit float"); return }
    if ($header.Frames / [double]$header.Rate -gt $script:MaxFileSeconds) { $Problems.Add("config.source.file: is longer than $($script:MaxFileSeconds) s"); return }
    # The file can be gone or locked by now. That is a problem like the others, without the text of the error, which has the path
    try { $whole = Test-LunaWavEnd $real; $sha = Get-HarnessSha256 $real } catch { $Problems.Add('config.source.file: cannot be read to its end'); return }
    if (-not $whole) { $Problems.Add('config.source.file: has something behind its samples that is cut off or is no part of a WAV file, which luna-tools refuses; export the file again'); return }
    [pscustomobject]@{ Seconds = $header.Frames / [double]$header.Rate; File = $real; Sha256 = $sha }
}

# SourceSec: the length of the source, $null when that has a problem of its own
function Get-LunaCheck($Node, [string]$At, $Known, $SourceSec, [Collections.Generic.List[string]]$Problems) {
    if (-not (Test-LunaObject $Node $At @('id', 'plugins', 'expect') @('repeatIdentical', 'silent', 'realtime', 'realtimeHeadSec') $Problems)) { return }
    $given = { param([string]$Key, $Default) $Node.Contains($Key) ? $Node[$Key] : $Default }
    if ($Node.Contains('id') -and -not (Test-LunaText $Node['id'] $script:IdPattern)) { $Problems.Add("$At.id: must match $($script:IdPattern)") }
    $ids = $Node.Contains('plugins') ? $Node['plugins'] : @('') # not through a block, which would unroll a list of one
    if ($ids -isnot [object[]] -or $ids.Count -lt 1) { $Problems.Add("$At.plugins: must be a list of at least one plugin id") }
    elseif ($Node.Contains('plugins')) { foreach ($p in $ids) { if ($p -isnot [string] -or -not $Known.Contains($p)) { $Problems.Add("$At.plugins: '$p' is not in config.plugins") } } }
    if ($Node.Contains('expect') -and (Test-LunaObject $Node['expect'] "$At.expect" @() @('same', 'changedAtLeastDb', 'differenceAtMostDb') $Problems)) {
        $expect = $Node['expect']
        if ($expect.get_Count() -ne 1) { $Problems.Add("$At.expect: needs exactly one of same, changedAtLeastDb, differenceAtMostDb") }
        if ($expect.Contains('same') -and -not ($expect['same'] -is [bool] -and $expect['same'])) { $Problems.Add("$At.expect.same: can only be true") }
        foreach ($k in 'changedAtLeastDb', 'differenceAtMostDb') { if ($expect.Contains($k) -and -not (Test-LunaNumber $expect[$k] -300 0)) { $Problems.Add("$At.expect.${k}: must be a number from -300 to 0") } }
    }
    $expected = [ordered]@{}
    if ($Node['expect'] -is [Collections.IDictionary]) { foreach ($k in $Node['expect'].get_Keys()) { $expected[$k] = $Node['expect'][$k] } }
    if ($Node['silent'] -is [bool] -and $Node['silent']) {
        if (-not $expected.Contains('changedAtLeastDb')) { $Problems.Add("$At.silent: only goes with expect.changedAtLeastDb") }
        $expected.silent = $true
    }
    foreach ($k in 'repeatIdentical', 'silent', 'realtime') { if ($Node.Contains($k) -and $Node[$k] -isnot [bool]) { $Problems.Add("$At.${k}: must be true or false") } }
    $headSec = $Node.Contains('realtimeHeadSec') ? $Node['realtimeHeadSec'] : 0.0 # as the plugins above: [0.5] is no number
    if (-not (Test-LunaNumber $headSec 0 5)) { $Problems.Add("$At.realtimeHeadSec: must be a number from 0 to 5") }
    elseif ($null -ne $SourceSec -and $headSec -ge $SourceSec) { $Problems.Add("$At.realtimeHeadSec: must be shorter than the source, or nothing is left to compare") }
    [pscustomobject]@{
        Id = $Node['id']; Plugins = $ids; Expect = $expected; RepeatIdentical = (& $given 'repeatIdentical' $true)
        Realtime = (& $given 'realtime' $false); RealtimeHeadSec = $headSec
    }
}

function Test-HarnessLunaConfigData {
    param([AllowNull()]$Raw, [Parameter(Mandatory)][string]$ConfigDir)
    $bad = [Collections.Generic.List[string]]::new()
    $source = $null; $plugins = [ordered]@{}; $checks = @()
    if (Test-LunaObject $Raw 'config' @('schema', 'source', 'plugins', 'checks') @() $bad) {
        if ($Raw.Contains('schema') -and -not (Test-LunaText $Raw['schema'] "\A$($script:Schema)\z")) { $bad.Add("config.schema: must be '$($script:Schema)'") }
        if ($Raw.Contains('source')) { $source = Get-LunaSource $Raw['source'] $ConfigDir $bad }
        $named = $Raw.Contains('plugins') ? $Raw['plugins'] : [ordered]@{}
        if ($named -isnot [Collections.IDictionary]) { $bad.Add('config.plugins: must be an object'); $named = [ordered]@{} }
        foreach ($id in $named.get_Keys()) {
            if ($id -cnotmatch $script:IdPattern) { $bad.Add("config.plugins: the id '$id' does not match $($script:IdPattern)") }
            $p = $named[$id]
            if (-not (Test-LunaObject $p "config.plugins.$id" @('lunaId', 'bundle') @() $bad)) { continue }
            if ($p.Contains('lunaId') -and -not (Test-LunaText $p['lunaId'] $script:LunaIdPattern)) { $bad.Add("config.plugins.$id.lunaId: must be 1 to 200 characters without a control character, and not start with a dash") }
            if ($p.Contains('bundle') -and -not (Test-LunaText $p['bundle'] $script:BundlePattern)) { $bad.Add("config.plugins.$id.bundle: must be the plain name of a .vst3 bundle") }
            $plugins[$id] = [pscustomobject]@{ Id = $id; LunaId = $p['lunaId']; Bundle = $p['bundle'] }
        }
        # One plugin of LUNA comes from one bundle: with two, what is installed would be proven for one and heard from the other
        foreach ($same in @($plugins.get_Values() | Where-Object { $_.LunaId -is [string] } | Group-Object -Property LunaId -CaseSensitive)) {
            if (@($same.Group | ForEach-Object { "$($_.Bundle)".ToLowerInvariant() } | Sort-Object -Unique).Count -gt 1) { $bad.Add("config.plugins: $($same.Group.Id -join ' and ') have the same lunaId and different bundles") }
        }
        $list = $Raw.Contains('checks') ? $Raw['checks'] : @()
        if ($Raw.Contains('checks') -and ($list -isnot [object[]] -or $list.Count -lt 1)) { $bad.Add('config.checks: must be a list of at least one check') }
        elseif ($Raw.Contains('checks')) {
            $checks = @(for ($i = 0; $i -lt $list.Count; $i++) { Get-LunaCheck $list[$i] "config.checks[$i]" $named ($source ? $source.Seconds : $null) $bad })
            foreach ($twice in @($checks | Group-Object -Property Id -CaseSensitive | Where-Object { $_.Name -and $_.Count -gt 1 })) { $bad.Add("config.checks: the id '$($twice.Name)' is used more than once") }
            $used = @($checks | ForEach-Object { $_.Plugins })
            # What a check that is no object, or names no plugins in a list, was to use is not known
            $complete = -not @($list | Where-Object { $_ -isnot [Collections.IDictionary] -or $_['plugins'] -isnot [object[]] -or -not $_['plugins'].Count }).Count
            foreach ($id in $named.get_Keys()) { if ($complete -and $id -cnotin $used) { $bad.Add("config.plugins.${id}: no check uses it") } }
        }
    }
    [pscustomobject]@{ Problems = $bad.ToArray(); Config = ($bad.Count ? $null : [pscustomobject]@{ Source = $source; Plugins = $plugins; Checks = $checks }) }
}

function Read-HarnessLunaConfig([Parameter(Mandatory)][string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-Usage "config: file not found: $(Split-Path -Leaf $Path)" }
    # One read: the hash the run records is the hash of the bytes it parsed
    $bytes = [IO.File]::ReadAllBytes($Path)
    $reader = [IO.StreamReader]::new([IO.MemoryStream]::new($bytes), [Text.Encoding]::UTF8, $true)
    try { $parsed = ConvertFrom-HarnessJson $reader.ReadToEnd() } catch { Stop-Usage "config: $($_.Exception.Message)" } finally { $reader.Dispose() }
    $dir = Split-Path -Parent (Get-Item -LiteralPath $Path).FullName
    $result = Test-HarnessLunaConfigData -Raw $parsed -ConfigDir $dir
    if ($result.Problems.Count) { Stop-Usage ("config has $($result.Problems.Count) problem(s): " + ($result.Problems -join '; ')) }
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $result.Config | Add-Member -NotePropertyMembers ([ordered]@{ ConfigDir = $dir; FileSha256 = $sha }) -PassThru
}

Export-ModuleMember -Function Read-HarnessLunaConfig, Test-HarnessLunaConfigData
