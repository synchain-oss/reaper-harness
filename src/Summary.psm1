# SPDX-License-Identifier: MIT
#
# The acceptance report (report.ps1): a short Markdown reading of one result file, with the screenshots that changed against
# a baseline kept on this machine. It reads the result file and the images beside it, never starts REAPER and never touches
# the private configuration directory; it writes only -Out and the baseline root. The full detail stays in the result file.
#   Read-HarnessSummaryResult       the result file, checked: a result of this tool, schema 1, not a listing
#   Get-HarnessSummaryEntries       (pure) one entry per id over the rounds (worst status, the problem of the first row that has
#                                   it, the rounds that were not PASS), the ids with no row, a line per round whose checks failed
#   Get-HarnessSummaryVerdict       (pure) the verdict shown and the exit code: the worst of the result's verdict, every entry
#                                   and a failed baseline update
#   Format-HarnessSummary           (pure) the report lines, never more than -MaxLines
#   Read-HarnessSummaryImage, Compare-HarnessSummaryImages
#                                   a PNG decoded to BGRA (the C# below, no System.Drawing), two images compared pixel by pixel
#   Get-HarnessSummaryShots         every shot of the result, checked against the file, the baseline and, between rounds, round 1
#   Resolve-HarnessSummaryBaseline  the guards on the baseline root, and the generation its current.txt names
#   Update-HarnessSummaryBaseline   a new generation from round 1, with the ids this run did not pick carried over
#   ConvertTo-HarnessSummaryOptions, Invoke-HarnessSummary   what report.ps1 does: options checked, report written, exit code

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Guard.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Json.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Config.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Capture.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Scenarios.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Suite.psm1') -ErrorAction Stop

$script:Dot = [string][char]0x00B7
$script:Ellipsis = [string][char]0x2026
# A name that goes into a path of the baseline: no separator, no dot or blank at its end, not a device name of Windows
$script:NamePart = '\A[0-9A-Za-z](?:[0-9A-Za-z._-]{0,126}[0-9A-Za-z_-])?\z'
$script:DeviceName = '(?i)\A(?:con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|\z)'
$script:ShotPattern = '\Arenders/[0-9A-Za-z][0-9A-Za-z._-]*/run[0-9]{1,4}/[0-9A-Za-z][0-9A-Za-z._-]*\.shots/([0-9A-Za-z](?:[0-9A-Za-z._-]{0,126}[0-9A-Za-z_-])?)\z'
$script:GenerationName = '\A[0-9A-Za-z][0-9A-Za-z._-]{0,79}\z'
$script:MaxFileBytes = 64MB # the harness moves no larger image into its results either

function Get-SummaryField($Holder, [string]$Name) { if ($Holder -is [Collections.IDictionary] -and $Holder.Contains($Name)) { , $Holder[$Name] } else { $null } }
# The elements of a JSON array, nothing for anything else. Call it as @(Get-SummaryList ...): a single element must stay one
function Get-SummaryList($Value) { if ($Value -is [Collections.IList]) { $Value } }
function Get-SummaryStatus($Claim) { if ($Claim -is [string] -and $Claim -cmatch '\A(?:PASS|FAIL|INCOMPLETE)\z') { $Claim } else { 'INCOMPLETE' } }
function Stop-SummaryRefuse([string]$Cause) { throw [System.InvalidOperationException]::new("REFUSED: $Cause") }
# The attributes of a path, $null when it is not there; any other failure is thrown (what cannot be looked at is not proven)
function Get-SummaryAttributes([string]$Path) {
    try { [IO.File]::GetAttributes($Path) } catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { $null }
}

# Text of the result as one line of the report: escape sequences and every other control character gone (a line break is a
# blank), then paths masked again. Mask a value on its own before composing a line with more text after it: a path takes the
# rest of its line.
function Clear-SummaryText($Text) {
    $plain = ([string]$Text) -replace '\x1B\[[0-?]*[ -/]*[@-~]|\x1B\][^\x07\x1B\r\n]*(?:\x07|\x1B\\)?|\x1B[@-_]', ''
    $masked = foreach ($line in ($plain -split '[\r\n]+')) {
        Hide-HarnessPaths ($line -replace '\t+', ' ' -replace '[\x00-\x1F\x7F-\x9F]', '')
    }
    ($masked -join ' ').Trim()
}
function Limit-SummaryText([string]$Text, [int]$Max = 300) {
    if ($Text.Length -le $Max) { return $Text }
    $end = $Max - 1
    if ([char]::IsHighSurrogate($Text[$end - 1])) { $end-- }
    $Text.Substring(0, $end) + $script:Ellipsis
}

# ---- the result file ----
function Read-HarnessSummaryResult([string]$Path) {
    # Check both parents before opening the file. A locked result can still be proven outside the default directory.
    $parent = [IO.Path]::GetDirectoryName($Path)
    if ($parent) { Assert-SummaryResultParent $parent '-Result' }
    if (Test-HarnessUnder $Path (Get-HarnessDefaultCfgDir)) { Stop-SummaryRefuse '-Result is in the default REAPER resource directory' }
    $real = Resolve-HarnessRealPath $Path
    $realParent = [IO.Path]::GetDirectoryName($real)
    if ($realParent -and -not [string]::Equals($parent, $realParent, [StringComparison]::Ordinal)) { Assert-SummaryResultParent $realParent '-Result' }
    if (Test-HarnessUnder $real (Resolve-HarnessRealPath (Get-HarnessDefaultCfgDir))) { Stop-SummaryRefuse '-Result points into the default REAPER resource directory' }
    $file = Get-Item -LiteralPath $Path -ErrorAction SilentlyContinue
    if ($null -eq $file -or $file.PSIsContainer) { Stop-Usage '-Result must be an existing file' }
    if ($file.Length -gt $script:MaxFileBytes) { Stop-Usage '-Result is larger than 64 MiB' }
    $bytes = [IO.File]::ReadAllBytes($file.FullName) # a file that cannot be read is no usage error: the report stops, exit 2
    $data = try { ConvertFrom-HarnessJson ([Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimStart([char]0xFEFF)) }
    catch { Stop-Usage "-Result is not valid JSON: $(Clear-SummaryText $_.Exception.Message)" }
    if ($data -isnot [Collections.IDictionary] -or $data['tool'] -isnot [string] -or -not [string]::Equals($data['tool'], 'reaper-harness', [StringComparison]::Ordinal) -or $data['schema'] -isnot [long] -or $data['schema'] -ne 1) {
        Stop-Usage '-Result is not a result file of reaper-harness (tool and schema 1)'
    }
    if ($null -ne $data['listing']) { Stop-Usage '-Result is a listing: a listing has no scenarios to report' }
    $shaped = $true
    foreach ($oneRun in @(Get-SummaryList $data['runs'])) {
        if ($oneRun -isnot [Collections.IDictionary] -or $oneRun['scenarios'] -isnot [Collections.IList]) { $shaped = $false; continue }
        foreach ($item in $oneRun['scenarios']) { if ($item -isnot [Collections.IDictionary] -or $item['id'] -isnot [string] -or -not $item['id']) { $shaped = $false } }
    }
    if (-not $shaped) { Stop-Usage '-Result has no readable runs: a round or a row is not what a result file holds' }
    $data
}

# ---- one entry per id ----
# The problem of a row that was not PASS: what its states say, then what the row says itself, else its detail
function Get-SummaryProblem($RowData) {
    $facts = Get-SummaryField $RowData 'facts'
    $said = @(
        foreach ($state in @(Get-SummaryList (Get-SummaryField $facts 'states'))) {
            foreach ($problem in @(Get-SummaryList (Get-SummaryField $state 'problems'))) { if ($problem -is [string] -and $problem) { "$(Clear-SummaryText (Get-SummaryField $state 'name')): $(Clear-SummaryText $problem)" } }
        }
        foreach ($problem in @(Get-SummaryList (Get-SummaryField $facts 'problems'))) { if ($problem -is [string] -and $problem) { Clear-SummaryText $problem } }
    )
    if (-not $said.Count) { $said = @(Clear-SummaryText (Get-SummaryField $RowData 'detail')) }
    $said -join '; '
}

# A round whose own checks are not PASS: the module check, the default resource directory, processes left, stillRunning and
# stoppedBecause. What is missing or malformed in the result is no proof, so it reads INCOMPLETE. Nothing for a round that passed.
function Get-SummaryRoundProblem($RunData, [int]$Index) {
    $mods = Get-SummaryField $RunData 'moduleCheck'; $dir = Get-SummaryField $RunData 'defaultCfgDir'
    $left = Get-SummaryField $RunData 'reaperProcessesLeft'; $still = Get-SummaryField $RunData 'stillRunning'; $why = Get-SummaryField $RunData 'stoppedBecause'
    $changedList = Get-SummaryField $dir 'changed'; $unreadList = Get-SummaryField $dir 'unreadable'
    $changed = @(Get-SummaryList $changedList); $unread = @(Get-SummaryList $unreadList)
    $modWord = Get-SummaryStatus (Get-SummaryField $mods 'status')
    $validLeft = $left -is [long] -and $left -ge 0
    $unproven = $mods -isnot [Collections.IDictionary] -or $changedList -isnot [Collections.IList] -or $unreadList -isnot [Collections.IList] -or -not $validLeft -or $still -isnot [bool] -or ($null -ne $why -and $why -isnot [string])
    $stopped = $why -is [string] -and $why
    # The suite reports the still-running PID separately. Only additional processes make this a FAIL.
    $residual = $validLeft ? [Math]::Max(0L, $left - [int]($still -is [bool] -and $still)) : 0L
    $word = Get-HarnessRunVerdict -RowStatuses @($modWord) -CfgChanged ($changed.Count -gt 0) -CfgUnreadable ($unproven -or $unread.Count -gt 0) -Residual ([int][Math]::Min($residual, [int]::MaxValue)) -StillRunning ($still -isnot [bool] -or $still)
    if ([string]::Equals($word, 'PASS', [StringComparison]::Ordinal)) {
        if (-not $stopped) { return }
        $word = 'INCOMPLETE'
    }
    $parts = @(
        if (-not [string]::Equals($modWord, 'PASS', [StringComparison]::Ordinal)) { "module check ${modWord}: $(Clear-SummaryText (Get-SummaryField $mods 'detail'))" }
        if ($changed.Count) { 'the default resource directory changed: ' + (@($changed | ForEach-Object { Clear-SummaryText $_ }) -join ', ') }
        if ($unread.Count) { 'the default resource directory could not be listed in full: ' + (@($unread | ForEach-Object { Clear-SummaryText $_ }) -join ', ') }
        if ($left -is [long] -and $left -gt 0) { "$left REAPER process(es) of this round left" }
        if ($still -is [bool] -and $still) { 'a REAPER of this round could not be ended' }
        if ($unproven) { 'the checks of this round are missing or unreadable in the result' }
        if ($stopped) { "no further round: $(Clear-SummaryText $why)" }
    )
    [pscustomobject]@{ Status = $word; Line = "- round $Index ${word}: $($parts -join '; ')" }
}

# Expect: ids to look for besides selection.scenarios. Each needs a row in every round, 1 to selection.repeat (without a
# selection: the runs present); one that has none is INCOMPLETE. Picked: the ids this run picked, for the baseline update.
function Get-HarnessSummaryEntries {
    param([Parameter(Mandatory)]$Result, [string[]]$Expect = @())
    $runList = @(Get-SummaryList (Get-SummaryField $Result 'runs'))
    $sel = Get-SummaryField $Result 'selection'
    $chosen = $null; $rounds = [Math]::Max(1, $runList.Count)
    $evidence = [Collections.Generic.List[string]]::new()
    if (-not $runList.Count) { $evidence.Add('- the result has no round') }
    if ($Result.Contains('selection')) {
        $named = Get-SummaryField $sel 'scenarios'
        $again = Get-SummaryField $sel 'repeat'
        if ($named -isnot [Collections.IList] -or @($named | Where-Object { $_ -isnot [string] }).Count -or $again -isnot [long] -or $again -lt 1) {
            $evidence.Add('- selection in the result is malformed')
        } else {
            $chosen = @($named)
            $rounds = [Math]::Max($rounds, [int][Math]::Min($again, 1000))
        }
        if ($again -is [long] -and $again -gt 1000) { $evidence.Add('- rounds above 1000 were not checked') }
    }
    $indices = [Collections.Generic.HashSet[long]]::new()
    $brokenIndex = $false
    $rowsOf = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::Ordinal)
    $toolKinds = Get-HarnessRowKinds
    $order = [Collections.Generic.List[string]]::new()
    for ($k = 1; $k -le $runList.Count; $k++) {
        $claimIndex = Get-SummaryField $runList[$k - 1] 'index'
        if ($claimIndex -isnot [long] -or $claimIndex -lt 1 -or $claimIndex -gt $runList.Count -or -not $indices.Add($claimIndex)) { $brokenIndex = $true }
        foreach ($row in @(Get-SummaryList (Get-SummaryField $runList[$k - 1] 'scenarios'))) {
            $kind = Get-SummaryField $row 'kind'
            $aux = $kind -is [string] -and $kind -cin $toolKinds # learning, a round's own error, the listings: no scenario has these kinds
            $groupKey = $aux ? "aux:$($row['id'])" : [string]$row['id']
            if (-not $rowsOf.ContainsKey($groupKey)) { $rowsOf[$groupKey] = [Collections.Generic.List[object]]::new(); $order.Add($groupKey) }
            $rowsOf[$groupKey].Add([pscustomobject]@{ Round = $k; Status = (Get-SummaryStatus (Get-SummaryField $row 'status')); Data = $row; Missing = $false; Aux = $aux })
        }
    }
    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($wanted in (@($chosen) + @($Expect))) {
        if (-not $wanted -or -not $seenIds.Add($wanted)) { continue }
        if (-not $rowsOf.ContainsKey($wanted)) { $rowsOf[$wanted] = [Collections.Generic.List[object]]::new(); $order.Add($wanted) }
        for ($k = 1; $k -le $rounds; $k++) {
            if (-not @($rowsOf[$wanted] | Where-Object { $_.Round -eq $k }).Count) { $rowsOf[$wanted].Add([pscustomobject]@{ Round = $k; Status = 'INCOMPLETE'; Data = $null; Missing = $true; Aux = $false }) }
        }
    }
    $entries = @(foreach ($groupKey in $order) {
            $rows = @($rowsOf[$groupKey] | Sort-Object Round -Stable)
            $worst = Get-HarnessWorstStatus @($rows | ForEach-Object { $_.Status })
            $aux = $rows[0].Aux
            $label = Clear-SummaryText ($aux ? $groupKey.Substring(4) : $groupKey)
            $line = $null
            $passed = [string]::Equals($worst, 'PASS', [StringComparison]::Ordinal)
            if (-not $passed) {
                $lead = @($rows | Where-Object { [string]::Equals($_.Status, $worst, [StringComparison]::Ordinal) })[0]
                $late = @($rows | Where-Object { -not [string]::Equals($_.Status, 'PASS', [StringComparison]::Ordinal) } | ForEach-Object { $_.Round } | Sort-Object -Unique)
                $note = $rounds -gt 1 ? " (run$($late.Count -gt 1 ? 's' : '') $($late -join ', ') of $rounds)" : ''
                $line = "- $label ${worst}${note}: $($lead.Missing ? "no result row (run $($lead.Round))" : (Get-SummaryProblem $lead.Data))"
            }
            [pscustomobject]@{ Id = $label; Status = $worst; Counted = (-not $aux -or -not $passed); Scenario = (-not $aux -and @($rows | Where-Object { -not $_.Missing }).Count -gt 0); Line = $line }
        })
    if ($brokenIndex) { $evidence.Add('- round numbering in the result is broken') }
    $roundList = @(
        foreach ($line in $evidence) { [pscustomobject]@{ Status = 'INCOMPLETE'; Line = $line } }
        for ($k = 1; $k -le $runList.Count; $k++) { Get-SummaryRoundProblem $runList[$k - 1] $k }
    )
    $pickedIds = $null -ne $chosen ? $chosen : @($order | Where-Object { -not $rowsOf[$_][0].Aux -and -not $rowsOf[$_][0].Missing })
    [pscustomobject]@{ Entries = $entries; RoundProblems = $roundList; Rounds = $rounds; Picked = @($pickedIds) }
}

# The verdict the report shows and the exit code. FAIL wins over INCOMPLETE, as in Get-HarnessWorstStatus. The result's own
# verdict counts, so does every status of the report and a failed baseline update. A skipped run stays SKIPPED and
# exits 3 unless something failed. A skipped scenario counts as INCOMPLETE.
function Get-HarnessSummaryVerdict {
    param([string]$Verdict, [string[]]$Statuses = @(), [bool]$BaselineFailed = $false)
    $own = ($Verdict -cmatch '\A(?:PASS|FAIL|SKIPPED)\z') ? $Verdict : 'INCOMPLETE'
    $worst = Get-HarnessWorstStatus (@($own) + @($Statuses | ForEach-Object { Get-SummaryStatus $_ }) + @(if ($BaselineFailed) { 'INCOMPLETE' }))
    $shown = ([string]::Equals($own, 'SKIPPED', [StringComparison]::Ordinal) -and -not [string]::Equals($worst, 'FAIL', [StringComparison]::Ordinal)) ? 'SKIPPED' : $worst
    [pscustomobject]@{ Verdict = $shown; ExitCode = @{ PASS = 0; FAIL = 1; INCOMPLETE = 2; SKIPPED = 3 }[$shown] }
}

# ---- the report ----
# Shots: Header (the screenshots line) and Lines (the section). Update: the result of Update-HarnessSummaryBaseline, or $null.
# Held: why an asked-for update was not made (the report did not pass), or empty.
# The header comes first; the lines left go to the sections one at a time in turn, after two lines (blank, heading) for each
# section that has any. A section the cap leaves no room for at all is left out; the header still counts what it holds.
function Format-HarnessSummary {
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)]$Reduced, [Parameter(Mandatory)]$Verdict, [Parameter(Mandatory)]$Shots, $Update = $null, [string]$Held = '', [string]$ResultName = '', [int]$MaxLines = 40)
    $field = { param($Which) Clear-SummaryText (Get-SummaryField $Result $Which) }
    $counted = @($Reduced.Entries | Where-Object { $_.Counted })
    $tally = { param($Bucket) @($counted | Where-Object { [string]::Equals($_.Status, $Bucket, [StringComparison]::Ordinal) }).Count }
    $runList = @(Get-SummaryList (Get-SummaryField $Result 'runs'))
    $seconds = 0.0
    foreach ($oneRun in $runList) { $spent = Get-SummaryField $oneRun 'seconds'; if ($spent -is [long] -or $spent -is [double]) { $seconds += $spent } }
    $launches = Get-SummaryField $Result 'launches'
    $commit = Get-SummaryField $Result 'toolCommit'
    $sel = Get-SummaryField $Result 'selection'
    $head = [Collections.Generic.List[string]]::new()
    $head.Add("# reaper-harness $($Verdict.Verdict) $script:Dot $(& $field 'config') $script:Dot build $(& $field 'buildLabel')")
    $head.Add("- scenarios: $(& $tally 'PASS') PASS, $(& $tally 'FAIL') FAIL, $(& $tally 'INCOMPLETE') INCOMPLETE $script:Dot $($runList.Count) round$($runList.Count -eq 1 ? '' : 's') $script:Dot $($seconds.ToString('0.#', [Globalization.CultureInfo]::InvariantCulture)) s $script:Dot REAPER started $($launches -is [long] ? $launches : '?') times")
    $claimed = Get-SummaryField $Result 'verdict'
    if ($claimed -is [string] -and [string]::Equals($claimed, 'SKIPPED', [StringComparison]::Ordinal)) {
        $head.Add("- skipped: $(@(Get-SummaryList (Get-SummaryField $Result 'skipReasons') | ForEach-Object { Clear-SummaryText $_ }) -join '; ')")
    }
    $problem = Get-SummaryField $Result 'error'
    if ($problem -is [string] -and $problem) { $head.Add("- stopped on an unexpected error: $(Clear-SummaryText $problem)") }
    elseif ($null -ne $problem -and $problem -isnot [string]) { $head.Add('- error: (not readable)') }
    $head.Add("- tool $(& $field 'toolVersion') $($commit -is [string] -and $commit -cmatch '\A[0-9a-f]{12,64}\z' ? $commit.Substring(0, 12) : 'unknown commit') $script:Dot started $(& $field 'startedUtc') $script:Dot $(Clear-SummaryText $ResultName)")
    if ($sel -is [Collections.IDictionary]) {
        $only = Get-SummaryField $sel 'only'; $tags = @(Get-SummaryList (Get-SummaryField $sel 'tags')); $rerun = Get-SummaryField $sel 'rerun'
        $picks = @(
            if ($only -is [string] -and $only) { "-Only $(Clear-SummaryText $only)" }
            if ($tags.Count) { "-Tags $(@($tags | ForEach-Object { Clear-SummaryText $_ }) -join ',')" }
            if ($rerun -is [string] -and [string]::Equals($rerun, 'failed', [StringComparison]::Ordinal)) { 'rerun of the scenarios that failed last time' }
        )
        if ($picks.Count) { $head.Add("- picked: $($picks -join " $script:Dot ")") }
    }
    $head.Add("- screenshots: $($Shots.Header)")
    if ($Held) { $head.Add("- baseline not updated: $Held") }
    elseif ($Update) { $head.Add($Update.Ok ? "- baseline updated: $($Update.Generation)" : "- baseline update FAILED: $($Update.Reason)") }
    $unfit = @(foreach ($level in 'FAIL', 'INCOMPLETE') {
            $Reduced.RoundProblems | Where-Object { [string]::Equals($_.Status, $level, [StringComparison]::Ordinal) } | ForEach-Object { $_.Line }
            $Reduced.Entries | Where-Object { [string]::Equals($_.Status, $level, [StringComparison]::Ordinal) } | ForEach-Object { $_.Line }
        })
    $sections = @(
        [pscustomobject]@{ Heading = 'Not passed'; Lines = $unfit; Tail = 'in the result file'; Take = 0 }
        [pscustomobject]@{ Heading = 'Screenshots to look at'; Lines = @($Shots.Lines); Tail = 'not shown'; Take = 0 }
    ) | Where-Object { $_.Lines.Count }
    $room = $MaxLines - $head.Count
    $shown = @(foreach ($section in $sections) { if ($room -ge 2) { $room -= 2; $section } })
    for ($more = $true; $room -gt 0 -and $more;) {
        $more = $false
        foreach ($section in $shown) { if ($room -gt 0 -and $section.Take -lt $section.Lines.Count) { $section.Take++; $room--; $more = $true } }
    }
    $out = [Collections.Generic.List[string]]::new($head)
    foreach ($section in $shown) {
        $cut = $section.Lines.Count - $section.Take
        $out.Add(''); $out.Add("## $($section.Heading) ($($section.Lines.Count))$($cut ? " ($cut more $($section.Tail))" : '')")
        foreach ($line in @($section.Lines | Select-Object -First $section.Take)) { $out.Add($line) }
    }
    $out | Select-Object -First $MaxLines | ForEach-Object { Limit-SummaryText $_ }
}

# ---- images ----
$script:PngSource = @'
using System;
using System.IO;
using System.IO.Compression;
using System.Text;

public sealed class HarnessPngImage { public int Width, Height; public byte[] Bgra; }

// What report.ps1 reads of a PNG: 8-bit RGB or RGBA, not interlaced, the CRC of every chunk checked, image data of exactly the
// size the header says. Anything else is refused with its reason. The output is BGRA, alpha 255 for RGB.
public static class HarnessPng
{
    public const long MaxPixels = 50000000;
    /* PNG CRC table */
    static uint Be(byte[] b, int at) { return ((uint)b[at] << 24) | ((uint)b[at + 1] << 16) | ((uint)b[at + 2] << 8) | b[at + 3]; }
    static FormatException Bad(string why) { return new FormatException(why); }

    public static HarnessPngImage Decode(byte[] f)
    {
        if (f.Length < 8 || f[0] != 137 || f[1] != 80 || f[2] != 78 || f[3] != 71 || f[4] != 13 || f[5] != 10 || f[6] != 26 || f[7] != 10) throw Bad("not a PNG file");
        int w = 0, h = 0, bpp = 0, pos = 8;
        bool header = false, ended = false, seenIdat = false, closedIdat = false;
        var data = new MemoryStream();
        while (pos < f.Length && !ended)
        {
            if (f.Length - pos < 12) throw Bad("a chunk is cut off");
            uint len = Be(f, pos);
            if (len > (uint)(f.Length - pos - 12)) throw Bad("a chunk is cut off");
            int n = (int)len, body = pos + 8;
            uint crc = 0xFFFFFFFFu;
            for (int i = pos + 4; i < body + n; i++) crc = CrcTable[(crc ^ f[i]) & 0xFF] ^ (crc >> 8);
            if ((crc ^ 0xFFFFFFFFu) != Be(f, body + n)) throw Bad("a chunk has a wrong CRC");
            string type = Encoding.ASCII.GetString(f, pos + 4, 4);
            if (!header && type != "IHDR") throw Bad("the first chunk is not IHDR");
            if (seenIdat && type != "IDAT") closedIdat = true;
            if (type == "IHDR")
            {
                if (header || n != 13) throw Bad("bad IHDR chunk");
                header = true;
                uint uw = Be(f, body), uh = Be(f, body + 4);
                if (uw == 0 || uh == 0) throw Bad("the width or the height is 0");
                if ((ulong)uw * uh > (ulong)MaxPixels) throw Bad("more than 50000000 pixels");
                w = (int)uw; h = (int)uh;
                if (f[body + 8] != 8) throw Bad("bit depth " + f[body + 8] + " (only 8 is read)");
                if (f[body + 9] != 2 && f[body + 9] != 6) throw Bad("colour type " + f[body + 9] + " (only 2, RGB, and 6, RGBA, are read)");
                if (f[body + 10] != 0 || f[body + 11] != 0) throw Bad("unknown compression or filter method");
                if (f[body + 12] != 0) throw Bad("interlaced image (only a plain one is read)");
                bpp = f[body + 9] == 2 ? 3 : 4;
            }
            else if (type == "IDAT")
            {
                if (closedIdat) throw Bad("IDAT chunks are not consecutive");
                seenIdat = true;
                data.Write(f, body, n);
            }
            else if (type == "IEND") { if (n != 0) throw Bad("bad IEND chunk"); ended = true; }
            else if (type[0] >= 'A' && type[0] <= 'Z' && type != "PLTE") throw Bad("unknown critical chunk");
            pos = body + n + 4;
        }
        if (!ended) throw Bad("no IEND chunk: the file is cut off");
        if (pos != f.Length) throw Bad("data after the IEND chunk");
        if (data.Length == 0) throw Bad("no image data");
        int stride = w * bpp;
        long rawSize = (long)h * (stride + 1);
        if (rawSize > 1100L * data.Length + 1024) throw Bad("the compressed data is too short for the declared size");
        var compressed = data.GetBuffer();
        int cmf = compressed[0], flg = compressed[1];
        if (data.Length < 6 || (cmf & 15) != 8 || (cmf >> 4) > 7 || ((cmf * 256 + flg) % 31) != 0 || (flg & 32) != 0)
            throw Bad("the image data has an invalid zlib header");
        var raw = new byte[rawSize];
        try
        {
            data.Position = 0;
            using (var z = new ZLibStream(data, CompressionMode.Decompress, true))
            {
                int got = 0, r;
                while (got < raw.Length && (r = z.Read(raw, got, raw.Length - got)) > 0) got += r;
                if (got < raw.Length) throw Bad("the image data is short");
                if (z.ReadByte() >= 0) throw Bad("the image data is long");
            }
        }
        catch (InvalidDataException e) { throw Bad("the image data is damaged (" + e.Message + ")"); }
        // The inflater can return all pixels even when the stream ends before its checksum.
        uint a32 = 1, b32 = 0;
        foreach (byte v in raw) { a32 = (a32 + v) % 65521; b32 = (b32 + a32) % 65521; }
        if (Be(compressed, (int)data.Length - 4) != ((b32 << 16) | a32)) throw Bad("the image data has an invalid Adler-32 trailer");
        var bgra = new byte[(long)w * h * 4];
        int prev = 0;
        for (int y = 0; y < h; y++)
        {
            int cur = y * (stride + 1) + 1;
            byte ft = raw[cur - 1];
            if (ft > 4) throw Bad("filter type " + ft);
            for (int i = 0; i < stride; i++)
            {
                int a = i >= bpp ? raw[cur + i - bpp] : 0, b = y > 0 ? raw[prev + i] : 0, c = (y > 0 && i >= bpp) ? raw[prev + i - bpp] : 0, v = raw[cur + i];
                switch (ft)
                {
                    case 1: v += a; break;
                    case 2: v += b; break;
                    case 3: v += (a + b) >> 1; break;
                    case 4: { int p = a + b - c, pa = Math.Abs(p - a), pb = Math.Abs(p - b), pc = Math.Abs(p - c); v += (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c); break; }
                }
                raw[cur + i] = (byte)v;
            }
            prev = cur;
            for (int px = 0, s = cur, d = y * w * 4; px < w; px++, s += bpp, d += 4) { bgra[d] = raw[s + 2]; bgra[d + 1] = raw[s + 1]; bgra[d + 2] = raw[s]; bgra[d + 3] = bpp == 4 ? raw[s + 3] : (byte)255; }
        }
        return new HarnessPngImage { Width = w, Height = h, Bgra = bgra };
    }

    // How many pixels differ by more than tolerance in any of B, G, R and A
    public static long Differ(byte[] a, byte[] b, int tolerance)
    {
        if (a.Length != b.Length) throw new ArgumentException("the images differ in size");
        long n = 0;
        for (int i = 0; i < a.Length; i += 4)
            if (Math.Abs(a[i] - b[i]) > tolerance || Math.Abs(a[i + 1] - b[i + 1]) > tolerance || Math.Abs(a[i + 2] - b[i + 2]) > tolerance || Math.Abs(a[i + 3] - b[i + 3]) > tolerance) n++;
        return n;
    }
}
'@

# The image as HarnessPngImage (Width, Height, Bgra); throws the reason when the file is not a PNG of the kind the harness writes
function Get-SummaryHash([byte[]]$HashBytes) { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($HashBytes)) }

function Read-SummaryImageBytes([string]$Path) {
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($stream.Length -gt $script:MaxFileBytes) { throw 'file over 64 MiB' }
        $bytes = [byte[]]::new([int]$stream.Length)
        $stream.ReadExactly($bytes, 0, $bytes.Length)
        [pscustomobject]@{ Bytes = $bytes; Hash = Get-SummaryHash $bytes }
    } finally { $stream.Dispose() }
}

function ConvertFrom-SummaryPng([byte[]]$PngBytes) {
    if (-not ('HarnessPng' -as [type])) {
        Add-Type -TypeDefinition ($script:PngSource.Replace('    /* PNG CRC table */', (Get-HarnessPngCrcSource))) -ErrorAction Stop
    }
    try { [HarnessPng]::Decode($PngBytes) } catch { throw ($_.Exception.InnerException ?? $_.Exception).Message }
}

function Read-HarnessSummaryImage([string]$Path) { ConvertFrom-SummaryPng (Read-SummaryImageBytes $Path).Bytes }

# The percent of pixels that differ by more than Tolerance in any channel; Note says why a comparison is 100 % or has none
# (Percent $null)
function Compare-SummaryImageBytes($Current, $Reference, [int]$Tolerance) {
    try {
        if ([string]::Equals($Current.Hash, $Reference.Hash, [StringComparison]::Ordinal)) { return [pscustomobject]@{ Percent = 0.0; Note = $null } }
        $now = ConvertFrom-SummaryPng $Current.Bytes; $was = ConvertFrom-SummaryPng $Reference.Bytes
        if ($now.Width -ne $was.Width -or $now.Height -ne $was.Height) { return [pscustomobject]@{ Percent = 100.0; Note = "size $($now.Width)x$($now.Height) was $($was.Width)x$($was.Height)" } }
        [pscustomobject]@{ Percent = [HarnessPng]::Differ($now.Bgra, $was.Bgra, $Tolerance) * 100.0 / ([double]$now.Width * $now.Height); Note = $null }
    } catch { [pscustomobject]@{ Percent = $null; Note = "could not be compared: $(Clear-SummaryText $_.Exception.Message)" } }
}

function Compare-HarnessSummaryImages {
    param([Parameter(Mandatory)][string]$Current, [Parameter(Mandatory)][string]$Reference, [int]$Tolerance = 24)
    if (-not (Test-Path -LiteralPath $Reference -PathType Leaf)) { return [pscustomobject]@{ Percent = 100.0; Note = 'no baseline image' } }
    try { Compare-SummaryImageBytes (Read-SummaryImageBytes $Current) (Read-SummaryImageBytes $Reference) $Tolerance }
    catch { [pscustomobject]@{ Percent = $null; Note = "could not be compared: $(Clear-SummaryText $_.Exception.Message)" } }
}

# Walk from the trusted end so checking a child never follows a link in its parent.
function Test-SummaryImagePath([string]$Root, [string]$Relative) {
    $componentPath = $Root
    $attr = Get-SummaryAttributes $componentPath
    if ($null -eq $attr) { return 'missing' }
    if ($attr -band [IO.FileAttributes]::ReparsePoint) { return 'link' }
    foreach ($part in ($Relative -split '/')) {
        $componentPath = Join-Path $componentPath $part
        $attr = Get-SummaryAttributes $componentPath
        if ($null -eq $attr) { return 'missing' }
        if ($attr -band [IO.FileAttributes]::ReparsePoint) { return 'link' }
    }
    if ($attr -band [IO.FileAttributes]::Directory) { 'missing' }
}

function Get-SummaryBaselineImage($Cache, [string]$Directory, [string]$ImageKey) {
    if (-not $Cache.ContainsKey($ImageKey)) {
        $image = $null; $problem = $null; $missing = $false; $blocked = $false
        try {
            switch (Test-SummaryImagePath $Directory $ImageKey) {
                'link' { $problem = 'the baseline holds a link'; $blocked = $true }
                'missing' { $missing = $true }
                default { }
            }
            if (-not $problem -and -not $missing) { $image = Read-SummaryImageBytes (Join-Path $Directory $ImageKey) }
        } catch {
            $problem = Clear-SummaryText $_.Exception.Message
            $blocked = [string]::Equals($problem, 'file over 64 MiB', [StringComparison]::Ordinal)
        }
        $Cache.Add($ImageKey, [pscustomobject]@{ Image = $image; Problem = $problem; Missing = $missing; BlocksUpdate = $blocked })
    }
    $Cache[$ImageKey]
}

# Header and Lines of the screenshots section; Items: key -> the shot of each round that has it (first round first), which the
# baseline update takes its images from. Baseline: Dir and Generation of Resolve-HarnessSummaryBaseline, or $null (not compared).
function Get-HarnessSummaryShots {
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$ResultDir, $Baseline = $null, [double]$Threshold = 5, [int]$Tolerance = 24)
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    $byKey = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $runList = @(Get-SummaryList (Get-SummaryField $Result 'runs'))
    for ($k = 1; $k -le $runList.Count; $k++) {
        foreach ($row in @(Get-SummaryList (Get-SummaryField $runList[$k - 1] 'scenarios'))) {
            $facts = Get-SummaryField $row 'facts'
            $found = @(foreach ($state in @(Get-SummaryList (Get-SummaryField $facts 'states'))) { Get-SummaryList (Get-SummaryField $state 'shots') }) + @(Get-SummaryList (Get-SummaryField $facts 'shots'))
            foreach ($shot in $found) {
                $shotPath = Get-SummaryField $shot 'path'; $taken = Get-SummaryField $shot 'taken'
                if ($taken -isnot [bool] -or -not $taken -or $null -eq $shotPath) { continue }
                $id = [string]$row['id']
                $parsed = $shotPath -is [string] ? [regex]::Match($shotPath, $script:ShotPattern) : $null
                $leaf = ($parsed -and $parsed.Success) ? $parsed.Groups[1].Value : ''
                $usable = $leaf -cmatch $script:NamePart -and $leaf -cnotmatch $script:DeviceName -and $id -cmatch $script:NamePart -and $id -cnotmatch $script:DeviceName
                $shotKey = $usable ? "$id/$leaf" : "$(Clear-SummaryText $id)/?"
                if (-not $byKey.Contains($shotKey)) { $byKey[$shotKey] = [Collections.Generic.List[object]]::new() }
                $byKey[$shotKey].Add([pscustomobject]@{ Round = $k; Path = ($usable ? $shotPath : $null); Full = ($usable ? (Join-Path $ResultDir $shotPath) : $null); Sha = (Get-SummaryField $shot 'sha256')
                        Problem = ($usable ? $null : 'unusable path in the result'); Image = $null; Note = $null; Percent = $null; Score = 0.0 })
            }
        }
    }
    $listed = [Collections.Generic.List[object]]::new()
    $currentCache = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $baselineCache = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $compared = 0; $changed = 0; $uncompared = 0; $blocked = $null
    foreach ($shotKey in @($byKey.get_Keys())) {
        $items = $byKey[$shotKey].ToArray()
        $baselineImage = if ($Baseline -and $Baseline.Dir -and $items[0].Path) { Get-SummaryBaselineImage $baselineCache $Baseline.Dir $shotKey }
        if ($baselineImage -and $baselineImage.BlocksUpdate) { $blocked = "$($baselineImage.Problem) ($shotKey)" }
        $keyCompared = $false; $keyChanged = $false; $keyUncompared = $false
        foreach ($one in $items) {
            if (-not $one.Problem) {
                try {
                    if (-not $currentCache.ContainsKey($one.Path)) {
                        $pathProblem = switch (Test-SummaryImagePath $ResultDir $one.Path) {
                            'link' { 'unusable path in the result' }
                            'missing' { 'missing' }
                        }
                        $image = if (-not $pathProblem) { Read-SummaryImageBytes $one.Full }
                        $currentCache.Add($one.Path, [pscustomobject]@{ Image = $image; Problem = $pathProblem })
                    }
                    $one.Image = $currentCache[$one.Path].Image; $one.Problem = $currentCache[$one.Path].Problem
                    if ($one.Image -and ($one.Sha -isnot [string] -or -not [string]::Equals($one.Image.Hash, $one.Sha, [StringComparison]::OrdinalIgnoreCase))) { $one.Problem = 'changed since the run' }
                } catch {
                    $why = Clear-SummaryText $_.Exception.Message
                    $one.Problem = "could not be compared: $why"
                    $currentCache[$one.Path] = [pscustomobject]@{ Image = $null; Problem = $one.Problem }
                    if ([string]::Equals($why, 'file over 64 MiB', [StringComparison]::Ordinal)) { $blocked = "$why ($shotKey)" }
                }
            }
            if ($baselineImage -and $baselineImage.Problem) { $one.Note = "could not be compared: $($baselineImage.Problem)" }
            elseif (-not $one.Problem -and $baselineImage) {
                if ($baselineImage.Missing) { $one.Percent = 100.0; $one.Note = 'no baseline image' }
                else {
                    $same = Compare-SummaryImageBytes $one.Image $baselineImage.Image $Tolerance
                    $one.Percent = $same.Percent; $one.Note = $same.Note
                    if ($null -ne $same.Percent) {
                        $keyCompared = $true
                        if ($same.Percent -gt $Threshold) { $keyChanged = $true }
                    }
                }
            }
            if ($one.Problem -or ($one.Note -and ($null -eq $one.Percent -or ($baselineImage -and $baselineImage.Missing)))) { $keyUncompared = $true }
            $one.Score = ($one.Problem -or ($null -eq $one.Percent -and $one.Note)) ? 100.0 : [double]($one.Percent ?? 0.0)
        }
        $unstable = $false; $roundsNote = $null
        if ($items[0].Round -ne 1) { $roundsNote = 'not in run 1' }
        elseif (-not $items[0].Problem) {
            foreach ($one in @($items | Where-Object { $_.Round -gt 1 -and -not $_.Problem })) {
                $same = Compare-SummaryImageBytes $one.Image $items[0].Image $Tolerance
                if ($null -eq $same.Percent) { $roundsNote = "rounds $($same.Note)"; $keyUncompared = $true; continue }
                if ($same.Percent -gt $Threshold) { $unstable = $true }
                $one.Score = [Math]::Max($one.Score, $same.Percent)
            }
        }
        if ($keyCompared) { $compared++ }
        if ($keyChanged) { $changed++ }
        if ($keyUncompared) { $uncompared++ }
        if (-not (@($items | Where-Object { $_.Problem -or $_.Note -or $_.Score -gt $Threshold }).Count -or $unstable -or $roundsNote)) { continue }
        $worst = @($items | Sort-Object Score -Descending -Stable)[0]
        $each = @(foreach ($one in $items) {
                $said = @($one.Problem; if ($null -ne $one.Percent) { $one.Percent.ToString('0.00', $invariant) + '%' }; $one.Note).Where({ $_ }) -join ' '
                if ($said) { $items.Count -gt 1 ? "$said (run $($one.Round))" : $said }
            })
        $parts = @("``$shotKey``") + @(if ($each.Count) { $each -join ', ' }) + @(if ($roundsNote) { $roundsNote }) + @(if ($unstable) { 'rounds differ' }) + @(if ($worst.Path) { "now $($worst.Path)" }) + @(if ($Baseline -and $Baseline.Generation -and $worst.Path) { "baseline $($Baseline.Generation)/$shotKey" })
        $listed.Add([pscustomobject]@{ Sort = ($roundsNote ? 100.0 : $worst.Score); Key = $shotKey; Line = "- $($parts -join " $script:Dot ")" })
    }
    $listed.Sort([Comparison[object]]{ param($left, $right) $left.Sort -eq $right.Sort ? [string]::CompareOrdinal($left.Key, $right.Key) : $right.Sort.CompareTo($left.Sort) })
    $lines = @($listed | ForEach-Object { $_.Line })
    $header = if (-not $Baseline) { "$($byKey.Count) in the result, not compared with a baseline" }
    elseif (-not $Baseline.Generation) { "$($byKey.Count) in the result, no baseline yet" }
    else { "$compared compared with baseline $($Baseline.Generation), $changed changed over $($Threshold.ToString($invariant))% (tolerance $Tolerance)" }
    if ($uncompared) { $header += ", $uncompared could not be compared" }
    [pscustomobject]@{ Header = $header; Lines = $lines; Items = $byKey; BaselineImages = $baselineCache; UpdateProblem = $blocked }
}

# ---- the baseline ----
# Off Windows there are no drives made of directories: with its links resolved, a path is where it leads
function Get-SummaryFinalPath([string]$Path) { $IsWindows ? [HarnessFileId]::FinalPath($Path) : (Resolve-HarnessRealPath $Path) }

# A subst drive can start below the repository's .git. Follow an open handle to the volume path of the nearest
# existing ancestor, and append any missing components so the check also works before creating the root.
function Resolve-SummaryVolumePath([string]$Path) {
    $above = $Path
    while ($above -and $null -eq (Get-SummaryAttributes $above)) { $above = [IO.Path]::GetDirectoryName($above) }
    $final = if ($above) { Get-SummaryFinalPath $above }
    if (-not $final -or -not [IO.Path]::IsPathFullyQualified($final)) { throw 'the volume path could not be read' }
    if ($above.Length -eq $Path.Length) { return $final }
    [IO.Path]::Join($final, $Path.Substring($above.Length).TrimStart([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar))
}

function Assert-SummaryResultParent([string]$ParentPath, [string]$OptionName) {
    Assert-HarnessResultDir $ParentPath -OptionName $OptionName
    $volume = try { Resolve-SummaryVolumePath $ParentPath } catch { Stop-SummaryRefuse "$OptionName cannot be proven to be outside the default REAPER resource directory" }
    if (-not [string]::Equals($ParentPath, $volume, [StringComparison]::Ordinal)) { Assert-HarnessResultDir $volume -OptionName $OptionName }
}

function Assert-SummaryBaselineRoot([string]$Root) {
    Assert-HarnessResultDir $Root -OptionName '-Baseline'
    $rootAttr = Get-SummaryAttributes $Root
    if ($null -ne $rootAttr -and ($rootAttr -band [IO.FileAttributes]::ReparsePoint)) { Stop-SummaryRefuse '-Baseline is a link or junction' }
    if ($null -ne $rootAttr -and -not ($rootAttr -band [IO.FileAttributes]::Directory)) { Stop-Usage '-Baseline is a file, not a directory' }
    $volume = try { Resolve-SummaryVolumePath $Root } catch { Stop-SummaryRefuse '-Baseline: cannot be proven that the root is outside every git working tree' }
    if (-not [string]::Equals($Root, $volume, [StringComparison]::Ordinal)) { Assert-HarnessResultDir $volume -OptionName '-Baseline' }
    foreach ($start in @($Root, (Resolve-HarnessRealPath $Root), $volume)) {
        for ($above = $start; $above; $above = [IO.Path]::GetDirectoryName($above)) {
            $gitAttr = try { Get-SummaryAttributes (Join-Path $above '.git') } catch { Stop-SummaryRefuse "a .git entry cannot be looked for above -Baseline ($($_.Exception.GetType().Name)), so it cannot be proven that the root is outside every git working tree" }
            if ($null -ne $gitAttr) { Stop-SummaryRefuse '-Baseline is inside a git working tree (a .git entry in it or in a parent): screenshots stay on this machine and out of every repository' }
        }
    }
}

function Read-SummaryBaselinePointer([string]$Root) {
    $pointer = Join-Path $Root 'current.txt'
    $pointerAttr = Get-SummaryAttributes $pointer
    if ($null -eq $pointerAttr) { return [pscustomobject]@{ Root = $Root; Generation = $null; Dir = $null } }
    if ($pointerAttr -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint) -or [IO.FileInfo]::new($pointer).Length -gt 256) { Stop-Usage '-Baseline: current.txt is not a plain file with one generation name' }
    $said = try { [Text.UTF8Encoding]::new($false, $true).GetString([IO.File]::ReadAllBytes($pointer)) } catch { '' }
    $named = [regex]::Match($said, '\A([^\r\n]*)\r?\n?\z')
    if (-not $named.Success -or $named.Groups[1].Value -cnotmatch $script:GenerationName) { Stop-Usage '-Baseline: current.txt does not hold one generation name' }
    $generation = $named.Groups[1].Value
    $dir = Join-Path $Root $generation
    $dirAttr = Get-SummaryAttributes $dir
    if ($null -eq $dirAttr -or -not ($dirAttr -band [IO.FileAttributes]::Directory) -or ($dirAttr -band [IO.FileAttributes]::ReparsePoint)) { Stop-Usage "-Baseline: current.txt names '$generation', which is not a plain directory of the baseline" }
    [pscustomobject]@{ Root = $Root; Generation = $generation; Dir = $dir }
}

function Resolve-HarnessSummaryBaseline([Parameter(Mandatory)][string]$Root) {
    Assert-SummaryBaselineRoot $Root
    Read-SummaryBaselinePointer $Root
}

function Open-SummaryBaselineLock([string]$Root) {
    $lockPath = Join-Path $Root 'update.lock'
    $attr = Get-SummaryAttributes $lockPath
    if ($null -ne $attr -and ($attr -band ([IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint))) {
        throw 'update.lock is not a plain file'
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { return [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
        catch [IO.IOException] {
            if (($_.Exception.GetBaseException().HResult -band 0xFFFF) -ne 32) { throw }
            $remaining = 10000 - $timer.ElapsedMilliseconds
            if ($remaining -le 0) { break }
            Start-Sleep -Milliseconds ([int][Math]::Min(100L, $remaining))
        }
    } while ($timer.ElapsedMilliseconds -lt 10000)
    throw 'another baseline update is running'
}

function Write-SummaryBaselineImage([string]$Path, $Snapshot) {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    if ($null -ne (Get-SummaryAttributes $Path)) { throw 'two baseline images have the same destination' }
    [IO.File]::WriteAllBytes($Path, $Snapshot.Bytes)
    if (-not [string]::Equals((Read-SummaryImageBytes $Path).Hash, $Snapshot.Hash, [StringComparison]::Ordinal)) {
        throw "the copy of $([IO.Path]::GetFileName($Path)) differs from the original"
    }
}

# The lock covers the pointer recheck and both moves. Until current.txt moves, only this update's directory can be removed.
function Update-HarnessSummaryBaseline {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Previous, [Parameter(Mandatory)]$Shots, [string[]]$Picked = @())
    $lock = $null; $ownedDir = $null; $temp = $null
    try {
        Assert-SummaryBaselineRoot $Root
        $null = [IO.Directory]::CreateDirectory($Root)
        Assert-SummaryBaselineRoot $Root
        $lock = Open-SummaryBaselineLock $Root
        $currentBase = try { Read-SummaryBaselinePointer $Root } catch {
            if (-not $_.Exception.Message.StartsWith('USAGE:', [StringComparison]::Ordinal)) { throw }
            $null
        }
        if ($null -eq $currentBase -or -not [string]::Equals($currentBase.Generation, $Previous.Generation, [StringComparison]::Ordinal)) {
            throw 'the baseline changed while this report ran; run the report again'
        }
        if ($Shots.UpdateProblem) { throw $Shots.UpdateProblem }
        $generation = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss-fff', [Globalization.CultureInfo]::InvariantCulture)
        $dir = Join-Path $Root $generation
        $pending = Join-Path $Root ".$generation.$([guid]::NewGuid().ToString('N')).tmp"
        $null = New-Item -ItemType Directory -Path $pending
        $ownedDir = $pending
        $copied = 0
        foreach ($shotKey in @($Shots.Items.get_Keys())) {
            $one = $Shots.Items[$shotKey][0]
            if ($one.Round -ne 1) { continue }
            if ([string]::Equals($one.Problem, 'changed since the run', [StringComparison]::Ordinal)) { throw "$shotKey does not match the hash the result recorded" }
            if ($one.Problem) { throw "$shotKey has no usable image ($($one.Problem))" }
            Write-SummaryBaselineImage (Join-Path $pending $shotKey) $one.Image
            $copied++
        }
        if ($currentBase.Dir) {
            $mine = [Collections.Generic.HashSet[string]]::new([string[]]@($Picked), [StringComparer]::Ordinal)
            foreach ($idDir in @(Get-ChildItem -LiteralPath $currentBase.Dir -Directory -Force)) {
                if ($mine.Contains($idDir.Name)) { continue }
                if ($idDir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "the previous generation holds a link ($($idDir.Name))" }
                foreach ($old in @(Get-ChildItem -LiteralPath $idDir.FullName -File -Force)) {
                    $key = "$($idDir.Name)/$($old.Name)"
                    if ($old.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "the previous generation holds a link ($key)" }
                    $source = Get-SummaryBaselineImage $Shots.BaselineImages $currentBase.Dir $key
                    if (-not $source.Image) { throw "could not carry over ${key}: $($source.Problem ?? 'missing')" }
                    Write-SummaryBaselineImage (Join-Path $pending $key) $source.Image
                    $copied++
                }
            }
        }
        if (-not $copied) { throw 'there is no image to take: this run kept no shot and the baseline has none to carry over' }
        $temp = Join-Path $Root "current.$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::WriteAllText($temp, "$generation`n", [Text.UTF8Encoding]::new($false))
        [IO.Directory]::Move($pending, $dir); $ownedDir = $dir
        [IO.File]::Move($temp, (Join-Path $Root 'current.txt'), $true); $temp = $null
        [pscustomobject]@{ Ok = $true; Generation = $generation; Reason = '' }
    } catch {
        $reason = Clear-SummaryText $_.Exception.Message
        if ($temp) { try { [IO.File]::Delete($temp) } catch { } }
        if ($ownedDir) { try { [IO.Directory]::Delete($ownedDir, $true) } catch { $reason += ' (the new generation directory could not be removed either)' } }
        [pscustomobject]@{ Ok = $false; Generation = $null; Reason = $reason }
    } finally { if ($lock) { $lock.Dispose() } }
}

# ---- report.ps1 ----
# Every option of report.ps1 is a plain value (Bound: its bound parameters), checked here: a bad one is a usage error
function ConvertTo-HarnessSummaryOptions {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Bound)
    $given = [Collections.Generic.HashSet[string]]::new([string[]]@($Bound.get_Keys()), [StringComparer]::Ordinal)
    $here = (Get-Location -PSProvider FileSystem).ProviderPath
    $word = { param($Option) $given.Contains($Option) -and -not [string]::IsNullOrWhiteSpace([string]$Bound[$Option]) ? [string]$Bound[$Option] : (Stop-Usage "-$Option needs a value") }
    $locate = { param($Option) try { [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((& $word $Option), $here)) } catch [ArgumentException] { Stop-Usage "-$Option is not a valid path" } }
    if ($given.Contains('Unexpected') -and @($Bound['Unexpected']).Count) { Stop-Usage "unexpected argument: $(Clear-SummaryText (@($Bound['Unexpected'])[0]))" }
    if (-not $given.Contains('Result')) { Stop-Usage '-Result is required' }
    $opts = [ordered]@{ Result = (& $locate 'Result'); Expect = @(); Out = $null; MaxLines = 40; Baseline = $null; Update = $false; Threshold = 5.0; Tolerance = 24 }
    if ($given.Contains('Expect')) {
        $idPattern = (Get-HarnessScenarioIdPattern) -replace '^\^', '\A' -replace '\$$', '\z'
        $tokens = @((& $word 'Expect').Trim() -split '[,\s]+' | Where-Object { $_ })
        if (-not $tokens.Count) { Stop-Usage '-Expect needs a value' }
        foreach ($token in $tokens) {
            if ($token -cnotmatch $idPattern) { Stop-Usage "-Expect: '$(Clear-SummaryText $token)' is not a scenario id (it must match $(Get-HarnessScenarioIdPattern))" }
        }
        $opts.Expect = @($tokens | Select-Object -Unique)
    }
    if ($given.Contains('MaxLines')) {
        $number = & $word 'MaxLines'
        if ($number -cnotmatch '\A[0-9]{1,4}\z' -or [int]$number -lt 10 -or [int]$number -gt 1000) { Stop-Usage '-MaxLines must be a whole number from 10 to 1000' }
        $opts.MaxLines = [int]$number
    }
    if ($given.Contains('Threshold')) {
        $number = & $word 'Threshold'
        # Bound the spelling as well as the parsed value: rounding can turn a decimal just above 100 into 100.
        if ($number -cnotmatch '\A(?:0*(?:[0-9]{1,2}(?:\.[0-9]*)?|100(?:\.0*)?)|\.[0-9]+)\z') { Stop-Usage '-Threshold must be a number from 0 to 100 (a dot for decimals)' }
        $opts.Threshold = [double]::Parse($number, [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($given.Contains('Tolerance')) {
        $number = & $word 'Tolerance'
        if ($number -cnotmatch '\A0*[0-9]{1,3}\z' -or [int]$number.TrimStart('0') -gt 255) { Stop-Usage '-Tolerance must be a whole number from 0 to 255' }
        $opts.Tolerance = [int]$number
    }
    if ($given.Contains('Baseline')) { $opts.Baseline = & $locate 'Baseline' }
    if ($given.Contains('UpdateBaseline') -and [bool]$Bound['UpdateBaseline']) {
        if (-not $opts.Baseline) { Stop-Usage '-UpdateBaseline needs -Baseline' }
        $opts.Update = $true
    }
    if ($given.Contains('Out')) {
        $opts.Out = & $locate 'Out'
        $folder = [IO.Path]::GetDirectoryName($opts.Out)
        if ($folder) { Assert-SummaryResultParent $folder '-Out' }
        $attr = Get-SummaryAttributes $opts.Out
        if ($null -ne $attr -and ($attr -band [IO.FileAttributes]::ReparsePoint)) { Stop-SummaryRefuse '-Out is a link or junction' }
        Assert-HarnessResultDir $opts.Out -OptionName '-Out'
        if ($null -ne $attr -and ($attr -band [IO.FileAttributes]::Directory)) { Stop-Usage '-Out is a directory, not a file' }
        if (-not $opts.Out.EndsWith('.md', [StringComparison]::OrdinalIgnoreCase)) { Stop-Usage '-Out must end in .md' }
        if (-not $folder -or -not (Test-Path -LiteralPath $folder -PathType Container)) { Stop-Usage '-Out: the directory it would be in does not exist' }
        if ($opts.Baseline -and (Test-HarnessUnder $opts.Out $opts.Baseline)) { Stop-Usage '-Out must be outside -Baseline' }
    }
    [pscustomobject]$opts
}

# UTF-8 without a BOM whatever the code page of the console: as bytes when the output is redirected
function Write-SummaryText([string]$Text) {
    if (-not [Console]::IsOutputRedirected) { Write-Host $Text -NoNewline; return }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
    $stdout = [Console]::OpenStandardOutput(); $stdout.Write($bytes, 0, $bytes.Length); $stdout.Flush()
}

# Returns the exit code of report.ps1; a usage error or a guard refusal is thrown (USAGE: / REFUSED:)
function Invoke-HarnessSummary {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Bound)
    $opts = ConvertTo-HarnessSummaryOptions $Bound
    $base = $opts.Baseline ? (Resolve-HarnessSummaryBaseline $opts.Baseline) : $null
    $data = Read-HarnessSummaryResult $opts.Result
    if ($opts.Out) {
        if ($base -and (Test-HarnessUnder (Resolve-SummaryVolumePath ([IO.Path]::GetDirectoryName($opts.Out))) (Resolve-SummaryVolumePath $base.Root))) {
            Stop-Usage '-Out must be outside -Baseline'
        }
        if ((Test-Path -LiteralPath $opts.Out -PathType Leaf) -and [string]::Equals((Get-HarnessFileIdentity $opts.Out), (Get-HarnessFileIdentity $opts.Result), [StringComparison]::Ordinal)) {
            Stop-Usage '-Out is the result file itself'
        }
    }
    $digest = Get-HarnessSummaryEntries -Result $data -Expect $opts.Expect
    $fault = Get-SummaryField $data 'error'
    $all = @($digest.Entries | ForEach-Object { $_.Status }) + @($digest.RoundProblems | ForEach-Object { $_.Status }) + @(if ($null -ne $fault -and ($fault -isnot [string] -or $fault.Length)) { 'INCOMPLETE' })
    $claimed = Get-SummaryField $data 'verdict'
    $resultVerdict = $claimed -is [string] ? $claimed : 'INCOMPLETE'
    $pre = Get-HarnessSummaryVerdict -Verdict $resultVerdict -Statuses $all
    $pics = Get-HarnessSummaryShots -Result $data -ResultDir ([IO.Path]::GetDirectoryName($opts.Result)) -Baseline $base -Threshold $opts.Threshold -Tolerance $opts.Tolerance
    # Only a PASS report updates the baseline. A held update is not an update: $upd stays null, so a failed update is
    # always the one test of $upd.Ok, and the held reason goes to the header alone.
    $upd = $null; $holdWhy = ''
    if ($opts.Update) {
        if ([string]::Equals($pre.Verdict, 'PASS', [StringComparison]::Ordinal)) {
            $upd = Update-HarnessSummaryBaseline -Root $opts.Baseline -Previous $base -Shots $pics -Picked $digest.Picked
        } else { $holdWhy = "the report is $($pre.Verdict), not PASS" }
    }
    $ver = ($null -ne $upd -and -not $upd.Ok) ? (Get-HarnessSummaryVerdict -Verdict $resultVerdict -Statuses $all -BaselineFailed $true) : $pre
    $lines = @(Format-HarnessSummary -Result $data -Reduced $digest -Verdict $ver -Shots $pics -Update $upd -Held $holdWhy -ResultName ([IO.Path]::GetFileName($opts.Result)) -MaxLines $opts.MaxLines)
    $body = ($lines -join "`n") + "`n"
    if ($opts.Out) {
        $temp = "$($opts.Out).$([guid]::NewGuid().ToString('N')).tmp"
        try { [IO.File]::WriteAllText($temp, $body, [Text.UTF8Encoding]::new($false)); [IO.File]::Move($temp, $opts.Out, $true); $temp = $null }
        finally { if ($temp) { Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue } }
        $exitNote = " (exit $($ver.ExitCode))"
        Write-SummaryText ((Limit-SummaryText $lines[0] (300 - $exitNote.Length)) + "$exitNote`n")
    } else { Write-SummaryText $body }
    $ver.ExitCode
}

Export-ModuleMember -Function Read-HarnessSummaryResult, Get-HarnessSummaryEntries, Get-HarnessSummaryVerdict, Format-HarnessSummary, Read-HarnessSummaryImage, Compare-HarnessSummaryImages, Get-HarnessSummaryShots,
    Resolve-HarnessSummaryBaseline, Update-HarnessSummaryBaseline, ConvertTo-HarnessSummaryOptions, Invoke-HarnessSummary
