# SPDX-License-Identifier: MIT
#
# A stand-in for luna-tools for the self-test, which never touches LUNA. It answers as docs/JSON.md of luna-tools 0.2.0 says.
#   pwsh -NoProfile -File FakeLunaTools.ps1 <plan.json> <the command line of luna-tools>
# The plan: { log, plugins: { "<LUNA id>": <gain> }, steps: { "<command>": [ <step>, ... ] } }
#   log      gets one line of JSON for each call: { command, args, env (its NODE_*, LUNA_*, OPENSSL_* and SSL_* variables) }, and
#            { ended: "stdin" } when its standard input ended while it was hanging, once its "cleanup" of 1.5 s is done
#   plugins  what LUNA lists; an export is the input WAV times the gains of its inserts
#   steps    the n-th call of a command takes the n-th step, or the last one; without steps everything goes well
# A step, every key optional:
#   error    a code of luna-tools, with its exit code; one from before the connection leaves the command's own fields out
#   set      { "<dotted path>": <value> } laid over the answer: "openSessions.otherCount": 1, "cleanup.leftBehind": true
#   exit     another exit code          text    printed instead of the answer ("" for none)
#   hang     "stdin": until standard input ends (60 s at most), then "interrupted" with exit code 4; "forever": 60 s, whatever happens
#   wav      { gain, shift, dropAt } for the export: a factor (0: silent), samples it is late, the sample 100 zeros start at;
#            false: no file is written
# Texts of luna-tools hold LEAK, which must never reach a result or the screen.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$plan = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($args[0])) -AsHashtable
$given = @($args | Select-Object -Skip 1)
$command = $given[0]
$valueOf = { param($Flag) $at = [Array]::IndexOf($given, $Flag); ($at -ge 0) ? $given[$at + 1] : $null }
$inserts = @(for ($i = 0; $i -lt $given.Count; $i++) { if ($given[$i] -ceq '--insert') { $given[$i + 1] } })
$listed = $plan['plugins'] ?? @{}

$calls = (Test-Path -LiteralPath $plan['log']) ? @([IO.File]::ReadAllLines($plan['log']) -clike "*`"command`":`"$command`"*").Count : 0
$environment = [ordered]@{}
foreach ($e in Get-ChildItem env: | Where-Object { $_.Name -match '\A(?:NODE_|LUNA_|OPENSSL_|SSL_)' }) { $environment[$e.Name] = $e.Value }
$note = { param($What) [IO.File]::AppendAllText($plan['log'], (ConvertTo-Json $What -Compress -Depth 5) + "`n") }
& $note ([ordered]@{ command = $command; args = $given; env = $environment })
$steps = @(if ($plan['steps']) { $plan['steps'][$command] })
$step = ($steps.Count -and $steps[0]) ? $steps[[Math]::Min($calls, $steps.Count - 1)] : @{}
[Console]::Error.WriteLine('LEAK on stderr')

$code = $step['error']
if ($step['hang'] -ceq 'forever') { Start-Sleep -Seconds 60 }
if ($step['hang'] -ceq 'stdin') {
    # At most 60 s, so a runner that forgets to close it makes a case red and does not hang the self-test
    $read = [Console]::OpenStandardInput().ReadAsync([byte[]]::new(64), 0, 64)
    if ($read.Wait(60000) -and $read.Result -eq 0) { Start-Sleep -Milliseconds 1500; & $note @{ ended = 'stdin' } } # a cleanup takes its time
    $code = 'interrupted'
}
$own = [ordered]@{}
$early = $code -cin 'bad_args', 'sdk_missing', 'sdk_load_failed', 'not_running', 'connect_failed'
if ($command -ceq 'status' -and -not $code) {
    $own = [ordered]@{ luna = @{ name = 'LEAK'; version = '3.1.3' }; ioBufferSize = 512; sampleRate = 48000; audioEngine = @{ enabled = $true; type = 'LEAK'; drivers = @() }; openSessions = [ordered]@{ count = 0; scratchCount = 0; otherCount = 0 } }
}
if ($command -ceq 'plugins' -and ($code ?? 'plugin_not_listed') -ceq 'plugin_not_listed') {
    $hits = @($listed.get_Keys() | Where-Object { $_.ToLowerInvariant().Contains($given[1].ToLowerInvariant()) } | ForEach-Object { [ordered]@{ id = $_; name = 'LEAK'; version = '1.0'; format = 'vst3' } })
    if (-not $hits.Count) { $code = 'plugin_not_listed' }
    $own = [ordered]@{ pattern = $given[1]; verdict = ($hits.Count ? 'listed' : 'not-found'); hint = 'LEAK'; listed = $hits; cache = @{ path = 'LEAK' } }
}
if ($command -ceq 'render' -and -not $early) {
    $wav = $step.Contains('wav') ? $step['wav'] : @{}
    $made = $null
    if (-not $code -and $wav -isnot [bool]) {
        $gain = [double]($wav['gain'] ?? 1); $shift = [int]($wav['shift'] ?? 0); $dropAt = [int]($wav['dropAt'] ?? -1)
        foreach ($id in $inserts) { $gain *= [double]($listed[$id] ?? 1) }
        Import-Module (Join-Path $PSScriptRoot '../src/Wav.psm1')
        $data = Read-HarnessWav (& $valueOf '--wav')
        $late = [double[]]::new($data.Samples.Length)
        [Array]::Copy($data.Samples, 0, $late, $shift * $data.Channels, $late.Length - $shift * $data.Channels)
        if ($gain -ne 1) { for ($i = 0; $i -lt $late.Length; $i++) { $late[$i] *= $gain } }
        if ($dropAt -ge 0) { [Array]::Clear($late, $dropAt * $data.Channels, 100 * $data.Channels) }
        Write-HarnessWav -Path (& $valueOf '--out') -Rate $data.Rate -Channels $data.Channels -Format $data.Format -Samples $late
        $made = [ordered]@{ out = 'LEAK'; bytes = 1; durationSec = $data.Frames / $data.Rate; sampleRate = $data.Rate; channels = $data.Channels; bitDepth = 32; format = 'float'; peakLinear = 0.5; peakDbfs = -6.0; nonFiniteSamples = 0; realtime = $given -ccontains '--realtime' }
    }
    $engine = @{ bufferSize = 512; sampleRate = 48000 }
    $own = [ordered]@{
        session = [ordered]@{ name = 'LEAK'; created = $true; kept = $false; scratchDir = 'LEAK' }; render = $made
        inserts = @($inserts | ForEach-Object { [ordered]@{ slot = 'effect_0'; pluginId = $_; loaded = -not $code; error = $null } }); engine = @{ before = $engine; after = $engine }
        cleanup = [ordered]@{ ok = $true; removed = $true; leftBehind = $false }; warnings = @('LEAK')
    }
}
$exit = -not $code ? 0 : ($code -ceq 'bad_args') ? 2 : ($early -or $code -ceq 'disconnected') ? 3 : ($code -ceq 'interrupted') ? 4 : 1
$answer = [ordered]@{ outputVersion = 1; ok = -not $code; command = $command; versions = [ordered]@{ lunaTools = '0.2.0'; luna = ($early ? $null : '3.1.3'); sdk = '1.0.0' } }
foreach ($k in $own.get_Keys()) { $answer[$k] = $own[$k] }
$answer.error = $code ? [ordered]@{ code = $code; message = 'LEAK'; rawCode = 'LEAK' } : $null
foreach ($path in @(if ($step['set']) { $step['set'].get_Keys() })) {
    $parts = $path.Split('.'); $at = $answer
    foreach ($part in @($parts | Select-Object -SkipLast 1)) { $at = $at[$part] }
    $at[$parts[-1]] = $step['set'][$path]
}
$text = $step.Contains('text') ? $step['text'] : ((ConvertTo-Json $answer -Compress -Depth 8) + "`n")
$octets = [Text.UTF8Encoding]::new($false).GetBytes($text)
$screen = [Console]::OpenStandardOutput()
$screen.Write($octets, 0, $octets.Length); $screen.Flush()
exit ($step['exit'] ?? $exit)
