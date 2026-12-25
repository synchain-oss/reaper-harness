#Requires -Version 7.4
# SPDX-License-Identifier: MIT
#
# reaper-harness, LUNA preview: exports audio from the LUNA you opened, with and without your plugins, and judges the files.
# A command of its own, with its own configuration and results; it is no part of a REAPER verdict. See docs/LUNA.md.
#   pwsh luna.ps1 -Config <luna.json> -LunaTools <directory of luna-tools> -LunaSdk <dist directory of the LUNA Builder SDK>
#                 -ResultDir <directory> [-PluginDir <directory with the .vst3 bundles you built>] [-Node <node executable>]
#                 [-AllowSound] [-SkipMarker <path>]... [-ExtraGuiLock <Local\name>]...
# It never starts, clicks, closes or ends LUNA, and only -AllowSound lets it make a sound. Windows only.
# The last line on screen starts with "LUNA PREVIEW: ". Exit codes: 0 all PASS, 1 a FAIL, 2 INCOMPLETE (no conclusion,
# never counted as PASS; also after Ctrl+C, but for a run that had a FAIL already or was at its end), 3 SKIPPED (LUNA is
# not running, a session is open in it, or this machine is in use), 64 refused or a usage error, before anything was
# created in LUNA.
#
# There is no param() on purpose. What the binder of PowerShell refuses (an option without its value, one given twice)
# ends a script with exit code 1, which is FAIL here, and it takes no option more than once. So the options are read below.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# With Ctrl+C no catch runs and no call returns, and PowerShell would end with 0, which is PASS here. The exit code is then
# left to the host, which ends with it: only where this script is all it runs, never somebody's prompt.
$alone = @(Get-PSCallStack).Count -eq 1
$ended = @{} # Code: what the run came to, also when it was stopped
$done = $false
try {
    Import-Module (Join-Path $PSScriptRoot 'src/Scenarios.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot 'src/LunaSuite.psm1') -ErrorAction Stop
    $baseDir = (Get-Location -PSProvider FileSystem).ProviderPath
    $params = @{ Ended = $ended }
    $line = [Collections.Generic.Queue[object]]::new([object[]]$args)
    while ($line.Count) {
        $given = $line.Dequeue()
        $option = 'Config', 'LunaTools', 'LunaSdk', 'ResultDir', 'PluginDir', 'Node', 'AllowSound', 'SkipMarker', 'ExtraGuiLock' | Where-Object { $given -is [string] -and $given.TrimEnd(':') -ieq "-$_" }
        if (-not $option) { throw "USAGE: unknown option or value: $given" }
        $listed = $option -cin 'SkipMarker', 'ExtraGuiLock'
        if ($params.ContainsKey($option) -and -not $listed) { throw "USAGE: -$option is given twice" }
        if ($option -ceq 'AllowSound') { $params.AllowSound = ($line.Count -and ($line.Peek() -is [bool] -or $line.Peek() -is [switch])) ? [bool]$line.Dequeue() : $true; continue } # -AllowSound:$false
        # At a prompt of PowerShell a,b is a list; from any other program it is one text
        $values = @(if ($line.Count) { $line.Dequeue() })
        if (-not $values.Count -or @($values | Where-Object { [string]::IsNullOrWhiteSpace($_) -or "$_".StartsWith('-') }).Count) { throw "USAGE: -$option needs a value" }
        if ($listed) {
            # Taken for one path, a list would name a file that is never there, and nobody would see that the marker is ignored
            if ("$values".Contains(',')) { throw "USAGE: -$option takes one value without a comma; repeat the option for each one" }
            $params[$option] = @(if ($params.ContainsKey($option)) { $params[$option] }) + @($values | ForEach-Object { [string]$_ })
        } elseif ($values.Count -gt 1) { throw "USAGE: -$option takes one value" }
        else { $params[$option] = [IO.Path]::GetFullPath([string]$values[0], $baseDir) }
    }
    $code = Invoke-HarnessLunaSuite @params
    $done = $true
} catch {
    # If Scenarios itself could not load, the path masker is unavailable
    $message = (Get-Command Hide-HarnessPaths -ErrorAction Ignore) ? (Hide-HarnessPaths $_.Exception.Message) : 'a module could not be loaded'
    if ($message -clike 'REFUSED:*' -or $message -clike 'USAGE:*') { Write-Host "LUNA PREVIEW: $message"; $code = 64 }
    else {
        # Exit code 1 is for a criterion that was checked and not met; this run has no conclusion at all
        Write-Host "LUNA PREVIEW: INCOMPLETE (the run stopped on an unexpected error and left no result: $($message -replace '\s+', ' '))"
        $code = 2
    }
    $done = $true
} finally {
    if (-not $done) {
        if ($null -eq $ended['Code']) {
            Write-Host "LUNA PREVIEW: INCOMPLETE ($($ended['Begun'] ? 'stopped, and there is no result; docs/LUNA.md says how to find a scratch session that was left' : 'stopped before anything was run'))"
            $ended.Code = 2
        }
        if ($alone) { $Host.SetShouldExit($ended.Code) }
    }
}
exit $code
