# SPDX-License-Identifier: MIT
#
# What the program in the made-up REAPER.app of MacRunCases.psm1 runs, with the command line REAPER would get: it does the
# one thing that is asked for the way tests/FakeReaper.psm1 does it, and ends. FAKE_SPEC names a JSON file: what
# Set-FakeReaper takes, and Log (a file that gets the command line of every launch), Reports (where a crash report goes),
# CrashAt (the launch, counted from 1, that leaves one), CrashLate (it comes a second after the launch has ended), HideAt
# (the launch a second after which the directory of reports and the one it is in have another name) and Touch (a file
# every launch writes).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$given = @($args)
$spec = ConvertFrom-Json -AsHashtable ([IO.File]::ReadAllText($env:FAKE_SPEC))
[IO.File]::AppendAllText($spec.Log, "$($given -join ' ')`n")
Import-Module (Join-Path $PSScriptRoot 'FakeReaper.psm1') -ErrorAction Stop
Set-FakeReaper $spec
$did = & (Get-Module FakeReaper) {
    param([string[]]$Line)
    $renderAt = [array]::IndexOf($Line, '-renderproject')
    if ($renderAt -ge 0) { Invoke-FakeRender $Line[$renderAt + 1] } elseif ($env:REAPER_HARNESS_JOB) { Invoke-FakeStep $env:REAPER_HARNESS_JOB }
} $given
$launch = [IO.File]::ReadAllLines($spec.Log).Count
if ($spec['Touch']) { [IO.File]::WriteAllText($spec.Touch, "$launch") }
if ($spec['CrashAt'] -eq $launch) {
    $null = [IO.Directory]::CreateDirectory($spec.Reports); $report = [IO.Path]::Join($spec.Reports, "REAPER-$launch.ips")
    if ($spec['CrashLate']) { $null = [Diagnostics.Process]::Start('/bin/sh', [string[]]@('-c', "sleep 1; echo x > '$report'")) } else { [IO.File]::WriteAllText($report, 'x') }
}
if ($spec['HideAt'] -eq $launch) { $itsParent = [IO.Path]::GetDirectoryName($spec.Reports); $null = [Diagnostics.Process]::Start('/bin/sh', [string[]]@('-c', "sleep 1; mv '$itsParent' '$itsParent-hidden'")) }
if ("$did" -ceq 'hang') { Start-Sleep -Seconds 60 }
