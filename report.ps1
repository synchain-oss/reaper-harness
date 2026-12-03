#Requires -Version 7.4
# SPDX-License-Identifier: MIT
#
# reaper-harness acceptance report: a short Markdown reading of one result file, with the screenshots that changed against a
# baseline kept on this machine. See docs/USAGE.md. It never starts REAPER and never touches the private configuration
# directory; it writes only -Out and the baseline root.
#   pwsh report.ps1 -Result <result.json> [-Expect <id,id...>] [-Out <file.md>] [-MaxLines <n>]
#                   [-Baseline <dir>] [-UpdateBaseline] [-Threshold <percent>] [-Tolerance <0-255>]
# The report goes to the console, or to -Out (then the console gets its first line and the exit code).
# Exit codes: the worst of the result's verdict, every scenario of the report (missing ones included) and a failed baseline
# update decides: 0 all PASS, 1 a FAIL, 2 an INCOMPLETE or a SKIPPED result or a failed baseline update, 64 refused by a guard or
# a usage error (a bad option or a result file that is not one of this tool's). Changed screenshots never change the code.
[CmdletBinding(PositionalBinding = $false)]
param(
    # Every option is a plain string (a switch aside), so the script checks its value (64), not the binder (1); what the
    # binder does not take (an option this script does not have, a stray value) lands in $Unexpected: a usage error too
    [string]$Result = '',
    [string]$Expect = '',
    [string]$Out = '',
    [string]$MaxLines = '',
    [string]$Baseline = '',
    [switch]$UpdateBaseline,
    [string]$Threshold = '',
    [string]$Tolerance = '',
    [Parameter(ValueFromRemainingArguments)][string[]]$Unexpected = @()
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'src/Scenarios.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/Summary.psm1') -ErrorAction Stop
    $code = Invoke-HarnessSummary -Bound $PSBoundParameters
} catch {
    # If Scenarios itself could not load, the path masker is unavailable.
    $message = if (Get-Command Hide-HarnessPaths -ErrorAction SilentlyContinue) { Hide-HarnessPaths $_.Exception.Message }
    else { 'a required report module could not be loaded' }
    if ($message -like 'REFUSED:*' -or $message -like 'USAGE:*') { Write-Host $message; exit 64 }
    # Exit code 1 is for a criterion that was checked and not met; this report has no conclusion at all
    Write-Host "INCOMPLETE: the report stopped on an unexpected error and gives no verdict: $($message -replace '\s+', ' ')"
    exit 2
}
exit $code
