# SPDX-License-Identifier: MIT
#
# Calling luna-tools, the only way the LUNA preview reaches LUNA. The harness starts it, reads its one line of JSON and
# never talks to LUNA itself.
#   Get-HarnessLunaToolsLock [-Path <file>]        luna-tools.lock.json: { Version; Commit; Files (relative path -> SHA-256) }
#   Assert-HarnessLunaTools -Directory -Lock       the files are exactly the pinned ones ("REFUSED: ..." if not); returns the full path
#   Resolve-HarnessNode [-Node <file>]             the Node executable, 22 or newer ("USAGE: ..." if there is none)
#   New-HarnessLunaScratch / Remove-HarnessLunaScratch -Path   a directory of this run's own for luna-tools' sessions; the
#       second one removes it only when it is empty and says whether it is gone: $false is a leftover
#   New-HarnessLunaTool -Node -Directory -Lock -SdkDirectory -ScratchDir [-AllowSound]   what a call needs: Directory is the
#       checkout of luna-tools and Lock what it has to be. Its LeftBehind is true as soon as a call left something behind, or was cut off before anybody could know; after Ctrl+C
#       too, when Invoke-HarnessLunaTool returns nothing
#   Get-HarnessLunaTimeLimit -Command [-LengthSec] [-PluginTimeoutSec] [-Realtime]   seconds
#   Invoke-HarnessLunaTool -Tool -Command -Options -TimeoutSec [-First]   the only call that starts luna-tools. It compares
#       the files with the pinned ones first, every time, and throws "REFUSED: ..." with nothing started if they differ
#       Options: plugins { Id }; render { Wav; Out; Inserts (LUNA ids); PluginTimeoutSec; Realtime }. First: the first call of its command
#       returns { Exit; Answer; Code; Status; Why; Stopped; LeftBehind }:
#       Status   'OK', 'INCOMPLETE', and with -First also 'SKIPPED' and 'REFUSED' (exit 64), see $script:Codes
#       Answer   the fields of $script:Fields and the versions, $null when the answer was not usable; plugins: listed;
#                render: insertsLoaded, one true or false for each insert, in order
#       Code     luna-tools' error code, 'unknown' for one that is not in the table, '' without one
#       Stopped  '' (it ended by itself), 'asked' (its input was closed, it cleaned up and ended), 'hard' (it was ended)
# What LUNA and luna-tools say is untrusted, and holds paths and names: nothing but the fields listed here is taken over,
# no message, warning, path or name, and nothing of stderr. Why is always a sentence of this file.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Guard', 'Json', 'Config', 'Plugins') { Import-Module (Join-Path $PSScriptRoot "$m.psm1") -ErrorAction Stop }

$script:Repository = 'https://github.com/synchain-oss/luna-tools'
$script:VersionPattern = '\A[0-9A-Za-z.+-]{1,40}\z'

# luna-tools' error codes (its docs/JSON.md): the command whose first call has an outcome of its own, that outcome, and
# what we say about it. Everywhere else an error is INCOMPLETE.
$script:Codes = [ordered]@{
    bad_args            = 'status', 'REFUSED', 'it did not accept how it was called'
    sdk_missing         = 'status', 'REFUSED', 'there is no LUNA Builder SDK in the directory given as -LunaSdk; it has to be the dist directory of the SDK'
    sdk_load_failed     = 'status', 'REFUSED', 'the LUNA Builder SDK in the directory given as -LunaSdk could not be loaded'
    not_running         = 'status', 'SKIPPED', 'LUNA is not running'
    connect_failed      = 'status', 'SKIPPED', 'no connection to LUNA came up (it is still starting or hangs, or another program answers in its place)'
    disconnected        = '', '', 'the connection to LUNA was lost'
    session_open        = 'render', 'SKIPPED', 'another session is open in LUNA'
    plugin_not_listed   = '', '', 'LUNA does not list the plugin under this ID: it lists it under another one, or has not scanned it yet (a new plugin has to be scanned in the settings of LUNA, under Plug-Ins)'
    plugin_load_failed  = '', '', 'LUNA did not load a plugin, or reports an error for it'
    plugin_load_timeout = '', '', 'a plugin was not loaded in time'
    import_failed       = '', '', 'LUNA did not import the source'
    render_failed       = '', '', 'the export failed, did not finish in time or left no usable file'
    render_file_missing = '', '', 'LUNA reported the export as finished, but there is no file'
    already_exists      = '', '', 'LUNA already has a session with the identity of the new scratch session'
    invalid_response    = '', '', 'what LUNA answered when the scratch session was created makes no sense'
    identity_mismatch   = '', '', 'a session in LUNA has either the identity or the name of the scratch session, but not both'
    no_effect           = '', '', 'LUNA made no track in the scratch session'
    session_gone        = '', '', 'somebody closed the scratch session during the run'
    not_scratch         = '', '', 'the scratch session did not pass the check before the cleanup, so it was left alone'
    close_failed        = '', '', 'the scratch session could not be closed'
    delete_failed       = '', '', 'LUNA did not delete the scratch session'
    name_in_use         = '', '', 'something else in LUNA has the name of the scratch session, so nothing was deleted'
    not_listed          = '', '', 'LUNA does not list the scratch session, so it was closed but not deleted'
    cleanup_failed      = '', '', 'the cleanup of the scratch session failed'
    luna_error          = '', '', 'LUNA or its SDK refused a request or did not answer it'
    internal            = '', '', 'it met an error of its own'
    interrupted         = '', '', 'it was asked to stop'
}
$script:UnknownCode = '', '', 'it reported an error this version of the harness does not know'

# What is taken over from an answer: our name -> path in the answer, type, lowest and highest value. A type ending in ? may
# be missing or null, which is what luna-tools says when LUNA did not say. One ending in ~ is only for the record: a value
# that makes no sense is null, and does not cost an answer that says everything else.
$script:Fields = @{
    status  = [ordered]@{
        bufferSize = 'ioBufferSize', 'int~', 1, 1e6; sampleRate = 'sampleRate', 'num~', 1, 1e7
        sessions = 'openSessions.count', 'int?', 0, 1e6; scratchSessions = 'openSessions.scratchCount', 'int?', 0, 1e6; otherSessions = 'openSessions.otherCount', 'int?', 0, 1e6
    }
    plugins = [ordered]@{}
    render  = [ordered]@{
        created = 'session.created', 'bool', 0, 0; removed = 'cleanup.removed', 'bool', 0, 0; leftBehind = 'cleanup.leftBehind', 'bool', 0, 0
    }
}

function Stop-LunaRefuse([string]$Why) { throw [System.InvalidOperationException]::new("REFUSED: $Why") }

# SHA-256 of a file with LF line ends, so a checkout on Windows has the hashes of the commit
function Get-HarnessLunaFileHash([Parameter(Mandatory)][string]$Path) {
    $latin = [Text.Encoding]::Latin1 # one character for each byte: only the line ends change
    $lf = $latin.GetString([IO.File]::ReadAllBytes($Path)).Replace("`r`n", "`n")
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($latin.GetBytes($lf))).ToLowerInvariant()
}

function Get-HarnessLunaToolsLock([string]$Path = (Join-Path $PSScriptRoot '../luna-tools.lock.json')) {
    $no = { param([string]$Why) Stop-LunaRefuse "luna-tools.lock.json $Why" }
    $raw = try { ConvertFrom-HarnessJson ([IO.File]::ReadAllText($Path)) } catch { & $no 'is missing or is no JSON' }
    if ($raw -isnot [Collections.IDictionary] -or (@($raw.get_Keys() | Sort-Object) -join ',') -cne 'commit,files,repository,schema,version') { & $no 'has other keys than schema, repository, version, commit and files' }
    if ($raw['schema'] -isnot [long] -or $raw['schema'] -ne 1 -or $raw['repository'] -isnot [string] -or $raw['repository'] -cne $script:Repository) { & $no "is not schema 1 for $($script:Repository)" }
    if ($raw['version'] -isnot [string] -or $raw['version'] -cnotmatch '\A\d+\.\d+\.\d+\z' -or $raw['commit'] -isnot [string] -or $raw['commit'] -cnotmatch '\A[0-9a-f]{40}\z') { & $no 'has no version, or no commit of 40 hex digits' }
    $files = $raw['files']
    if ($files -isnot [Collections.IDictionary] -or -not $files.Contains('package.json') -or -not $files.Contains('bin/luna-tools.mjs')) { & $no 'does not list package.json and bin/luna-tools.mjs' }
    foreach ($rel in $files.get_Keys()) {
        if ($rel -cnotmatch '\A(?:package\.json|(?:bin|src)(?:/[A-Za-z0-9_-][A-Za-z0-9._-]*)+)\z') { & $no 'lists something else than package.json and files under bin/ and src/' }
        if ($files[$rel] -isnot [string] -or $files[$rel] -cnotmatch '\A[0-9a-f]{64}\z') { & $no "has no SHA-256 for $rel" }
    }
    [pscustomobject]@{ Version = $raw['version']; Commit = $raw['commit']; Files = $files }
}

function Assert-HarnessLunaTools([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)]$Lock) {
    $no = { param([string]$Why) Stop-LunaRefuse "-LunaTools is not luna-tools $($Lock.Version) as pinned (commit $($Lock.Commit)): $Why" }
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { & $no 'there is no such directory' }
    $full = Remove-HarnessEndSeparator (Get-Item -LiteralPath $Directory -Force).FullName
    # What was checked has to be what is started later, and a link can be turned elsewhere in between
    if ((Resolve-HarnessRealPath $full) -cne $full) { & $no 'there is a link on the way to it; give the directory itself' }
    if (Test-Path -LiteralPath (Join-Path $full 'node_modules')) { & $no 'it has node_modules, and luna-tools needs none' }
    $found = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($top in 'package.json', 'bin', 'src') {
        if (-not (Test-Path -LiteralPath (Join-Path $full $top))) { & $no "$top is missing" }
        $scan = Get-HarnessTreeScan (Join-Path $full $top)
        if ($scan.Link) { & $no "$($scan.Link) is a link" }
        if ($scan.Unreadable) { & $no "$($scan.Unreadable) cannot be listed" }
        foreach ($entry in $scan.Files.GetEnumerator()) {
            $rel = ($entry.Key -ceq $top) ? $top : "$top/$($entry.Key)"
            if (-not $Lock.Files.Contains($rel)) { & $no "$rel does not belong to it" }
            if ((Get-HarnessLunaFileHash $entry.Value.FullName) -cne $Lock.Files[$rel]) { & $no "$rel differs" }
            $null = $found.Add($rel)
        }
    }
    foreach ($rel in $Lock.Files.get_Keys()) { if (-not $found.Contains($rel)) { & $no "$rel is missing" } }
    $full
}

# How every process here is started: without a window or a command interpreter, all its streams ours, and nothing in the
# environment of the caller that Node, its OpenSSL or luna-tools would read.
function New-LunaStartInfo([string]$Exe, [string[]]$Arguments) {
    $psi = [Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($name in @($psi.Environment.get_Keys())) { if ($name -match '\A(?:NODE_|LUNA_|OPENSSL_|SSL_)') { $null = $psi.Environment.Remove($name) } }
    $psi
}

# What an executable answers to --version. A function of its own so that the self-test can stand in for another Node.
function Get-LunaNodeVersion([string]$Exe) {
    try { $p = [Diagnostics.Process]::Start((New-LunaStartInfo $Exe '--version')) } catch { return '' }
    $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit(20000)) { $p.Kill(); return '' }
    ($p.ExitCode -eq 0) ? $out.Result : ''
}

function Resolve-HarnessNode([string]$Node = '') {
    $shims = '.cmd', '.bat', '.ps1' # they hand their arguments to a command interpreter, which reads them its own way
    # On Windows a file named node without .exe is a script for another shell, which often lies in front of the real one
    $real = { param([string]$File) $end = [IO.Path]::GetExtension($File); $IsWindows ? ($end -eq '.exe') : ($end -notin $shims) }
    if (-not $Node) { $Node = [string](Get-Command node -All -CommandType Application -ErrorAction Ignore | Where-Object { & $real $_.Source } | Select-Object -First 1 -ExpandProperty Source) }
    if (-not $Node) { Stop-Usage 'Node 22 or newer is needed and none was found: name its executable with -Node' }
    if (-not (Test-Path -LiteralPath $Node -PathType Leaf) -or [IO.Path]::GetExtension($Node) -in $shims) { Stop-Usage '-Node has to be the Node executable itself (no directory, no script that starts it)' }
    $full = (Get-Item -LiteralPath $Node -Force).FullName
    $said = [regex]::Match((Get-LunaNodeVersion $full), '\Av(\d{1,4})\.\d+\.\d+')
    if (-not $said.Success) { Stop-Usage '-Node does not answer --version as Node does' }
    if ([int]$said.Groups[1].Value -lt 22) { Stop-Usage "Node 22 or newer is needed, this is Node $($said.Groups[1].Value)" }
    $full
}

function New-HarnessLunaScratch {
    $dir = Join-Path (Resolve-HarnessRealPath ([IO.Path]::GetTempPath())) "reaper-harness-luna-$([guid]::NewGuid().ToString('N'))"
    [IO.Directory]::CreateDirectory($dir).FullName
}
function Remove-HarnessLunaScratch([Parameter(Mandatory)][string]$Path) {
    try { [IO.Directory]::Delete($Path) } catch { $null = $_ } # not recursive: one that holds something stays
    -not (Test-Path -LiteralPath $Path)
}

function New-HarnessLunaTool {
    param([Parameter(Mandatory)][string]$Node, [Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)]$Lock, [Parameter(Mandatory)][string]$SdkDirectory, [Parameter(Mandatory)][string]$ScratchDir, [switch]$AllowSound)
    [pscustomobject]@{ Node = $Node; Directory = $Directory; Lock = $Lock; SdkDirectory = $SdkDirectory; ScratchDir = $ScratchDir; AllowSound = [bool]$AllowSound; LeftBehind = $false }
}

# The program that is luna-tools and its first arguments: the only place that names them. A function of its own so that the
# self-test can put its stand-in here; the files in the directory are compared with the pinned ones before it is asked.
function Get-LunaToolsProgram([string]$Node, [string]$Directory) { $Node, (Join-Path $Directory 'bin/luna-tools.mjs') }

function Get-HarnessLunaTimeLimit([Parameter(Mandatory)][string]$Command, [double]$LengthSec = 0, [double]$PluginTimeoutSec = 60, [switch]$Realtime) {
    ($Command -cne 'render') ? 300 : ($PluginTimeoutSec + ($Realtime ? 3 : 2) * $LengthSec + 600)
}

# Whether the value of one row of $script:Fields has the type and range asked for, and the value
function Get-LunaField($Node, [object[]]$Row) {
    $dotted, $type, $low, $high = $Row
    $at = $Node
    foreach ($key in $dotted.Split('.')) {
        if ($null -eq $at) { break }
        if ($at -isnot [Collections.IDictionary]) { return $false, $null }
        $at = $at[$key]
    }
    if ($null -eq $at) { return ($type -cne 'bool'), $null }
    if ($type -ceq 'bool') { return ($at -is [bool]), $at }
    $fits = ($at -is [long] -or ($type -clike 'num*' -and $at -is [double])) -and $at -ge $low -and $at -le $high
    if (-not $fits -and $type.EndsWith('~')) { return $true, $null }
    $fits, $at
}

# What a call came to, from what luna-tools printed and its exit code (pure). Late: how it was stopped, for Why.
function ConvertTo-LunaOutcome([string]$Text, $ExitCode, [string]$Command, [Collections.IDictionary]$Options, [bool]$First, [string]$Stopped = '', [string]$Late = '') {
    # Until an answer says otherwise a render may have left its session behind, and so may everything that was ended hard
    $made = [pscustomobject]@{ Exit = $ExitCode; Answer = $null; Code = ''; Status = 'INCOMPLETE'; Why = ''; Stopped = $Stopped; LeftBehind = ($Command -ceq 'render' -or $Stopped -ceq 'hard') }
    $no = { param([string]$Why) $made.Why = "luna-tools $Command${Late}: $Why"; $made }
    $line = $Text -creplace '\r?\n\z', ''
    if (-not $line.Trim()) { return & $no 'it gave no answer' }
    if ($line -cmatch '[\r\n]') { return & $no 'it answered more than one line' }
    $raw = try { ConvertFrom-HarnessJson $line } catch { $null }
    if ($raw -isnot [Collections.IDictionary]) { return & $no 'its answer is no JSON object' }
    if ($raw['outputVersion'] -isnot [long] -or $raw['outputVersion'] -ne 1) { return & $no 'its answer has another format version than 1' }
    $ok = $raw['ok']
    if ($ok -isnot [bool] -or $ok -ne ($ExitCode -eq 0) -or $ok -ne ($null -eq $raw['error'])) { return & $no 'its answer contradicts its exit code or itself' }
    if ($ok -and $raw['command'] -cne $Command) { return & $no 'its answer is for another command' }
    if (-not $ok) {
        $said = $raw['error'] -is [Collections.IDictionary] ? $raw['error']['code'] : $null
        $made.Code = ($said -is [string] -and @($script:Codes.get_Keys()) -ccontains $said) ? $said : 'unknown'
    }
    $got = [ordered]@{}
    foreach ($k in 'luna', 'sdk') {
        $value = $raw['versions'] -is [Collections.IDictionary] ? $raw['versions'][$k] : $null
        $got["${k}Version"] = ($value -is [string] -and $value -cmatch $script:VersionPattern) ? $value : $null
    }
    # A render that failed before it was connected has no session in its answer and left nothing. One that a second signal
    # ended at once has none either, but names no command: that one may have left everything.
    $untouched = -not $ok -and $Command -ceq 'render' -and -not $raw.Contains('session')
    if ($untouched) { $got.created = $false; $got.leftBehind = -not ($raw['command'] -ceq 'render' -or $made.Code -ceq 'bad_args') }
    else {
        foreach ($name in $script:Fields[$Command].get_Keys()) {
            $fits, $value = Get-LunaField $raw $script:Fields[$Command][$name]
            if (-not $fits) { return & $no "its answer has no usable value for $name" }
            $got[$name] = $value
        }
    }
    if ($Command -ceq 'plugins') {
        $got.listed = @($raw['listed'] | Where-Object { $_ -is [Collections.IDictionary] -and $_['id'] -is [string] -and $_['id'] -ceq $Options['Id'] }).Count -gt 0
        if ($ok -and -not $got.listed) { $made.Code = 'plugin_not_listed' } # it found others that have this ID in theirs
    }
    if ($Command -ceq 'render' -and -not $untouched) {
        # Its session was removed, or something of it is left; both when only its folder stayed
        if (($got.created -and -not $got.removed -and -not $got.leftBehind) -or ($ok -and -not $got.created)) { return & $no 'its answer contradicts itself about its session' }
        $asked = @($Options['Inserts'] | Where-Object { $_ })
        $slots = $raw['inserts']
        if ($slots -isnot [object[]] -or $slots.Count -ne $asked.Count) { return & $no 'its answer is about other plugins than the ones asked for' }
        for ($i = 0; $i -lt $asked.Count; $i++) {
            if ($slots[$i] -isnot [Collections.IDictionary] -or $slots[$i]['pluginId'] -isnot [string] -or $slots[$i]['pluginId'] -cne $asked[$i]) { return & $no 'its answer is about other plugins than the ones asked for' }
        }
        $got.insertsLoaded = @($slots | ForEach-Object { $_['loaded'] -is [bool] -and $_['loaded'] -and $null -eq $_['error'] })
        if ($ok -and ($raw['render'] -isnot [Collections.IDictionary] -or $got.insertsLoaded -contains $false)) { return & $no 'its answer says success without an export, or with a plugin that is not loaded' }
    }
    $made.Answer = $got
    $made.LeftBehind = $Stopped -ceq 'hard' -or ($Command -ceq 'render' -and $got.leftBehind)
    if ($made.Code) {
        $entry = ($made.Code -ceq 'unknown') ? $script:UnknownCode : $script:Codes[$made.Code]
        if ($First -and -not $Stopped -and $Command -ceq $entry[0] -and -not ($Command -ceq 'render' -and ($got.created -or $got.leftBehind))) { $made.Status = $entry[1] }
        return & $no $entry[2]
    }
    if ($Command -ceq 'status' -and ($null -eq $got.scratchSessions -or $null -eq $got.otherSessions)) { return & $no 'LUNA did not say whether a session is open' }
    if ($Stopped) { return & $no 'it ended only after it was asked to stop' }
    $made.Status = 'OK'
    $made
}

# Asks a running luna-tools to stop, by closing its input, and waits: it still has to close and delete its session in LUNA,
# and ended hard it would leave that open. Returns how it ended: 'asked', or 'hard' when it had to be ended after WaitSec.
function Stop-LunaProcess([Diagnostics.Process]$Process, [double]$WaitSec) {
    try { $Process.StandardInput.Close() } catch { $null = $_ } # it may have ended just now
    $since = [Diagnostics.Stopwatch]::StartNew()
    $say = 0
    while (-not $Process.WaitForExit(100)) {
        if ($since.Elapsed.TotalSeconds -ge $WaitSec) {
            try { $Process.Kill() } catch { $null = $_ }
            $null = $Process.WaitForExit(10000)
            Write-Host '  [luna] luna-tools did not stop and was ended; a scratch session may still be open in LUNA'
            return 'hard'
        }
        if ($since.Elapsed.TotalSeconds -ge $say) { Write-Host "  [luna] waiting for luna-tools to clean up in LUNA and end (at most $WaitSec s, please do not end it)"; $say += 30 }
    }
    'asked'
}

# Throws REFUSED, with nothing started, when the files of luna-tools are not the pinned ones. That is asked before every call:
# a run can wait long for the locks and then take a while, and a checkout somebody updates meanwhile is not what was pinned.
function Invoke-HarnessLunaTool {
    param([Parameter(Mandatory)]$Tool, [Parameter(Mandatory)][ValidateSet('status', 'plugins', 'render', IgnoreCase = $false)][string]$Command, [Collections.IDictionary]$Options = @{},
        [Parameter(Mandatory)][double]$TimeoutSec, [switch]$First, [double]$StopWaitSec = 600) # StopWaitSec: luna-tools' docs/JSON.md asks for ten minutes; less is for the self-test only
    if ($Options['Realtime'] -and -not $Tool.AllowSound) { throw 'a realtime export plays sound and needs -AllowSound' }
    $program, $leading = Get-LunaToolsProgram -Node $Tool.Node -Directory (Assert-HarnessLunaTools -Directory $Tool.Directory -Lock $Tool.Lock)
    $line = @($leading) + $Command
    if ($Command -ceq 'plugins') { $line += $Options['Id'] }
    if ($Command -ceq 'render') {
        $line += '--scratch-dir', $Tool.ScratchDir, '--wav', $Options['Wav'], '--out', $Options['Out']
        foreach ($id in $Options['Inserts']) { $line += '--insert', $id }
        if ($Options['PluginTimeoutSec']) { $line += '--plugin-timeout', [string]$Options['PluginTimeoutSec'] }
        if ($Options['Realtime']) { $line += '--realtime' }
    }
    $psi = New-LunaStartInfo $program ($line + '--json' + '--exit-with-stdin')
    $psi.Environment['LUNA_SDK'] = $Tool.SdkDirectory # never on the command line, which other programs can read
    $before = $Tool.LeftBehind
    $ending = ''; $how = ''; $p = $out = $noise = $made = $null
    if ($Command -ceq 'render') { $Tool.LeftBehind = $true } # until its answer is read
    try {
        # The message of .NET names the path of the executable
        try { $p = [Diagnostics.Process]::Start($psi) } catch { $Tool.LeftBehind = $before; return [pscustomobject]@{ Exit = $null; Answer = $null; Code = ''; Status = 'INCOMPLETE'; Why = "luna-tools ${Command}: it could not be started"; Stopped = ''; LeftBehind = $false } }
        $out = $p.StandardOutput.ReadToEndAsync(); $noise = $p.StandardError.ReadToEndAsync() # stderr is read so that it cannot fill up
        $since = [Diagnostics.Stopwatch]::StartNew()
        while (-not $p.WaitForExit(100) -and $since.Elapsed.TotalSeconds -lt $TimeoutSec) { }
    } finally {
        # Also after Ctrl+C or an error in here. Where there is a common console Ctrl+C reaches luna-tools too, which does no harm
        $end = {
            if (-not $p.HasExited) { $ending = Stop-LunaProcess $p $StopWaitSec }
            if ($ending) { $how = ($ending -ceq 'hard') ? " (not finished after $TimeoutSec s and ended hard $StopWaitSec s later)" : " (not finished after $TimeoutSec s and stopped)" }
            # Read in here, since after Ctrl+C nothing below runs: this answer says whether luna-tools removed its session
            if ($noise) { $null = [Threading.Tasks.Task]::WaitAll(@($out, $noise), 10000) }
            $made = ConvertTo-LunaOutcome -Text (($out -and $out.IsCompletedSuccessfully) ? $out.Result : '') -ExitCode ($p.HasExited ? $p.ExitCode : $null) -Command $Command -Options $Options -First $First.IsPresent -Stopped $ending -Late $how
            $Tool.LeftBehind = $before -or $made.LeftBehind
        }
        # A finally runs to its end only when Ctrl+C came before it. One that comes while it runs, as in the long wait after a
        # time limit, cuts it off, and then the inner one does all of it again; there is no second stop that could cut that off
        $whole = $false
        if ($p) { try { . $end; $whole = $true } finally { if (-not $whole) { . $end } } }
    }
    $p.Dispose()
    $made
}

Export-ModuleMember -Function Get-HarnessLunaFileHash, Get-HarnessLunaToolsLock, Assert-HarnessLunaTools, Resolve-HarnessNode, New-HarnessLunaScratch, Remove-HarnessLunaScratch, New-HarnessLunaTool,
    Get-HarnessLunaTimeLimit, Invoke-HarnessLunaTool
