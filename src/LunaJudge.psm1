# SPDX-License-Identifier: MIT
#
# Judging for the LUNA preview: exported WAV files in, facts and verdicts out. Nothing here starts, contacts or knows
# LUNA; reading and comparing samples is Wav.psm1.
#   Compare-HarnessLunaExports        two exports -> facts (below)
#   Get-HarnessLunaControlVerdict     the two exports without a plugin: PASS or INCOMPLETE (there is nothing to compare
#                                     with), never FAIL: no plugin was involved
#   Get-HarnessLunaExpectVerdict      the control against the export of a check, by the expect of that check
#   Get-HarnessLunaRepeatVerdict      the two exports of a check against each other
#   Get-HarnessLunaRealtimeVerdict    realtime exports against offline ones
#   New-HarnessLunaCounterExamples    writes the control one sample late and 6 dB quieter; Get-HarnessLunaCounterVerdict
#                                     is PASS when both are judged different, for the right reason
#   Get-HarnessLunaRunVerdict         rows -> outcome, exit code and the last line on screen
# A verdict is { Status; Detail }. FAIL only for a criterion that was checked and not met; whatever could not be read,
# compared or shown is INCOMPLETE. Neither facts nor details hold a path.
#
# The facts of a comparison (Reference first, Test second):
#   readable         both files are finished WAV files; if not, why says which one is not, and nothing below was measured
#   sameFormat       same rate, channel count and encoding (bit depth). sameLength: same number of frames
#   identical        both of these, at least one frame compared, and every compared sample the same. By value: a plugin
#                    that adds 0 turns -0.0 into 0.0, which is the same signal. A NaN only equals the very same NaN
#   maxDiffDb        the greatest sample difference in dBFS, not rounded. -400 is no difference at all: that is below
#                    every limit a configuration can name (-300 to 0), so it never counts as a change. null: no two
#                    samples could be compared
#   firstDiffSec     where the first difference is, from the start of the file. lag: by how many frames Test is late (best
#                    fit within 64, over one second around the first difference), 0 when nothing differs; it only
#                    explains a difference, nothing is ever realigned
#   silentReference, silentTest   the peak of what was compared is not above -120 dBFS (also when there is no sample)
#   skippedHeadSec   the head that was left out of all of the above, and headMaxDiffDb the greatest difference in it;
#                    null when nothing was skipped
#   nonFiniteReference, nonFiniteTest   NaN and infinite samples of the whole file, a skipped head included: they are no
#                    part of maxDiffDb, so nothing else shows them. nonFiniteTestHead: how many of Test are in that head
#   peakReferenceDb, framesReference, framesTest, formatReference, formatTest   for the details
#   secondsReference the length of the whole Reference

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Wav.psm1') -ErrorAction Stop

$script:Inv = [Globalization.CultureInfo]::InvariantCulture
$script:NoLevelDb = -400.0 # what ConvertTo-HarnessLevelDb gives for 0
$script:SilentDb = -120.0  # as notSilent in Wav.psm1
$script:LengthSec = 0.05   # how far the length of an export may be from that of its source: LUNA rounds it to its own grid

function New-LunaVerdict([string]$Status, [string]$Detail) { [pscustomobject]@{ Status = $Status; Detail = $Detail } }

# Up to 6 decimals, so that a level just beyond a limit does not read as the limit itself
function Format-LunaDb([double]$Db) { ($Db -le $script:NoLevelDb) ? 'none' : ($Db.ToString('0.00####', $script:Inv) + ' dBFS') }

# The frames of a file from one on, as a file of its own for the comparison
function Select-LunaFrames($Wav, [long]$From, [long]$Count) {
    if ($From -eq 0 -and $Count -eq $Wav.Frames) { return $Wav }
    $part = [HarnessWavData]::new()
    $part.Rate = $Wav.Rate; $part.Channels = $Wav.Channels; $part.Format = $Wav.Format; $part.Frames = $Count
    $part.Samples = [double[]]::new($Count * $Wav.Channels)
    [Array]::Copy($Wav.Samples, $From * $Wav.Channels, $part.Samples, 0, $part.Samples.LongLength)
    $part
}

function Compare-HarnessLunaExports {
    param([Parameter(Mandatory)][string]$Reference, [Parameter(Mandatory)][string]$Test, [ValidateRange(0.0, 5.0)][double]$SkipHeadSec = 0)
    if ([string]::Equals([IO.Path]::GetFullPath($Reference), [IO.Path]::GetFullPath($Test), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Compare-HarnessLunaExports: a file compared with itself is always identical and shows nothing'
    }
    $Facts = [ordered]@{
        readable = $false; sameFormat = $false; sameLength = $false; identical = $false; maxDiffDb = $null; firstDiffSec = $null
        silentReference = $null; silentTest = $null; headMaxDiffDb = $null; why = ''; lag = $null; skippedHeadSec = $SkipHeadSec
        nonFiniteReference = 0; nonFiniteTest = 0; nonFiniteTestHead = 0; peakReferenceDb = $null; framesReference = $null; framesTest = $null; formatReference = $null; formatTest = $null
        secondsReference = $null
    }
    $side = 'reference'
    try { $wavA = Read-HarnessWav $Reference; $side = 'tested'; $wavB = Read-HarnessWav $Test } catch {
        # The texts of the reader hold no path; any other error could
        $known = $_.Exception.Message -clike 'WAV: *'
        $Facts.why = "the $side export cannot be read" + ($known ? " ($($_.Exception.Message.Substring(5)))" : '')
        return $Facts
    }
    $headA = [Math]::Min([long][Math]::Round($SkipHeadSec * $wavA.Rate), $wavA.Frames)
    $headB = [Math]::Min([long][Math]::Round($SkipHeadSec * $wavB.Rate), $wavB.Frames)
    $restA = Select-LunaFrames $wavA $headA ($wavA.Frames - $headA)
    $restB = Select-LunaFrames $wavB $headB ($wavB.Frames - $headB)
    $rest = [HarnessWav]::Compare($restA, $restB, 0, 0, 0)
    $head = [HarnessWav]::Compare((Select-LunaFrames $wavA 0 $headA), (Select-LunaFrames $wavB 0 $headB), 0, 0, 0)
    $measured = -not [double]::IsNaN($rest.MaxDiff) # NaN: other rate or channel count, no frame, or no finite pair

    $Facts.readable = $true
    $Facts.sameFormat = $rest.Comparable -and $wavA.Format -ceq $wavB.Format
    $Facts.sameLength = $wavA.Frames -eq $wavB.Frames
    $sameValues = $rest.Identical -or ($rest.NonFiniteA + $rest.NonFiniteB -eq 0 -and $rest.MaxDiff -eq 0)
    $Facts.identical = $Facts.sameFormat -and $Facts.sameLength -and $rest.FramesA -gt 0 -and $sameValues
    if ($measured) {
        $Facts.maxDiffDb = ConvertTo-HarnessLevelDb $rest.MaxDiff
        $Facts.lag = 0
    }
    if ($rest.FirstDiff -ge 0) {
        $Facts.firstDiffSec = [Math]::Round(($headA + $rest.FirstDiff) / $wavA.Rate, 6)
        # The search goes over the samples 129 times: one second of them, with the first difference in it, is enough
        $common = [Math]::Min($restA.Frames, $restB.Frames)
        $span = [Math]::Min([long]$wavA.Rate, $common)
        $start = [Math]::Max(0L, [Math]::Min($rest.FirstDiff - 64, $common - $span))
        $Facts.lag = [HarnessWav]::Compare((Select-LunaFrames $restA $start $span), (Select-LunaFrames $restB $start $span), 0, 64, 0).BestLag
    }
    $Facts.peakReferenceDb = ConvertTo-HarnessLevelDb $rest.PeakA
    $Facts.silentReference = $Facts.peakReferenceDb -le $script:SilentDb
    $Facts.silentTest = (ConvertTo-HarnessLevelDb $rest.PeakB) -le $script:SilentDb
    if (-not [double]::IsNaN($head.MaxDiff)) { $Facts.headMaxDiffDb = ConvertTo-HarnessLevelDb $head.MaxDiff }
    $Facts.nonFiniteReference = $rest.NonFiniteA + $head.NonFiniteA
    $Facts.nonFiniteTest = $rest.NonFiniteB + $head.NonFiniteB
    $Facts.nonFiniteTestHead = $head.NonFiniteB
    $Facts.framesReference = $wavA.Frames; $Facts.framesTest = $wavB.Frames
    $Facts.formatReference = "$($wavA.Rate) Hz, $($wavA.Channels) ch, $($wavA.Format)"
    $Facts.formatTest = "$($wavB.Rate) Hz, $($wavB.Channels) ch, $($wavB.Format)"
    $Facts.secondsReference = [Math]::Round($wavA.Frames / $wavA.Rate, 6)
    $Facts
}

# Why two exports show nothing about each other; '' when they do. Whole: a skipped head is such a reason too, because a
# difference in it would go unseen; only the realtime comparison may skip one.
function Get-LunaGap($Facts, [switch]$Whole) {
    if (-not $Facts.readable) { return $Facts.why }
    if (-not $Facts.sameFormat) { return "the formats differ ($($Facts.formatReference) against $($Facts.formatTest))" }
    if ($null -eq $Facts.maxDiffDb) { return 'no sample could be compared' }
    if ($Whole -and $Facts.skippedHeadSec -gt 0) { return 'the start of the exports was not compared' }
    ''
}

function Format-LunaDifference($Facts) {
    $parts = @(
        if (-not $Facts.sameLength) { "the lengths differ ($($Facts.framesReference) against $($Facts.framesTest) frames)" }
        if ($null -ne $Facts.maxDiffDb) { "greatest difference $(Format-LunaDb $Facts.maxDiffDb)" }
        if ($null -ne $Facts.firstDiffSec) { "first at $($Facts.firstDiffSec.ToString('0.######', $script:Inv)) s" }
        if ($Facts.lag) { "best fit at lag $($Facts.lag)" }
        if ($Facts.nonFiniteTest) { "$($Facts.nonFiniteTest) NaN or infinite samples" + ($Facts.nonFiniteTestHead ? ", $($Facts.nonFiniteTestHead) of them in the start that was not compared" : '') })
    $parts -join ', '
}

# Seconds: the length of the source. An export of a part of it would be judged on that part alone, and nobody would know.
function Get-HarnessLunaControlVerdict {
    param([Parameter(Mandatory)]$Facts, [Parameter(Mandatory)][double]$Seconds)
    if ($Facts.nonFiniteReference + $Facts.nonFiniteTest -gt 0) { return New-LunaVerdict 'INCOMPLETE' 'the control holds NaN or infinite samples' }
    $gap = Get-LunaGap $Facts -Whole
    if ($gap) { return New-LunaVerdict 'INCOMPLETE' $gap }
    if ($Facts.silentReference -or $Facts.silentTest) { return New-LunaVerdict 'INCOMPLETE' 'the control is silent' }
    if (-not $Facts.identical) { return New-LunaVerdict 'INCOMPLETE' "two exports without a plugin differ: $(Format-LunaDifference $Facts)" }
    $long = "$($Facts.secondsReference.ToString('0.######', $script:Inv)) s long"
    if ([Math]::Abs($Facts.secondsReference - $Seconds) -gt $script:LengthSec) { return New-LunaVerdict 'INCOMPLETE' "the exports are $long, the source has $($Seconds.ToString('0.######', $script:Inv)) s" }
    New-LunaVerdict 'PASS' "two exports without a plugin are identical, $long, peak $(Format-LunaDb $Facts.peakReferenceDb)"
}

# Expect is the table of the configuration: exactly one of same (true), changedAtLeastDb and differenceAtMostDb, and with
# changedAtLeastDb also silent = true, which says that the export has to be silent. Without that a silent export is
# never PASS: silence is also far from the control, and close to a quiet one.
function Get-HarnessLunaExpectVerdict {
    param([Parameter(Mandatory)]$Facts, [Parameter(Mandatory)][Collections.IDictionary]$Expect)
    $kind = @('same', 'changedAtLeastDb', 'differenceAtMostDb' | Where-Object { $Expect.Contains($_) })
    if ($kind.Count -ne 1 -or ($kind[0] -ceq 'same' -and $Expect['same'] -ne $true)) { throw 'Get-HarnessLunaExpectVerdict: expect holds exactly one of same (true), changedAtLeastDb and differenceAtMostDb' }
    $wantSilent = $kind[0] -ceq 'changedAtLeastDb' -and $Expect.Contains('silent') -and $Expect['silent'] -eq $true
    if ($Facts.nonFiniteReference -gt 0) { return New-LunaVerdict 'INCOMPLETE' 'the control holds NaN or infinite samples' }
    if ($Facts.silentReference) { return New-LunaVerdict 'INCOMPLETE' 'the control is silent' }
    if ($Facts.nonFiniteTest -gt 0) { return New-LunaVerdict 'FAIL' "the export holds $($Facts.nonFiniteTest) NaN or infinite samples" }
    $gap = Get-LunaGap $Facts -Whole
    if ($gap) { return New-LunaVerdict 'INCOMPLETE' $gap }
    if ($Facts.silentTest -and -not $wantSilent) { return New-LunaVerdict 'FAIL' 'the export is silent, the control is not' }
    if ($wantSilent -and -not $Facts.silentTest) { return New-LunaVerdict 'FAIL' 'the export is not silent, and silent says it has to be' }
    $found = Format-LunaDifference $Facts
    if ($kind[0] -ceq 'same') {
        if ($Facts.identical) { return New-LunaVerdict 'PASS' 'identical to the control' }
        return New-LunaVerdict 'FAIL' "not identical to the control: $found"
    }
    $limit = [double]$Expect[$kind[0]]
    if ($kind[0] -ceq 'differenceAtMostDb') {
        $met = $Facts.sameLength -and $Facts.maxDiffDb -le $limit
        return New-LunaVerdict ($met ? 'PASS' : 'FAIL') "$found; allowed is at most $(Format-LunaDb $limit)"
    }
    # The export has the length of the source, as the control has, whatever the plugin does. One that has not is another
    # stretch of audio, and what differs there says nothing about the plugin
    if (-not $Facts.sameLength) { return New-LunaVerdict 'INCOMPLETE' $found }
    New-LunaVerdict (($Facts.maxDiffDb -ge $limit) ? 'PASS' : 'FAIL') "$found; expected is at least $(Format-LunaDb $limit)"
}

function Get-HarnessLunaRepeatVerdict {
    param([Parameter(Mandatory)]$Facts)
    if ($Facts.nonFiniteReference + $Facts.nonFiniteTest -gt 0) { return New-LunaVerdict 'FAIL' 'an export holds NaN or infinite samples' }
    $gap = Get-LunaGap $Facts -Whole
    if ($gap) { return New-LunaVerdict 'INCOMPLETE' $gap }
    if (-not $Facts.identical) { return New-LunaVerdict 'FAIL' "two exports with the same plugins differ: $(Format-LunaDifference $Facts)" }
    New-LunaVerdict 'PASS' 'two exports with the same plugins are identical'
}

# Controls: the offline control against each of the two realtime exports without a plugin. Runs: the offline export of
# the check against each of its two realtime exports, in the order they were made. Between: those two against each other.
# LUNA's realtime export drops out by itself now and then, also without any plugin, so FAIL needs everything at once: the
# same difference twice, both controls good, and an offline export that is the same every time. Offline: the two offline
# exports of the check against each other, $null when there are not two. Silent: the check says that its export is silent.
function Get-HarnessLunaRealtimeVerdict {
    param([Parameter(Mandatory)][object[]]$Controls, [Parameter(Mandatory)][object[]]$Runs, [Parameter(Mandatory)]$Between, [Parameter(Mandatory)][AllowNull()]$Offline, [switch]$Silent)
    if ($Controls.Count -ne 2 -or $Runs.Count -ne 2) { return New-LunaVerdict 'INCOMPLETE' 'two realtime exports without a plugin and two with it are needed' }
    $equal = { param($Pair) $Pair.identical -and $Pair.nonFiniteReference + $Pair.nonFiniteTest -eq 0 }
    $skipped = $Runs[0].skippedHeadSec
    # A head skipped in only one of the comparisons would hide there what another one shows
    if ($Runs[1].skippedHeadSec -ne $skipped -or $Between.skippedHeadSec -ne $skipped -or @($Controls | Where-Object { $_.skippedHeadSec -gt $skipped }).Count) {
        return New-LunaVerdict 'INCOMPLETE' 'the realtime exports were not all compared from the same point on'
    }
    $note = ''
    if ($skipped -gt 0) {
        $inHead = @($Runs | ForEach-Object { $_.headMaxDiffDb } | Where-Object { $null -ne $_ } | Sort-Object -Descending)
        $note = "; the first $($skipped.ToString($script:Inv)) s were not compared, greatest difference there $($inHead.Count ? (Format-LunaDb $inHead[0]) : 'not known')"
    }
    $good = @($Controls | Where-Object { (& $equal $_) -and -not $_.silentReference }).Count
    if ($good -eq 0) { return New-LunaVerdict 'INCOMPLETE' "neither realtime export without a plugin equals the offline one$note" }
    if (& $equal $Runs[0]) {
        if ($Runs[0].silentReference -and -not $Silent) { return New-LunaVerdict 'INCOMPLETE' "the realtime export equals the offline one, but what was compared is silent in both$note" }
        return New-LunaVerdict 'PASS' "the realtime export equals the offline one$note"
    }
    if ($Runs[0].nonFiniteReference -gt 0) { return New-LunaVerdict 'INCOMPLETE' "the offline export holds NaN or infinite samples$note" }
    foreach ($compared in @($Runs) + $Between) {
        $gap = Get-LunaGap $compared
        if ($gap) { return New-LunaVerdict 'INCOMPLETE' "$gap$note" }
    }
    $found = Format-LunaDifference $Runs[0]
    if (& $equal $Runs[1]) { return New-LunaVerdict 'INCOMPLETE' "the first realtime export differs from the offline one ($found), the second does not$note" }
    if (-not $Between.identical) { return New-LunaVerdict 'INCOMPLETE' "both realtime exports differ from the offline one, and from each other ($found)$note" }
    if ($good -lt 2) { return New-LunaVerdict 'INCOMPLETE' "both realtime exports differ from the offline one in the same way ($found), but so does one without a plugin$note" }
    if ($null -eq $Offline -or -not (& $equal $Offline)) { return New-LunaVerdict 'INCOMPLETE' "both realtime exports differ from the offline one in the same way ($found), but it is not known that the offline one is the same every time$note" }
    New-LunaVerdict 'FAIL' "both realtime exports differ from the offline one in the same way: $found$note"
}

# The control, one sample late (a zero in front, the last frame dropped) and at half its level, in the format it has.
# Returns the two paths; Into has to exist.
function New-HarnessLunaCounterExamples {
    param([Parameter(Mandatory)][string]$Control, [Parameter(Mandatory)][string]$Into)
    $source = Read-HarnessWav $Control
    $late = [double[]]::new($source.Samples.Length)
    [Array]::Copy($source.Samples, 0, $late, $source.Channels, $late.Length - $source.Channels)
    $half = [double[]]::new($late.Length)
    for ($i = 0; $i -lt $half.Length; $i++) { $half[$i] = 0.5 * $source.Samples[$i] }
    $made = [ordered]@{ shifted = (Join-Path $Into 'counter-shifted.wav'); quieter = (Join-Path $Into 'counter-quieter.wav') }
    Write-HarnessWav -Path $made.shifted -Rate $source.Rate -Channels $source.Channels -Format $source.Format -Extensible:$source.Extensible -Samples $late
    Write-HarnessWav -Path $made.quieter -Rate $source.Rate -Channels $source.Channels -Format $source.Format -Extensible:$source.Extensible -Samples $half
    $made
}

# Shifted, Quieter: the facts of the control against each file. All three expectations a check can have judge them, at the
# lowest limit there is, and what was measured has to be what was done to the file: one frame late, and a difference of
# half the peak (within 0.5 dB, for the rounding of a quiet integer file).
function Get-HarnessLunaCounterVerdict {
    param([Parameter(Mandatory)]$Shifted, [Parameter(Mandatory)]$Quieter)
    $asMade = [ordered]@{
        'shifted by one sample' = @($Shifted, ($Shifted.lag -eq 1))
        '6 dB quieter' = @($Quieter, ($null -ne $Quieter.maxDiffDb -and [Math]::Abs($Quieter.maxDiffDb - $Quieter.peakReferenceDb - 20 * [Math]::Log10(0.5)) -lt 0.5))
    }
    foreach ($name in $asMade.get_Keys()) {
        $one, $rightReason = $asMade[$name]
        $said = foreach ($wish in @{ same = $true }, @{ changedAtLeastDb = -300 }, @{ differenceAtMostDb = -300 }) { (Get-HarnessLunaExpectVerdict -Facts $one -Expect $wish).Status }
        if (($said -join ' ') -cne 'FAIL PASS FAIL') { return New-LunaVerdict 'INCOMPLETE' "the control $name is not judged as different, so no verdict of this run can be trusted" }
        if (-not $rightReason) { return New-LunaVerdict 'INCOMPLETE' "the control $name is judged as different, but not for that ($(Format-LunaDifference $one))" }
    }
    New-LunaVerdict 'PASS' 'the control shifted by one sample and 6 dB quieter are both judged as different'
}

# Rows are anything with a status. 'not asked for' is counted on the line and left out of the verdict; a status that is
# no outcome of a row (SKIPPED too: only a whole run is skipped, and then it has no rows) counts as INCOMPLETE.
function Get-HarnessLunaRunVerdict {
    param([AllowNull()][AllowEmptyCollection()][object[]]$Rows)
    $counts = [ordered]@{ PASS = 0; FAIL = 0; INCOMPLETE = 0; 'not asked for' = 0 }
    foreach ($row in $Rows) { $counts[($counts.get_Keys() -ccontains ${row}?.status) ? $row.status : 'INCOMPLETE']++ }
    $verdict = $counts['FAIL'] ? 'FAIL' : ($counts['INCOMPLETE'] -or -not $counts['PASS']) ? 'INCOMPLETE' : 'PASS'
    [pscustomobject]@{
        Status = $verdict; ExitCode = @{ PASS = 0; FAIL = 1; INCOMPLETE = 2 }[$verdict]
        Line = "LUNA PREVIEW: $verdict ($($counts['PASS']) passed, $($counts['FAIL']) failed, $($counts['INCOMPLETE']) incomplete, $($counts['not asked for']) not asked for)"
    }
}

Export-ModuleMember -Function Compare-HarnessLunaExports, Get-HarnessLunaControlVerdict, Get-HarnessLunaExpectVerdict, Get-HarnessLunaRepeatVerdict, Get-HarnessLunaRealtimeVerdict,
    New-HarnessLunaCounterExamples, Get-HarnessLunaCounterVerdict, Get-HarnessLunaRunVerdict
