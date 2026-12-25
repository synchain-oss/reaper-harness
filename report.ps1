#Requires -Version 7.4
# SPDX-License-Identifier: MIT
#
# reaper-harness acceptance report: a short Markdown reading of one result file, with the screenshots that changed against a
# baseline kept on this machine. See docs/USAGE.md. It never starts REAPER and never touches the private configuration
# directory; it writes only -Out and the baseline root.
#   pwsh report.ps1 -Result <result.json> [-Expect <id,id...>] [-Out <file.md>] [-MaxLines <n>]
#                   [-Baseline <dir>] [-UpdateBaseline] [-Threshold <percent>] [-Tolerance <0-255>]
# The report goes to the console, or to -Out (then the console gets its first line and the exit code).
# Exit codes: 0 all PASS, 1 a FAIL, 2 INCOMPLETE, a failed baseline update or stopped with Ctrl+C, 3 a SKIPPED result with no FAIL,
# 64 refused by a guard or a usage error (a bad option or a result file that is not one of this tool's).
# Changed screenshots never change the code.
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

# With Ctrl+C no catch runs and no call returns, and PowerShell would end with 0, which means PASS here. So the only way out
# is Exit-Script, and what comes to the finally below without it was stopped. The exit code is then left to the host, which
# ends with it: only where this script is all it runs, never somebody's prompt.
$alone = @(Get-PSCallStack).Count -eq 1
$done = $false; $exitCode = $null
function Exit-Script([AllowNull()][object]$Code) {
    if ($Code -isnot [int]) { Write-Host 'INCOMPLETE: what was run gave no exit code'; $Code = 2 } # nothing would end as 0, which reads as PASS
    $script:done = $true; exit $Code
}

try {
    try {
        Import-Module (Join-Path $PSScriptRoot 'src/Scenarios.psm1') -ErrorAction Stop
        Import-Module (Join-Path $PSScriptRoot 'src/Summary.psm1') -ErrorAction Stop
        $exitCode = Invoke-HarnessSummary -Bound $PSBoundParameters
    } catch {
        # If Scenarios itself could not load, the path masker is unavailable.
        $message = if (Get-Command Hide-HarnessPaths -ErrorAction SilentlyContinue) { Hide-HarnessPaths $_.Exception.Message }
        else { 'a required report module could not be loaded' }
        if ($message -like 'REFUSED:*' -or $message -like 'USAGE:*') { Write-Host $message; Exit-Script 64 }
        # Exit code 1 is for a criterion that was checked and not met; this report has no conclusion at all
        Write-Host "INCOMPLETE: the report stopped on an unexpected error and gives no verdict: $($message -replace '\s+', ' ')"
        Exit-Script 2
    }
    Exit-Script $exitCode
} catch {
    $done = $true # an error of its own, which PowerShell reports and ends with 1
    throw
} finally {
    if (-not $done) {
        if ($null -eq $exitCode) { Write-Host 'INCOMPLETE: stopped before it was finished'; $exitCode = 2 }
        if ($alone) { $Host.SetShouldExit($exitCode) }
    }
}
