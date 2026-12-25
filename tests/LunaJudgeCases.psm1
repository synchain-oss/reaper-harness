# SPDX-License-Identifier: MIT
#
# Self-test cases of src/LunaJudge.psm1: made-up facts for the verdicts, small WAV files for the comparison. No LUNA, no
# window, no lock; they run on every platform.
#   Get-LunaJudgeCases -Tmp <scratch directory>   returns { Label; Bad; Passed } like the groups of tests/SelfTest.psm1

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($m in 'Json', 'Wav', 'LunaJudge') { Import-Module (Join-Path $PSScriptRoot "../src/$m.psm1") -ErrorAction Stop }

# Facts of two identical exports that are not silent, with what a case changes. A name the comparison does not give is an
# error here, so a case cannot test a fact that does not exist.
function New-LunaFacts([hashtable]$Set = @{}) {
    $made = [ordered]@{
        readable = $true; sameFormat = $true; sameLength = $true; identical = $true; maxDiffDb = -400.0; firstDiffSec = $null
        silentReference = $false; silentTest = $false; headMaxDiffDb = $null; why = ''; lag = 0; skippedHeadSec = 0.0
        nonFiniteReference = 0; nonFiniteTest = 0; nonFiniteTestHead = 0; peakReferenceDb = -6.0; framesReference = 96000; framesTest = 96000; formatReference = '48000 Hz, 2 ch, float32'; formatTest = '48000 Hz, 2 ch, float32'
        secondsReference = 2.0
    }
    foreach ($k in $Set.get_Keys()) { if (-not $made.Contains($k)) { throw "no such fact: $k" }; $made[$k] = $Set[$k] }
    $made
}

function Get-LunaJudgeCases([Parameter(Mandatory)][string]$Tmp) {
    $cases = [Collections.Generic.List[object]]::new()
    $add = { param($Label, $Bad, $Passed) $cases.Add([pscustomobject]@{ Label = "luna judge: $Label"; Bad = $Bad; Passed = [bool]$Passed }) }
    $throws = { param([scriptblock]$Action, [string]$Like) try { $null = & $Action; $false } catch { $_.Exception.Message -clike $Like } }
    $dir = Join-Path $Tmp 'luna-judge'
    $null = New-Item -ItemType Directory -Force -Path $dir
    $write = { param([string]$Name, [double[]]$Data, [string]$Format = 'float32', [int]$Rate = 48000, [int]$Channels = 2) $p = Join-Path $dir "$Name.wav"; Write-HarnessWav -Path $p -Rate $Rate -Channels $Channels -Format $Format -Samples $Data; $p }
    $gone = @{ readable = $false; sameFormat = $false; sameLength = $false; identical = $false; maxDiffDb = $null; why = 'the tested export cannot be read' }
    $otherFormat = @{ sameFormat = $false; identical = $false; formatTest = '44100 Hz, 2 ch, float32' }
    $nothing = @{ identical = $false; maxDiffDb = $null }
    $apart = @{ identical = $false; maxDiffDb = -20.0; firstDiffSec = 0.25 }
    $shorter = @{ identical = $false; sameLength = $false; framesTest = 95999 }

    # ---- the comparison, on files. One second of noise with an impulse of 1.0: more than one block of the reader
    $ref = Join-Path $dir 'ref.wav'
    New-HarnessSignalFile -Path $ref -Seconds 1 -Seed 7
    $base = (Read-HarnessWav $ref).Samples
    $change = { param([string]$Name, [int]$At, [double]$To) $s = [double[]]$base.Clone(); $s[$At] = $To; & $write $Name $s }
    $copy = & $write 'copy' $base
    $same = Compare-HarnessLunaExports -Reference $ref -Test $copy
    & $add 'the same samples in two files are identical: no difference is -400 dB, lag 0, not silent' $false (
        $same.readable -and $same.sameFormat -and $same.sameLength -and $same.identical -and $same.maxDiffDb -eq -400 -and $same.lag -eq 0 -and $null -eq $same.firstDiffSec -and $null -eq $same.headMaxDiffDb -and
        $same.silentReference -eq $false -and $same.silentTest -eq $false -and $same.nonFiniteTest -eq 0 -and $same.peakReferenceDb -eq 0 -and $same.secondsReference -eq 1)
    & $add 'the made-up facts of these cases have the names a comparison gives, in the same order' $true ((@((New-LunaFacts).get_Keys()) -join ',') -ceq (@($same.get_Keys()) -join ','))
    & $add 'facts can be written as JSON without a NaN or an infinity, whatever was compared' $true (
        @(@($same, (Compare-HarnessLunaExports $ref (Join-Path $dir 'none.wav')), (Compare-HarnessLunaExports $ref (& $write 'nan-all' ([double[]]@([double]::NaN) * 8)))) | Where-Object { (ConvertTo-HarnessJsonText -Value $_) -cmatch 'NaN|Infinity' }).Count -eq 0)
    & $add 'a file compared with itself is refused' $true (& $throws { Compare-HarnessLunaExports $ref (Join-Path $dir 'REF.wav') } '*compared with itself*')

    $cut = Join-Path $dir 'cut.wav'
    [IO.File]::WriteAllBytes($cut, [IO.File]::ReadAllBytes($ref)[0..9999])
    $f = Compare-HarnessLunaExports $ref (Join-Path $dir 'none.wav'); $g = Compare-HarnessLunaExports $cut $ref
    & $add 'a missing and a cut-off export are not readable, and why says which one without a path' $true (
        -not $f.readable -and $f.why -ceq 'the tested export cannot be read (cannot read the file (FileNotFoundException))' -and -not $f.identical -and -not $g.readable -and $g.why -clike 'the reference export cannot be read (data chunk is truncated*')

    # Values that 16 bits hold exactly, so that only the format differs
    $coarse = [double[]](0.5, -0.5, 0.25, 0.125, -0.25, 0.75)
    $f32 = & $write 'coarse' $coarse
    $formats = @((Compare-HarnessLunaExports $f32 (& $write 'coarse-16' $coarse 'pcm16')), (Compare-HarnessLunaExports $f32 (& $write 'coarse-rate' $coarse 'float32' 44100)), (Compare-HarnessLunaExports $f32 (& $write 'coarse-3ch' $coarse 'float32' 48000 3)))
    & $add 'another bit depth, sample rate or channel count is another format and never identical, with the same values too' $true (@($formats | Where-Object { $_.readable -and -not $_.sameFormat -and -not $_.identical }).Count -eq 3)

    $last = Compare-HarnessLunaExports $ref (& $change 'last' ($base.Length - 1) 0.5)
    $first = Compare-HarnessLunaExports $ref (& $change 'first' 0 0.5)
    & $add 'a difference in the very last sample only, or in the very first one only, is found, and where it is' $true (
        -not $last.identical -and $last.maxDiffDb -gt -7 -and $last.firstDiffSec -eq 0.999979 -and -not $first.identical -and $first.firstDiffSec -eq 0)
    $short = Compare-HarnessLunaExports $ref (& $write 'short' $base[0..($base.Length - 3)])
    & $add 'one frame less is another length and not identical, although every sample there is the same' $true ($short.sameFormat -and -not $short.sameLength -and -not $short.identical -and $short.maxDiffDb -eq -400)
    # The writer refuses to write no samples, so a header without data is cut out of a file
    $noData = [byte[]][IO.File]::ReadAllBytes($f32)[0..43]; [Array]::Clear($noData, 40, 4)
    $emptyOne = Join-Path $dir 'empty-1.wav'; $emptyTwo = Join-Path $dir 'empty-2.wav'
    foreach ($p in $emptyOne, $emptyTwo) { [IO.File]::WriteAllBytes($p, $noData) }
    $empty = Compare-HarnessLunaExports $emptyOne $emptyTwo
    & $add 'two exports without a sample are not identical: nothing was compared' $true ($empty.readable -and $empty.sameLength -and -not $empty.identical -and $null -eq $empty.maxDiffDb -and $empty.silentTest)

    $nan = Compare-HarnessLunaExports $ref (& $change 'nan' 5000 ([double]::NaN))
    $nanTwice = Compare-HarnessLunaExports (Join-Path $dir 'nan.wav') (& $change 'nan-2' 5000 ([double]::NaN))
    & $add 'a NaN sample is counted and never identical to a number; the same NaN in both files is identical and still counted' $true (
        -not $nan.identical -and $nan.nonFiniteTest -eq 1 -and $nan.nonFiniteReference -eq 0 -and $nan.maxDiffDb -eq -400 -and $nanTwice.identical -and $nanTwice.nonFiniteReference -eq 1 -and $nanTwice.nonFiniteTest -eq 1)
    $f = Compare-HarnessLunaExports (& $write 'zero' ([double[]](0.5, 0.0))) (& $write 'minus-zero' ([double[]](0.5, -0.0)))
    & $add '0.0 and -0.0 are the same sample' $false ($f.identical -and $f.maxDiffDb -eq -400)

    $at120 = & $write 'at-120' ([double[]](1e-6, 0)) 'float64'; $over120 = & $write 'over-120' ([double[]](1.01e-6, 0)) 'float64'
    $f = Compare-HarnessLunaExports $at120 $over120; $g = Compare-HarnessLunaExports $over120 $at120
    & $add 'a peak of exactly -120 dBFS is silent, one just above is not, in either file' $true ($f.silentReference -and -not $f.silentTest -and -not $g.silentReference -and $g.silentTest)
    $late3 = [double[]]::new($base.Length); [Array]::Copy($base, 0, $late3, 6, $base.Length - 6)
    # Two seconds of silence first, so that the second the lag is looked for in is not the first one; and a click at the very end
    $padded = [double[]]::new(192000) + $base; $paddedLate = [double[]]::new(192006) + $base[0..($base.Length - 7)]
    $endLag = (Compare-HarnessLunaExports (& $write 'padded' $padded) (& $write 'padded-end' ($padded[0..($padded.Length - 2)] + 0.5))).lag
    & $add 'the lag says by how many frames the tested export is late, wherever the sound starts; a difference in the last sample is no lag' $false (
        (Compare-HarnessLunaExports $ref (& $write 'late3' $late3)).lag -eq 3 -and (Compare-HarnessLunaExports (Join-Path $dir 'padded.wav') (& $write 'padded-late' $paddedLate)).lag -eq 3 -and $endLag -eq 0)

    # A skipped head: 0.1 s are 4800 frames, so sample 9599 is the last one skipped and 9600 the first one compared
    $inHead = & $change 'in-head' 9599 0.5
    $f = Compare-HarnessLunaExports $ref $inHead -SkipHeadSec 0.1
    & $add 'a difference in the last skipped frame does not count, and is reported as the difference in the head' $false ($f.identical -and $f.maxDiffDb -eq -400 -and $f.headMaxDiffDb -gt -7.5 -and $f.headMaxDiffDb -lt -4 -and $f.skippedHeadSec -eq 0.1)
    $f = Compare-HarnessLunaExports $ref (& $change 'after-head' 9600 0.5) -SkipHeadSec 0.1
    & $add 'a difference in the first compared frame counts, at its place in the whole file' $true (-not $f.identical -and $f.firstDiffSec -eq 0.1 -and $f.headMaxDiffDb -eq -400)
    & $add 'without a skipped head the same file differs in its head' $true (-not (Compare-HarnessLunaExports $ref $inHead).identical)
    $nanHead = & $change 'nan-head' 10 ([double]::NaN)
    $f = Compare-HarnessLunaExports $ref $nanHead -SkipHeadSec 0.1; $g = Compare-HarnessLunaExports $nanHead $ref -SkipHeadSec 0.1
    & $add 'a NaN in the skipped head is still counted, in either file' $true ($f.identical -and $f.nonFiniteTest -eq 1 -and $f.nonFiniteReference -eq 0 -and $g.nonFiniteReference -eq 1 -and $g.nonFiniteTest -eq 0)
    & $add 'it is told how many of them are in the head: one there, none for a NaN after it or without a head' $true ($f.nonFiniteTestHead -eq 1 -and $nan.nonFiniteTestHead -eq 0 -and (Compare-HarnessLunaExports $ref (& $change 'nan-late' 9600 ([double]::NaN)) -SkipHeadSec 0.1).nonFiniteTestHead -eq 0)
    $f = Compare-HarnessLunaExports $ref $copy -SkipHeadSec 5
    & $add 'a head longer than the file leaves nothing to compare: not identical, and silent' $true (-not $f.identical -and $null -eq $f.maxDiffDb -and $f.silentReference)
    $click = [double[]]::new(9600); $click[0] = 0.5
    $f = Compare-HarnessLunaExports (& $write 'click' $click) (& $write 'click-2' $click) -SkipHeadSec 0.01
    & $add 'a file with sound in the skipped head only is silent where it is compared' $true ($f.silentReference -and $f.silentTest)
    & $add 'a head of less than 0 or more than 5 s is refused' $true ((& $throws { Compare-HarnessLunaExports $ref $copy -SkipHeadSec -1 } '*SkipHeadSec*') -and (& $throws { Compare-HarnessLunaExports $ref $copy -SkipHeadSec 5.1 } '*SkipHeadSec*'))

    # ---- the control
    $control = { param([hashtable]$Set, [double]$Seconds = 2) (Get-HarnessLunaControlVerdict -Facts (New-LunaFacts $Set) -Seconds $Seconds).Status }
    & $add 'control: two identical exports with sound are PASS, and the detail says how long they are' $false ((Get-HarnessLunaControlVerdict -Facts $same -Seconds 1).Status -ceq 'PASS' -and (Get-HarnessLunaControlVerdict -Facts $same -Seconds 1).Detail -clike '*identical, 1 s long, peak*')
    & $add 'control: exports that are not as long as the source are INCOMPLETE, up to 0.05 s more or less are fine' $true ((& $control @{} 2.051) -ceq 'INCOMPLETE' -and (& $control @{} 1.949) -ceq 'INCOMPLETE' -and (& $control @{} 20) -ceq 'INCOMPLETE' -and (& $control @{} 2.049) -ceq 'PASS' -and (& $control @{} 1.951) -ceq 'PASS')
    foreach ($c in @(
            @('one that cannot be read', $gone), @('two that differ', $apart), @('two of different length', $shorter), @('another format', $otherFormat), @('no sample compared', $nothing), @('a silent first one', @{ silentReference = $true }),
            @('a silent second one', @{ silentTest = $true }), @('NaN in the first one', @{ nonFiniteReference = 1 }), @('NaN in the second one', @{ nonFiniteTest = 1 }), @('a skipped head', @{ skippedHeadSec = 0.5 }))) {
        & $add "control: $($c[0]) is INCOMPLETE, never PASS or FAIL" $true ((& $control $c[1]) -ceq 'INCOMPLETE')
    }

    # ---- expect
    $wish = @{ same = [ordered]@{ same = $true }; changed = [ordered]@{ changedAtLeastDb = [long]-40 }; close = [ordered]@{ differenceAtMostDb = [long]-90 } }
    $judge = { param([hashtable]$Set, $Expect) (Get-HarnessLunaExpectVerdict -Facts (New-LunaFacts $Set) -Expect $Expect).Status }
    $each = { param([hashtable]$Set) (& $judge $Set $wish.same), (& $judge $Set $wish.changed), (& $judge $Set $wish.close) -join ' ' }
    & $add 'expect: an identical export is PASS for same and differenceAtMostDb, and FAIL for changedAtLeastDb' $false ((& $each @{}) -ceq 'PASS FAIL PASS')
    & $add 'expect: a difference of -20 dBFS is FAIL for same and differenceAtMostDb, and PASS for changedAtLeastDb' $true ((& $each $apart) -ceq 'FAIL PASS FAIL')
    & $add 'expect: exactly at the limit is met both ways, just beyond it is not' $true (
        (& $judge @{ identical = $false; maxDiffDb = -40.0 } $wish.changed) -ceq 'PASS' -and (& $judge @{ identical = $false; maxDiffDb = -40.000001 } $wish.changed) -ceq 'FAIL' -and
        (& $judge @{ identical = $false; maxDiffDb = -90.0 } $wish.close) -ceq 'PASS' -and (& $judge @{ identical = $false; maxDiffDb = -89.999999 } $wish.close) -ceq 'FAIL')
    $tiny = Compare-HarnessLunaExports (& $write 'tiny-1' ([double[]](0.5, 0)) 'float64') (& $write 'tiny-2' ([double[]](0.5, 1e-16)) 'float64')
    & $add 'expect: at the lowest limit, -300, no difference and one of -320 dBFS are not a change, one of -20 is' $true (
        $tiny.maxDiffDb -lt -319 -and (Get-HarnessLunaExpectVerdict $tiny @{ changedAtLeastDb = -300 }).Status -ceq 'FAIL' -and (& $judge @{} @{ changedAtLeastDb = -300 }) -ceq 'FAIL' -and (& $judge $apart @{ changedAtLeastDb = -300 }) -ceq 'PASS')
    foreach ($c in @(
            @('an export that cannot be read', $gone, 'INCOMPLETE INCOMPLETE INCOMPLETE'), @('another format', $otherFormat, 'INCOMPLETE INCOMPLETE INCOMPLETE'), @('no sample compared', $nothing, 'INCOMPLETE INCOMPLETE INCOMPLETE'),
            @('a skipped head', @{ skippedHeadSec = 0.5 }, 'INCOMPLETE INCOMPLETE INCOMPLETE'), @('a silent control', @{ silentReference = $true; silentTest = $true }, 'INCOMPLETE INCOMPLETE INCOMPLETE'),
            @('NaN in the control', @{ nonFiniteReference = 1; identical = $false }, 'INCOMPLETE INCOMPLETE INCOMPLETE'), @('NaN in the export', ($apart + @{ nonFiniteTest = 1 }), 'FAIL FAIL FAIL'), @('nothing but NaN in the export', ($nothing + @{ nonFiniteTest = 9 }), 'FAIL FAIL FAIL'),
            @('another length', ($shorter + @{ maxDiffDb = -20.0 }), 'FAIL INCOMPLETE FAIL'), @('another length and no difference before the end', $shorter, 'FAIL INCOMPLETE FAIL'))) {
        & $add "expect: $($c[0]) is $($c[2]) for same, changedAtLeastDb, differenceAtMostDb" $true ((& $each $c[1]) -ceq $c[2])
    }
    $mute = $apart + @{ silentTest = $true }
    & $add 'expect: a silent export is FAIL for each of the three, however generous the limit' $true ((& $each $mute) -ceq 'FAIL FAIL FAIL' -and (& $judge $mute @{ differenceAtMostDb = 0 }) -ceq 'FAIL' -and (& $judge $mute @{ changedAtLeastDb = -300; silent = $false }) -ceq 'FAIL')
    & $add 'expect: a silent export is PASS when changedAtLeastDb comes with silent = true and the difference is there' $false ((& $judge $mute @{ changedAtLeastDb = -40; silent = $true }) -ceq 'PASS')
    & $add 'expect: silent = true does not help same or differenceAtMostDb, nor a difference that is too small, and an export with sound does not meet it' $true (
        (& $judge $mute @{ same = $true; silent = $true }) -ceq 'FAIL' -and (& $judge $mute @{ differenceAtMostDb = 0; silent = $true }) -ceq 'FAIL' -and (& $judge $mute @{ changedAtLeastDb = -10; silent = $true }) -ceq 'FAIL' -and (& $judge $apart @{ changedAtLeastDb = -40; silent = $true }) -ceq 'FAIL')
    & $add 'expect: none, two or same = false is refused, not judged' $true (@(@{}, @{ same = $true; changedAtLeastDb = -40 }, @{ same = $false } | Where-Object { $odd = $_; & $throws { & $judge @{} $odd } '*exactly one of*' }).Count -eq 3)
    $v = Get-HarnessLunaExpectVerdict -Facts (New-LunaFacts @{ identical = $false; maxDiffDb = -89.999998; firstDiffSec = 0.25; lag = 3 }) -Expect $wish.close
    & $add 'expect: the detail gives the difference to 6 decimals, where it starts, the lag and the limit' $false ($v.Detail -ceq 'greatest difference -89.999998 dBFS, first at 0.25 s, best fit at lag 3; allowed is at most -90.00 dBFS')

    # ---- repeat
    $repeat = { param([hashtable]$Set) (Get-HarnessLunaRepeatVerdict -Facts (New-LunaFacts $Set)).Status }
    & $add 'repeat: two identical exports are PASS' $false ((& $repeat @{}) -ceq 'PASS')
    foreach ($c in @(@('two that differ', $apart, 'FAIL'), @('two of different length', $shorter, 'FAIL'), @('the same NaN in both', @{ nonFiniteReference = 1; nonFiniteTest = 1 }, 'FAIL'), @('one that cannot be read', $gone, 'INCOMPLETE'),
            @('another format', $otherFormat, 'INCOMPLETE'), @('no sample compared', $nothing, 'INCOMPLETE'), @('a skipped head', @{ skippedHeadSec = 0.5 }, 'INCOMPLETE'))) {
        & $add "repeat: $($c[0]) is $($c[2])" $true ((& $repeat $c[1]) -ceq $c[2])
    }

    # ---- realtime
    $liveVerdict = { param([hashtable[]]$Controls, [hashtable[]]$Runs, [hashtable]$Between, $Offline = @{}, [bool]$Silent = $false)
        Get-HarnessLunaRealtimeVerdict -Controls @($Controls | ForEach-Object { New-LunaFacts $_ }) -Runs @($Runs | ForEach-Object { New-LunaFacts $_ }) -Between (New-LunaFacts $Between) -Offline (($null -eq $Offline) ? $null : (New-LunaFacts $Offline)) -Silent:$Silent }
    $live = { try { (& $liveVerdict @args).Status } catch { "threw: $($_.Exception.Message)" } }
    $ok = @{}
    & $add 'realtime: a first export that equals the offline one is PASS, with one good control and whatever the second does' $false (
        (& $live @($ok, $ok) @($ok, $ok) $ok) -ceq 'PASS' -and (& $live @($apart, $ok) @($ok, $apart) $apart) -ceq 'PASS' -and (& $live @($ok, $gone) @($ok, $gone) $gone) -ceq 'PASS')
    & $add 'realtime: the same difference twice with two good controls is FAIL, also when it is only the length or the same NaN' $true (
        (& $live @($ok, $ok) @($apart, $apart) $ok) -ceq 'FAIL' -and (& $live @($ok, $ok) @($shorter, $shorter) $ok) -ceq 'FAIL' -and (& $live @($ok, $ok) @(@{ identical = $false; nonFiniteTest = 1 }, @{ identical = $false; nonFiniteTest = 1 }) @{ nonFiniteReference = 1; nonFiniteTest = 1 }) -ceq 'FAIL')
    & $add 'realtime: the same difference twice is INCOMPLETE when the two offline exports differ too, or there is only one; a first export that is equal is PASS all the same' $true (
        (& $live @($ok, $ok) @($apart, $apart) $ok $apart) -ceq 'INCOMPLETE' -and (& $live @($ok, $ok) @($apart, $apart) $ok $null) -ceq 'INCOMPLETE' -and (& $live @($ok, $ok) @($ok, $ok) $ok $apart) -ceq 'PASS')
    $quiet = @{ silentReference = $true; silentTest = $true; skippedHeadSec = 0.5; headMaxDiffDb = -0.01 }; $noisy = @{ silentReference = $true; skippedHeadSec = 0.5; identical = $false; maxDiffDb = -20.0 }; $skippedSame = @{ skippedHeadSec = 0.5 }
    & $add 'realtime: silence that equals silence is INCOMPLETE, unless the check says that its export is silent; sound where the offline export is silent is still FAIL' $true (
        (& $live @($ok, $ok) @($quiet, $quiet) $quiet) -ceq 'INCOMPLETE' -and (& $live @($ok, $ok) @($quiet, $quiet) $quiet @{} $true) -ceq 'PASS' -and (& $live @($ok, $ok) @($noisy, $noisy) $skippedSame) -ceq 'FAIL')
    $nanHeadRun = @{ identical = $true; nonFiniteTest = 3; nonFiniteTestHead = 2; skippedHeadSec = 0.5 }
    $v = & $liveVerdict @($ok, $ok) @($nanHeadRun, $nanHeadRun) (@{ nonFiniteReference = 3 } + $nanHeadRun); $w = & $liveVerdict @($ok, $ok) @(@{ identical = $false; nonFiniteTest = 1 }, @{ identical = $false; nonFiniteTest = 1 }) @{ nonFiniteReference = 1; nonFiniteTest = 1 }
    & $add 'realtime: NaN counts in a skipped head too, and the detail says how many there are and where' $true ($v.Status -ceq 'FAIL' -and $v.Detail -clike '*3 NaN or infinite samples, 2 of them in the start that was not compared*' -and $w.Status -ceq 'FAIL' -and $w.Detail -clike '*, 1 NaN or infinite samples')
    $silentOne = @{ silentReference = $true; silentTest = $true }; $nanBoth = @{ nonFiniteReference = 1; nonFiniteTest = 1 }; $skip = @{ skippedHeadSec = 0.5 }
    foreach ($c in @(
            @('no good control, although the first export is equal', @($apart, $apart), @($ok, $ok), $ok), @('two silent controls', @($silentOne, $silentOne), @($ok, $ok), $ok), @('two controls with the same NaN as the offline one', @($nanBoth, $nanBoth), @($ok, $ok), $ok),
            @('the first differs and the second is equal', @($ok, $ok), @($apart, $ok), $apart), @('both differ, and differ from each other', @($ok, $ok), @($apart, $apart), $apart),
            @('the same difference twice with the first control bad', @($apart, $ok), @($apart, $apart), $ok), @('the same difference twice with the second control bad', @($ok, $apart), @($apart, $apart), $ok),
            @('a first export that cannot be read', @($ok, $ok), @($gone, $ok), $gone), @('a second export that cannot be read after a first that differs', @($ok, $ok), @($apart, $gone), $gone), @('another format than the offline one, twice', @($ok, $ok), @($otherFormat, $otherFormat), $ok),
            @('two exports without a sample', @($ok, $ok), @($nothing, $nothing), $nothing), @('NaN in the offline export of the check', @($ok, $ok), @(@{ nonFiniteReference = 1; identical = $false }, @{ nonFiniteReference = 1; identical = $false }), $ok),
            @('a head skipped in the second export only', @($ok, $ok), @($ok, $skip), $ok), @('a head skipped only between the two', @($ok, $ok), @($apart, $apart), $skip), @('a head skipped only for a control', @($skip, $ok), @($apart, $apart), $ok),
            @('one control only', @(, $ok), @($ok, $ok), $ok), @('one export only', @($ok, $ok), @(, $ok), $ok))) {
        & $add "realtime: $($c[0]) is INCOMPLETE" $true ((& $live $c[1] $c[2] $c[3]) -ceq 'INCOMPLETE')
    }
    & $add 'realtime: the detail tells apart a second export that cannot be read, one that is equal, and one that differs in another way' $true (
        (& $liveVerdict @($ok, $ok) @($apart, $gone) $gone).Detail -clike 'the tested export cannot be read*' -and (& $liveVerdict @($ok, $ok) @($apart, $ok) $apart).Detail -clike 'the first realtime export differs*the second does not' -and
        (& $liveVerdict @($ok, $ok) @($apart, $apart) $apart).Detail -clike '*and from each other*')
    $headed = New-LunaFacts @{ skippedHeadSec = 0.5; headMaxDiffDb = -30.0 }; $louder = New-LunaFacts @{ skippedHeadSec = 0.5; headMaxDiffDb = -12.5 }
    $v = Get-HarnessLunaRealtimeVerdict -Controls @($same, $same) -Runs @($headed, $louder) -Between $headed -Offline $same
    & $add 'realtime: a skipped head is allowed, and the detail says how long it was and the greatest difference in it' $false ($v.Status -ceq 'PASS' -and $v.Detail -clike '*; the first 0.5 s were not compared, greatest difference there -12.50 dBFS')

    # ---- counter-examples
    $counter = { param([string]$From, [string]$Name) $into = Join-Path $dir $Name; $null = New-Item -ItemType Directory -Force -Path $into; $two = New-HarnessLunaCounterExamples -Control $From -Into $into
        [pscustomobject]@{ Files = $two; Late = (Compare-HarnessLunaExports $From $two.shifted); Half = (Compare-HarnessLunaExports $From $two.quieter) } }
    $made = & $counter $ref 'counter'
    $lateSamples = (Read-HarnessWav $made.Files.shifted).Samples; $halfSamples = (Read-HarnessWav $made.Files.quieter).Samples
    & $add 'counter-examples: one frame late, a zero in front and the same length; and half of every sample' $false (
        $lateSamples.Length -eq $base.Length -and $lateSamples[0] -eq 0 -and $lateSamples[1] -eq 0 -and $lateSamples[2] -eq $base[0] -and $lateSamples[-1] -eq $base[-3] -and $halfSamples[24000] -eq 0.5 -and $halfSamples[-1] -eq [float](0.5 * $base[-1]))
    $v = Get-HarnessLunaCounterVerdict -Shifted $made.Late -Quieter $made.Half
    & $add 'counter-examples: both are judged as different: PASS' $false ($v.Status -ceq 'PASS' -and $made.Late.lag -eq 1 -and [Math]::Round($made.Half.maxDiffDb, 2) -eq -6.02)
    $m24 = & $counter (& $write 'pcm24' $base[24000..24599] 'pcm24' 44100 1) 'counter-24'
    & $add 'counter-examples: they keep the rate, channels and bit depth of the control' $false ($m24.Late.sameFormat -and $m24.Half.sameFormat -and (Get-HarnessLunaCounterVerdict -Shifted $m24.Late -Quieter $m24.Half).Status -ceq 'PASS')
    # A level that never changes hides a delay: only the zero in front shows it
    $flat = & $counter (& $write 'flat' ([double[]]@(0.5) * 400)) 'counter-flat'
    & $add 'counter-examples: with a constant control the delayed file still differs, at its start' $true ((Get-HarnessLunaCounterVerdict -Shifted $flat.Late -Quieter $flat.Half).Status -ceq 'PASS' -and $flat.Late.firstDiffSec -eq 0 -and $flat.Late.lag -eq 1)
    $still = & $counter (& $write 'still' ([double[]]::new(400))) 'counter-still'
    $counterSays = { param($Late, $Half) (Get-HarnessLunaCounterVerdict -Shifted $Late -Quieter $Half).Status }
    & $add 'counter-examples: a silent control gives two files that do not differ: INCOMPLETE' $true ($still.Late.identical -and (& $counterSays $still.Late $still.Half) -ceq 'INCOMPLETE')
    & $add 'counter-examples: either one not judged as different is INCOMPLETE' $true ((& $counterSays $same $made.Half) -ceq 'INCOMPLETE' -and (& $counterSays $made.Late $same) -ceq 'INCOMPLETE')
    $counterDetail = { param([hashtable]$Late, [hashtable]$Half) (Get-HarnessLunaCounterVerdict -Shifted (New-LunaFacts $Late) -Quieter (New-LunaFacts $Half)).Detail }
    $lateFacts = $apart + @{ lag = 1 }; $halfFacts = @{ identical = $false; maxDiffDb = -12.02 }
    & $add 'counter-examples: different for another reason (no delay found, not half the level) is INCOMPLETE and says so' $true (
        (& $counterDetail $lateFacts $halfFacts) -clike '*are both judged as different' -and (& $counterDetail $apart $halfFacts) -clike '*shifted by one sample is judged as different, but not for that*' -and
        (& $counterDetail $lateFacts @{ identical = $false; maxDiffDb = -11.0 }) -clike '*6 dB quieter is judged as different, but not for that*')
    & $add 'counter-examples: one that only same finds, or that a limit of -300 lets pass, is INCOMPLETE' $true (
        (& $counterDetail ($lateFacts + @{ sameLength = $false }) $halfFacts) -clike '*not judged as different*' -and (& $counterDetail @{ identical = $false; maxDiffDb = -300.0; lag = 1 } $halfFacts) -clike '*not judged as different*')

    # ---- the run
    $run = { param([string[]]$Said) Get-HarnessLunaRunVerdict -Rows @($Said | ForEach-Object { [ordered]@{ id = 'x'; status = $_ } }) }
    $v = & $run 'PASS', 'not asked for', 'PASS'
    & $add 'run: only PASS is PASS, exit 0; what was not asked for is counted on the line and nowhere else' $false ($v.Status -ceq 'PASS' -and $v.ExitCode -eq 0 -and $v.Line -ceq 'LUNA PREVIEW: PASS (2 passed, 0 failed, 0 incomplete, 1 not asked for)')
    $v = & $run 'PASS', 'INCOMPLETE', 'FAIL'
    & $add 'run: a FAIL is FAIL next to anything, exit 1' $true ($v.Status -ceq 'FAIL' -and $v.ExitCode -eq 1 -and $v.Line -clike 'LUNA PREVIEW: FAIL (1 passed, 1 failed, 1 incomplete,*')
    $v = & $run 'PASS', 'INCOMPLETE'
    & $add 'run: an INCOMPLETE among PASS is INCOMPLETE, exit 2' $true ($v.Status -ceq 'INCOMPLETE' -and $v.ExitCode -eq 2)
    & $add 'run: no rows, and only rows that were not asked for, are INCOMPLETE' $true ((Get-HarnessLunaRunVerdict -Rows @()).Status -ceq 'INCOMPLETE' -and (Get-HarnessLunaRunVerdict -Rows $null).ExitCode -eq 2 -and (& $run 'not asked for').ExitCode -eq 2)
    & $add 'run: a row without an outcome, with an unknown one or with one in other letters is INCOMPLETE' $true (@($null, '', 'SKIPPED', 'pass', 'Fail' | Where-Object { (Get-HarnessLunaRunVerdict -Rows @([ordered]@{ status = 'PASS' }, [ordered]@{ status = $_ })).Status -cne 'INCOMPLETE' }).Count -eq 0 -and
        (Get-HarnessLunaRunVerdict -Rows @([ordered]@{ status = 'PASS' }, $null)).Status -ceq 'INCOMPLETE')
    $cases
}

Export-ModuleMember -Function Get-LunaJudgeCases
