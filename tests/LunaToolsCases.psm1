# SPDX-License-Identifier: MIT
#
# Self-test cases of the LUNA preview: its configuration (src/LunaConfig.psm1) and calling luna-tools (src/LunaTools.psm1).
# No LUNA and no luna-tools: tests/FakeLunaTools.ps1 stands in for it. Every case runs on every platform;
# the five about scripts/pin-luna-tools.ps1 need git, and count as not run for real where there is none.
#   Get-LunaConfigCases -Tmp <scratch>     Get-LunaToolsCases -Tmp <scratch>     both return { Label; Bad; Passed }

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Json', 'Wav', 'LunaConfig', 'LunaTools') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }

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
            @('a check of a plugin nobody defined', { param($r) $r.checks[1].plugins += 'EQ' }, "config.checks(1).plugins: 'EQ' is not in config.plugins"), @('a check of no plugins, and nothing about the ones only it may use', { param($r) $r.checks[0].plugins = @() }, 'config.checks(0).plugins: must be a list of at least one plugin id'), @('plugins that are no list, likewise', { param($r) $r.checks[0].plugins = 'verb' }, 'config.checks(0).plugins: must be a list of at least one plugin id')
            @('two expectations', { param($r) $r.checks[1].expect.differenceAtMostDb = -90 }, 'config.checks(1).expect: needs exactly one*'), @('none', { param($r) $r.checks[1].expect = @{} }, 'config.checks(1).expect: needs exactly one*')
            @('same: false', { param($r) $r.checks[1].expect.same = $false }, 'config.checks(1).expect.same: can only be true'), @('a limit above 0 dB', { param($r) $r.checks[1].expect = @{ differenceAtMostDb = 0.1 } }, 'config.checks(1).expect.differenceAtMostDb: must*')
            @('one below -300 dB', { param($r) $r.checks[0].expect.changedAtLeastDb = -301 }, 'config.checks(0).expect.changedAtLeastDb: must*'), @('silent where nothing has to change', { param($r) $r.checks[1].silent = $true }, 'config.checks(1).silent: only goes with*')
            @('repeatIdentical as text', { param($r) $r.checks[1].repeatIdentical = 'false' }, 'config.checks(1).repeatIdentical: must be true or false'), @('silent as text', { param($r) $r.checks[0].silent = 'true' }, 'config.checks(0).silent: must be true or false')
            @('a skipped head as long as the source', { param($r) $r.source.seconds = 2; $r.checks[0].realtimeHeadSec = 2 }, 'config.checks(0).realtimeHeadSec: must be shorter than the source*'), @('one longer than a source that is a file', { param($r) $r.source = @{ file = 'in.wav' } }, 'config.checks(0).realtimeHeadSec: must be shorter than the source*')
            @('a skipped head in a list', { param($r) $r.checks[0].realtimeHeadSec = @(0.5) }, 'config.checks(0).realtimeHeadSec: must be a number*'), @('a source of more than ten minutes', { param($r) $r.source = @{ file = '601.wav' } }, 'config.source.file: is longer than 600 s'), @('a check that is no object, and nothing about the plugins only it may use', { param($r) $r.checks = @(1) }, 'config.checks(0): must be an object'), @('one without its plugins, likewise', { param($r) $r.checks[0].Remove('plugins') }, "config.checks(0): missing 'plugins'")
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

function Get-LunaToolsCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "luna-tools: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $module = (Get-Command Invoke-HarnessLunaTool).Module
    $dir = New-Folder (Join-Path $Tmp 'luna tools') # with a blank: arguments are never one command line
    $sha = 'a' * 40
    # Runs an action with one inner function of the module replaced, for what cannot be made on every machine
    $withStub = { param([string]$Inner, [scriptblock]$Stub, [scriptblock]$Action)
        $original = & $module { param($n) (Get-Item "function:$n").ScriptBlock } $Inner
        & $module { param($n, $s) Set-Item "function:script:$n" $s } $Inner $Stub
        try { & $Action } finally { & $module { param($n, $s) Set-Item "function:script:$n" $s } $Inner $original } }

    # ---- the lock file and the pinned files
    $makeTree = { param([string]$EndOfLine = "`n")
        $at = New-Folder (Join-Path $dir ([guid]::NewGuid().ToString('N')))
        foreach ($rel in 'package.json', 'bin/luna-tools.mjs', 'src/a.mjs', 'src/commands/b.mjs') { $null = New-Folder (Split-Path (Join-Path $at $rel)); [IO.File]::WriteAllText((Join-Path $at $rel), "// $rel${EndOfLine}x$EndOfLine") }
        $at }
    $tree = & $makeTree
    $files = [ordered]@{}
    foreach ($rel in 'bin/luna-tools.mjs', 'package.json', 'src/a.mjs', 'src/commands/b.mjs') { $files[$rel] = Get-HarnessLunaFileHash (Join-Path $tree $rel) }
    $lockFile = Join-Path $dir 'lock.json'
    $readLock = { param([scriptblock]$Change)
        $raw = [ordered]@{ schema = 1; repository = 'https://github.com/synchain-oss/luna-tools'; version = '0.2.0'; commit = $sha; files = [ordered]@{} + $files }
        & $Change $raw
        [IO.File]::WriteAllText($lockFile, (ConvertTo-HarnessJsonText $raw))
        Get-HarnessLunaToolsLock $lockFile }
    $lock = & $readLock { }
    & $add 'the lock file of the repository is well-formed and pins a commit' $false ((Get-HarnessLunaToolsLock).Commit -cmatch '\A[0-9a-f]{40}\z' -and $lock.Commit -ceq $sha -and $lock.Files.get_Count() -eq 4)
    foreach ($row in @(
            @('an unknown key', { param($r) $r.note = 'x' }), @('a missing key', { param($r) $r.Remove('version') }), @('another schema', { param($r) $r.schema = 2 }), @('another repository', { param($r) $r.repository += '-fork' })
            @('a version that is none', { param($r) $r.version = 'main' }), @('a short commit', { param($r) $r.commit = 'a' * 39 }), @('a list without the program', { param($r) $r.files.Remove('bin/luna-tools.mjs') }), @('one without package.json', { param($r) $r.files.Remove('package.json') })
            @('a file outside bin/ and src/', { param($r) $r.files['src/../x.mjs'] = 'a' * 64 }), @('a hash that is none', { param($r) $r.files['src/a.mjs'] = 'A' * 64 }))) {
        & $add "a lock file with $($row[0]) is refused" $true ((Get-Thrown { & $readLock $row[1] }) -clike 'REFUSED: luna-tools.lock.json *')
    }
    & $add 'a checkout with the pinned files passes, with CRLF line ends too, and gives its full path without a separator at the end' $false (
        (Assert-HarnessLunaTools "$tree/" $lock) -ceq $tree -and (Assert-HarnessLunaTools (& $makeTree "`r`n") $lock))
    $link = { param([string]$Path, [string]$LeadsTo) $null = New-Item -ItemType ($IsWindows ? 'Junction' : 'SymbolicLink') -Path $Path -Target $LeadsTo }
    foreach ($row in @(
            @('a missing file', { param($t) [IO.File]::Delete("$t/src/a.mjs") }, 'src/a.mjs is missing'), @('a missing directory', { param($t) [IO.Directory]::Delete("$t/bin", $true) }, 'bin is missing')
            @('a changed file', { param($t) [IO.File]::AppendAllText("$t/src/commands/b.mjs", ' ') }, 'src/commands/b.mjs differs'), @('one more file', { param($t) [IO.File]::WriteAllText("$t/src/package.json", '{}') }, 'src/package.json does not belong to it')
            @('node_modules', { param($t) New-Folder "$t/node_modules" }, 'it has node_modules*'), @('a link in it', { param($t) [IO.Directory]::Delete("$t/src/commands", $true); & $link "$t/src/commands" "$tree/src/commands" }, 'src/commands is a link'))) {
        $other = & $makeTree
        $null = & $row[1] $other
        $why = Get-Thrown { Assert-HarnessLunaTools $other $lock }
        & $add "a checkout with $($row[0]) is refused, naming the commit and no path ($why)" $true ($why -clike "REFUSED: *(commit $sha): $($row[2])" -and -not $why.Contains($Tmp))
    }
    & $link (Join-Path $dir 'linked') $tree
    $denied = & $withStub 'Get-HarnessTreeScan' { [pscustomobject]@{ Link = ''; Unreadable = 'src/x'; Files = @{} } } { Get-Thrown { Assert-HarnessLunaTools $tree $lock } }
    & $add 'a link to the checkout, a directory that is not there and one in it that cannot be listed are refused' $true ($denied -clike 'REFUSED: *src/x cannot be listed' -and (Get-Thrown { Assert-HarnessLunaTools (Join-Path $dir 'linked') $lock }) -clike 'REFUSED: *a link on the way*' -and (Get-Thrown { Assert-HarnessLunaTools (Join-Path $dir 'none') $lock }) -clike 'REFUSED: *no such directory')

    # ---- scripts/pin-luna-tools.ps1, on a git repository of its own. These five need git, so the number of the group in
    # PortableGroups leaves them out. Where the repository of a hook is, and how the user has set up git, is not for this git
    $pin = Join-Path $PSScriptRoot '../scripts/pin-luna-tools.ps1'
    $hasGit = [bool](Get-Command git -CommandType Application -ErrorAction Ignore)
    $noGit = $hasGit ? '' : ' (there is no git; not run for real)'
    $pinned = Join-Path $dir 'pinned.json'
    $asGit = { param([string]$Folder, [string[]]$More) $told = git -C $Folder -c core.autocrlf=false -c core.hooksPath=none -c commit.gpgsign=false -c user.name=self-test -c user.email= @More 2>&1; if ($LASTEXITCODE) { throw "git $($More[0]) ended with ${LASTEXITCODE}: $told" } }
    $makeRepo = { param([scriptblock]$Change = {})
        $at = & $makeTree
        [IO.File]::WriteAllText((Join-Path $at 'package.json'), '{"version":"1.2.3"}')
        $null = & $Change $at
        foreach ($words in @('init', '-q'), @('add', '-A'), @('commit', '-q', '-m', 'x')) { & $asGit $at $words }
        $at }
    # What the script says or throws, its exit code, and whether the lock file is still the old one and no draft is left
    $runPin = { param([string]$Folder, [string]$Commit)
        [IO.File]::WriteAllText($pinned, 'old'); $global:LASTEXITCODE = 0; $printed = [Collections.Generic.List[string]]::new()
        Push-Location -LiteralPath $dir # a path without a directory starts where PowerShell is, which .NET does not know
        $why = Get-Thrown { & $pin -Checkout $Folder -Commit $Commit -LockFile (Split-Path $pinned -Leaf) *>&1 | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { $printed.Add("$_") } }
        Pop-Location
        [pscustomobject]@{ Said = ($printed -join '|') + $why; Code = $LASTEXITCODE; Kept = [IO.File]::ReadAllText($pinned) -ceq 'old' -and -not [IO.File]::Exists("$pinned.new") } }
    $noSetup = Join-Path $dir 'no-git-config'; [IO.File]::WriteAllText($noSetup, '')
    $gitSetup = [ordered]@{ GIT_CONFIG_GLOBAL = $noSetup; GIT_CONFIG_NOSYSTEM = '1' }
    foreach ($name in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_PREFIX', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY') { $gitSetup[$name] = [NullString]::Value }
    $gitWas = @{}
    foreach ($name in $gitSetup.get_Keys()) { $gitWas[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $gitSetup[$name]) }
    try {
        $repo = $hasGit ? (& $makeRepo) : ''; $head = $hasGit ? "$(git -C $repo rev-parse HEAD)" : ''
        $done = $hasGit ? (& $runPin $repo $head) : $null
        $new = $hasGit -and -not $done.Kept ? (Get-HarnessLunaToolsLock $pinned) : $null
        & $add "the pin script writes a lock file of the commit that the checkout then passes$noGit" $false (-not $hasGit -or (
                $done.Code -eq 0 -and -not $done.Kept -and $done.Said -ceq 'luna-tools.lock.json: luna-tools 1.2.3, 4 files' -and $new.Commit -ceq $head -and $new.Version -ceq '1.2.3' -and
                (@($new.Files.get_Keys()) -join ',') -ceq 'bin/luna-tools.mjs,package.json,src/a.mjs,src/commands/b.mjs' -and (Assert-HarnessLunaTools $repo $new) -ceq $repo))
        foreach ($row in @(
                @('a changed file', {}, { param($t) [IO.File]::AppendAllText("$t/src/a.mjs", ' ') }, 'the checkout differs from the commit*', 64),
                @('a commit git does not know', {}, { }, 'the checkout differs from the commit, or git does not know it', 64),
                @('one more file', {}, { param($t) [IO.File]::WriteAllText("$t/src/more.mjs", '') }, 'REFUSED: *src/more.mjs does not belong to it', 0),
                @('a file name the harness does not take', { param($t) [IO.File]::WriteAllText("$t/src/a b.mjs", '') }, { }, 'REFUSED: *lists something else than*', 0))) {
            $got = $null
            if ($hasGit) {
                $repo = & $makeRepo $row[1]
                $null = & $row[2] $repo
                $got = & $runPin $repo ($row[0] -clike 'a commit*' ? $sha : "$(git -C $repo rev-parse HEAD)")
            }
            & $add "the pin script refuses $($row[0]) and keeps the old lock file ($(${got}?.Said))$noGit" $true (-not $hasGit -or ($got.Kept -and $got.Code -eq $row[4] -and $got.Said -clike $row[3]))
        }
    } finally { foreach ($name in $gitWas.get_Keys()) { [Environment]::SetEnvironmentVariable($name, $gitWas[$name] ?? [NullString]::Value) } }

    # ---- Node, the scratch directory, the time limits
    $pwshExe = [Environment]::ProcessPath
    $said = @('v22.0.0', 'v100.1.2', 'v21.9.9', 'v9.0.0', 'x v22.0.0', '' | ForEach-Object { $version = $_; & $withStub 'Get-LunaNodeVersion' { $version }.GetNewClosure() { Get-Thrown { Resolve-HarnessNode $pwshExe } } })
    & $add 'Node 22 and later are accepted' $false ($said[0] -ceq '' -and $said[1] -ceq '')
    & $add 'an older Node, and a program that does not answer as Node does, are usage errors' $true (
        $said[2] -ceq 'USAGE: Node 22 or newer is needed, this is Node 21' -and $said[3] -clike 'USAGE: *Node 9' -and $said[4] -clike 'USAGE: *' -and $said[5] -clike 'USAGE: *' -and (Get-Thrown { Resolve-HarnessNode $pwshExe }) -clike 'USAGE: -Node does not answer*')
    # A program that answers as Node does and then fails is no Node that works. A file of its own is the only way to have one
    $broken = Join-Path (New-Folder (Join-Path $dir 'broken')) ($IsWindows ? 'node.cmd' : 'node')
    [IO.File]::WriteAllText($broken, ($IsWindows ? "@echo v22.0.0`r`n@exit /b %BROKEN_NODE_EXIT%`r`n" : "#!/bin/sh`necho v22.0.0`nexit `$BROKEN_NODE_EXIT`n"))
    if (-not $IsWindows) { [IO.File]::SetUnixFileMode($broken, 'UserRead, UserWrite, UserExecute') }
    $answered = @('0', '3' | ForEach-Object { $env:BROKEN_NODE_EXIT = $_; & $module { param($Exe) Get-LunaNodeVersion $Exe } $broken }); $env:BROKEN_NODE_EXIT = $null
    & $add 'a program that names a version of Node and ends with an error has none' $true ($answered.Count -eq 2 -and $answered[0].Trim() -ceq 'v22.0.0' -and $answered[1] -ceq '')
    $shim = Join-Path (New-Folder (Join-Path $dir 'shim')) 'node.cmd'
    [IO.File]::WriteAllText($shim, "@echo v22.0.0`r`n")
    $searched = $env:PATH
    try { $env:PATH = Split-Path $shim; $none = Get-Thrown { Resolve-HarnessNode } } finally { $env:PATH = $searched }
    & $add 'a script that starts Node is not used, given or found, nor is a directory' $true ($none -clike 'USAGE: *none was found*' -and (Get-Thrown { Resolve-HarnessNode $shim }) -clike 'USAGE: *itself*' -and (Get-Thrown { Resolve-HarnessNode $dir }) -clike 'USAGE: *itself*')
    # Two directories of the search path: in the first one a file named node, as some tools for other shells put it there
    $bare = Join-Path (New-Folder (Join-Path $dir 'bare')) 'node'; $proper = Join-Path (New-Folder (Join-Path $dir 'exe')) ($IsWindows ? 'node.exe' : 'node')
    foreach ($f in $bare, $proper) { [IO.File]::WriteAllText($f, "#!/bin/sh`n"); if (-not $IsWindows) { [IO.File]::SetUnixFileMode($f, 'UserRead, UserWrite, UserExecute') } }
    try { $env:PATH = (Split-Path $bare), (Split-Path $proper) -join [IO.Path]::PathSeparator; $found = & $withStub 'Get-LunaNodeVersion' { 'v22.0.0' } { Resolve-HarnessNode } } finally { $env:PATH = $searched }
    & $add 'on Windows a file named node without .exe is passed over for the program behind it; elsewhere that is the program' $true ($found -ceq ($IsWindows ? $proper : $bare))
    $scratch = New-HarnessLunaScratch
    [IO.File]::WriteAllText((Join-Path $scratch 'left'), 'x')
    & $add 'a scratch directory with something in it stays and counts as a leftover' $true (-not (Remove-HarnessLunaScratch $scratch) -and (Test-Path -LiteralPath (Join-Path $scratch 'left')))
    [IO.File]::Delete((Join-Path $scratch 'left'))
    & $add 'an empty one is removed; the time limits are 5 minutes, and for a render its parts together; ten minutes pass before a hard end' $false ((Remove-HarnessLunaScratch $scratch) -and -not (Test-Path -LiteralPath $scratch) -and
        (Get-HarnessLunaTimeLimit status) -eq 300 -and (Get-HarnessLunaTimeLimit render 8 60) -eq 676 -and (Get-HarnessLunaTimeLimit render 8 60 -Realtime) -eq 684 -and (Get-Command Invoke-HarnessLunaTool).Definition.Contains('[double]$StopWaitSec = 600)'))

    # ---- what an answer comes to, without a process: the stand-in's good answers, changed
    $fake = Join-Path $PSScriptRoot 'FakeLunaTools.ps1'
    $planFile = Join-Path $dir 'plan.json'; $log = Join-Path $dir 'log.txt'; $sourceWav = Join-Path $dir 'in.wav'; $export = Join-Path $dir 'out 1.wav'
    New-HarnessSignalFile -Path $sourceWav -Seconds 0.1
    $setPlan = { param($Steps) [IO.File]::Delete($log); [IO.File]::Delete($export); [IO.File]::WriteAllText($planFile, (ConvertTo-HarnessJsonText @{ log = $log; plugins = [ordered]@{ 'fx:one' = 0.5; 'fx:one more' = 1 }; steps = $Steps })) }
    & $setPlan @{}
    $answers = @{}
    foreach ($call in @(, @('status') + , @('plugins', 'fx:one') + , @('render', '--wav', $sourceWav, '--out', $export, '--insert', 'fx:one'))) {
        $answers[$call[0]] = "$(& $pwshExe -NoProfile -File $fake $planFile @call 2>$null)"
        if ($LASTEXITCODE -ne 0) { throw "the stand-in failed for $($call[0])" }
    }
    $asked = @{ status = @{}; plugins = @{ Id = 'fx:one' }; render = @{ Inserts = @('fx:one') } }
    $outcome = { param([string]$Command, [string]$Text, [int]$ExitCode = 0, [bool]$First = $false, [string]$Stopped = '', $Options = $asked[$Command])
        & $module { param($a) ConvertTo-LunaOutcome @a } @{ Text = $Text; ExitCode = $ExitCode; Command = $Command; Options = $Options; First = $First; Stopped = $Stopped } }
    # The good answer of a command with changes ("a.b" -> value), or with an error (then the exit code is 1)
    $changed = { param([string]$Command, [Collections.IDictionary]$Set = @{}, [string]$ErrorCode = '', [bool]$First = $false, [string]$Stopped = '', [string[]]$Without = @(), $Options = $asked[$Command])
        $raw = ConvertFrom-HarnessJson $answers[$Command]
        foreach ($k in $Set.get_Keys()) { $at = $raw; $parts = $k.Split('.'); foreach ($part in @($parts | Select-Object -SkipLast 1)) { $at = $at[$part] }; $at[$parts[-1]] = $Set[$k] }
        foreach ($k in $Without) { $raw.Remove($k) }
        if ($ErrorCode) { $raw.ok = $false; $raw.error = [ordered]@{ code = $ErrorCode; message = 'LEAK'; rawCode = 'LEAK' } }
        & $outcome $Command (ConvertTo-HarnessJsonText $raw) ([int][bool]$ErrorCode) $First $Stopped $Options }
    $show = { param($Result) ConvertTo-HarnessJsonText $Result }
    & $add 'good answers are OK, with the listed fields and nothing else of what LUNA said' $false (
        (& $show (& $changed status)) -ceq '{"Exit":0,"Answer":{"lunaVersion":"3.1.3","sdkVersion":"1.0.0","bufferSize":512,"sampleRate":48000,"sessions":0,"scratchSessions":0,"otherSessions":0},"Code":"","Status":"OK","Why":"","Stopped":"","LeftBehind":false}' -and
        (& $show (& $changed plugins)) -ceq '{"Exit":0,"Answer":{"lunaVersion":"3.1.3","sdkVersion":"1.0.0","listed":true},"Code":"","Status":"OK","Why":"","Stopped":"","LeftBehind":false}' -and
        (& $show (& $changed render)) -ceq ('{"Exit":0,"Answer":{"lunaVersion":"3.1.3","sdkVersion":"1.0.0","created":true,"removed":true,"leftBehind":false,' +
            '"insertsLoaded":[true]},"Code":"","Status":"OK","Why":"","Stopped":"","LeftBehind":false}'))
    foreach ($row in @(
            @('no answer', '', 0, 'no answer'), @('two lines', "{}`n{}", 0, 'more than one line'), @('what is no JSON', 'LEAK', 0, 'no JSON object'), @('a JSON list', '[1]', 0, 'no JSON object'), @('success with exit code 1', $answers.render, 1, 'contradicts*')
            @('another outputVersion', $answers.render.Replace('"outputVersion":1', '"outputVersion":2'), 0, 'another format version than 1'), @('an error with exit code 0', '{"outputVersion":1,"ok":false,"error":{"code":"internal"}}', 0, 'contradicts*')
            @('an ok that is text', $answers.render.Replace('"ok":true', '"ok":"true"'), 0, 'contradicts*'), @('success with an error', $answers.render.Replace('"error":null}', '"error":{"code":"internal"}}'), 0, 'contradicts*'), @('the answer of another command', $answers.status, 0, 'for another command'))) {
        $r = & $outcome render $row[1] $row[2]
        & $add "$($row[0]) is INCOMPLETE, and after a render something may be left ($($r.Why))" $true ($r.Status -ceq 'INCOMPLETE' -and $r.LeftBehind -and $null -eq $r.Answer -and $r.Why -clike "*$($row[3])" -and -not $r.Why.Contains('LEAK'))
    }
    $wrong = @('status', @{ openSessions = 5 }), @('status', @{ 'openSessions.count' = '0' }), @('status', @{ 'openSessions.otherCount' = -1 }), @('status', @{ 'openSessions.scratchCount' = 0.5 }),
    @('render', @{ 'session.created' = 'true' }), @('render', @{ 'cleanup.removed' = 1 }), @('render', @{ 'cleanup.leftBehind' = $null })
    $usable = @($wrong | Where-Object { $r = & $changed $_[0] $_[1]; $r.Status -cne 'INCOMPLETE' -or $r.Why -cnotlike '*no usable value for *' } | ForEach-Object { "$($_[1].get_Keys())" })
    & $add "a field of another type, out of its range or missing makes an answer INCOMPLETE ($($usable -join ', '))" $true ($usable.Count -eq 0)
    # Nothing is decided by these. An answer that says that the session is gone is not thrown away for a buffer size of 0
    $odd = @{ ioBufferSize = 0 }, @{ ioBufferSize = '512' }, @{ ioBufferSize = 1e9 }, @{ sampleRate = 0 }, @{ sampleRate = 'LEAK' } | ForEach-Object { & $changed status $_ }
    $zero = & $changed render @{ 'engine.after.bufferSize' = 0; 'engine.before.sampleRate' = 'LEAK'; 'render.durationSec' = -1 }
    & $add 'a buffer size or rate that makes no sense is not taken over, and does not cost the answer' $true (@($odd | Where-Object { $_.Status -ceq 'OK' -and ($null -eq $_.Answer.bufferSize) -ne ($null -eq $_.Answer.sampleRate) }).Count -eq 5 -and $zero.Status -ceq 'OK' -and -not $zero.LeftBehind)
    & $add 'a LUNA that does not say whether a session is open is INCOMPLETE; one that does not say its rate or buffer size is not' $true (
        (& $changed status @{ openSessions = $null }).Why -clike '*did not say whether a session is open' -and (& $changed status @{ 'openSessions.otherCount' = $null }).Status -ceq 'INCOMPLETE' -and (& $changed status @{ 'openSessions.scratchCount' = $null }).Status -ceq 'INCOMPLETE' -and (& $changed status @{ ioBufferSize = $null; sampleRate = $null }).Status -ceq 'OK')
    & $add 'a version that does not look like one is not taken over' $true ($null -eq (& $changed status @{ 'versions.luna' = 'LEAK/3 x' }).Answer.lunaVersion -and $null -eq (& $changed status @{ 'versions.sdk' = 'a' * 41 }).Answer.sdkVersion)

    $known = 'already_exists bad_args cleanup_failed close_failed connect_failed delete_failed disconnected identity_mismatch import_failed internal interrupted invalid_response luna_error name_in_use no_effect not_listed not_running not_scratch plugin_load_failed plugin_load_timeout plugin_not_listed render_failed render_file_missing sdk_load_failed sdk_missing session_gone session_open'
    $table = & $module { $script:Codes }
    & $add 'the table of errors has the codes of docs/JSON.md of the pinned luna-tools, no other, each with a sentence' $true ((@($table.get_Keys() | Sort-Object) -join ' ') -ceq $known -and @($table.get_Values() | Where-Object { $_.Count -ne 3 -or -not $_[2] }).Count -eq 0)
    $statusOf = { param([string]$Command, [bool]$First, [Collections.IDictionary]$Set = @{}) @($known.Split(' ') | ForEach-Object { $r = & $changed $Command $Set $_ $First; if ($r.Code -cne $_ -or -not $r.Why) { "$_ lost" } elseif ($r.Status -cne 'INCOMPLETE') { "$_ $($r.Status)" } }) -join ', ' }
    & $add 'only at the start do some errors skip or refuse the run' $false ((& $statusOf status $true) -ceq 'bad_args REFUSED, connect_failed SKIPPED, not_running SKIPPED, sdk_load_failed REFUSED, sdk_missing REFUSED' -and
        (& $statusOf render $true @{ 'session.created' = $false }) -ceq 'session_open SKIPPED')
    & $add 'later every error is INCOMPLETE, and so is another session once ours was created or left' $true ((& $statusOf status $false) -ceq '' -and (& $statusOf render $false) -ceq '' -and (& $statusOf render $true) -ceq '' -and
        (& $statusOf render $true @{ 'session.created' = $false; 'cleanup.leftBehind' = $true }) -ceq '')
    $odd = & $changed status @{} 'LEAK_code' $true
    & $add 'an error code nobody knows, one in other letters and one that is a number are "unknown", with nothing of what was said' $true (
        $odd.Code -ceq 'unknown' -and $odd.Status -ceq 'INCOMPLETE' -and -not (& $show $odd).Contains('LEAK') -and (& $changed status @{} 'Not_Running' $true).Code -ceq 'unknown' -and (& $outcome status '{"outputVersion":1,"ok":false,"error":{"code":3}}' 1 $true).Code -ceq 'unknown')
    $early = & $changed render @{} 'not_running' $true -Without 'session', 'render', 'inserts', 'engine', 'cleanup'
    $twice = & $changed render @{ command = $null } 'interrupted' $true -Without 'session', 'render', 'inserts', 'engine', 'cleanup'
    & $add 'a render that failed before it was connected left nothing behind' $false (-not $early.LeftBehind -and $early.Answer.created -eq $false -and $early.Code -ceq 'not_running')
    $unread = & $changed render @{ command = $null } 'bad_args' $true -Without 'session', 'render', 'inserts', 'engine', 'cleanup'
    & $add 'one whose command line was not understood names no command, and left nothing behind either' $false (-not $unread.LeftBehind -and $unread.Code -ceq 'bad_args')
    & $add 'one ended by a second signal has the same gap in its answer, but may have left its session' $true ($twice.LeftBehind)
    $left = & $changed render @{ 'cleanup.leftBehind' = $true }
    & $add 'something left behind counts although the render went well' $true ($left.LeftBehind -and $left.Status -ceq 'OK')
    $hidden = @(@{ render = $null }, @{ inserts = @([ordered]@{ pluginId = 'fx:one'; loaded = $false; error = $null }) }, @{ inserts = @([ordered]@{ pluginId = 'fx:one'; loaded = $true; error = 'LEAK' }) }, @{ inserts = @() }, @{ inserts = @([ordered]@{ pluginId = 'FX:one'; loaded = $true; error = $null }) })
    & $add 'success without an export, with a plugin that is not loaded or has an error, or about other plugins, is INCOMPLETE' $true (@($hidden | Where-Object { (& $changed render $_).Status -cne 'INCOMPLETE' }).Count -eq 0)
    $torn = @((& $changed render @{ 'session.created' = $false }), (& $changed render @{ 'cleanup.removed' = $false }), (& $changed render @{ 'cleanup.removed' = $false } 'render_failed'))
    & $add 'success without a session, and a session that is neither removed nor left behind, are INCOMPLETE and may have left one' $true (@($torn | Where-Object { $_.Status -ceq 'INCOMPLETE' -and $_.LeftBehind -and $_.Why -clike '*contradicts itself about its session' }).Count -eq 3)
    $ids = 'fx:on', 'FX:one', 'fx:one more!' | ForEach-Object { & $changed plugins @{} -Options @{ Id = $_ } }
    & $add 'a plugin LUNA lists only under an ID that is longer, shorter or in other letters is not listed' $true (@($ids | Where-Object { $_.Status -ceq 'INCOMPLETE' -and $_.Code -ceq 'plugin_not_listed' -and -not $_.Answer.listed }).Count -eq 3)
    $hard = & $changed render -Stopped 'hard'
    & $add 'an answer that came only after the time limit is no result, and after a hard end something may be left whatever it says' $true ((& $changed status -Stopped 'asked').Status -ceq 'INCOMPLETE' -and (& $changed status @{} 'not_running' $true 'asked').Status -ceq 'INCOMPLETE' -and $hard.Status -ceq 'INCOMPLETE' -and $hard.LeftBehind)

    # ---- the process: the stand-in started, watched and stopped by the real runner
    $sdk = Join-Path $dir 'the sdk'
    $newTool = { param([string]$Exe = $pwshExe, [switch]$Sound) New-HarnessLunaTool -Node $Exe -Directory $tree -Lock $lock -SdkDirectory $sdk -ScratchDir $dir -AllowSound:$Sound }
    # Only the program is stood in for: the files of $tree are compared with $lock before every call here as well
    $standing = { param($Node, $Directory) $Node, '-NoProfile', '-File', $fake, $planFile }.GetNewClosure()
    $invoke = { param([hashtable]$Wanted) & $withStub 'Get-LunaToolsProgram' $standing { Invoke-HarnessLunaTool @Wanted } }
    & $add 'the program is Node with the script of the checkout' $false ((@(& $module { Get-LunaToolsProgram -Node 'a node' -Directory 'a tree' }) -join '|') -ceq "a node|$(Join-Path 'a tree' 'bin/luna-tools.mjs')")
    $logged = { if (Test-Path -LiteralPath $log) { [IO.File]::ReadAllLines($log) | ForEach-Object { ConvertFrom-HarnessJson $_ } } }
    $tool = & $newTool -Sound
    $umlaut = "fx:zw$([char]0xF6)lf" # luna-tools answers in UTF-8, whatever the console here is set to
    $render = @{ Wav = $sourceWav; Out = $export; Inserts = @('fx:one', $umlaut); PluginTimeoutSec = 30; Realtime = $true }
    $kept = @{}; foreach ($name in 'NODE_OPTIONS', 'LUNA_URL', 'LUNA_SDK', 'OPENSSL_CONF', 'SSL_CERT_FILE') { $kept[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, 'LEAK') }
    try { $r = & $invoke @{ Tool = $tool; Command = 'render'; Options = $render; TimeoutSec = 60 } } finally { foreach ($name in $kept.get_Keys()) { [Environment]::SetEnvironmentVariable($name, $kept[$name] ?? [NullString]::Value) } }
    $call = @(& $logged)[-1]
    & $add "a render reaches luna-tools argument by argument, and its export is there ($($r.Status) $($r.Why))" $false ($r.Status -ceq 'OK' -and -not $tool.LeftBehind -and (Test-Path -LiteralPath $export) -and
        ($call.args -join '|') -ceq "render|--scratch-dir|$dir|--wav|$sourceWav|--out|$export|--insert|fx:one|--insert|$umlaut|--plugin-timeout|30|--realtime|--json|--exit-with-stdin")
    & $add 'the SDK goes through the environment of luna-tools alone, and no other variable of Node, OpenSSL or LUNA gets there' $true ((ConvertTo-HarnessJsonText $call.env) -ceq (ConvertTo-HarnessJsonText @{ LUNA_SDK = $sdk }) -and -not ($call.args -join '|').Contains($sdk))
    $argsOf = { param([string]$Command, $Options) & $withStub 'New-LunaStartInfo' { param($Exe, $Arguments) throw (@($Arguments | Select-Object -Skip 4) -join '|') } { Get-Thrown { & $invoke @{ Tool = $tool; Command = $Command; Options = $Options; TimeoutSec = 60 } } } }
    & $add 'status, plugins and an offline render without plugins ask for that and nothing more' $false ((& $argsOf status @{}) -ceq 'status|--json|--exit-with-stdin' -and (& $argsOf plugins @{ Id = 'fx:one' }) -ceq 'plugins|fx:one|--json|--exit-with-stdin' -and
        (& $argsOf render @{ Wav = 'in'; Out = 'out' }) -ceq "render|--scratch-dir|$dir|--wav|in|--out|out|--json|--exit-with-stdin")
    [IO.File]::Delete($log)
    & $add 'clean is never run, nor a realtime export without -AllowSound: neither starts anything' $true ((Get-Thrown { & $invoke @{ Tool = $tool; Command = 'clean'; TimeoutSec = 60 } }) -and (Get-Thrown { & $invoke @{ Tool = $tool; Command = 'Status'; TimeoutSec = 60 } }) -and
        (Get-Thrown { & $invoke @{ Tool = (& $newTool); Command = 'render'; Options = $render; TimeoutSec = 60 } }) -clike '*needs -AllowSound' -and @(& $logged).Count -eq 0)
    $absent = & $newTool (Join-Path $dir 'none.exe')
    $r = & $invoke @{ Tool = $absent; Command = 'render'; Options = @{ Wav = $sourceWav; Out = $export }; TimeoutSec = 60; First = $true }
    & $add "a program that cannot be started is INCOMPLETE, without its path, and left nothing behind ($($r.Why))" $true ($r.Status -ceq 'INCOMPLETE' -and $r.Why -clike '*could not be started' -and -not $r.LeftBehind -and -not $absent.LeftBehind)
    $updated = & $makeTree
    $own = New-HarnessLunaTool -Node $pwshExe -Directory $updated -Lock $lock -SdkDirectory $sdk -ScratchDir $dir
    $early = & $invoke @{ Tool = $own; Command = 'status'; TimeoutSec = 60 }
    [IO.File]::AppendAllText((Join-Path $updated 'src/a.mjs'), 'x')
    $why = Get-Thrown { & $invoke @{ Tool = $own; Command = 'status'; TimeoutSec = 60 } }
    & $add 'a checkout that changes after a good call is refused at the next one, and nothing is started' $true ($early.Status -ceq 'OK' -and $why -clike 'REFUSED: *src/a.mjs differs' -and @(& $logged).Count -eq 1)
    & $setPlan @{ status = @(@{ hang = 'stdin' }); plugins = @(@{ hang = 'forever' }); render = @(@{ hang = 'stdin' }) }
    $r = & $invoke @{ Tool = $tool; Command = 'plugins'; Options = @{ Id = 'fx:one' }; TimeoutSec = 1; StopWaitSec = 1 }
    & $add "one that does not stop is ended, which counts as a leftover ($($r.Why))" $true ($r.Stopped -ceq 'hard' -and $null -ne $r.Exit -and $r.Exit -ne 0 -and $r.LeftBehind -and $tool.LeftBehind)
    $r = & $invoke @{ Tool = $tool; Command = 'status'; TimeoutSec = 1; First = $true }
    & $add "after the time limit the input is closed and the cleanup waited for; what an earlier call left still counts ($($r.Why))" $true (
        $r.Stopped -ceq 'asked' -and $r.Code -ceq 'interrupted' -and $r.Exit -eq 4 -and $r.Status -ceq 'INCOMPLETE' -and @(& $logged)[-1]['ended'] -ceq 'stdin' -and -not $r.LeftBehind -and $tool.LeftBehind)
    # Ctrl+C stops a pipeline; so does Stop(), which returns when every finally has run. Each stopped render has a log of its own.
    # With a time limit of a second the finally is entered before the stop, which then comes in the middle of it
    $render.Remove('Realtime')
    $halted = @(foreach ($row in @(
                @('says that nothing is left, that is taken over', $false, @{ hang = 'stdin' }), @('says that something is left, that is taken over', $true, @{ hang = 'stdin'; set = @{ 'cleanup.leftBehind' = $true } }),
                @('says nothing any more, something may be left', $true, @{ hang = 'stdin'; text = '' }),
                @('is cleaning up already, after its time limit, and says that nothing is left, that is taken over', $false, @{ hang = 'stdin' }, 1), @('is cleaning up already and says that something is left, that is taken over', $true, @{ hang = 'stdin'; set = @{ 'cleanup.leftBehind' = $true } }, 1))) {
            $n = [guid]::NewGuid().ToString('N'); $ownPlan = Join-Path $dir "plan-$n.json"; $ownLog = Join-Path $dir "log-$n.txt"
            [IO.File]::WriteAllText($ownPlan, (ConvertTo-HarnessJsonText @{ log = $ownLog; steps = @{ render = @($row[2]) } }))
            $tool = & $newTool
            $shell = [powershell]::Create()
            $null = $shell.AddScript('param($m, $t, $o, $s, $f, $p) & (Import-Module $m -PassThru) { param($File, $Plan) $script:Standing = $File, $Plan; function script:Get-LunaToolsProgram($Node) { @($Node, "-NoProfile", "-File") + $script:Standing } } $f $p; Invoke-HarnessLunaTool -Tool $t -Command render -Options $o -TimeoutSec $s').AddArgument($module.Path).AddArgument($tool).AddArgument($render).AddArgument(($row.Count -gt 3) ? $row[3] : 60).AddArgument($fake).AddArgument($ownPlan)
            $null = $shell.BeginInvoke()
            [pscustomobject]@{ Label = $row[0]; Left = $row[1]; Tool = $tool; Shell = $shell; Log = $ownLog; Late = $row.Count -gt 3 }
        })
    $limit = [datetime]::UtcNow.AddSeconds(60)
    foreach ($h in $halted) { while (-not (Test-Path -LiteralPath $h.Log) -and [datetime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 100 } } # read only later, when nobody writes it any more
    $halted = @($halted | Where-Object Late) + @($halted | Where-Object { -not $_.Late }) # those are not cleaning up for long
    foreach ($h in $halted) {
        while ($h.Late -and -not @($h.Shell.Streams.Information -clike '*waiting for luna-tools*').Count -and [datetime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 20 }
        $h.Shell.Stop(); $h.Shell.Dispose()
        $lastLine = (Test-Path -LiteralPath $h.Log) ? (ConvertFrom-HarnessJson @([IO.File]::ReadAllLines($h.Log))[-1]) : @{}
        & $add "when the harness is stopped (Ctrl+C) luna-tools is asked to stop and waited for; when it $($h.Label)" $true ($lastLine['ended'] -ceq 'stdin' -and $h.Tool.LeftBehind -eq $h.Left)
    }
    $cases
}

Export-ModuleMember -Function Get-LunaConfigCases, Get-LunaToolsCases
