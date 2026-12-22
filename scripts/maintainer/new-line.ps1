#!/usr/bin/env pwsh
# SPDX-License-Identifier: MIT
#
# Open a new feature line: create feature/<name> on GitHub at the newest dev, without a commit of its own. Without -Apply it only
# says what it would do. Run it with -Apply only after the maintainer has explicitly authorized this very line (CLAUDE.md, section
# 3, on long-lived branches); the script cannot check that. It creates a line and nothing else: an existing name is refused, and
# commits come in through feat/<slug> and a pull request. A name somebody creates between that question and the push is only noticed
# after it: an error. Before anything is sent:
#   - the name is feature/<name> and passes the public-text gate (dev, prod and feat/ are never a line);
#   - the gh credential resolves to the maintainer and every URL of origin names that maintainer and this repository;
#   - dev is fetched and GitHub has no branch of that name.
# The pre-push hook refuses long-lived branches unless HARNESS_ALLOW_LONGLIVED_PUSH is 1. This script sets it for its one push and
# puts the old value back; every other check of the hook stays on. Afterwards the branch is read back
# from GitHub.
#   pwsh scripts/maintainer/new-line.ps1 -Line feature/<name> [-Apply]
#   pwsh scripts/maintainer/new-line.ps1 -SelfTest

[CmdletBinding()]
param([switch]$SelfTest, [string]$Line, [switch]$Apply)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/HarnessGh.psm1') -Force

<# The commit a branch has on GitHub, '' when there is none. A failed question is an error, never "there is none". #>
function Get-RemoteTip {
    param([Parameter(Mandatory)][string]$Branch)
    $answer = (Invoke-HarnessGit @('ls-remote', '--heads', 'origin', "refs/heads/$Branch")).Out.Trim()
    if ($answer) { ($answer -split '\s+')[0] } else { '' }
}

function New-FeatureLine {
    param([AllowEmptyString()][string]$Line, [switch]$Apply)
    if (-not (Test-HarnessFeatureLine $Line)) { throw "-Line must be feature/<name> (lowercase letters, digits, . and -), got '$Line'" }
    Assert-PublicText $Line 'line name'
    Initialize-HarnessIdentity
    Assert-HarnessPushUrl (Get-HarnessRepoRoot)
    Invoke-HarnessGitLocked { Invoke-HarnessGit @('fetch', '--no-tags', 'origin', '+refs/heads/dev:refs/remotes/origin/dev') | Out-Null } | Out-Null
    $sha = (Invoke-HarnessGit @('rev-parse', '--verify', 'refs/remotes/origin/dev^{commit}')).Out.Trim()
    if ($sha -cnotmatch '^[0-9a-f]{40}\z') { throw "origin/dev does not resolve to a commit: '$sha'" }
    $there = Get-RemoteTip $Line
    if ($there) { throw "$Line exists on GitHub already (at $there); nothing is changed" }
    if (-not $Apply) { return "Dry run: would create $Line at origin/dev $sha. Use -Apply only once the maintainer has authorized this line" }
    $before = $env:HARNESS_ALLOW_LONGLIVED_PUSH
    try {
        $env:HARNESS_ALLOW_LONGLIVED_PUSH = '1'
        $answer = (Invoke-HarnessGit @('push', '--porcelain', 'origin', "${sha}:refs/heads/$Line")).Out
    } finally { $env:HARNESS_ALLOW_LONGLIVED_PUSH = $before }
    # somebody can create the same name between the question and the push: git marks a new branch with *, a moved one with a space
    if ($answer -cnotmatch "(?m)^\*\t${sha}:refs/heads/$([regex]::Escape($Line))\t") { throw "$Line was not created by this push; somebody else may have created it just before. Look at it on GitHub" }
    $now = Get-RemoteTip $Line
    if ($now -cne $sha) { throw "$Line was pushed at $sha, but GitHub answers '$now'" }
    "Created $Line at origin/dev $sha"
}

function Invoke-SelfTest {
    $cases = New-HarnessCases
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "harness-line-selftest-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $savedToken = $env:GH_TOKEN
    $savedSwitch = $env:HARNESS_ALLOW_LONGLIVED_PUSH
    $goodUrl = 'https://DLsnows@github.com/synchain-oss/reaper-harness.git'
    $devSha = 'a' * 40
    $log = [System.Collections.Generic.List[string]]::new()
    $locked = [System.Collections.Generic.List[string]]::new()
    $state = @{ Login = 'DLsnows'; Url = $goodUrl; Dev = $devSha; Tip = ''; AfterPush = $devSha; Ask = 0; Push = 0; Flag = '*'; Switch = @() }
    $routes = [ordered]@{
        '^gh auth token --user DLsnows$' = { 'tok-selftest' }
        '^gh api user --jq \.login$'     = { $state.Login }
        'remote get-url'                 = { $state.Url }
        ' fetch '                        = { '' }
        'rev-parse'                      = { $state.Dev }
        'ls-remote'                      = { @{ Code = $state.Ask; Out = $(if ($state.Tip) { "$($state.Tip)`trefs/heads/feature/example" } else { '' }); Err = 'fatal: unable to access' } }
        ' push '                         = {
            $state.Switch = @("$env:HARNESS_ALLOW_LONGLIVED_PUSH")
            if (-not $state.Push) { $state.Tip = $state.AfterPush }
            @{ Code = $state.Push; Out = "To $goodUrl`n$($state.Flag)`t${devSha}:refs/heads/feature/example`t[answer]`nDone"; Err = 'pre-push refused' }
        }
    }
    $pushes = { @($log | Where-Object { $_ -match ' push ' }) }
    # a refusal comes back as text: a run that was meant to pass then turns its own case red, by name
    $run = {
        param([string]$lineName = 'feature/example', [switch]$really)
        $log.Clear(); $locked.Clear(); $state.Switch = @()
        try { New-FeatureLine -Line $lineName -Apply:$really } catch { "threw: $($_.Exception.Message)" }
    }
    try {
        New-HarnessSelfTestNeedles -Directory $tmp | Out-Null
        Set-HarnessFake (New-HarnessFake -Routes $routes -Log $log)
        Set-HarnessLockImpl { param($name, $block) $locked.Add($name); & $block }
        $env:HARNESS_ALLOW_LONGLIVED_PUSH = $null

        $dry = & $run
        Add-HarnessCase $cases 'without -Apply nothing is pushed, and the answer names the line and the commit' $false (-not ($dry -match "^Dry run: would create feature/example at origin/dev $devSha" -and @(& $pushes).Count -eq 0))
        $made = & $run -really
        $sent = @(& $pushes)
        Add-HarnessCase $cases 'with -Apply exactly origin/dev is pushed to the new name, once' $false (-not ($made -ceq "Created feature/example at origin/dev $devSha" -and $sent.Count -eq 1 -and $sent[0] -cmatch " push --porcelain origin ${devSha}:refs/heads/feature/example$"))
        Add-HarnessCase $cases 'the push has no force and keeps the hook' $false (@($sent | Where-Object { $_ -match '--force|--no-verify| -f |\+[0-9a-f]' }).Count -gt 0)
        Add-HarnessCase $cases 'the switch is 1 during the push' $false (($state.Switch -join ',') -cne '1')
        Add-HarnessCase $cases 'the switch is gone after the push' $false ([bool]$env:HARNESS_ALLOW_LONGLIVED_PUSH)
        $order = { param($pattern) for ($k = 0; $k -lt $log.Count; $k++) { if ($log[$k] -match $pattern) { return $k } }; -1 }
        Add-HarnessCase $cases 'identity, URLs, the newest dev and the question for the name all come before the push' $false (-not (
                (& $order '^gh api user') -ge 0 -and (& $order 'remote get-url') -gt (& $order '^gh api user') -and (& $order 'fetch --no-tags origin \+refs/heads/dev:refs/remotes/origin/dev$') -gt (& $order 'remote get-url') -and
                (& $order 'rev-parse --verify refs/remotes/origin/dev') -gt (& $order ' fetch ') -and (& $order 'ls-remote --heads origin refs/heads/feature/example$') -gt (& $order ' fetch ') -and (& $order ' push ') -gt (& $order 'ls-remote')))
        Add-HarnessCase $cases 'dev is fetched under the git lock' $false (($locked -join ',') -cne 'git')

        # -Apply on every refusal: a dry run that refuses proves nothing about the push
        $state.Tip = 'b' * 40
        Add-HarnessCase $cases 'the line exists on GitHub: refused, nothing is pushed' $true ((& $run -really) -match "exists on GitHub already \(at b{40}\)" -and @(& $pushes).Count -eq 0)
        $state.Tip = $devSha
        Add-HarnessCase $cases 'the line exists at the same commit: refused as well' $true ((& $run -really) -match 'exists on GitHub already' -and @(& $pushes).Count -eq 0)
        $state.Tip = ''; $state.Ask = 128
        Add-HarnessCase $cases 'GitHub cannot be asked for the name: an error, not a free name' $true ((& $run -really) -match '^threw: git ls-remote' -and @(& $pushes).Count -eq 0)
        $state.Ask = 0; $state.Dev = 'origin/dev'
        Add-HarnessCase $cases 'origin/dev does not resolve to a commit' $true ((& $run -really) -match 'does not resolve to a commit' -and @(& $pushes).Count -eq 0)
        $state.Dev = $devSha
        foreach ($notLine in @('', 'dev', 'prod', 'main', 'feat/example', 'feature/', 'feature/a/b', 'feature/-x', 'Feature/example', 'feature/Example', 'refs/heads/feature/example', "feature/example$([char]0x200B)")) {
            $refused = & $run $notLine -really
            Add-HarnessCase $cases "not a feature line: '$notLine'" $true ($refused -match '^threw: -Line must be feature/<name>' -and $log.Count -eq 0)
        }
        Add-HarnessCase $cases 'a name that fails the public-text gate' $true ((& $run ('feature/r' + 'h-03-x') -really) -match '^threw: line name failed the public-text check' -and @(& $pushes).Count -eq 0)
        $state.Login = 'someone-else'
        Add-HarnessCase $cases 'another gh account: no question to git and no push' $true ((& $run -really) -match 'resolves to someone-else' -and @($log | Where-Object { $_ -match '^git .*(fetch|ls-remote| push )' }).Count -eq 0)
        $state.Login = 'DLsnows'; $state.Url = 'https://DLsnows@github.com/someone/reaper-harness.git'
        Add-HarnessCase $cases 'origin is another repository: no push' $true ((& $run -really) -match 'URL of origin must be' -and @(& $pushes).Count -eq 0)
        $state.Url = $goodUrl; $state.Push = 1; $env:HARNESS_ALLOW_LONGLIVED_PUSH = '0'
        Add-HarnessCase $cases 'the hook refuses the push: an error' $true ((& $run -really) -match '^threw: git push')
        Add-HarnessCase $cases 'after a failed push the switch has its old value' $false ($env:HARNESS_ALLOW_LONGLIVED_PUSH -cne '0')
        $env:HARNESS_ALLOW_LONGLIVED_PUSH = $null
        $state.Push = 0; $state.Tip = ''
        foreach ($flag in ' ', '=', '+') {
            $state.Flag = $flag; $state.Tip = ''
            Add-HarnessCase $cases "the push did not create the branch (git answers '$flag'): an error" $true ((& $run -really) -match '^threw: feature/example was not created by this push')
        }
        $state.Flag = '*'; $state.Tip = ''; $state.AfterPush = 'c' * 40
        Add-HarnessCase $cases 'GitHub answers another commit after the push: an error' $true ((& $run -really) -match '^threw: feature/example was pushed at')
        $selfText = Get-Content -Raw -LiteralPath $PSCommandPath
        Add-HarnessCase $cases 'source hygiene: new-line.ps1' $false (@(Get-HarnessSourceProblems -Text $selfText -Name 'new-line.ps1').Count -gt 0)
    } catch {
        # a crash does not hide what already turned red by name
        Write-HarnessFailedCases $cases
        throw
    } finally {
        Set-HarnessFake $null
        Set-HarnessLockImpl $null
        Set-HarnessNeedles
        $env:GH_TOKEN = $savedToken
        $env:HARNESS_ALLOW_LONGLIVED_PUSH = $savedSwitch
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Complete-HarnessSelfTest $cases 'new-line'
}

if ($SelfTest) { exit [int]@(Invoke-SelfTest)[-1] }
Write-Output (New-FeatureLine -Line $Line -Apply:$Apply)
