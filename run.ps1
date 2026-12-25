#Requires -Version 7.4
# SPDX-License-Identifier: MIT
#
# reaper-harness: drives a real REAPER through a private configuration to test VST3 plugins. See docs/USAGE.md.
#   pwsh run.ps1 -Config <config.json> -CfgDir <private configuration directory> -PluginDir <directory with the .vst3
#                bundles> -ResultDir <directory> [-SkipMarker <path>]... [-ExtraGuiLock <Local\name>]... [-Only <id regex>]
#                [-Tags <tag,tag...>] [-Rerun failed] [-Repeat <n>] [-NoNegative] [-BuildLabel <label>]
#                [-KeepWork] [-ReaperExe <reaper.exe>]
#   pwsh run.ps1 -List params -Config ... -CfgDir ... -PluginDir ... -ResultDir ... [-ListPlugin <id,id...>]
#                [-ListParam <name> | -ListParamFile <file of names>] [-ListValues <v,v...>]
#                lists the parameters of the configured plugins (one learn launch under every guard; no scenario runs)
#   pwsh run.ps1 -List classes -Config ... -CfgDir ... -PluginDir ... -ResultDir ... [-ListPlugin <id,id...>]
#                lists the classes REAPER shows for the configured VST3 plugins (one launch under every guard)
#   pwsh run.ps1 -SelfTest [-ExtraGuiLock <Local\name>]... [-CollisionSample <a .ps1 with variable names that differ only
#                by case>] [-Portable]   no REAPER needed; its dialog cases take the GUI locks like a real run. Windows
#                only, but for -Portable: the part of it that runs on every platform, without a desktop or a GUI lock
#   pwsh run.ps1 -WriteSchema    regenerates schema/config.schema.json from the validator in src/Config.psm1
# -CfgDir only accepts an explicit absolute path holding the sentinel written by doctor.ps1 -Init; the default REAPER
# resource directory (%APPDATA%\REAPER) is never touched, and -ResultDir may not be in it either.
# Exit codes: 0 all PASS, 1 a FAIL, 2 an INCOMPLETE (no conclusion, an unexpected error, a result file that could not be
# written, or stopped with Ctrl+C before there was a verdict, included; never counted as PASS),
# 3 the whole suite SKIPPED, 64 refused by a guard or usage error (including a configuration with problems, -Only
# picking nothing, or -List options that do not fit).
[CmdletBinding()]
param(
    [string]$Config = '',
    [string]$CfgDir = '',
    [string]$PluginDir = '',
    [string]$ResultDir = '',
    # Not given: Get-HarnessReaperExe has the default, asked below. A default that throws in here would end the script with 1
    [string]$ReaperExe = '',
    [string[]]$SkipMarker = @(),
    [string[]]$ExtraGuiLock = @(),
    [string]$Only = '',
    [string]$Tags = '',
    [string]$Rerun = '',
    [int]$Repeat = 1,
    [switch]$NoNegative,
    [string]$BuildLabel = '',
    [switch]$KeepWork,
    # Every -List option is a plain string, so Test-HarnessListRequest checks its value (64), not the binder (1). An option
    # given no value at all (-List as the last argument) is still refused by the binder (1), as every option is.
    [string]$List = '',
    [string]$ListPlugin = '',
    [string]$ListParam = '',
    [string]$ListParamFile = '',
    [string]$ListValues = '',
    [switch]$SelfTest,
    [switch]$Portable,
    [string]$CollisionSample = '',
    [switch]$WriteSchema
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
    if ($Portable -and -not $SelfTest) { Write-Host 'USAGE: -Portable goes with -SelfTest: it picks the part of the self-test that runs on every platform'; Exit-Script 64 }
    if ($SelfTest) {
        Import-Module (Join-Path $PSScriptRoot 'tests/SelfTest.psm1') -ErrorAction Stop
        try { Exit-Script (Invoke-HarnessSelfTest -RepoRoot $PSScriptRoot -CollisionSample $CollisionSample -ExtraGuiLock $ExtraGuiLock -PortableOnly:$Portable) }
        catch { if ($_.Exception.Message -like 'REFUSED:*' -or $_.Exception.Message -like 'USAGE:*') { Write-Host $_.Exception.Message; Exit-Script 64 }; throw }
    }
    if ($WriteSchema) {
        Import-Module (Join-Path $PSScriptRoot 'src/Config.psm1') -ErrorAction Stop
        $schemaPath = Join-Path $PSScriptRoot 'schema/config.schema.json'
        [IO.File]::WriteAllText($schemaPath, (ConvertTo-HarnessJsonSchema), [Text.UTF8Encoding]::new($false))
        Write-Host 'schema/config.schema.json written'
        Exit-Script 0
    }

    foreach ($need in @(@('-Config', $Config), @('-PluginDir', $PluginDir), @('-ResultDir', $ResultDir))) {
        if (-not $need[1]) { Write-Host "USAGE: $($need[0]) is required"; Exit-Script 64 }
    }
    Import-Module (Join-Path $PSScriptRoot 'src/Scenarios.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/Suite.psm1') -ErrorAction Stop

    try {
        $ReaperExe = Get-HarnessReaperExe -Bound $PSBoundParameters
        $listRequest = Test-HarnessListRequest -Bound $PSBoundParameters # $null without -List
        $baseDir = (Get-Location -PSProvider FileSystem).ProviderPath
        $params = @{
            CfgDir = $CfgDir; Config = [IO.Path]::GetFullPath($Config, $baseDir); PluginDir = [IO.Path]::GetFullPath($PluginDir, $baseDir); ResultDir = [IO.Path]::GetFullPath($ResultDir, $baseDir)
            ReaperExe = $ReaperExe; SkipMarker = $SkipMarker; ExtraGuiLock = $ExtraGuiLock; Only = $Only; Repeat = $Repeat; NoNegative = $NoNegative; BuildLabel = $BuildLabel; KeepWork = $KeepWork
            List = $listRequest
        }
        foreach ($option in 'Tags', 'Rerun') { if ($PSBoundParameters.ContainsKey($option)) { $params[$option] = $PSBoundParameters[$option] } }
        $outcome = Invoke-HarnessSuite @params
        $exitCode = Complete-HarnessRun -Outcome $outcome -ResultDir $params.ResultDir
        Save-HarnessRerunState -Outcome $outcome -ConfigPath $params.Config
    } catch {
        $message = Hide-HarnessPaths $_.Exception.Message
        if ($message -like 'REFUSED:*' -or $message -like 'USAGE:*') { Write-Host $message; Exit-Script 64 }
        # Exit code 1 is for a criterion that was checked and not met; this run has no conclusion at all
        Write-Host "INCOMPLETE: the run stopped on an unexpected error and left no result file: $($message -replace '\s+', ' ')"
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
