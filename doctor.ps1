#Requires -Version 7.4
# SPDX-License-Identifier: MIT
#
# Checks and initialisation for reaper-harness. Never starts REAPER.
#   pwsh doctor.ps1 -CfgDir <private configuration directory> -Init
#       creates the configuration directory (private plugins directory, minimal reaper.ini) and writes the sentinel
#   pwsh doctor.ps1 -Config <config.json>
#       validates the configuration (and its extensions) only
#   pwsh doctor.ps1 -CfgDir <dir> [-Config <config.json> -PluginDir <dir> [-SkipMarker <path>]... [-ReaperExe <exe>]]
#       checks the configuration directory; with -Config and -PluginDir also runs the same preflight as run.ps1
# -Init only takes over a directory that does not exist, an empty one, or one initialised before (with the
# sentinel); a directory with content but no sentinel is refused and nothing is written. A -CfgDir under AppData (or
# pointing there) is always refused, -Init included, and so is one with other characters than plain ASCII in its path.
# Exit codes: 0 ready to run, 2 the check itself failed on an unexpected error or was stopped with Ctrl+C, 3 run.ps1 would be SKIPPED, 64 refused
# by a guard or usage error.
[CmdletBinding()]
param(
    [string]$CfgDir = '',
    [switch]$Init,
    [string]$Config = '',
    [string]$PluginDir = '',
    [string[]]$SkipMarker = @(),
    # Not given: Get-HarnessReaperExe has the default, asked where it is needed. A default that throws in here would end the script with 1
    [string]$ReaperExe = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# With Ctrl+C no catch runs and no call returns, and PowerShell would end with 0, which means ready here. So the only way out
# is Exit-Script, and what comes to the finally below without it was stopped. The exit code is then left to the host, which
# ends with it: only where this script is all it runs, never somebody's prompt.
$alone = @(Get-PSCallStack).Count -eq 1
$done = $false; $exitCode = $null
function Exit-Script([AllowNull()][object]$Code) {
    if ($Code -isnot [int]) { Write-Host 'INCOMPLETE: what was run gave no exit code'; $Code = 2 } # nothing would end as 0, which reads as PASS
    $script:done = $true; exit $Code
}

try {
    Import-Module (Join-Path $PSScriptRoot 'src/Guard.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/Config.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/Extensions.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/States.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/Scenarios.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/Suite.psm1') -ErrorAction Stop

    try {
        if ($Init) {
            Assert-HarnessCfgSpelling $CfgDir # before anything is made
            $made = New-HarnessCfgDir $CfgDir
            Write-Host "initialised: sentinel and reaper.ini ready ($(Split-Path -Leaf $made.Dir))"
            Exit-Script 0
        }
        $conf = $null
        if ($Config) {
            $ext = Import-HarnessExtensions (Read-HarnessConfigExtensions $Config)
            $conf = Read-HarnessConfig -Path $Config -Kinds $ext.Kinds
            $states = Read-HarnessStates -Config $conf
            Write-Host ("[OK] configuration '{0}': {1} plugins, {2} layouts, {3} scenarios, {4} negative cases of its own, {5} extension kinds, {6} plugin states" -f $conf.Name, $conf.Plugins.Count, $conf.Layouts.Count,
                @($conf.Scenarios).Count, @($conf.Negative).Count, $ext.Kinds.Count, $states.get_Count())
            if (-not $CfgDir) { Exit-Script 0 }
        }
        $null = Assert-HarnessCfgDir $CfgDir # a bad path is refused; a missing sentinel is refused too
        Assert-HarnessCfgSpelling $CfgDir
        Write-Host '[OK] configuration directory (outside the default resource directory, with sentinel and reaper.ini)'
        $problems = [Collections.Generic.List[string]]::new()
        if ($conf -and $PluginDir) {
            $ReaperExe = Get-HarnessReaperExe -Bound $PSBoundParameters
            $pre = Get-HarnessPreflight -ReaperExe $ReaperExe -PluginDir $PluginDir -Config $conf -SkipMarkers $SkipMarker -ExtensionPreflight $ext.Preflight
            foreach ($r in $pre.Reasons) { $problems.Add((Hide-HarnessPaths $r)) }
            if (-not $pre.Reasons.Count) {
                $infos = [ordered]@{}
                foreach ($id in $pre.Plugins.get_Keys()) { $infos[$id] = $pre.Plugins[$id].Info }
                Assert-HarnessStateIdentity -States $states -Infos $infos
                Write-Host "[OK] REAPER $($pre.ReaperVersion); $($pre.Plugins.Count) plugin bundles readable; every plugin state belongs to its plugin; no other REAPER running; no skip marker"
            }
        } else {
            Write-Host '(no -Config and -PluginDir given: only the configuration directory was checked)'
        }
        foreach ($p in $problems) { Write-Host "[missing] $p" }
        if ($problems.Count) { Write-Host 'SKIPPED: run.ps1 would not run because of the items above'; Exit-Script 3 }
        Write-Host 'ready: run.ps1 can run'
        Exit-Script 0
    } catch {
        $message = Hide-HarnessPaths $_.Exception.Message
        if ($message -like 'REFUSED:*' -or $message -like 'USAGE:*') { Write-Host $message; Exit-Script 64 }
        Write-Host "the check stopped on an unexpected error: $($message -replace '\s+', ' ')"
        Exit-Script 2
    }
} catch {
    $done = $true # an error of its own, which PowerShell reports and ends with 1
    throw
} finally {
    if (-not $done) {
        if ($null -eq $exitCode) { Write-Host 'INCOMPLETE: stopped before it was finished'; $exitCode = 2 }
        if ($alone) { $Host.SetShouldExit($exitCode) }
    }
}
