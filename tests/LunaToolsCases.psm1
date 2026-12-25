# SPDX-License-Identifier: MIT
#
# Self-test cases of the LUNA preview: its configuration (src/LunaConfig.psm1). Every case runs on every
# platform.
#   Get-LunaConfigCases -Tmp <scratch>     returns { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Json', 'Wav', 'LunaConfig') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }

# The message an action ends with, '' when it does not throw
function Get-Thrown([scriptblock]$Action) { try { $null = & $Action; '' } catch { $_.Exception.Message } }
function New-Folder([string]$Path) { [IO.Directory]::CreateDirectory($Path).FullName }

function Get-LunaConfigCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "luna config: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $dir = New-Folder (Join-Path $Tmp 'luna-config/in')
    foreach ($to in 'in.wav', '../out.wav') { Write-HarnessWav -Path (Join-Path $dir $to) -Rate 8000 -Samples ([double[]]::new(8000)) }
    # A header and no samples
    [IO.File]::WriteAllBytes((Join-Path $dir 'empty.wav'), [Convert]::FromHexString('524946462400000057415645666D74201000000001000100401F0000803E0000020010006461746100000000'))
    [IO.File]::WriteAllText((Join-Path $dir 'text.wav'), 'no WAV')
    foreach ($long in 600, 601) { Write-HarnessWav -Path (Join-Path $dir "$long.wav") -Rate 1000 -Samples ([double[]]::new($long * 2000)) }
    foreach ($format in 'pcm16', 'pcm24', 'pcm32', 'float32', 'float64') { Write-HarnessWav -Path (Join-Path $dir "$format.wav") -Rate 8000 -Format $format -Samples ([double[]]::new(8000)) }
    # The same WAV with something behind its samples: a whole part of odd length and its filling byte, one that was cut off, the
    # tag some programs append, which is no part of a WAV file, and a few bytes too few to be anything
    $samplesAndMore = { param([string]$Called, [byte[]]$More) [IO.File]::WriteAllBytes((Join-Path $dir $Called), [byte[]]([IO.File]::ReadAllBytes((Join-Path $dir 'in.wav')) + $More)) }
    $ascii = { param([string]$Text) [Text.Encoding]::ASCII.GetBytes($Text) }
    & $samplesAndMore 'whole.wav' ((& $ascii 'LIST') + [byte[]](3, 0, 0, 0, 1, 2, 3, 0) + (& $ascii 'junk') + [byte[]](0, 0, 0, 0))
    & $samplesAndMore 'cut.wav' ((& $ascii 'LIST') + [byte[]](100, 0, 0, 0) + [byte[]]::new(10))
    & $samplesAndMore 'tag.wav' ((& $ascii 'TAGMy song') + [byte[]]::new(118))
    & $samplesAndMore 'few.wav' ([byte[]]::new(5))
    $good = '{"schema":"luna-preview-1","source":{"seconds":8},"plugins":{"verb":{"lunaId":"vst3-fx:Some Verb","bundle":"Verb.vst3"},"eq":{"lunaId":"x","bundle":"E q.vst3"}},"checks":[' +
    '{"id":"verb-changes","plugins":["verb","eq"],"expect":{"changedAtLeastDb":-40},"repeatIdentical":false,"silent":true,"realtime":true,"realtimeHeadSec":0.5},{"id":"0","plugins":["eq"],"expect":{"same":true}}]}'
    $file = Join-Path $dir 'luna.json'
    [IO.File]::WriteAllText($file, $good)
    $c = Read-HarnessLunaConfig $file
    & $add 'every key and every default arrives, with the hash of the file' $false (
        (ConvertTo-HarnessJsonText $c.Checks) -ceq '[{"Id":"verb-changes","Plugins":["verb", "eq"],"Expect":{"changedAtLeastDb":-40,"silent":true},"RepeatIdentical":false,"Realtime":true,"RealtimeHeadSec":0.5},{"Id":"0","Plugins":["eq"],"Expect":{"same":true},"RepeatIdentical":true,"Realtime":false,"RealtimeHeadSec":0}]' -and
        (ConvertTo-HarnessJsonText $c.Plugins) -ceq '{"verb":{"Id":"verb","LunaId":"vst3-fx:Some Verb","Bundle":"Verb.vst3"},"eq":{"Id":"eq","LunaId":"x","Bundle":"E q.vst3"}}' -and
        $c.Source.Seconds -eq 8 -and $c.Source.File -ceq '' -and $c.ConfigDir -ceq $dir -and $c.FileSha256 -ceq (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant())
    $check = { param([scriptblock]$Change)
        $raw = ConvertFrom-HarnessJson $good
        & $Change $raw
        Test-HarnessLunaConfigData -Raw (ConvertFrom-HarnessJson (ConvertTo-HarnessJsonText $raw)) -ConfigDir $dir }
    $wav = & $check { param($r) $r.source = @{ file = 'in.wav' }; $r.checks[0].realtimeHeadSec = 0.4 }
    & $add 'a WAV below the configuration as the source gives its length and path; the limits themselves are fine' $false (
        $wav.Problems.Count -eq 0 -and $wav.Config.Source.Seconds -eq 0.5 -and $wav.Config.Source.File -ceq (Join-Path $dir 'in.wav') -and
        (& $check { param($r) $r.source.seconds = 1 }).Problems.Count -eq 0 -and (& $check { param($r) $r.checks[0].realtimeHeadSec = 5; $r.checks[0].expect.changedAtLeastDb = -300; $r.checks[1].expect = @{ differenceAtMostDb = 0 }; $r.checks[1].id = 'a' * 63; $r.plugins.eq.lunaId = 'i' * 200 }).Problems.Count -eq 0 -and
        (& $check { param($r) $r.source.seconds = 120 }).Problems.Count -eq 0)
    & $add 'a source of every format luna-tools takes is fine, and so are two plugins of one bundle' $false (-not @('pcm16', 'pcm24', 'pcm32', 'float32' | Where-Object { $format = $_; (& $check { param($r) $r.source = @{ file = "$format.wav" }; $r.checks[0].realtimeHeadSec = 0.4 }).Problems.Count }) -and
        (& $check { param($r) $r.plugins.eq.bundle = 'Verb.vst3' }).Problems.Count -eq 0)
    $behind = @('whole.wav', 'few.wav' | ForEach-Object { $wavName = $_; & $check { param($r) $r.source = @{ file = $wavName }; $r.checks[0].realtimeHeadSec = 0.4 } })
    & $add 'a source with whole parts behind its samples is fine, and its hash comes along; a generated one has none' $false (
        -not @($behind | Where-Object { $_.Problems.Count }) -and $behind[0].Config.Source.Sha256 -ceq (Get-FileHash -LiteralPath (Join-Path $dir 'whole.wav')).Hash.ToLowerInvariant() -and $null -eq $c.Source.Sha256)
    & $add 'a source of ten minutes is fine' $false ((& $check { param($r) $r.source = @{ file = '600.wav' } }).Problems.Count -eq 0)
    $module = (Get-Command Read-HarnessLunaConfig).Module
    $original = & $module { ${function:Test-LunaWavEnd} }
    & $module { ${function:script:Test-LunaWavEnd} = { param($Path) throw "$Path is locked" } }
    try { $gone = (& $check { param($r) $r.source = @{ file = 'whole.wav' }; $r.extra = 1 }).Problems -join '|' } finally { & $module { param($f) ${function:script:Test-LunaWavEnd} = $f } $original }
    & $add 'a source that cannot be read any more after its header is one problem among the others, without its path' $true ($gone -ceq "config: unknown key 'extra'|config.source.file: cannot be read to its end")
    # One change each, and exactly the one problem it makes
    foreach ($row in @(
            @('another schema', { param($r) $r.schema = 'luna-preview-2' }, "config.schema: must be 'luna-preview-1'"), @('a schema in a list', { param($r) $r.schema = @('luna-preview-1') }, 'config.schema: must be*')
            @('an unknown key', { param($r) $r.extra = 1 }, "config: unknown key 'extra'"), @('an unknown key of a check', { param($r) $r.checks[1].Silent = $true }, "config.checks(1): unknown key 'Silent'")
            @('a missing key', { param($r) $r.Remove('source') }, "config: missing 'source'"), @('a missing key of a check', { param($r) $r.checks[1].Remove('expect') }, "config.checks(1): missing 'expect'")
            @('a source with both kinds', { param($r) $r.source.file = 'in.wav' }, 'config.source: needs exactly one*'), @('an empty source', { param($r) $r.source = @{} }, 'config.source: needs exactly one*')
            @('a source of less than a second', { param($r) $r.source.seconds = 0.9 }, 'config.source.seconds: must*'), @('one of more than two minutes', { param($r) $r.source.seconds = 121 }, 'config.source.seconds: must*')
            @('seconds as text', { param($r) $r.source.seconds = '1' }, 'config.source.seconds: must*'), @('a file outside', { param($r) $r.source = @{ file = '../out.wav' } }, 'config.source.file: *leaves the directory*')
            @('a file that is not there', { param($r) $r.source = @{ file = 'none.wav' } }, 'config.source.file: *not found*'), @('a file that is no WAV', { param($r) $r.source = @{ file = 'text.wav' } }, 'config.source.file: is not a WAV*')
            @('a WAV without samples', { param($r) $r.source = @{ file = 'empty.wav' } }, 'config.source.file: is not a WAV*'), @('a file that is a number', { param($r) $r.source = @{ file = 5 } }, 'config.source.file: must be a path*')
            @('a source luna-tools cannot read', { param($r) $r.source = @{ file = 'float64.wav' } }, 'config.source.file: is float64, and has to be*'), @('a file name with a control character', { param($r) $r.source = @{ file = "in`n.wav" } }, 'config.source.file: must be a path*')
            @('a source with a part behind its samples that was cut off', { param($r) $r.source = @{ file = 'cut.wav' } }, 'config.source.file: has something behind its samples*'), @('one with a tag of another kind there', { param($r) $r.source = @{ file = 'tag.wav' } }, 'config.source.file: has something behind its samples*')
            @('a file name of 261 characters', { param($r) $r.source = @{ file = 'i' * 261 } }, 'config.source.file: must be a path*'), @('one ID of LUNA for two bundles', { param($r) $r.plugins.eq.lunaId = 'vst3-fx:Some Verb' }, 'config.plugins: verb and eq have the same lunaId and different bundles')
            @('plugins as a list', { param($r) $r.plugins = @(1); $r.checks = @(1) }, 'config.plugins: must be an object|config.checks(0): must be an object'), @('a plugin nobody uses', { param($r) $r.plugins.spare = $r.plugins.eq }, 'config.plugins.spare: no check uses it')
            @('a plugin id with a capital', { param($r) $r.plugins.Eq2 = $r.plugins.eq; $r.checks[0].plugins += 'Eq2' }, "config.plugins: the id 'Eq2' does not match*"), @('a bundle with a directory', { param($r) $r.plugins.eq.bundle = '../E.vst3' }, 'config.plugins.eq.bundle: must*')
            @('a bundle of another kind', { param($r) $r.plugins.eq.bundle = 'E.dll' }, 'config.plugins.eq.bundle: must*'), @('a LUNA id of 201 characters', { param($r) $r.plugins.eq.lunaId = 'i' * 201 }, 'config.plugins.eq.lunaId: must*')
            @('one with a control character', { param($r) $r.plugins.eq.lunaId = "a`nb" }, 'config.plugins.eq.lunaId: must*'), @('one that luna-tools would read as an option', { param($r) $r.plugins.eq.lunaId = '--keep' }, 'config.plugins.eq.lunaId: must*')
            @('no check', { param($r) $r.checks = @() }, 'config.checks: must be a list*'), @('two checks of one id', { param($r) $r.checks[0].id = '0' }, "config.checks: the id '0' is used more than once")
            @('a check id with an underscore', { param($r) $r.checks[0].id = 'a_b' }, 'config.checks(0).id: must match*'), @('one of 64 characters', { param($r) $r.checks[0].id = 'a' * 64 }, 'config.checks(0).id: must match*')
            @('a check of a plugin nobody defined', { param($r) $r.checks[1].plugins += 'EQ' }, "config.checks(1).plugins: 'EQ' is not in config.plugins"), @('a check without plugins', { param($r) $r.checks[1].plugins = @() }, 'config.checks(1).plugins: must be a list*')
            @('two expectations', { param($r) $r.checks[1].expect.differenceAtMostDb = -90 }, 'config.checks(1).expect: needs exactly one*'), @('none', { param($r) $r.checks[1].expect = @{} }, 'config.checks(1).expect: needs exactly one*')
            @('same: false', { param($r) $r.checks[1].expect.same = $false }, 'config.checks(1).expect.same: can only be true'), @('a limit above 0 dB', { param($r) $r.checks[1].expect = @{ differenceAtMostDb = 0.1 } }, 'config.checks(1).expect.differenceAtMostDb: must*')
            @('one below -300 dB', { param($r) $r.checks[0].expect.changedAtLeastDb = -301 }, 'config.checks(0).expect.changedAtLeastDb: must*'), @('silent where nothing has to change', { param($r) $r.checks[1].silent = $true }, 'config.checks(1).silent: only goes with*')
            @('repeatIdentical as text', { param($r) $r.checks[1].repeatIdentical = 'false' }, 'config.checks(1).repeatIdentical: must be true or false'), @('silent as text', { param($r) $r.checks[0].silent = 'true' }, 'config.checks(0).silent: must be true or false')
            @('a skipped head as long as the source', { param($r) $r.source.seconds = 2; $r.checks[0].realtimeHeadSec = 2 }, 'config.checks(0).realtimeHeadSec: must be shorter than the source*'), @('one longer than a source that is a file', { param($r) $r.source = @{ file = 'in.wav' } }, 'config.checks(0).realtimeHeadSec: must be shorter than the source*')
            @('a skipped head in a list', { param($r) $r.checks[0].realtimeHeadSec = @(0.5) }, 'config.checks(0).realtimeHeadSec: must be a number*'), @('a source of more than ten minutes', { param($r) $r.source = @{ file = '601.wav' } }, 'config.source.file: is longer than 600 s'), @('a check that is no object, and nothing about the plugins only it may use', { param($r) $r.checks = @(1) }, 'config.checks(0): must be an object')
            @('a switch as text', { param($r) $r.checks[1].realtime = 'true' }, 'config.checks(1).realtime: must be true or false'), @('6 s of skipped head', { param($r) $r.checks[0].realtimeHeadSec = 6 }, 'config.checks(0).realtimeHeadSec: must*'))) {
        $why = (& $check $row[1]).Problems -join '|'
        & $add "$($row[0]) is a problem ($why)" $true ($why.Replace('[', '(').Replace(']', ')') -clike $row[2] -and $why.Split('|').Count -eq $row[2].Split('|').Count)
    }
    # Pasted from a web page a name can hold a character nobody sees. Compared by the rules of a language it is the known name
    $seen = @(foreach ($code in 0x00, 0xAD, 0x200B, 0x200D, 0x2060, 0xFEFF) {
            $hidden = [char]$code
            (& $check { param($r) $r.checks[0].Remove('realtime'); $r.checks[0].Remove('realtimeHeadSec'); $r.checks[0]["realtime$hidden"] = $true }).Problems -join '|'
            (& $check { param($r) $r.checks[1].expect = @{ "same$hidden" = $true } }).Problems -join '|'
        })
    & $add 'a key with a character nobody sees in it is an unknown key, not one that is silently left out' $true ($seen.Count -eq 12 -and -not @($seen -cnotlike "config.checks*: unknown key '*"))
    [IO.File]::WriteAllText($file, $good.Replace('"seconds":8', '"seconds":0').Replace('"same"', '"equal"').Replace('E q.vst3', 'E q'))
    $all = Get-Thrown { Read-HarnessLunaConfig $file }
    & $add "every problem of a file is in one usage error ($all)" $true ($all -clike 'USAGE: config has 3 problem(s): config.source.seconds*; config.plugins.eq.bundle*; *unknown key ''equal''')
    [IO.File]::WriteAllText($file, $good.Replace('"eq":{', '"verb":{'))
    & $add 'a plugin id given twice, what is no JSON at all and a file that is not there are usage errors' $true (
        (Get-Thrown { Read-HarnessLunaConfig $file }) -clike 'USAGE: config: JSON: *' -and (Get-Thrown { Read-HarnessLunaConfig (Join-Path $dir 'text.wav') }) -clike 'USAGE: config: JSON: *' -and
        (Get-Thrown { Read-HarnessLunaConfig (Join-Path $dir 'none.json') }) -ceq 'USAGE: config: file not found: none.json')
    $cases
}

Export-ModuleMember -Function Get-LunaConfigCases
