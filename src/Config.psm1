# SPDX-License-Identifier: MIT
#
# The configuration file (schema 1): strict reading, validation and normalisation.
#   Read-HarnessConfig -Path <file> [-Kinds <extension kind table>]
#       reads and validates; returns the normalised configuration (defaults filled in, matrices expanded, built-in
#       negative cases appended; ConfigDir, and FileSha256: the SHA-256 of the bytes that were parsed). Any problem
#       throws "USAGE: config: ..." listing every problem: the caller exits with 64 and REAPER is never started.
#   Get-HarnessConfigSpec / ConvertTo-HarnessJsonSchema
#       the structure as data, and the JSON Schema generated from it (schema/config.schema.json is that output;
#       the self-test regenerates it and compares, and checks Test-Json agrees with this validator on fixtures)
#   Get-HarnessBuiltinNegatives
#       the product-independent negative cases run every round unless -NoNegative
# Structural rules (types, unknown keys, required keys, ranges, patterns) come from the spec table; cross-reference
# rules (layouts, plugins, parent tracks, ids, matrices, regexes, extension paths) are checked in code after it.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Guard.psm1') -ErrorAction Stop

function Stop-Usage([string]$Reason) { throw [System.InvalidOperationException]::new("USAGE: $Reason") }

# ---- spec constructors (a small subset of JSON Schema, as data) ----
# MinKeys: for the schema only, where the validator refuses an empty object with a message of its own
function SObj([System.Collections.Specialized.OrderedDictionary]$Props, [string[]]$Required = @(), [string]$Doc = '', [int]$MinKeys = 0) { @{ t = 'object'; props = $Props; req = $Required; doc = $Doc; minKeys = $MinKeys } }
function SMap([string]$Key, $Value, [int]$Min = 0, [string]$Doc = '') { @{ t = 'map'; key = $Key; value = $Value; min = $Min; doc = $Doc } }
function SArr($Items, [int]$Min = 0, [switch]$Unique, [string]$Doc = '', [int]$Max = 0) { @{ t = 'array'; items = $Items; min = $Min; max = $Max; unique = [bool]$Unique; doc = $Doc } }
function SStr([string]$Pattern = '', [string[]]$Enum = @(), [string]$Doc = '') { @{ t = 'string'; pattern = $Pattern; enum = $Enum; doc = $Doc } }
function SInt([long]$Min, [long]$Max, [string]$Doc = '') { @{ t = 'integer'; min = $Min; max = $Max; doc = $Doc } }
function SNum([double]$Min, [double]$Max, [switch]$ExclusiveMin, [string]$Doc = '') { @{ t = 'number'; min = $Min; max = $Max; exmin = [bool]$ExclusiveMin; doc = $Doc } }
function SBool([string]$Doc = '') { @{ t = 'boolean'; doc = $Doc } }
function SAny([object[]]$Options, [string]$Label, [string]$Doc = '') { @{ t = 'any'; options = $Options; label = $Label; doc = $Doc } }
function SRef([string]$Name) { @{ t = 'ref'; name = $Name } }

$script:IdPattern = '^[a-z][a-z0-9-]{0,39}$'
$script:TagPattern = '^[a-z0-9][a-z0-9._-]{0,31}$'
$script:ScenarioIdPattern = '^[a-z0-9][a-z0-9-]{0,59}$'
$script:StatePattern = '^[a-z0-9][a-z0-9-]{0,39}$'
$script:TrackNamePattern = '^[^"\u0000-\u001f]{1,64}$'
$script:ChannelPattern = '^(L|R|[1-9][0-9]?)$'
$script:FieldPattern = '^[A-Za-z_][A-Za-z0-9_]{0,63}$'
# A parameter name a configuration can set (a parameter listing says which names match it)
$script:ParamNamePattern = '^[^\u0000-\u001f]{1,128}$'
# Stem files are named after their track: plain ASCII without characters Windows refuses, not ending in a space or a dot
# (a name of one character included, so "." is no stem name)
$script:StemNamePattern = '^(?:[A-Za-z0-9()+_-]|[A-Za-z0-9()+_.-][A-Za-z0-9 ()+_.-]*[A-Za-z0-9()+_-])$'
$script:Modes = 'offline', '1x', 'online'
$script:Expectable = 'PASS', 'FAIL', 'SKIPPED', 'INCOMPLETE', 'REFUSED'
$script:BuiltinKinds = 'render', 'device', 'savereopen', 'instances', 'transport'
$script:InternalKinds = 'hang', 'guard' # built-in negative cases only; never accepted from a configuration file
# The kinds of the rows the harness writes itself (learning, a round's own error, the two listings). No scenario may
# have one, so the kind of a row in a result file tells those rows apart: extensions cannot register them
# (Extensions.psm1) and report.ps1 groups rows by them (Summary.psm1). This is the one list of them.
$script:RowKinds = 'learn', 'internal', 'params', 'classes'
$script:SendModes = @{ post = 0; prefx = 1; pre = 3 } # REAPER's send modes: post-fader, pre-FX, post-FX (pre-fader)
$script:JsfxNames = 'harness-pdc-delay' # the JSFX in jsfx/ a configuration can name (the others are tools of the transport kind)

function Get-HarnessTagPattern { $script:TagPattern }
function Get-HarnessScenarioIdPattern { $script:ScenarioIdPattern }
function Get-HarnessRowKinds { , [string[]]$script:RowKinds }
function Get-TagSpec { SArr (SStr $script:TagPattern) -Min 1 -Max 16 -Unique }

function New-HarnessSpec {
    $defs = [ordered]@{}
    $rate = SInt 8000 384000 'sample rate in Hz'
    $block = SInt 16 8192 'audio device block size in samples'
    $mode = SStr -Enum $script:Modes -Doc 'offline: full-speed offline render; 1x: REAPER''s 1x offline render, at real-time speed but still offline; online: online render, in real time. Whether a plugin is told it runs offline depends on REAPER''s preference to inform plugins of the offline rendering state, which the tool does not set'
    $range = SArr (SNum -400 24) -Min 2 -Max 2 -Doc '[min, max] in dB'
    $defs.paramValue = SAny @((SNum 0 1), (SObj ([ordered]@{ normalized = (SNum 0 1); display = (SStr '^[^\u0000-\u001f]{0,128}$') }) @('normalized'))) 'a normalized value 0..1, or { normalized, display }'
    $params = SMap $script:ParamNamePattern (SRef paramValue) -Doc 'parameter name -> value, set by name and read back by the Lua driver'
    $relPath = SStr '^[^\u0000-\u001f]{1,260}$' -Doc 'a path relative to the configuration file, inside its directory'
    $defs.stateSource = SAny @(
        (SObj ([ordered]@{ template = $relPath; track = (SStr $script:TrackNamePattern -Doc 'name of the track in the template project'); fx = (SInt 1 1000 -Doc 'which FX of that track, counted from 1') }) @('template', 'track', 'fx'))
        (SObj ([ordered]@{ stateFile = $relPath }) @('stateFile'))
    ) '{ template, track, fx } or { stateFile }'
    $field = SStr $script:FieldPattern
    $defs.report = SObj ([ordered]@{
            env      = (SStr '^[A-Z][A-Z0-9_]{2,63}$' -Doc 'environment variable that tells the plugin the path of its report file; set for the REAPER the harness starts only (names Windows, a runtime, REAPER or WebView2 reads are refused: docs/SAFETY.md)')
            fields   = (SArr $field -Min 1 -Max 32 -Unique -Doc 'the numeric fields of the report to record and judge')
            pid      = (SStr $script:FieldPattern -Doc 'the field holding the id of the process that wrote the file: it must be the REAPER of that step')
            periodMs = (SInt 10 10000 -Doc 'how often at most the plugin writes the file, default 500')
        }) @('env', 'fields') -Doc 'the plugin writes counts of its own to a small JSON file'
    $defs.probeValue = SAny @(
        (SObj ([ordered]@{ file = $relPath }) @('file'))
        (SObj ([ordered]@{ dir = (SBool -Doc 'true: a new empty directory for each render'); min = (SInt 0 32 -Doc 'the fewest files the plugin must write there, default 1') }) @('dir'))
    ) '{ file } or { dir, min }' -Doc 'a path the harness makes: the copy of a file of the configuration, or a new empty directory'
    $probeName = '^[A-Z][A-Z0-9_]{2,63}$'
    $probeMap = SMap $probeName (SRef probeValue) -Min 1
    $defs.reportBound = SAny @((SNum -1e15 1e15), (SObj ([ordered]@{ min = (SNum -1e15 1e15); max = (SNum -1e15 1e15) }) -MinKeys 1)) 'a number (exactly that) or { min, max }'
    $defs.reportCriterion = SObj ([ordered]@{ delta = (SRef reportBound); value = (SRef reportBound) }) -MinKeys 1 -Doc 'delta: how much the field grew over the stretch; value: what it reads at its end'
    $defs.reportExpect = SMap $script:IdPattern (SMap $script:FieldPattern (SRef reportCriterion) -Min 1) -Min 1 -Doc 'plugin id -> field -> criterion'
    $classText = '^[^\u0000-\u001f\u007f-\u009f]{1,120}$'
    $defs.plugin = SObj ([ordered]@{
            bundle    = (SStr '^[^\\/:*?"<>|\u0000-\u001f]{1,120}\.vst3$' -Doc 'the name of a .vst3 entry in -PluginDir: a bundle directory or a single .vst3 file')
            class     = (SObj ([ordered]@{ name = (SStr $classText); vendor = (SStr $classText); cid = (SStr '^[0-9A-Fa-f]{32}$' -Doc 'class ID, 32 hex digits') }) @('name', 'vendor', 'cid') -Doc 'the class to test, shown by REAPER as "VST3: <name> (<vendor>)": needed without moduleinfo.json or with several Audio Module Classes in it, else checked against it')
            resources = (SArr (SStr '^[^\\/:*?"<>|\u0000-\u001f]{0,119}[^\\/:*?"<>|\u0000-\u001f. ]$') -Min 1 -Max 8 -Unique -Doc 'names of files or directories in -PluginDir the plugin needs beside it; copied beside the private copy. Not ending in a dot or a space (Windows would read the name as another). Duplicates are judged without regard to case, as Windows compares file names (uniqueItems alone does not)')
            jsfx      = (SStr -Enum $script:JsfxNames -Doc 'a JSFX shipped with the tool, instead of a bundle')
            expectPdc = (SAny @((SInt 0 1000000), (SStr -Enum 'report')) 'an integer 0..1000000, or "report"' -Doc 'the latency in samples the plugin must report (default 0), or "report": recorded, never compared')
            params    = $params
            states    = (SMap $script:StatePattern (SRef stateSource) -Min 1 -Doc 'named plugin states taken from a project or a file')
            report    = (SRef report)
            probe     = (SMap $probeName (SRef probeValue) -Min 1 -Doc 'environment variables the plugin reads, each set to a path the harness makes, for the renders that ask for them (scenarios[].probe); names as report.env, with a longer deny list (docs/SAFETY.md)')
        })
    $defs.fx = SObj ([ordered]@{
            plugin = (SStr $script:IdPattern -Doc 'id from plugins')
            state  = (SStr $script:StatePattern -Doc 'name of a state of that plugin')
            bypass = (SBool)
            params = $params
        }) @('plugin')
    $defs.send = SObj ([ordered]@{
            to     = (SStr $script:TrackNamePattern -Doc 'name of the receiving track')
            mode   = (SStr -Enum 'post', 'pre', 'prefx' -Doc 'post: after the fader (default); pre: after the FX, before the fader; prefx: before the FX')
            volume = (SNum 0 4 -Doc 'linear send volume, default 1')
        }) @('to')
    $sine = SObj ([ordered]@{ hz = (SNum 0 20000 -ExclusiveMin); db = (SNum -200 0) }) @('hz')
    $defs.track = SObj ([ordered]@{
            name       = (SStr $script:TrackNamePattern)
            source     = (SBool -Doc 'the track carries the test signal')
            signal     = (SObj ([ordered]@{ seed = (SInt 0 4294967295); noiseDb = (SNum -200 0); sine = $sine }) -Doc 'this track''s signal: each field given replaces the one of the top-level signal')
            file       = (SStr $relPath.pattern -Doc 'a WAV file the track plays instead of the test signal (pcm16, pcm24 or float32, 1 or 2 channels, at the scenario''s rate), relative to the configuration file; only on a source track, not with signal')
            folder     = (SBool -Doc 'a REAPER folder (bus) track; its children are the following tracks that name it as parent')
            parent     = (SStr $script:TrackNamePattern -Doc 'name of the folder track this track belongs to')
            volume     = (SNum 0 4 -Doc 'linear track volume')
            pan        = (SNum -1 1 -Doc 'pan, -1 left … 1 right, default 0')
            mute       = (SBool)
            masterSend = (SBool -Doc 'master / parent send, default true; false keeps the track out of the master (or out of its folder)')
            sends      = (SArr (SRef send))
            fx         = (SArr (SRef fx))
        }) @('name', 'source')
    $defs.layout = SObj ([ordered]@{ tracks = (SArr (SRef track) -Min 1) }) @('tracks')
    $bypass = SAny @((SBool), (SArr (SStr $script:IdPattern) -Min 1 -Unique)) 'true (every FX) or a list of plugin ids'
    $defs.compareVariant = SObj ([ordered]@{ layout = (SStr $script:IdPattern); block = $block; mode = $mode; bypass = $bypass })
    # A parameter variant of a render: the FX of the named plugins with another state or other parameters, and more bypassed
    $defs.variantFx = SObj ([ordered]@{ state = (SStr $script:StatePattern -Doc 'a state of that plugin, in place of the FX''s own'); params = $params }) -MinKeys 1 -Doc 'every FX of that plugin in the layout gets these on top'
    $defs.variant = SObj ([ordered]@{
            id     = (SStr $script:StatePattern -Doc 'appended to the scenario id: <id>[-<matrix>]-<variant id>')
            fx     = (SMap $script:IdPattern (SRef variantFx) -Min 1 -Doc 'plugin id -> state and parameters')
            bypass = $bypass
            probe  = (SMap $probeName (SRef probeValue) -Min 1 -Doc 'replaces values of the scenario''s probe')
        }) @('id')
    $defs.matrix = SObj ([ordered]@{ mode = (SArr $mode -Min 1 -Unique); sr = (SArr $rate -Min 1 -Unique); block = (SArr $block -Min 1 -Unique) })
    # The device step renders nothing, so a render mode would only multiply identical scenarios
    $defs.deviceMatrix = SObj ([ordered]@{ sr = (SArr $rate -Min 1 -Unique); block = (SArr $block -Min 1 -Unique) })
    $defs.host = SObj ([ordered]@{
            anticipativeFx   = (SBool -Doc 'REAPER''s anticipative FX processing (default true, as REAPER ships)')
            runFxWhenStopped = (SBool -Doc 'REAPER''s "Run FX when stopped" (default true, as REAPER ships); off, the FX of a track that is not armed and has no media are not run while stopped, nor (measured on REAPER 7.82) while playing')
            informOfflineState = (SBool -Doc 'REAPER''s "Inform plug-ins of offline rendering state" (default true, as REAPER ships; measured on REAPER 7.82); off, a plugin is not told that a render is one')
        })
    # The transport kind: a sequence of transport, arm and monitoring states, each observed for a number of device samples
    $defs.transportExpect = SObj ([ordered]@{
            called     = (SBool -Doc 'the FX chain of the tested track is run in this state (true) or not at all (false)')
            input      = (SStr -Enum 'silent', 'signal' -Doc 'silent: every block the chain gets is all zeros; signal: none is')
            channels   = (SStr -Enum 'left', 'same', 'different' -Doc 'left: signal on the left only; same: left and right equal sample for sample; different: both carry signal and differ')
            monitoring = (SBool -Doc 'REAPER reports input monitoring in effect on the tested track (B_RECMON_IN_EFFECT)')
            report     = (SRef reportExpect)
        }) -MinKeys 1
    $defs.transportState = SObj ([ordered]@{
            name      = (SStr $script:StatePattern)
            transport = (SStr -Enum 'stop', 'play', 'pause')
            arm       = (SBool -Doc 'the tested track is armed (it never records: the harness never starts a recording)')
            monitor   = (SStr -Enum 'off', 'on', 'auto' -Doc 'input monitoring of the tested track: off, on, or auto (REAPER''s tape style: only while not playing)')
            samples   = (SInt 64 115200000 -Doc 'length of the observation window in device samples, default 2 x sr')
            windows   = (SObj ([ordered]@{
                        plugin       = (SStr $script:IdPattern -Doc 'a plugin on the tested track (once)')
                        count        = (SInt 1 1000 -Doc 'open and close its floating window this many times during the window')
                        holdMs       = (SInt 0 60000 -Doc 'keep each window open at least this long before it is closed, in ms of message-loop time; default 0: ten turns of the message loop. count x holdMs is at most 600000')
                        capture      = (SArr (SInt 0 60000) -Min 1 -Max 8 -Unique -Doc 'shots of the held window, in ms of the hold: each a PNG of its client area, taken when the hold time reaches it (rising, at most holdMs; needs holdMs above 0); in the first window of the state that opened; at most 32 in a scenario; not in a negative case; never judged')
                        maxBlockDiff = (SInt 0 1000000 -Doc 'the most the tested chain''s blocks may differ from the device''s in the window, default 4')
                    }) @('plugin', 'count'))
            expect    = (SRef transportExpect)
        }) @('name', 'transport', 'arm', 'monitor')
    $defs.feed = SObj ([ordered]@{
            wav      = $relPath
            channels = (SStr -Enum 'left', 'same', 'different' -Doc 'left: the source''s first channel on the left, the right silent; same: the first channel on both; different: the source''s two channels (default)')
        }) -Doc 'the input fed to the tested track through its input FX chain: the harness test signal, or a WAV file at the scenario sample rate'
    # Criteria of one render file, also used by stems
    $criteria = [ordered]@{
        maxDiffDb     = (SAny @((SNum -400 24), (SStr -Enum 'report')) 'a number -400..24, or "report"' -Doc 'allowed residual in dBFS (a mix of several tracks can differ by more than full scale), or "report": measured and written down, never judged; absent means bit-identical')
        lag           = (SInt -4096 4096 -Doc 'expected lag in samples (the test render later than the reference is positive), default 0')
        peakMaxDb     = (SNum -400 24 -Doc 'the test render must not peak above this')
        notSilent     = (SBool -Doc 'the test render must peak above -120 dBFS')
        rmsDb         = (SMap $script:ChannelPattern $range -Min 1 -Doc 'channel (L, R or 1, 2, …) -> [min, max] RMS in dBFS; digital silence counts as -400')
        energyRatioDb = (SMap '^(L|R|[1-9][0-9]?)/(L|R|[1-9][0-9]?)$' $range -Min 1 -Doc '"A/B" -> [min, max] of RMS(A) - RMS(B) in dB')
        rmsChangeDb   = (SMap $script:ChannelPattern $range -Min 1 -Doc 'channel -> [min, max] of RMS(test) - RMS(reference) in dB')
    }
    $stemProps = [ordered]@{ track = (SStr $script:TrackNamePattern); compare = (SStr -Enum 'reference', 'none' -Doc 'reference: with the same stem of the reference render (default unless the scenario compares with none); none: on its own') }
    foreach ($e in $criteria.GetEnumerator()) { $stemProps[$e.Key] = $e.Value }
    $defs.stem = SAny @((SStr $script:TrackNamePattern), (SObj $stemProps @('track'))) 'a track name or { track, criteria }'
    $common = { [ordered]@{ id = (SStr $script:ScenarioIdPattern); kind = (SStr -Enum $args[0]); tags = (Get-TagSpec) } }
    $Kinds = [ordered]@{}
    # The render criteria are fields of the scenario itself (not an "expect" object): in negative cases "expect" is
    # the expected outcome
    $renderProps = [ordered]@{
        layout = (SStr $script:IdPattern); mode = $mode; sr = $rate; block = $block; mono = (SBool); bypass = $bypass
        compare = (SAny @((SStr -Enum 'dry', 'repeat', 'none'), (SRef compareVariant)) '"dry" (default), "repeat", "none" or a variant object')
    }
    foreach ($e in $criteria.GetEnumerator()) { $renderProps[$e.Key] = $e.Value }
    $renderProps.stems = SArr (SRef stem) -Min 1 -Doc 'tracks rendered as stems of their own, next to the master'
    $renderProps.report = SRef reportExpect
    $renderProps.probe = SAny @((SBool), $probeMap) 'true, or variable -> { file } or { dir, min }' -Doc 'set the probe variables of the plugins of the layout for this render and collect what they write; an object replaces some values'
    $renderProps.host = SRef host
    $renderProps.matrix = SRef matrix
    $renderProps.keep = SBool -Doc 'keep the render (and its stems) under renders/ of the result directory, with a line in its manifest'
    $renderProps.keepFirst = SBool -Doc 'with keep, compare "repeat" and a reported residual: keep the first render too, also when the two are bit-identical'
    $renderProps.tailSeconds = SNum 0 60 -Doc 'seconds rendered past the end of the longest source, at the scenario sample rate; default 0'
    $renderProps.variants = SArr (SRef variant) -Min 1 -Max 1000 -Doc 'one scenario per variant, the layout with its settings on top; needs compare'
    $p = & $common 'render'; foreach ($e in $renderProps.GetEnumerator()) { $p[$e.Key] = $e.Value }
    $Kinds.render = SObj $p @('id', 'kind', 'layout')
    $p = & $common 'device'; foreach ($e in ([ordered]@{ layout = (SStr $script:IdPattern); sr = $rate; block = $block; host = (SRef host); matrix = (SRef deviceMatrix) }).GetEnumerator()) { $p[$e.Key] = $e.Value }
    $Kinds.device = SObj $p @('id', 'kind', 'layout')
    $p = & $common 'savereopen'
    foreach ($e in ([ordered]@{ layout = (SStr $script:IdPattern); mode = $mode; sr = $rate; block = $block; bypass = $bypass; cycles = (SInt 1 100 -Doc 'save and reopen this many times, default 1'); host = (SRef host); matrix = (SRef matrix) }).GetEnumerator()) { $p[$e.Key] = $e.Value }
    $Kinds.savereopen = SObj $p @('id', 'kind', 'layout')
    $p = & $common 'instances'
    foreach ($e in ([ordered]@{ plugins = (SArr (SStr $script:IdPattern) -Min 1 -Unique); cycles = (SInt 1 10000); warmup = (SInt 0 10000); play = (SBool); maxHandleGrowth = (SInt 0 1000000); maxPrivateGrowthMB = (SNum 0 1000000); sr = $rate; block = $block; host = (SRef host) }).GetEnumerator()) { $p[$e.Key] = $e.Value }
    $Kinds.instances = SObj $p @('id', 'kind')
    $p = & $common 'transport'
    foreach ($e in ([ordered]@{
                layout = (SStr $script:IdPattern); track = (SStr $script:TrackNamePattern -Doc 'the tested track, by name; may be left out when the layout has one track')
                sr = $rate; block = $block; host = (SRef host); matrix = (SRef deviceMatrix); feed = (SRef feed)
                settleSamples = (SInt 0 115200000 -Doc 'device samples to let pass after each change of state before its window opens; default: REAPER''s "run FX after stopping" time plus half a second')
                states = (SArr (SRef transportState) -Min 1 -Max 64)
            }).GetEnumerator()) { $p[$e.Key] = $e.Value }
    $Kinds.transport = SObj $p @('id', 'kind', 'layout', 'states')
    $root = SObj ([ordered]@{
            '$schema'  = (SStr)
            schema     = (SInt 1 1)
            name       = (SStr '^[a-z0-9-]{1,40}$' -Doc 'goes into result file names')
            notes      = (SStr)
            plugins    = (SMap $script:IdPattern (SRef plugin) -Min 1)
            signal     = (SObj ([ordered]@{ seconds = (SNum 0.5 600); seed = (SInt 0 4294967295); noiseDb = (SNum -200 0); sine = $sine }))
            limits     = (SObj ([ordered]@{
                        renderTimeoutSec = (SNum 1 3600); luaTimeoutSec = (SNum 1 3600); learnTimeoutSec = (SNum 1 3600); lockWaitSec = (SNum 0 86400)
                        lagSearch = (SInt 0 4096); headSeconds = (SNum 0 600 -ExclusiveMin); learnBatchSize = (SInt 1 256 -Doc 'plugin variants per learn launch, default 32 (the default variants of all plugins share the first launch, however many there are)')
                        instances = (SObj ([ordered]@{ cycles = (SInt 1 10000); warmup = (SInt 0 10000); play = (SBool); maxHandleGrowth = (SInt 0 1000000); maxPrivateGrowthMB = (SNum 0 1000000) }))
                    }))
            layouts    = (SMap $script:IdPattern (SRef layout) -Min 1)
            scenarios  = (SArr (SRef scenario) -Min 1)
            negative   = (SArr (SRef negativeScenario))
            extensions = (SObj ([ordered]@{ modules = (SArr (SStr '^[^\u0000-\u001f]{1,260}\.psm1$') -Unique); lua = (SArr (SStr '^[^\u0000-\u001f]{1,260}\.lua$') -Unique) }))
        }) @('schema', 'name', 'plugins', 'layouts', 'scenarios')
    @{ Root = $root; Defs = $defs; Kinds = $Kinds }
}

$script:Spec = New-HarnessSpec
function Get-HarnessConfigSpec { $script:Spec }
function Get-HarnessParamNamePattern { $script:ParamNamePattern }

# Negative variant of a kind: the same fields without matrix, keep, keepFirst, variants and probe, plus expect and expectDetail (both required).
function Get-NegativeKindSpec([string]$Kind) {
    $k = $script:Spec.Kinds[$Kind]
    $Props = [ordered]@{}
    foreach ($e in $k.props.GetEnumerator()) { if ($e.Key -cnotin 'matrix', 'keep', 'keepFirst', 'variants', 'probe') { $Props[$e.Key] = $e.Value } }
    $Props.expect = SStr -Enum $script:Expectable
    $Props.expectDetail = SStr -Doc 'regex (.NET, case sensitive) the outcome detail must match'
    SObj $Props (@($k.req) + 'expect', 'expectDetail')
}

# ---- structural validation ----
function Test-IsInteger($v) { ($v -is [long] -or $v -is [int]) -or ($v -is [double] -and -not [double]::IsInfinity($v) -and [Math]::Floor($v) -eq $v) }
function Test-IsNumber($v) { $v -is [long] -or $v -is [int] -or $v -is [double] }
function Get-SpecText($v) { ConvertTo-HarnessJsonText -Value $v }

# Walks Spec over Value and adds one problem per violation to Problems (paths like scenarios[2].expect.lag).
# Kinds: extension kinds (kind name -> registration); their items only get id / kind checked here.
function Test-SpecValue($Spec, $Value, [string]$Path, [Collections.Generic.List[string]]$Problems, [hashtable]$Kinds = @{}, [switch]$NegativeContext) {
    switch ($Spec.t) {
        'ref' {
            if ($Spec.name -in 'scenario', 'negativeScenario') { return Test-ScenarioItem $Value $Path $Problems $Kinds -Negative:($Spec.name -eq 'negativeScenario') }
            return Test-SpecValue $script:Spec.Defs[$Spec.name] $Value $Path $Problems $Kinds
        }
        'object' {
            if ($Value -isnot [System.Collections.IDictionary]) { $Problems.Add("${Path}: must be an object"); return }
            foreach ($k in $Value.get_Keys()) { if ([Array]::IndexOf(@($Spec.props.get_Keys()), $k) -lt 0) { $Problems.Add("${Path}: unknown key '$k'") } }
            foreach ($r in $Spec.req) { if (-not $Value.Contains($r)) { $Problems.Add("${Path}: missing '$r'") } }
            foreach ($k in $Spec.props.get_Keys()) { if ($Value.Contains($k)) { Test-SpecValue $Spec.props[$k] $Value[$k] "$Path.$k" $Problems $Kinds } }
        }
        'map' {
            if ($Value -isnot [System.Collections.IDictionary]) { $Problems.Add("${Path}: must be an object"); return }
            if ($Value.get_Count() -lt $Spec.min) { $Problems.Add("${Path}: needs at least $($Spec.min) entr$($Spec.min -eq 1 ? 'y' : 'ies')") }
            foreach ($k in $Value.get_Keys()) {
                if (-not (Test-Pattern $k $Spec.key)) { $Problems.Add("${Path}: key '$k' does not match $($Spec.key)") }
                Test-SpecValue $Spec.value $Value[$k] "$Path.$k" $Problems $Kinds
            }
        }
        'array' {
            if ($Value -isnot [object[]]) { $Problems.Add("${Path}: must be an array"); return }
            if ($Value.Count -lt $Spec.min) { $Problems.Add("${Path}: needs at least $($Spec.min) item$($Spec.min -eq 1 ? '' : 's')") }
            if ($Spec.max -and $Value.Count -gt $Spec.max) { $Problems.Add("${Path}: has more than $($Spec.max) item$($Spec.max -eq 1 ? '' : 's')") }
            if ($Spec.unique) {
                $texts = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
                foreach ($item in $Value) {
                    if (-not $texts.Add((Get-SpecText $item))) { $Problems.Add("${Path}: items must be unique"); break }
                }
            }
            for ($i = 0; $i -lt $Value.Count; $i++) { Test-SpecValue $Spec.items $Value[$i] "$Path[$i]" $Problems $Kinds }
        }
        'string' {
            if ($Value -isnot [string]) { $Problems.Add("${Path}: must be a string"); return }
            if ($Spec.enum.Count -and [Array]::IndexOf($Spec.enum, $Value) -lt 0) { $Problems.Add("${Path}: must be one of $($Spec.enum -join ', ')") }
            if ($Spec.pattern -and -not (Test-Pattern $Value $Spec.pattern)) { $Problems.Add("${Path}: '$Value' does not match $($Spec.pattern)") }
        }
        'integer' {
            if ($Value -is [bool] -or -not (Test-IsInteger $Value)) { $Problems.Add("${Path}: must be an integer"); return }
            if ([double]$Value -lt $Spec.min -or [double]$Value -gt $Spec.max) { $Problems.Add("${Path}: must be between $($Spec.min) and $($Spec.max)") }
        }
        'number' {
            if ($Value -is [bool] -or -not (Test-IsNumber $Value)) { $Problems.Add("${Path}: must be a number"); return }
            $low = $Spec.exmin ? ([double]$Value -le $Spec.min) : ([double]$Value -lt $Spec.min)
            if ($low -or [double]$Value -gt $Spec.max) { $Problems.Add("${Path}: must be $($Spec.exmin ? 'above' : 'at least') $($Spec.min) and at most $($Spec.max)") }
        }
        'boolean' { if ($Value -isnot [bool]) { $Problems.Add("${Path}: must be true or false") } }
        'any' {
            $tries = [Collections.Generic.List[object]]::new()
            foreach ($o in $Spec.options) {
                $sub = [Collections.Generic.List[string]]::new()
                Test-SpecValue $o $Value $Path $sub $Kinds
                if ($sub.Count -eq 0) { return }
                $tries.Add([pscustomobject]@{ Spec = $o; Problems = $sub })
            }
            # One option of the same shape (an object that uses its keys, a string, ...): its own problems say more
            $near = @($tries | Where-Object { Test-SpecShape $_.Spec $Value })
            if ($near.Count -eq 1) { foreach ($x in $near[0].Problems) { $Problems.Add($x) }; return }
            $Problems.Add("${Path}: must be $($Spec.label)")
        }
    }
}

# Whether a value has the shape of a spec (used to pick the option whose problems are reported). An object only
# counts when it uses a key of the spec, so { stateFile } is not reported against { template, track, fx }.
function Test-SpecShape($Spec, $Value) {
    $s = ($Spec.t -eq 'ref') ? $script:Spec.Defs[$Spec.name] : $Spec
    switch ($s.t) {
        'object' { return $Value -is [System.Collections.IDictionary] -and @($Value.get_Keys() | Where-Object { [Array]::IndexOf(@($s.props.get_Keys()), $_) -ge 0 }).Count -gt 0 }
        'map' { return $Value -is [System.Collections.IDictionary] }
        'array' { return $Value -is [object[]] }
        'string' { return $Value -is [string] }
        'boolean' { return $Value -is [bool] }
        default { return $Value -isnot [bool] -and (Test-IsNumber $Value) }
    }
}

# Anchored patterns: a trailing newline never counts as the end (.NET $ would accept "abc`n").
function Test-Pattern([string]$Text, [string]$Pattern) { -not $Text.Contains("`n") -and $Text -cmatch $Pattern }

function Test-ScenarioItem($Value, [string]$Path, [Collections.Generic.List[string]]$Problems, [hashtable]$Kinds, [switch]$Negative) {
    if ($Value -isnot [System.Collections.IDictionary]) { $Problems.Add("${Path}: must be an object"); return }
    $Kind = $Value['kind']
    if ($Kind -isnot [string]) { $Problems.Add("${Path}: missing 'kind' (a string)"); return }
    if ([Array]::IndexOf($script:BuiltinKinds, $Kind) -ge 0) {
        $kindSpec = $Negative ? (Get-NegativeKindSpec $Kind) : $script:Spec.Kinds[$Kind]
        return Test-SpecValue $kindSpec $Value $Path $Problems $Kinds
    }
    if ($Kinds.ContainsKey($Kind)) {
        $Id = $Value['id']
        if ($Id -isnot [string] -or -not (Test-Pattern $Id $script:ScenarioIdPattern)) { $Problems.Add("${Path}: 'id' must match $($script:ScenarioIdPattern)") }
        if ($Negative) {
            if ([Array]::IndexOf($script:Expectable, $Value['expect']) -lt 0) { $Problems.Add("${Path}: 'expect' must be one of $($script:Expectable -join ', ')") }
            if ($Value['expectDetail'] -isnot [string]) { $Problems.Add("${Path}: missing 'expectDetail' (a regex string)") }
        }
        if ($Value.Contains('tags')) { Test-SpecValue (Get-TagSpec) $Value['tags'] "$Path.tags" $Problems }
        $copy = [ordered]@{}
        foreach ($k in $Value.get_Keys()) { if ($k -cnotmatch '\A(?:id|kind|expect|expectDetail|tags)\z') { $copy[$k] = $Value[$k] } }
        try { foreach ($x in @(& $Kinds[$Kind].Validate $copy)) { if ($x) { $Problems.Add("${Path}: $x") } } }
        catch { $Problems.Add("${Path}: the validator of extension kind '$Kind' threw: $($_.Exception.Message)") }
        return
    }
    $known = @($script:BuiltinKinds) + @($Kinds.get_Keys() | Sort-Object)
    $Problems.Add("${Path}: unknown kind '$Kind' (known: $($known -join ', '))")
}

# ---- JSON Schema generation ----
function ConvertTo-SchemaNode($Spec) {
    $n = [ordered]@{}
    switch ($Spec.t) {
        'ref' { $n['$ref'] = "#/`$defs/$($Spec.name)"; return $n }
        'object' {
            $n.type = 'object'
            $Props = [ordered]@{}
            foreach ($k in $Spec.props.get_Keys()) { $Props[$k] = ConvertTo-SchemaNode $Spec.props[$k] }
            $n.properties = $Props
            if ($Spec.req.Count) { $n.required = @($Spec.req) }
            if ($Spec.minKeys) { $n.minProperties = $Spec.minKeys }
            $n.additionalProperties = $false
        }
        'map' {
            $n.type = 'object'
            $n.propertyNames = [ordered]@{ pattern = $Spec.key }
            $n.additionalProperties = ConvertTo-SchemaNode $Spec.value
            if ($Spec.min) { $n.minProperties = $Spec.min }
        }
        'array' {
            $n.type = 'array'
            $n.items = ConvertTo-SchemaNode $Spec.items
            if ($Spec.min) { $n.minItems = $Spec.min }
            if ($Spec.max) { $n.maxItems = $Spec.max }
            if ($Spec.unique) { $n.uniqueItems = $true }
        }
        'string' {
            $n.type = 'string'
            if ($Spec.enum.Count -eq 1) { $n.const = $Spec.enum[0] } elseif ($Spec.enum.Count) { $n.enum = @($Spec.enum) }
            if ($Spec.pattern) { $n.pattern = $Spec.pattern }
        }
        'integer' { $n.type = 'integer'; $n.minimum = $Spec.min; $n.maximum = $Spec.max }
        'number' {
            $n.type = 'number'
            if ($Spec.exmin) { $n.exclusiveMinimum = $Spec.min } else { $n.minimum = $Spec.min }
            $n.maximum = $Spec.max
        }
        'boolean' { $n.type = 'boolean' }
        'any' { $n.anyOf = @($Spec.options | ForEach-Object { ConvertTo-SchemaNode $_ }) }
    }
    if ($Spec.Contains('doc') -and $Spec.doc) { $n.description = $Spec.doc }
    $n
}

# Scenario items: id and kind always; built-in kinds must match their own object; other kinds (extensions) are left
# open here and validated by the extension.
function ConvertTo-ScenarioSchema([switch]$Negative) {
    $branches = foreach ($Kind in $script:BuiltinKinds) {
        $kindSpec = $Negative ? (Get-NegativeKindSpec $Kind) : $script:Spec.Kinds[$Kind]
        [ordered]@{ if = [ordered]@{ properties = [ordered]@{ kind = [ordered]@{ const = $Kind } }; required = @('kind') }; then = (ConvertTo-SchemaNode $kindSpec) }
    }
    $req = $Negative ? @('id', 'kind', 'expect', 'expectDetail') : @('id', 'kind')
    $Props = [ordered]@{ id = [ordered]@{ type = 'string'; pattern = $script:ScenarioIdPattern }; kind = [ordered]@{ type = 'string'; not = [ordered]@{ enum = @($script:InternalKinds) } } }
    $Props.tags = ConvertTo-SchemaNode (Get-TagSpec)
    if ($Negative) { $Props.expect = [ordered]@{ enum = @($script:Expectable) }; $Props.expectDetail = [ordered]@{ type = 'string' } }
    [ordered]@{ type = 'object'; required = $req; properties = $Props; allOf = @($branches) }
}

function ConvertTo-HarnessJsonSchema {
    $schema = [ordered]@{ '$schema' = 'https://json-schema.org/draft/2020-12/schema'; '$id' = 'https://github.com/synchain-oss/reaper-harness/schema/config.schema.json' }
    $schema.title = 'reaper-harness configuration (schema 1)'
    $schema.description = 'Generated from src/Config.psm1 (Get-HarnessConfigSpec); the validator there is authoritative. Do not edit by hand: run.ps1 -WriteSchema regenerates it.'
    foreach ($e in (ConvertTo-SchemaNode $script:Spec.Root).GetEnumerator()) { $schema[$e.Key] = $e.Value }
    $defs = [ordered]@{}
    foreach ($k in $script:Spec.Defs.get_Keys()) { $defs[$k] = ConvertTo-SchemaNode $script:Spec.Defs[$k] }
    $defs.scenario = ConvertTo-ScenarioSchema
    $defs.negativeScenario = ConvertTo-ScenarioSchema -Negative
    $schema['$defs'] = $defs
    (ConvertTo-HarnessJsonText -Value $schema -Indent 2) + "`n"
}

# ---- defaults ----
$script:Defaults = @{
    signal    = [ordered]@{ seconds = 4.0; seed = 1; noiseDb = -20.0 }
    limits    = [ordered]@{ renderTimeoutSec = 90.0; luaTimeoutSec = 120.0; learnTimeoutSec = 120.0; lockWaitSec = 1800.0; lagSearch = 64; headSeconds = 2.0; learnBatchSize = 32 }
    instances = [ordered]@{ cycles = 25; warmup = 5; play = $false; maxHandleGrowth = 150; maxPrivateGrowthMB = 150.0 }
    sineDb    = -20.0
    sr        = 48000
    block     = 512
    mode      = 'offline'
}
function Get-HarnessConfigDefaults { $script:Defaults }

function Get-Or($Dict, [string]$Key, $Default) { ($null -ne $Dict -and $Dict.Contains($Key)) ? $Dict[$Key] : $Default }

# ---- built-in negative cases ----
# Product independent: two that prove the comparer (on a layout without plugins), two that prove the watchdog, three
# that prove the entry guards, and with -Transport one that proves the block probe of the transport kind. Like every
# negative case, a row only passes when both the outcome and the reason (expectDetail) match; a case that could not run
# is INCOMPLETE, never PASS.
function Get-HarnessBuiltinNegatives {
    param([switch]$Transport)
    $dry = '@dry' # internal layout: one source track, no FX ('@' cannot appear in configuration ids)
    $make = { param($h) [pscustomobject]$h }
    $render = { param($h) foreach ($e in (New-RenderDefaults).GetEnumerator()) { if (-not $h.ContainsKey($e.Key)) { $h[$e.Key] = $e.Value } }; [pscustomobject]$h }
    # Only with a transport scenario in the configuration: the block probe in both directions. Unarmed and stopped with
    # "Run FX when stopped" off the chain is not run, so expecting it called must fail as "not called"; armed and
    # monitored the probe sees the feed, so expecting silence must fail as "signal in". A probe that sees nothing fails
    # the second state as "not called" instead: the reason does not match, and the case is not verified.
    $expect = { param($c, $i) [pscustomobject]@{ Called = $c; Input = $i; Channels = $null; Monitoring = $null } }
    $state = { param($n, $a, $m, $x) [pscustomobject]@{ Name = $n; Transport = 'stop'; Arm = $a; Monitor = $m; Samples = 48000; Windows = $null; Report = [ordered]@{}; Expect = $x } }
    @(
        (& $render @{ id = 'neg-offset-1-sample'; kind = 'render'; negative = $true; builtin = $true; layout = $dry; mode = 'offline'; sr = 48000; block = 512; mono = $false; bypass = @(); compare = [pscustomobject]@{ Kind = 'dry' }
                mutate = [pscustomobject]@{ sourceOffsetSamples = 1; trackVolume = 1.0 }; expect = 'FAIL'; expectDetail = '^identical=no lag=1 ' })
        (& $render @{ id = 'neg-track-minus-6db'; kind = 'render'; negative = $true; builtin = $true; layout = $dry; mode = 'offline'; sr = 48000; block = 512; mono = $false; bypass = @(); compare = [pscustomobject]@{ Kind = 'dry' }
                mutate = [pscustomobject]@{ sourceOffsetSamples = 0; trackVolume = 0.5 }; expect = 'FAIL'; expectDetail = '^identical=no lag=0 maxdiff=-6\.0' })
        (& $make @{ id = 'neg-timeout'; kind = 'hang'; negative = $true; builtin = $true; timeoutSec = 8.0; killAfterSec = 0.0; expect = 'INCOMPLETE'; expectDetail = '^timed out after .*; the process has ended and the GUI locks are free$' })
        (& $make @{ id = 'neg-killed'; kind = 'hang'; negative = $true; builtin = $true; timeoutSec = 0.0; killAfterSec = 4.0; expect = 'INCOMPLETE'; expectDetail = '^killed at the deadline .*; the process has ended and the GUI locks are free$' })
        (& $make @{ id = 'neg-skip-marker'; kind = 'guard'; negative = $true; builtin = $true; guard = 'skip-marker'; expect = 'SKIPPED'; expectDetail = '^launches=0; skip marker present' })
        (& $make @{ id = 'neg-sentinel-missing'; kind = 'guard'; negative = $true; builtin = $true; guard = 'sentinel-missing'; expect = 'REFUSED'; expectDetail = '^REFUSED: .*sentinel' })
        (& $make @{ id = 'neg-default-dir'; kind = 'guard'; negative = $true; builtin = $true; guard = 'default-dir'; expect = 'REFUSED'; expectDetail = '^REFUSED: .*never touched' })
    )
    if ($Transport) {
        & $make @{ id = 'neg-transport-probe'; kind = 'transport'; negative = $true; builtin = $true; layout = $dry; track = 'Dry'; sr = 48000; block = 512; settleSamples = $null
            host = [pscustomobject]@{ AnticipativeFx = $true; RunFxWhenStopped = $false; InformOfflineState = $true }
            feed = [pscustomobject]@{ Wav = ''; Channels = 'different'; File = ''; Sha256 = ''; FileChannels = 2 }
            states = @((& $state 'stopped-unarmed' $false 'off' (& $expect $true $null)), (& $state 'stopped-armed' $true 'on' (& $expect $null 'silent')))
            expect = 'FAIL'; expectDetail = '^stopped-unarmed: blocks=0/[1-9][0-9]* [^|]*; failed: not called \(0 blocks while the device ran [1-9][0-9]*\) \| stopped-armed: blocks=[1-9][0-9]*/[1-9][0-9]* [^|]*; failed: signal in [1-9][0-9]* of [1-9][0-9]* blocks$' }
    }
}

# The criteria fields of a render scenario (and of a stem) when the configuration gives none.
function New-CriteriaDefaults { [ordered]@{ maxDiffDb = $null; lag = 0; peakMaxDb = $null; notSilent = $false; rmsDb = $null; energyRatioDb = $null; rmsChangeDb = $null } }
function New-RenderDefaults {
    $d = New-CriteriaDefaults
    $d.stems = @(); $d.report = [ordered]@{}; $d.host = (New-HostDefaults); $d.mutate = $null; $d.keep = $false; $d.variant = $null; $d.variantLayout = $null
    $d.keepFirst = $false; $d.tailSeconds = 0.0; $d.tailFrames = [long]0; $d.probe = $null
    $d
}

# A residual that is reported, not judged: maxDiffDb is the word "report", exactly (criteria built by hand are not
# validated, so no other spelling may mean it).
function Test-HarnessResidualReported($Holder) { $Holder.maxDiffDb -is [string] -and [string]::Equals($Holder.maxDiffDb, 'report', [StringComparison]::Ordinal) }

# Whether a render scenario reports a residual: its own, or one of a stem compared with the reference.
function Test-HarnessScenarioReports($Scenario) {
    if (Test-HarnessResidualReported $Scenario) { return $true }
    foreach ($st in @($Scenario.stems)) { if ([string]::Equals($st.Compare, 'reference', [StringComparison]::Ordinal) -and (Test-HarnessResidualReported $st.Criteria)) { return $true } }
    $false
}
function New-HostDefaults { [pscustomobject]@{ AnticipativeFx = $true; RunFxWhenStopped = $true; InformOfflineState = $true } }

# ---- normalisation and cross-reference checks ----
function ConvertTo-Bypass($Value, [string]$Path, $LayoutPlugins, $Problems, $AllPlugins) {
    if ($null -eq $Value -or $Value -is [bool] -and -not $Value) { return , @() }
    if ($Value -is [bool]) { return , @('*') }
    $ids = @($Value | ForEach-Object { [string]$_ })
    foreach ($i in $ids) {
        if ([Array]::IndexOf(@($AllPlugins), $i) -lt 0) { $Problems.Add("${Path}: plugin '$i' is not defined in plugins") }
        elseif ($null -ne $LayoutPlugins -and [Array]::IndexOf(@($LayoutPlugins), $i) -lt 0) { $Problems.Add("${Path}: plugin '$i' is not used in that layout") }
    }
    , $ids
}

# Parameter values: name -> @{ Normalized; Display }, names in ordinal order.
function ConvertTo-ParamTable($Raw) {
    $params = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    if ($Raw) {
        foreach ($pn in @($Raw.get_Keys() | Sort-Object -CaseSensitive)) {
            $pv = $Raw[$pn]
            $params[$pn] = ($pv -is [System.Collections.IDictionary]) ? [pscustomobject]@{ Normalized = [double]$pv['normalized']; Display = (Get-Or $pv 'display' $null) } : [pscustomobject]@{ Normalized = [double]$pv; Display = $null }
        }
    }
    $params
}

# Parameters of one FX (pure): Top over Base, names in the order of Sort-Object -CaseSensitive (-Stable: names that
# sort equal, such as two that differ only by an ignorable character, keep their input order).
function Merge-HarnessParams($Base, $Top) {
    $params = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($pn in @(@($Base.get_Keys()) + @($Top.get_Keys()) | Sort-Object -CaseSensitive -Stable)) {
        if (-not $params.Contains($pn)) { $params[$pn] = $Top.Contains($pn) ? $Top[$pn] : $Base[$pn] }
    }
    $params
}

# The key of one FX setting (pure): plugin, state and the normalized values in the order of Params. Equal settings give
# equal keys and are learned once; display texts are no part of it.
function Get-HarnessVariantKey([string]$FxPlugin, [string]$FxState, $FxParams) {
    $FxPlugin + ($FxState ? "@$FxState" : '') + '|' + (@($FxParams.get_Keys() | ForEach-Object { '{0}={1}' -f $_, $FxParams[$_].Normalized.ToString('R', [Globalization.CultureInfo]::InvariantCulture) }) -join ';')
}

# The plugins: id -> @{ Id; Kind (vst3 | jsfx); Bundle; Jsfx; ExpectPdc (samples, or 'report'); Params; States (name -> source);
# Report; Probe (name -> ConvertTo-ProbeEntry); Resources (names); Class (@{ Name; Vendor; Cid upper-case } or $null) }.
# Report and probe names share one table, without regard to case.
function ConvertTo-Plugins($Raw, $Problems) {
    $Plugins = [ordered]@{}
    $envs = @{}
    foreach ($k in $Raw.get_Keys()) {
        $r = $Raw[$k]
        $hasBundle = $r.Contains('bundle'); $hasJs = $r.Contains('jsfx')
        if ($hasBundle -eq $hasJs) { $Problems.Add("config.plugins.${k}: needs exactly one of bundle (a VST3) and jsfx") }
        $States = [ordered]@{}
        $rawStates = Get-Or $r 'states' $null
        if ($rawStates) {
            if ($hasJs) { $Problems.Add("config.plugins.${k}.states: states are only for VST3 plugins") }
            foreach ($sn in $rawStates.get_Keys()) {
                $src = $rawStates[$sn]
                $States[$sn] = [pscustomobject]@{
                    Name = $sn; Template = [string](Get-Or $src 'template' ''); Track = [string](Get-Or $src 'track' ''); Fx = [int](Get-Or $src 'fx' 0); StateFile = [string](Get-Or $src 'stateFile' '')
                }
            }
        }
        $rep = Get-Or $r 'report' $null
        $report = $null
        if ($null -ne $rep) {
            $report = [pscustomobject]@{ Env = [string]$rep['env']; Fields = @($rep['fields'] | ForEach-Object { [string]$_ }); PidField = [string](Get-Or $rep 'pid' ''); PeriodMs = [int](Get-Or $rep 'periodMs' 500) }
            $why = Test-HarnessReportEnvName $report.Env
            if ($why) { $Problems.Add("config.plugins.$k.report.env: $why") }
            if ($envs.ContainsKey($report.Env)) { $Problems.Add("config.plugins.$k.report.env: '$($report.Env)' is $(Get-EnvHolder $envs[$report.Env]) too") }
            $envs[$report.Env] = @{ Plugin = $k; Kind = 'the report variable' }
        }
        $probe = [ordered]@{}
        $rawProbe = Get-Or $r 'probe' $null
        if ($rawProbe) {
            if ($hasJs) { $Problems.Add("config.plugins.$k.probe: probe variables are for VST3 plugins (a JSFX reads no environment)") }
            foreach ($n in $rawProbe.get_Keys()) {
                $probe[$n] = ConvertTo-ProbeEntry $rawProbe[$n] "config.plugins.$k.probe.$n" $n $k $false $Problems
                $why = Test-HarnessReportEnvName $n -What 'a probe variable' -Strict
                if ($why) { $Problems.Add("config.plugins.$k.probe.${n}: $why") }
                if ($envs.ContainsKey($n)) { $Problems.Add("config.plugins.$k.probe.${n}: '$n' is $(Get-EnvHolder $envs[$n]) too") }
                $envs[$n] = @{ Plugin = $k; Kind = 'a probe variable' }
            }
            if (@($probe.get_Values() | Where-Object { $_.Kind -ceq 'dir' }).Count -gt 1) { $Problems.Add("config.plugins.$k.probe: at most one dir variable") }
        }
        $pdc = Get-Or $r 'expectPdc' 0
        $cls = Get-Or $r 'class' $null
        $resources = @(Get-Or $r 'resources' @() | ForEach-Object { [string]$_ })
        if ($hasJs -and ($null -ne $cls -or $resources.Count)) { $Problems.Add("config.plugins.${k}: class and resources are only for VST3 plugins") }
        # File names: Windows does not tell case apart
        $once = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($n in $resources) { if (-not $once.Add($n)) { $Problems.Add("config.plugins.$k.resources: '$n' is given twice (names are compared without regard to case)") } }
        $Plugins[$k] = [pscustomobject]@{
            Id = $k; Kind = ($hasJs ? 'jsfx' : 'vst3'); Bundle = [string](Get-Or $r 'bundle' ''); Jsfx = [string](Get-Or $r 'jsfx' ''); ExpectPdc = (($pdc -is [string]) ? 'report' : [int]$pdc)
            Params = (ConvertTo-ParamTable (Get-Or $r 'params' $null)); States = $States; Report = $report; Probe = $probe; Resources = $resources
            Class = (($null -ne $cls) ? [pscustomobject]@{ Name = [string]$cls['name']; Vendor = [string]$cls['vendor']; Cid = ([string]$cls['cid']).ToUpperInvariant() } : $null)
        }
    }
    $Plugins
}

# Who holds a plugin variable name already: "the report variable of <id>" or "a probe variable of <id>".
function Get-EnvHolder($Holder) { "$($Holder.Kind) of $($Holder.Plugin)" }

# One probe value: @{ Name; Plugin; Kind (file | dir); File (config-relative, '' for a dir); Min (0 for a file). An
# override that gives no min has Min $null and takes the one below it (Merge-HarnessProbe).
function ConvertTo-ProbeEntry($Raw, [string]$Path, [string]$Name, [string]$Owner, [bool]$Override, $Problems) {
    if ($Raw.Contains('file')) { return [pscustomobject]@{ Name = $Name; Plugin = $Owner; Kind = 'file'; File = [string]$Raw['file']; Min = 0 } }
    if (-not [bool]$Raw['dir']) { $Problems.Add("$Path.dir: only true (a new empty directory for each render)") }
    $least = $Raw.Contains('min') ? [int]$Raw['min'] : ($Override ? $null : 1)
    [pscustomobject]@{ Name = $Name; Plugin = $Owner; Kind = 'dir'; File = ''; Min = $least }
}

# The probe variables the plugins of a layout declare (name -> entry), in the order of its plugin list.
function Get-LayoutProbe($UsedIn, $PluginTable) {
    $probe = [ordered]@{}
    foreach ($pluginId in $UsedIn.Plugins) {
        if (-not $PluginTable.Contains($pluginId)) { continue }
        $declared = $PluginTable[$pluginId].Probe
        foreach ($n in $declared.get_Keys()) { $probe[$n] = $declared[$n] }
    }
    $probe
}

# Overrides of a scenario's or a variant's probe: name -> entry, each a variable of Base of the same kind.
function ConvertTo-ProbeOverrides($Raw, [string]$Path, $Base, [string]$layoutId, $Problems) {
    $over = [ordered]@{}
    foreach ($n in $Raw.get_Keys()) {
        if (-not $Base.Contains($n)) { $Problems.Add("$Path.${n}: not a probe variable of a plugin in layout '$layoutId'"); continue }
        $e = ConvertTo-ProbeEntry $Raw[$n] "$Path.$n" $n $Base[$n].Plugin $true $Problems
        if ($e.Kind -cne $Base[$n].Kind) { $Problems.Add("$Path.${n}: $n is a $($Base[$n].Kind) variable"); continue }
        $over[$n] = $e
    }
    $over
}

# A probe with overrides on top (pure): a new map, neither is changed; a dir override without min keeps the one below.
function Merge-HarnessProbe($Base, $Top) {
    $m = [ordered]@{}
    foreach ($n in $Base.get_Keys()) { $m[$n] = $Base[$n] }
    foreach ($n in $Top.get_Keys()) {
        $e = $Top[$n]
        if ($null -eq $e.Min) { $e = $e.PSObject.Copy(); $e.Min = $Base[$n].Min }
        $m[$n] = $e
    }
    $m
}

# The effective probe of a render scenario: every variable the plugins of its layout declare, its overrides on top.
# $null without probe (or false), and without a defined layout (a problem of its own already).
function ConvertTo-ScenarioProbe($Raw, [string]$Path, $UsedIn, $PluginTable, [string]$CompareKind, $Problems) {
    if ($null -eq $UsedIn -or $null -eq $Raw -or ($Raw -is [bool] -and -not $Raw)) { return $null }
    $probe = Get-LayoutProbe $UsedIn $PluginTable
    if (-not $probe.get_Count()) { $Problems.Add("$Path.probe: layout '$($UsedIn.Id)' uses no plugin that declares probe variables"); return $null }
    foreach ($pluginId in @($probe.get_Values() | ForEach-Object { $_.Plugin } | Select-Object -Unique)) {
        $uses = @($UsedIn.Tracks | ForEach-Object { $_.Fx } | Where-Object { [string]::Equals($_.Plugin, $pluginId, [StringComparison]::Ordinal) }).Count
        if ($uses -ne 1) { $Problems.Add("$Path.probe: the layout uses '$pluginId' $uses times; a plugin told its paths needs exactly one instance") }
    }
    $dirs = @($probe.get_Values() | Where-Object { $_.Kind -ceq 'dir' }).Count
    if ($dirs -gt 1) { $Problems.Add("$Path.probe: the plugins of the layout declare $dirs dir variables; a render collects one directory") }
    # The dry reference has no FX; a repeat or a compare variant would render the plugin a second time without them
    if ([Array]::IndexOf(@('repeat', 'variant'), $CompareKind) -ge 0) { $Problems.Add("$Path.probe: a render that sets probe variables compares with ""dry"" or ""none"": a repeat or a compare variant would load the plugin again without them") }
    if ($Raw -is [bool]) { return $probe }
    Merge-HarnessProbe $probe (ConvertTo-ProbeOverrides $Raw "$Path.probe" $probe $UsedIn.Id $Problems)
}

# Report criteria (plugin -> field -> { delta, value }) of a transport state or a render: plugin -> field -> @{ Delta;
# Value }, each $null or a bound @{ Exact; Min; Max }. The plugin must declare a report with that field and be used
# exactly once in the layout UsedIn (a report may hold the totals of every instance in the process).
function ConvertTo-ReportCriteria($Raw, [string]$Path, $PluginTable, $UsedIn, $Problems) {
    $out = [ordered]@{}
    if ($null -eq $Raw) { return $out }
    foreach ($pluginId in $Raw.get_Keys()) {
        $rep = $PluginTable.Contains($pluginId) ? $PluginTable[$pluginId].Report : $null
        if ($null -eq $rep) { $Problems.Add("$Path.${pluginId}: plugin '$pluginId' $($PluginTable.Contains($pluginId) ? 'declares no report' : 'is not defined in plugins')"); continue }
        $uses = $UsedIn ? @($UsedIn.Tracks | ForEach-Object { $_.Fx } | Where-Object { [string]::Equals($_.Plugin, $pluginId, [StringComparison]::Ordinal) }).Count : 1
        if ($uses -ne 1) { $Problems.Add("$Path.${pluginId}: the layout uses '$pluginId' $uses times; a judged report needs exactly one instance") }
        $out[$pluginId] = [ordered]@{}
        foreach ($f in $Raw[$pluginId].get_Keys()) {
            $p = "$Path.$pluginId.$f"
            if ([Array]::IndexOf($rep.Fields, $f) -lt 0) { $Problems.Add("${p}: '$f' is not one of the report's fields") }
            $c = $Raw[$pluginId][$f]
            if ($c.get_Count() -eq 0) { $Problems.Add("${p}: needs delta or value") }
            $bounds = @{}
            foreach ($b in 'delta', 'value') {
                $v = Get-Or $c $b $null
                if ($null -eq $v) { $bounds[$b] = $null; continue }
                if ($v -is [System.Collections.IDictionary]) {
                    $lo = Get-Or $v 'min' $null; $hi = Get-Or $v 'max' $null
                    if ($null -eq $lo -and $null -eq $hi) { $Problems.Add("$p.${b}: needs min or max") }
                    if ($null -ne $lo -and $null -ne $hi -and [double]$lo -gt [double]$hi) { $Problems.Add("$p.${b}: min is above max") }
                    $bounds[$b] = [pscustomobject]@{ Exact = $null; Min = (($null -ne $lo) ? [double]$lo : $null); Max = (($null -ne $hi) ? [double]$hi : $null) }
                } else { $bounds[$b] = [pscustomobject]@{ Exact = [double]$v; Min = $null; Max = $null } }
            }
            $out[$pluginId][$f] = [pscustomobject]@{ Delta = $bounds['delta']; Value = $bounds['value'] }
        }
    }
    $out
}

# A track's own signal: $null when it has none (the top-level signal is used), otherwise the top-level signal with
# the fields the track gives replaced.
function ConvertTo-TrackSignal($Raw, $Global) {
    if ($null -eq $Raw) { return $null }
    $sine = Get-Or $Raw 'sine' $null
    [pscustomobject]@{
        Seed = [uint32](Get-Or $Raw 'seed' $Global.Seed); NoiseDb = [double](Get-Or $Raw 'noiseDb' $Global.NoiseDb)
        SineHz = ($null -ne $sine) ? [double]$sine['hz'] : $Global.SineHz; SineDb = ($null -ne $sine) ? [double](Get-Or $sine 'db' $script:Defaults.sineDb) : $Global.SineDb
    }
}

function ConvertTo-Layout([string]$Id, $Raw, $Plugins, $Signal, $Problems) {
    $tracks = [Collections.Generic.List[object]]::new()
    $names = @{}
    $open = [Collections.Generic.List[string]]::new() # folder names enclosing the current position, outermost first
    $i = 0
    foreach ($t in $Raw.tracks) {
        $Path = "layouts.$Id.tracks[$i]"
        $Name = [string]$t.name
        if ($names.ContainsKey($Name)) { $Problems.Add("${Path}: track name '$Name' is used twice in layout '$Id'") }
        $parent = Get-Or $t 'parent' ''
        if ($parent) {
            if (-not $names.ContainsKey($parent)) { $Problems.Add("${Path}: parent '$parent' is not a track listed before this one") }
            elseif (-not [string]::Equals($names[$parent].Name, $parent, [StringComparison]::Ordinal)) { $Problems.Add("${Path}: parent '$parent' must match the track name '$($names[$parent].Name)' exactly (case included)") }
            elseif (-not $names[$parent].Folder) { $Problems.Add("${Path}: parent '$parent' is not a folder track") }
            elseif (-not $open.Contains($parent)) { $Problems.Add("${Path}: tracks of folder '$parent' must follow it without other tracks in between") }
            else { while ($open.Count -and -not [string]::Equals($open[$open.Count - 1], $parent, [StringComparison]::Ordinal)) { $open.RemoveAt($open.Count - 1) } }
        } else { $open.Clear() }
        $fxList = [Collections.Generic.List[object]]::new()
        $j = 0
        foreach ($fx in @(Get-Or $t 'fx' @())) {
            $plugin = [string]$fx.plugin
            $def = $Plugins.Contains($plugin) ? $Plugins[$plugin] : $null
            if (-not $def) { $Problems.Add("${Path}.fx[$j]: plugin '$plugin' is not defined in plugins") }
            $state = [string](Get-Or $fx 'state' '')
            if ($state -and $def -and -not $def.States.Contains($state)) { $Problems.Add("${Path}.fx[$j]: plugin '$plugin' has no state '$state'") }
            # The plugin's own parameters first, the FX's on top
            $params = Merge-HarnessParams ($def ? $def.Params : @{}) (ConvertTo-ParamTable (Get-Or $fx 'params' $null))
            $fxList.Add([pscustomobject]@{ Plugin = $plugin; State = $state; Bypass = [bool](Get-Or $fx 'bypass' $false); Params = $params; Variant = (Get-HarnessVariantKey $plugin $state $params) })
            $j++
        }
        $sends = @(Get-Or $t 'sends' @() | ForEach-Object { [pscustomobject]@{ To = [string]$_['to']; Mode = [string](Get-Or $_ 'mode' 'post'); Volume = [double](Get-Or $_ 'volume' 1.0) } })
        $track = [pscustomobject]@{
            Name = $Name; Source = [bool]$t.source; Signal = (ConvertTo-TrackSignal (Get-Or $t 'signal' $null) $Signal); Folder = [bool](Get-Or $t 'folder' $false); Parent = $parent
            Volume = [double](Get-Or $t 'volume' 1.0); Pan = [double](Get-Or $t 'pan' 0.0); Mute = [bool](Get-Or $t 'mute' $false); MasterSend = [bool](Get-Or $t 'masterSend' $true)
            Sends = $sends; Fx = $fxList.ToArray(); Depth = $open.Count; File = [string](Get-Or $t 'file' '')
        }
        if ($track.Signal -and -not $track.Source) { $Problems.Add("${Path}: signal is given but the track carries no signal (source is false)") }
        if ($track.File -and -not $track.Source) { $Problems.Add("${Path}: file is given but the track carries no signal (source is false)") }
        if ($track.File -and $track.Signal) { $Problems.Add("${Path}: file and signal are both given: a track plays a file or a test signal, not both") }
        $names[$Name] = $track
        $tracks.Add($track)
        if ($track.Folder) { $open.Add($Name) }
        $i++
    }
    foreach ($t in $tracks) {
        if ($t.Folder -and -not @($tracks | Where-Object { [string]::Equals($_.Parent, $t.Name, [StringComparison]::Ordinal) }).Count) { $Problems.Add("layouts.${Id}: folder track '$($t.Name)' has no tracks in it") }
        foreach ($s in $t.Sends) {
            if (-not $names.ContainsKey($s.To)) { $Problems.Add("layouts.${Id}: track '$($t.Name)' sends to '$($s.To)', which is not a track of this layout") }
            elseif (-not [string]::Equals($names[$s.To].Name, $s.To, [StringComparison]::Ordinal)) { $Problems.Add("layouts.${Id}: track '$($t.Name)' sends to '$($s.To)', which must match the track name '$($names[$s.To].Name)' exactly (case included)") }
            elseif ([string]::Equals($s.To, $t.Name, [StringComparison]::Ordinal)) { $Problems.Add("layouts.${Id}: track '$($t.Name)' sends to itself") }
        }
    }
    $loop = Find-RoutingCycle $tracks.ToArray()
    if ($loop) { $Problems.Add("layouts.${Id}: the routing has a loop: $loop") }
    if (-not @($tracks | Where-Object { $_.Source }).Count) { $Problems.Add("layouts.${Id}: no track has source: true, so nothing would be rendered") }
    $usedPlugins = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    [pscustomobject]@{ Id = $Id; Tracks = $tracks.ToArray(); Plugins = @($tracks | ForEach-Object { $_.Fx } | ForEach-Object { $_.Plugin } | Where-Object { $usedPlugins.Add($_) } | Sort-Object -CaseSensitive -Stable) }
}

# Signal flow between tracks: a send goes from its track to the receiving one; a track with its master / parent send
# on feeds its folder. Returns the first loop as "A -> B -> A", or '' when there is none.
function Find-RoutingCycle([object[]]$Nodes) {
    $edges = @{}
    foreach ($t in $Nodes) {
        $out = [Collections.Generic.List[string]]::new()
        foreach ($s in $t.Sends) { if (-not [string]::Equals($s.To, $t.Name, [StringComparison]::Ordinal)) { $out.Add($s.To) } }
        if ($t.Parent -and $t.MasterSend) { $out.Add($t.Parent) }
        $edges[$t.Name] = $out
    }
    $state = @{} # name -> 1 on the current path, 2 done
    $trail = [Collections.Generic.List[string]]::new()
    $visit = $null
    $visit = {
        param([string]$n)
        $state[$n] = 1; $trail.Add($n)
        foreach ($m in @($edges[$n])) {
            if (-not $edges.ContainsKey($m)) { continue }
            if ($state[$m] -eq 1) { return ((@($trail[$trail.IndexOf($m)..($trail.Count - 1)]) + $m) -join ' -> ') }
            if (-not $state[$m]) { $r = & $visit $m; if ($r) { return $r } }
        }
        $state[$n] = 2; $trail.RemoveAt($trail.Count - 1)
        ''
    }
    foreach ($t in $Nodes) { if (-not $state[$t.Name]) { $r = & $visit $t.Name; if ($r) { return $r } } }
    ''
}

# The internal layout of the comparer negatives: one source track, no FX.
function Get-HarnessDryLayout {
    [pscustomobject]@{
        Id = '@dry'; Plugins = @()
        Tracks = @([pscustomobject]@{ Name = 'Dry'; Source = $true; Signal = $null; Folder = $false; Parent = ''; Volume = 1.0; Pan = 0.0; Mute = $false; MasterSend = $true; Sends = @(); Fx = @(); Depth = 0; File = '' })
    }
}

function Expand-Matrix($Raw) {
    $m = Get-Or $Raw 'matrix' $null
    if ($null -eq $m) { return , @(, $Raw) }
    $axes = @('mode', 'sr', 'block' | Where-Object { $m.Contains($_) })
    $out = [Collections.Generic.List[object]]::new()
    $out.Add([ordered]@{ suffix = ''; picked = @{} })
    foreach ($axis in $axes) {
        $next = [Collections.Generic.List[object]]::new()
        foreach ($partial in $out) { foreach ($v in $m[$axis]) { $vals = $partial.picked.Clone(); $vals[$axis] = $v; $next.Add([ordered]@{ suffix = "$($partial.suffix)-$v"; picked = $vals }) } }
        $out = $next
    }
    , @(foreach ($o in $out) {
        $copy = [ordered]@{}
        foreach ($k in $Raw.get_Keys()) { if (-not [string]::Equals($k, 'matrix', [StringComparison]::Ordinal)) { $copy[$k] = $Raw[$k] } }
        $copy['id'] = [string]$Raw['id'] + $o.suffix
        foreach ($k in $o.picked.get_Keys()) { $copy[$k] = $o.picked[$k] }
        $copy
    })
}

# Channel key (L, R, 1, 2, ...) -> 1-based channel number.
function ConvertTo-ChannelNumber([string]$Key) { switch -CaseSensitive ($Key) { 'L' { 1 } 'R' { 2 } default { [int]$Key } } }

# A channel criterion (rmsDb, rmsChangeDb: channel -> range; energyRatioDb: "A/B" -> range) as an ordered table of
# key -> @{ Key; Channels (numbers); Min; Max }, checked against the channel count of the render.
function ConvertTo-ChannelCriterion($Raw, [string]$Path, [int]$Channels, [switch]$Ratio, $Problems) {
    if ($null -eq $Raw) { return $null }
    $out = [ordered]@{}
    foreach ($k in $Raw.get_Keys()) {
        $r = @($Raw[$k])
        $nums = @($k -split '/' | ForEach-Object { ConvertTo-ChannelNumber $_ })
        foreach ($n in $nums) { if ($n -gt $Channels) { $Problems.Add("${Path}.${k}: the render has $Channels channel$($Channels -eq 1 ? '' : 's')") } }
        if ($Ratio -and $nums[0] -eq $nums[1]) { $Problems.Add("${Path}.${k}: a ratio needs two different channels") }
        if ([double]$r[0] -gt [double]$r[1]) { $Problems.Add("${Path}.${k}: min $($r[0]) is above max $($r[1])") }
        $out[$k] = [pscustomobject]@{ Key = $k; Channels = $nums; Min = [double]$r[0]; Max = [double]$r[1] }
    }
    $out
}

# The criteria of one render (the scenario's own, or a stem's on top of the scenario's).
function ConvertTo-Criteria($Raw, $Base, [string]$Path, [int]$Channels, [bool]$HasReference, $Problems) {
    $c = [ordered]@{}
    foreach ($k in 'maxDiffDb', 'lag', 'peakMaxDb', 'notSilent') { $c[$k] = $Raw.Contains($k) ? $Raw[$k] : $Base[$k] }
    $c.lag = [int]$c.lag; $c.notSilent = [bool]$c.notSilent
    $c.rmsDb = $Raw.Contains('rmsDb') ? (ConvertTo-ChannelCriterion $Raw['rmsDb'] "$Path.rmsDb" $Channels $Problems) : $Base.rmsDb
    $c.energyRatioDb = $Raw.Contains('energyRatioDb') ? (ConvertTo-ChannelCriterion $Raw['energyRatioDb'] "$Path.energyRatioDb" $Channels -Ratio $Problems) : $Base.energyRatioDb
    $c.rmsChangeDb = $Raw.Contains('rmsChangeDb') ? (ConvertTo-ChannelCriterion $Raw['rmsChangeDb'] "$Path.rmsChangeDb" $Channels $Problems) : $Base.rmsChangeDb
    if (-not $HasReference) {
        foreach ($k in 'maxDiffDb', 'lag', 'rmsChangeDb') { if ($Raw.Contains($k)) { $Problems.Add("${Path}: $k needs a reference, but this render is compared with none") } }
    }
    $c
}

function ConvertTo-Host($Raw) {
    $h = New-HostDefaults
    if ($null -ne $Raw -and $Raw.Contains('anticipativeFx')) { $h.AnticipativeFx = [bool]$Raw['anticipativeFx'] }
    if ($null -ne $Raw -and $Raw.Contains('runFxWhenStopped')) { $h.RunFxWhenStopped = [bool]$Raw['runFxWhenStopped'] }
    if ($null -ne $Raw -and $Raw.Contains('informOfflineState')) { $h.InformOfflineState = [bool]$Raw['informOfflineState'] }
    $h
}

function ConvertTo-Scenario($Raw, [string]$Path, [bool]$Negative, $Layouts, $PluginTable, $Limits, $Problems, [hashtable]$Kinds) {
    $Plugins = @($PluginTable.get_Keys())
    $Kind = [string]$Raw['kind']
    $o = [ordered]@{ id = [string]$Raw['id']; kind = $Kind; negative = $Negative; builtin = $false; tags = [string[]]@(Get-Or $Raw 'tags' @()) }
    if ($Negative) {
        $o.expect = [string]$Raw['expect']; $o.expectDetail = [string]$Raw['expectDetail']
        # A regex that matches the empty text (nothing at all, .*, ^, a?) matches every reason: the case would pass on its outcome alone
        try { if ([regex]::IsMatch('', $o.expectDetail)) { $Problems.Add("${Path}: expectDetail must not match an empty text: it would accept any reason") } }
        catch { $Problems.Add("${Path}: expectDetail is not a valid regex") }
    }
    if ([Array]::IndexOf($script:BuiltinKinds, $Kind) -lt 0) {
        # Extension kinds: a string 'layout' is checked here and its plugin variants are learned like any other
        if ($Raw['layout'] -is [string]) {
            $o.layout = $Raw['layout']
            if (-not $Layouts.Contains($o.layout)) { $Problems.Add("${Path}: layout '$($o.layout)' is not defined in layouts") }
        }
        $o.raw = $Raw
        return [pscustomobject]$o
    }
    $LayoutPlugins = $null
    $layout = $null
    if ($Raw.Contains('layout')) {
        $o.layout = [string]$Raw['layout']
        if (-not $Layouts.Contains($o.layout)) { $Problems.Add("${Path}: layout '$($o.layout)' is not defined in layouts") } else { $layout = $Layouts[$o.layout]; $LayoutPlugins = $layout.Plugins }
    }
    $o.sr = [int](Get-Or $Raw 'sr' $script:Defaults.sr)
    $o.block = [int](Get-Or $Raw 'block' $script:Defaults.block)
    $o.host = ConvertTo-Host (Get-Or $Raw 'host' $null)
    switch ($Kind) {
        'render' {
            $o.mode = [string](Get-Or $Raw 'mode' $script:Defaults.mode); $o.mono = [bool](Get-Or $Raw 'mono' $false)
            $o.bypass = ConvertTo-Bypass (Get-Or $Raw 'bypass' $null) "$Path.bypass" $LayoutPlugins $Problems $Plugins
            $c = Get-Or $Raw 'compare' 'dry'
            $variantLayout = $null
            if ($c -is [string]) { $o.compare = [pscustomobject]@{ Kind = $c } }
            else {
                if ($c.get_Count() -eq 0) { $Problems.Add("$Path.compare: a variant needs at least one of layout, block, mode, bypass") }
                $vl = [string](Get-Or $c 'layout' $o.layout)
                $vlPlugins = $null
                if ($c.Contains('layout')) { if (-not $Layouts.Contains($vl)) { $Problems.Add("$Path.compare.layout: layout '$vl' is not defined in layouts") } else { $variantLayout = $Layouts[$vl]; $vlPlugins = $variantLayout.Plugins } } else { $vlPlugins = $LayoutPlugins; $variantLayout = $layout }
                # SameLayout: no layout of its own, so it renders the scenario's (with the scenario's variant on top, when it has one);
                # OwnBypass: it gives its bypass, else it takes the scenario's (after variant expansion, too)
                $o.compare = [pscustomobject]@{
                    Kind = 'variant'; Layout = $vl; Block = [int](Get-Or $c 'block' $o.block); Mode = [string](Get-Or $c 'mode' $o.mode)
                    Bypass = $c.Contains('bypass') ? (ConvertTo-Bypass $c['bypass'] "$Path.compare.bypass" $vlPlugins $Problems $Plugins) : $o.bypass
                    SameLayout = -not $c.Contains('layout'); OwnBypass = $c.Contains('bypass')
                }
            }
            $Channels = $o.mono ? 1 : 2
            $hasRef = -not [string]::Equals($o.compare.Kind, 'none', [StringComparison]::Ordinal)
            $crit = ConvertTo-Criteria $Raw (New-CriteriaDefaults) $Path $Channels $hasRef $Problems
            foreach ($k in $crit.get_Keys()) { $o[$k] = $crit[$k] }
            # A stem takes the scenario's maxDiffDb, lag, peakMaxDb and notSilent unless it gives its own; levels and
            # balances describe one signal, so the channel criteria are a stem's own only
            $stemBase = [ordered]@{}
            foreach ($k in $crit.get_Keys()) { $stemBase[$k] = ($k -in 'rmsDb', 'energyRatioDb', 'rmsChangeDb') ? $null : $crit[$k] }
            $stems = [Collections.Generic.List[object]]::new()
            $seenStems = @{}
            $si = 0
            foreach ($st in @(Get-Or $Raw 'stems' @())) {
                $sp = "$Path.stems[$si]"
                $sraw = ($st -is [string]) ? [ordered]@{ track = $st } : $st
                $tn = [string]$sraw['track']
                if ($layout -and -not @($layout.Tracks | Where-Object { [string]::Equals($_.Name, $tn, [StringComparison]::Ordinal) }).Count) { $Problems.Add("${sp}: '$tn' is not a track of layout '$($o.layout)'") }
                if ($tn -cnotmatch $script:StemNamePattern -or $tn.Contains("`n")) { $Problems.Add("${sp}: '$tn' cannot name a stem file: use letters, digits, space and ( ) + _ . - only, not ending in a space or a dot") }
                if ([string]::Equals($tn, 'Master', [StringComparison]::OrdinalIgnoreCase)) { $Problems.Add("${sp}: a track named Master cannot be a stem (REAPER names the master file so)") }
                if ($seenStems.ContainsKey($tn.ToLowerInvariant())) { $Problems.Add("${sp}: '$tn' is listed twice (file names ignore case)") }
                $seenStems[$tn.ToLowerInvariant()] = $true
                $sc = [string](Get-Or $sraw 'compare' ($hasRef ? 'reference' : 'none'))
                if ([string]::Equals($sc, 'reference', [StringComparison]::Ordinal) -and -not $hasRef) { $Problems.Add("${sp}: compare reference needs a reference, but the scenario compares with none") }
                if ([string]::Equals($sc, 'reference', [StringComparison]::Ordinal) -and [string]::Equals($o.compare.Kind, 'variant', [StringComparison]::Ordinal) -and $variantLayout -and -not @($variantLayout.Tracks | Where-Object { [string]::Equals($_.Name, $tn, [StringComparison]::Ordinal) }).Count) {
                    $Problems.Add("${sp}: the layout compared with ('$($o.compare.Layout)') has no track '$tn'")
                }
                $sCrit = ConvertTo-Criteria $sraw $stemBase $sp $Channels ([string]::Equals($sc, 'reference', [StringComparison]::Ordinal)) $Problems
                $stems.Add([pscustomobject]@{ Track = $tn; Compare = $sc; Criteria = [pscustomobject]$sCrit })
                $si++
            }
            $o.stems = $stems.ToArray()
            $o.report = ConvertTo-ReportCriteria (Get-Or $Raw 'report' $null) "$Path.report" $PluginTable $layout $Problems
            if ($o.report.get_Count() -and $o.host.RunFxWhenStopped) { $Problems.Add("$Path.report: judging a render by a report needs host.runFxWhenStopped false: with it on, the plugin also runs in real time before and after the render") }
            $reports = Test-HarnessScenarioReports $o
            # The second render would be the driver's render step and the first -renderproject: a difference between the
            # two ways of rendering would read as a plugin that is not deterministic
            if ($o.report.get_Count() -and [string]::Equals($o.compare.Kind, 'repeat', [StringComparison]::Ordinal) -and $reports) { $Problems.Add("$Path.report: a repeat that reports its residual cannot judge plugin reports as well: its two renders would be made in two different ways") }
            $o.probe = ConvertTo-ScenarioProbe (Get-Or $Raw 'probe' $null) $Path $layout $PluginTable $o.compare.Kind $Problems
            $o.mutate = $null
            $o.keep = [bool](Get-Or $Raw 'keep' $false)
            $o.keepFirst = [bool](Get-Or $Raw 'keepFirst' $false)
            if ($Raw.Contains('keepFirst') -and -not ($o.keep -and [string]::Equals($o.compare.Kind, 'repeat', [StringComparison]::Ordinal) -and $reports)) { $Problems.Add("$Path.keepFirst: needs keep true, compare ""repeat"" and maxDiffDb ""report"" (on the scenario or a stem compared with the reference)") }
            # Per leg: the frames of the tail at this leg's rate
            $o.tailSeconds = [double](Get-Or $Raw 'tailSeconds' 0)
            $o.tailFrames = [long][Math]::Round($o.tailSeconds * $o.sr, [MidpointRounding]::AwayFromZero)
            if ($o.tailSeconds -gt 0 -and $o.tailFrames -lt 1) { $Problems.Add("$Path.tailSeconds: $($o.tailSeconds.ToString('R', [Globalization.CultureInfo]::InvariantCulture)) s is less than one frame at $($o.sr) Hz") }
            $o.variant = $null; $o.variantLayout = $null # set by New-HarnessVariantScenario
        }
        'device' { }
        'savereopen' {
            $o.mode = [string](Get-Or $Raw 'mode' $script:Defaults.mode)
            $o.bypass = ConvertTo-Bypass (Get-Or $Raw 'bypass' $null) "$Path.bypass" $LayoutPlugins $Problems $Plugins
            $o.cycles = [int](Get-Or $Raw 'cycles' 1)
        }
        'instances' {
            $o.plugins = @(Get-Or $Raw 'plugins' $Plugins | ForEach-Object { [string]$_ })
            foreach ($i in $o.plugins) { if ([Array]::IndexOf($Plugins, $i) -lt 0) { $Problems.Add("${Path}.plugins: plugin '$i' is not defined in plugins") } }
            foreach ($k in 'cycles', 'warmup', 'play', 'maxHandleGrowth', 'maxPrivateGrowthMB') { $o[$k] = Get-Or $Raw $k $Limits.instances[$k] }
            if ([int]$o.warmup -ge [int]$o.cycles) { $Problems.Add("${Path}: warmup ($($o.warmup)) must be smaller than cycles ($($o.cycles))") }
        }
        'transport' {
            $o.track = ''
            if ($layout) {
                $names = @($layout.Tracks | ForEach-Object { $_.Name })
                if ($Raw.Contains('track')) {
                    $o.track = [string]$Raw['track']
                    if ([Array]::IndexOf($names, $o.track) -lt 0) { $Problems.Add("$Path.track: '$($o.track)' is not a track of layout '$($o.layout)'") }
                } elseif ($names.Count -eq 1) { $o.track = $names[0] }
                else { $Problems.Add("${Path}: layout '$($o.layout)' has $($names.Count) tracks: name the tested one in 'track'") }
            }
            $o.settleSamples = $Raw.Contains('settleSamples') ? [int]$Raw['settleSamples'] : $null
            $f = Get-Or $Raw 'feed' $null
            # File, Sha256 and FileChannels are filled in by Read-HarnessFeeds (Transport.psm1), which reads the file
            $o.feed = ($null -eq $f) ? $null : [pscustomobject]@{ Wav = [string](Get-Or $f 'wav' ''); Channels = [string](Get-Or $f 'channels' 'different'); File = ''; Sha256 = ''; FileChannels = 2 }
            $o.states = ConvertTo-TransportStates @($Raw['states']) $Path $o.sr $o.block $Problems -PluginTable $PluginTable -UsedIn $layout -TestedTrack $o.track -Negative:$Negative
        }
    }
    [pscustomobject]$o
}

# The states of a transport scenario: names unique, at least one with an expectation (a scenario that judges nothing
# would be an empty PASS), no expectation that contradicts itself, every window at least 4 blocks long. Windows: a plugin
# that is on the tested track (TestedTrack of the layout UsedIn) exactly once; Fx is its index in that track's FX. At
# most ten minutes of holding windows open in one state: a digit too many would keep REAPER busy for hours. Shots
# (windows.capture) need a hold, rise and end within it, are not taken in a negative case, and number at most 32.
function ConvertTo-TransportStates([object[]]$Raw, [string]$Path, [int]$Sr, [int]$DeviceBlock, $Problems, $PluginTable = @{}, $UsedIn = $null, [string]$TestedTrack = '', [switch]$Negative) {
    $seen = @{}
    $judged = 0
    $shotCount = 0
    $trackFx = @($UsedIn ? @($UsedIn.Tracks | Where-Object { [string]::Equals($_.Name, $TestedTrack, [StringComparison]::Ordinal) } | Select-Object -First 1 | ForEach-Object { $_.Fx }) : @())
    $out = for ($i = 0; $i -lt $Raw.Count; $i++) {
        $r = $Raw[$i]
        $p = "$Path.states[$i]"
        $stateName = [string]$r['name']
        if ($seen.ContainsKey($stateName)) { $Problems.Add("${p}: state name '$stateName' is used twice") }
        $seen[$stateName] = $true
        $samples = [int](Get-Or $r 'samples' (2 * $Sr))
        if ($samples -lt 4 * $DeviceBlock) { $Problems.Add("$p.samples: $samples samples are less than 4 blocks of $DeviceBlock") }
        $w = Get-Or $r 'windows' $null
        $win = $null
        if ($null -ne $w) {
            $judged++
            $at = @(for ($k = 0; $k -lt $trackFx.Count; $k++) { if ([string]::Equals($trackFx[$k].Plugin, $w['plugin'], [StringComparison]::Ordinal)) { $k } })
            if ($UsedIn -and $at.Count -ne 1) { $Problems.Add("$p.windows.plugin: '$($w['plugin'])' is on the tested track $($at.Count) times; its window needs exactly one") }
            $win = [pscustomobject]@{ Plugin = [string]$w['plugin']; Count = [int]$w['count']; HoldMs = [int](Get-Or $w 'holdMs' 0); MaxBlockDiff = [int](Get-Or $w 'maxBlockDiff' 4); Fx = ($at.Count ? $at[0] : -1)
                Capture = [int[]]@(Get-Or $w 'capture' @() | ForEach-Object { [int]$_ }) }
            $holding = $win.Count * $win.HoldMs
            if ($holding -gt 600000) { $Problems.Add("$p.windows: $($win.Count) windows held $($win.HoldMs) ms each is $holding ms of holding, more than 600000 in one state") }
            # One problem a state at most: the first that applies
            $offsets = $win.Capture
            $shotCount += $offsets.Count
            $falls = @(for ($k = 1; $k -lt $offsets.Count; $k++) { if ($offsets[$k] -lt $offsets[$k - 1]) { $k } })
            $shotWhy = if (-not $offsets.Count) { '' }
            elseif ($Negative) { 'no shots in a negative case' }
            elseif ($win.HoldMs -le 0) { 'shots are taken while the window is held open: it needs holdMs above 0' }
            elseif ($falls.Count) { "the offsets must rise: $($offsets[$falls[0]]) comes after $($offsets[$falls[0] - 1])" }
            elseif ($offsets[-1] -gt $win.HoldMs) { "$($offsets[-1]) ms is after the hold of $($win.HoldMs) ms" }
            else { '' }
            if ($shotWhy) { $Problems.Add("$p.windows.capture: $shotWhy") }
        }
        $e = Get-Or $r 'expect' $null
        $x = $null
        if ($null -ne $e) {
            $judged++
            if ($e.get_Count() -eq 0) { $Problems.Add("$p.expect: needs at least one of called, input, channels, monitoring, report") }
            $x = [pscustomobject]@{ Called = (Get-Or $e 'called' $null); Input = (Get-Or $e 'input' $null); Channels = (Get-Or $e 'channels' $null); Monitoring = (Get-Or $e 'monitoring' $null) }
            if ($false -eq $x.Called -and ($null -ne $x.Input -or $null -ne $x.Channels)) { $Problems.Add("$p.expect: called false leaves no input to judge: drop input and channels, or expect called true") }
            if ([string]::Equals('silent', $x.Input, [StringComparison]::Ordinal) -and $null -ne $x.Channels) { $Problems.Add("$p.expect: channels describe a signal, and input silent says there is none") }
        }
        $crit = ConvertTo-ReportCriteria (Get-Or $e 'report' $null) "$p.expect.report" $PluginTable $UsedIn $Problems
        [pscustomobject]@{ Name = $stateName; Transport = [string]$r['transport']; Arm = [bool]$r['arm']; Monitor = [string]$r['monitor']; Samples = $samples; Windows = $win; Report = $crit; Expect = $x }
    }
    if ($Raw.Count -and $judged -eq 0) { $Problems.Add("$Path.states: no state has an expect or windows: the scenario would judge nothing") }
    if ($shotCount -gt 32) { $Problems.Add("$Path.states: $shotCount shots in one scenario, more than 32") }
    , @($out)
}

# ---- parameter variants of a render ----
# The variants of one scenario item, checked once before its matrix is expanded: @{ Id; Fx (plugin -> @{ State; Params });
# Bypass; Probe (name -> override) } each. None when the item has none, or when its layout is not defined (a problem of its own already).
function ConvertTo-Variants($ScenarioRaw, [string]$Path, $Layouts, $PluginTable, $Problems) {
    if (-not [string]::Equals($ScenarioRaw['kind'], 'render', [StringComparison]::Ordinal) -or -not $ScenarioRaw.Contains('variants')) { return , @() }
    if (-not $ScenarioRaw.Contains('compare')) { $Problems.Add("${Path}: a scenario with variants needs compare (`"none`" to only render)") }
    $layoutId = [string]$ScenarioRaw['layout']
    if (-not $Layouts.Contains($layoutId)) { return , @() }
    $used = $Layouts[$layoutId].Plugins
    $ids = @{}
    $list = for ($i = 0; $i -lt $ScenarioRaw['variants'].Count; $i++) {
        $variantRaw = $ScenarioRaw['variants'][$i]
        $vp = "$Path.variants[$i]"
        $vid = [string]$variantRaw['id']
        $twice = $ids.ContainsKey($vid)
        if ($twice) { $Problems.Add("${vp}: variant id '$vid' is used twice") }
        $ids[$vid] = $true
        $over = [ordered]@{}
        $rawFx = Get-Or $variantRaw 'fx' ([ordered]@{})
        foreach ($pluginId in @($rawFx.get_Keys())) {
            $fp = "$vp.fx.$pluginId"
            if (-not $PluginTable.Contains($pluginId)) { $Problems.Add("${fp}: plugin '$pluginId' is not defined in plugins"); continue }
            if ([Array]::IndexOf($used, $pluginId) -lt 0) { $Problems.Add("${fp}: plugin '$pluginId' is not used in layout '$layoutId'"); continue }
            $vState = [string](Get-Or $rawFx[$pluginId] 'state' '')
            if ($vState -and -not $PluginTable[$pluginId].States.Contains($vState)) { $Problems.Add("${fp}: plugin '$pluginId' has no state '$vState'") }
            $vParams = ConvertTo-ParamTable (Get-Or $rawFx[$pluginId] 'params' $null)
            if (-not $vState -and -not $vParams.get_Count()) { $Problems.Add("${fp}: needs state or params") }
            $over[$pluginId] = [pscustomobject]@{ State = $vState; Params = $vParams }
        }
        $bypass = ConvertTo-Bypass (Get-Or $variantRaw 'bypass' $null) "$vp.bypass" $used $Problems @($PluginTable.get_Keys())
        $vProbe = [ordered]@{}
        if ($variantRaw.Contains('probe')) {
            $scenarioProbe = Get-Or $ScenarioRaw 'probe' $false
            if ($scenarioProbe -is [bool] -and -not $scenarioProbe) { $Problems.Add("$vp.probe: needs probe on the scenario") }
            else { $vProbe = ConvertTo-ProbeOverrides $variantRaw['probe'] "$vp.probe" (Get-LayoutProbe $Layouts[$layoutId] $PluginTable) $layoutId $Problems }
        }
        # Checked like the others, but not expanded: its id would clash again in every leg of a matrix
        if (-not $twice) { [pscustomobject]@{ Id = $vid; Fx = $over; Bypass = $bypass; Probe = $vProbe } }
    }
    , @($list)
}

# A layout with a variant on top (pure; the layout is shared and never changed): every FX of a plugin the variant names
# takes its state when it gives one and its parameters over the FX's own, and the key of that setting. Shallow copies:
# only Fx of a track and State, Params and Variant of such an FX are replaced; file, signal, sends, the FX's own bypass
# and everything else stay as they are.
function New-HarnessVariantLayout($BaseLayout, $Variant) {
    $tracks = foreach ($t in $BaseLayout.Tracks) {
        $copy = $t.PSObject.Copy()
        $copy.Fx = @(foreach ($fx in $t.Fx) {
                if (-not $Variant.Fx.Contains($fx.Plugin)) { $fx; continue }
                $over = $Variant.Fx[$fx.Plugin]
                $f = $fx.PSObject.Copy()
                if ($over.State) { $f.State = $over.State }
                $f.Params = Merge-HarnessParams $fx.Params $over.Params
                $f.Variant = Get-HarnessVariantKey $f.Plugin $f.State $f.Params
                $f
            })
        $copy
    }
    [pscustomobject]@{ Id = $BaseLayout.Id; Tracks = @($tracks); Plugins = $BaseLayout.Plugins }
}

# Two bypass lists as one (pure): '*' (every FX) wins, otherwise each plugin id once, in order
function Join-HarnessBypass([string[]]$ScenarioBypass, [string[]]$VariantBypass) {
    $ids = @(@($ScenarioBypass) + @($VariantBypass) | Where-Object { $_ })
    if ([Array]::IndexOf($ids, '*') -ge 0) { return , @('*') }
    , @($ids | Select-Object -Unique)
}

# One expanded scenario of a variant (pure): <id>-<variant id>, the variant's layout, the bypass of both. A compare
# variant without a layout of its own renders the same variant layout, and without a bypass of its own takes this one.
function New-HarnessVariantScenario($Scenario, $Variant, $BaseLayout) {
    $s = $Scenario.PSObject.Copy()
    $s.id = "$($Scenario.id)-$($Variant.Id)"
    $s.variant = $Variant.Id
    $s.variantLayout = New-HarnessVariantLayout $BaseLayout $Variant
    $s.bypass = Join-HarnessBypass $Scenario.bypass $Variant.Bypass
    if ([string]::Equals($s.compare.Kind, 'variant', [StringComparison]::Ordinal) -and $s.compare.SameLayout -and -not $s.compare.OwnBypass) { $c = $s.compare.PSObject.Copy(); $c.Bypass = $s.bypass; $s.compare = $c }
    # A new map: the legs of a matrix and the other variants share the scenario's
    if ($Variant.PSObject.Properties['Probe'] -and $Variant.Probe.get_Count() -and $s.probe) { $s.probe = Merge-HarnessProbe $s.probe $Variant.Probe }
    $s
}

# Every report and probe variable name of a configuration (-OnlyReports: the report names), sorted (wrap the call in
# @()); none for one built by hand without them.
function Get-HarnessPluginEnvNames($Conf, [switch]$OnlyReports) {
    $table = ($Conf -is [Collections.IDictionary]) ? $Conf['Plugins'] : (($null -ne $Conf -and $Conf.PSObject.Properties['Plugins']) ? $Conf.Plugins : $null)
    if ($null -eq $table) { return }
    $names = foreach ($p in @($table.get_Values())) {
        if ($p.PSObject.Properties['Report'] -and $p.Report) { $p.Report.Env }
        if ($p.PSObject.Properties['Probe'] -and $p.Probe -and -not $OnlyReports) { @($p.Probe.get_Keys()) }
    }
    @($names | Where-Object { $_ } | Sort-Object -Unique)
}

# One learned entry per setting (Get-HarnessVariantKey): the display texts asked of one parameter of it must agree, over
# every layout and every variant layout. A display given once and left out elsewhere is checked all the same (learn).
function Test-HarnessDisplays([object[]]$Layouts, $Problems) {
    $first = @{}
    $told = @{}
    foreach ($l in $Layouts) {
        foreach ($fx in @($l.Tracks | ForEach-Object { $_.Fx })) {
            foreach ($pn in $fx.Params.get_Keys()) {
                $d = $fx.Params[$pn].Display
                if ($null -eq $d) { continue }
                $k = "$($fx.Variant)`n$pn"
                if (-not $first.ContainsKey($k)) { $first[$k] = $d; continue }
                if (-not [string]::Equals($first[$k], $d, [StringComparison]::Ordinal) -and -not $told.ContainsKey($k)) {
                    $told[$k] = $true # once per setting
                    $Problems.Add("plugin '$($fx.Plugin)' parameter '$pn' at $($fx.Params[$pn].Normalized.ToString('R', [Globalization.CultureInfo]::InvariantCulture)) is asked to show both '$($first[$k])' and '$d': one learned setting has one display text")
                }
            }
        }
    }
}

# Reads, validates and normalises one configuration file. Kinds: extension kinds already registered (kind -> @{
# Validate; Handler; ... }); pass them so scenarios of those kinds validate. ConfigDir of the result is the real
# directory of the file (extension and state paths are relative to it).
function Read-HarnessConfig {
    param([Parameter(Mandatory)][string]$Path, [hashtable]$Kinds = @{})
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-Usage "config: file not found: $(Split-Path -Leaf $Path)" }
    # One read: the hash the run records is the hash of the bytes it parsed (decoded as File.ReadAllText would)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $reader = [IO.StreamReader]::new([IO.MemoryStream]::new($bytes), [Text.Encoding]::UTF8, $true)
    try { $Text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    try { $Raw = ConvertFrom-HarnessJson $Text } catch { Stop-Usage "config: $($_.Exception.Message)" }
    $result = Test-HarnessConfigData -Raw $Raw -Kinds $Kinds
    if ($result.Problems.Count) { Stop-Usage ("config has $($result.Problems.Count) problem(s): " + ($result.Problems -join '; ')) }
    $sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $result.Config | Add-Member -NotePropertyName ConfigDir -NotePropertyValue (Split-Path -Parent ([IO.Path]::GetFullPath($Path))) -PassThru | Add-Member -NotePropertyName FileSha256 -NotePropertyValue $sha -PassThru
}

# Pure function (no files): structural and cross-reference checks of parsed data. Returns @{ Problems; Config }.
function Test-HarnessConfigData {
    param([AllowNull()]$Raw, [hashtable]$Kinds = @{})
    $Problems = [Collections.Generic.List[string]]::new()
    Test-SpecValue $script:Spec.Root $Raw 'config' $Problems $Kinds
    if ($Problems.Count) { return [pscustomobject]@{ Problems = $Problems.ToArray(); Config = $null } }
    $Plugins = ConvertTo-Plugins $Raw.plugins $Problems
    $bundles = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $duplicateBundle = $false
    foreach ($p in $Plugins.get_Values()) { if ($p.Bundle -and -not $bundles.Add($p.Bundle)) { $duplicateBundle = $true } }
    if ($duplicateBundle) { $Problems.Add('config.plugins: two plugins use the same bundle') }
    foreach ($p in @($Plugins.get_Values())) { foreach ($n in $p.Resources) { if ($bundles.Contains($n)) { $Problems.Add("config.plugins.$($p.Id).resources: '$n' is the bundle of a plugin") } } }
    $sig = Get-Or $Raw 'signal' $null
    $Signal = [pscustomobject]@{
        Seconds = [double](Get-Or $sig 'seconds' $script:Defaults.signal.seconds); Seed = [uint32](Get-Or $sig 'seed' $script:Defaults.signal.seed); NoiseDb = [double](Get-Or $sig 'noiseDb' $script:Defaults.signal.noiseDb)
        SineHz = [double](Get-Or (Get-Or $sig 'sine' $null) 'hz' 0); SineDb = [double](Get-Or (Get-Or $sig 'sine' $null) 'db' $script:Defaults.sineDb)
    }
    $lim = Get-Or $Raw 'limits' $null
    $Limits = [ordered]@{}
    foreach ($k in $script:Defaults.limits.get_Keys()) { $Limits[$k] = Get-Or $lim $k $script:Defaults.limits[$k] }
    $inst = Get-Or $lim 'instances' $null
    $Limits.instances = [ordered]@{}
    foreach ($k in $script:Defaults.instances.get_Keys()) { $Limits.instances[$k] = Get-Or $inst $k $script:Defaults.instances[$k] }
    $Layouts = [ordered]@{}
    foreach ($k in $Raw.layouts.get_Keys()) { $Layouts[$k] = ConvertTo-Layout $k $Raw.layouts[$k] $Plugins $Signal $Problems }
    $all = [Collections.Generic.List[object]]::new()
    $reserved = @(Get-HarnessBuiltinNegatives -Transport | ForEach-Object { $_.id })
    foreach ($section in 'scenarios', 'negative') {
        $Items = @(Get-Or $Raw $section @())
        for ($i = 0; $i -lt $Items.Count; $i++) {
            $Path = "config.$section[$i]"
            $item = $Items[$i]
            if ($section -eq 'negative' -and $item.Contains('matrix')) { $Problems.Add("${Path}: matrix is not allowed in negative cases"); continue }
            if ($item.Contains('matrix')) {
                foreach ($axis in $item['matrix'].get_Keys()) { if ($item.Contains($axis)) { $Problems.Add("${Path}: '$axis' is given both directly and in matrix") } }
                if ($item['matrix'].get_Count() -eq 0) { $Problems.Add("${Path}.matrix: needs at least one of mode, sr, block (device and transport: sr, block)") }
            }
            # baseId: the id as written, before matrix and variant expansion; the legs of a matrix outside, its variants inside
            $variantList = ConvertTo-Variants $item $Path $Layouts $Plugins $Problems
            foreach ($expanded in (Expand-Matrix $item)) {
                $one = ConvertTo-Scenario $expanded $Path ($section -eq 'negative') $Layouts $Plugins $Limits $Problems $Kinds | Add-Member -NotePropertyName baseId -NotePropertyValue ([string]$item['id']) -PassThru
                if (-not $variantList.Count) { $all.Add($one) }
                foreach ($v in $variantList) { $all.Add((New-HarnessVariantScenario $one $v $Layouts[$one.layout])) }
            }
        }
    }
    Test-HarnessDisplays (@($Layouts.get_Values()) + @($all | Where-Object { $_.PSObject.Properties['variantLayout'] -and $_.variantLayout } | ForEach-Object { $_.variantLayout })) $Problems
    $seen = @{}
    foreach ($s in $all) {
        if ($s.id.Length -gt 80) { $Problems.Add("scenario id '$($s.id)' is longer than 80 characters after matrix and variant expansion") }
        if ([Array]::IndexOf(@('learn', 'round-error', 'crash-report'), $s.id) -ge 0) { $Problems.Add("scenario id '$($s.id)' is the id of a row the tool writes") }
        elseif ([Array]::IndexOf($reserved, $s.id) -ge 0) { $Problems.Add("scenario id '$($s.id)' is reserved for a built-in negative case") }
        if ($seen.ContainsKey($s.id)) { $Problems.Add("scenario id '$($s.id)' is used twice") }
        $seen[$s.id] = $true
    }
    $ext = Get-Or $Raw 'extensions' $null
    $config = [pscustomobject]@{
        Schema = 1; Name = [string]$Raw.name; Plugins = $Plugins; Signal = $Signal; Limits = $Limits; Layouts = $Layouts
        Scenarios = @($all | Where-Object { -not $_.negative }); Negative = @($all | Where-Object { $_.negative })
        Extensions = [pscustomobject]@{ Modules = @(Get-Or $ext 'modules' @() | ForEach-Object { [string]$_ }); Lua = @(Get-Or $ext 'lua' @() | ForEach-Object { [string]$_ }) }
    }
    [pscustomobject]@{ Problems = $Problems.ToArray(); Config = $config }
}

# Only the extensions section, read before full validation (extension kinds must be registered first). Returns the
# parsed data and the extension paths; structural problems of the section itself are usage errors.
function Read-HarnessConfigExtensions([Parameter(Mandatory)][string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-Usage "config: file not found: $(Split-Path -Leaf $Path)" }
    try { $Raw = ConvertFrom-HarnessJson ([IO.File]::ReadAllText($Path)) } catch { Stop-Usage "config: $($_.Exception.Message)" }
    if ($Raw -isnot [System.Collections.IDictionary]) { Stop-Usage 'config: must be an object' }
    $ext = Get-Or $Raw 'extensions' $null
    $Problems = [Collections.Generic.List[string]]::new()
    if ($null -ne $ext) { Test-SpecValue $script:Spec.Root.props['extensions'] $ext 'config.extensions' $Problems }
    if ($Problems.Count) { Stop-Usage ("config has $($Problems.Count) problem(s): " + ($Problems -join '; ')) }
    [pscustomobject]@{ Modules = @(Get-Or $ext 'modules' @()); Lua = @(Get-Or $ext 'lua' @()); ConfigDir = (Split-Path -Parent ([IO.Path]::GetFullPath($Path))) }
}

Export-ModuleMember -Function Get-HarnessRowKinds, Read-HarnessConfig, Read-HarnessConfigExtensions, Test-HarnessConfigData, Get-HarnessConfigSpec, ConvertTo-HarnessJsonSchema, Get-HarnessBuiltinNegatives,
    Get-HarnessTagPattern, Get-HarnessScenarioIdPattern, Get-HarnessConfigDefaults, Get-HarnessDryLayout, Stop-Usage, Find-RoutingCycle, ConvertTo-ChannelNumber, Get-HarnessParamNamePattern, Test-HarnessResidualReported, Test-HarnessScenarioReports, Get-HarnessPluginEnvNames
