#!/usr/bin/env pwsh
# SPDX-License-Identifier: MIT
#
# Push the current sub-branch: exactly the checked commit to refs/heads/feat/<slug>. There is no force option; long-lived
# branches and a detached HEAD are refused; an already pushed branch may only fast-forward. Before anything is sent:
#   - the gh credential resolves to the maintainer (GH_TOKEN of this process) and every push URL and fetch URL of origin
#     names that maintainer and this repository (git's credential helper picks the credential by the user name in the URL);
#   - the branch name passes the public-text gate; the working tree is clean (the commits are what is pushed);
#   - every new commit (not on origin/dev, not on the feature line given with -Line, not on the remote branch) has the maintainer as author and committer
#     and passes the message rules of scripts/check-commits.mjs (subject, sign-off, no AI attribution, privacy);
#   - scripts/check-privacy.mjs --commits finds nothing in those commits;
#   - scripts/check-secrets.mjs proves that the pinned gitleaks really scanned them and found nothing (HARNESS_GITLEAKS / git config harness.gitleaks).
# The push itself goes through the pre-push hook as usual; there is no --no-verify.
#   pwsh scripts/maintainer/push.ps1 -Line feature/<name> [-Repo <worktree>]
#   pwsh scripts/maintainer/push.ps1 -SelfTest

[CmdletBinding()]
param([switch]$SelfTest, [string]$Repo, [string]$Line)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'lib/HarnessGh.psm1') -Force

$FieldSep = [string][char]0x1f
$RecordSep = [string][char]0x1e
$Maintainer = 'DLsnows'
$MaintainerEmail = 'noreply@synchain.ca'

<#
  git remote get-url has already expanded pushurl and insteadOf: these are the addresses git really uses. A remote can hold several
  push URLs and git pushes to all of them, so --all, every one must be right; the fetch URL too, since new commits are measured against it.
#>
function Assert-PushUrl {
    param([Parameter(Mandatory)][string]$Worktree)
    $want = "^https://$([regex]::Escape((Get-HarnessMaintainer)))@github\.com/$([regex]::Escape((Get-HarnessRepo)))(?:\.git)?$"
    $sets = [ordered]@{ push = @('remote', 'get-url', '--push', '--all', 'origin'); fetch = @('remote', 'get-url', '--all', 'origin') }
    foreach ($direction in $sets.get_Keys()) {
        $urls = @(((Invoke-HarnessGit $sets[$direction] -Repo $Worktree).Out -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $urls.Count -or @($urls | Where-Object { $_ -notmatch $want }).Count) {
            throw "every $direction URL of origin must be https://$(Get-HarnessMaintainer)@github.com/$(Get-HarnessRepo) (.git optional); nothing is pushed"
        }
    }
}

<# New commits: reachable from the head, not from origin/dev (the line may have been updated from it), its feature line or the remote branch. #>
function Get-NewCommits {
    param([Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)][string[]]$RevArgs)
    $format = "--format=$($RecordSep)%H$($FieldSep)%an$($FieldSep)%ae$($FieldSep)%cn$($FieldSep)%ce$($FieldSep)%P$($FieldSep)%B"
    $raw = (Invoke-HarnessGit (@('log', $format) + $RevArgs) -Repo $Worktree).Out
    foreach ($rec in ($raw -split $RecordSep | Where-Object { $_.Trim() })) {
        $f = $rec.TrimStart("`n") -split $FieldSep, 7
        [pscustomobject]@{
            Sha = $f[0]; Author = "$($f[1]) <$($f[2])>"; Committer = "$($f[3]) <$($f[4])>"
            Parents = @($f[5] -split '\s+' | Where-Object { $_ }).Count; Message = $f[6]
        }
    }
}

<# Problems of one commit; empty = fine. Author and committer are checked here; the message rules are those of check-commits.mjs. #>
function Get-CommitProblems {
    param([Parameter(Mandatory)]$Commit)
    $want = "$Maintainer <$MaintainerEmail>"
    $problems = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-HarnessSameText $Commit.Author $want)) { $problems.Add("author is not $want") }
    if (-not (Test-HarnessSameText $Commit.Committer $want)) { $problems.Add("committer is not $want") }
    foreach ($e in @(Get-MessageErrors $Commit.Message -Merge:($Commit.Parents -gt 1))) { $problems.Add($e) }
    $problems.ToArray()
}

function Invoke-Push {
    param([Parameter(Mandatory)][string]$Worktree, [AllowEmptyString()][string]$Line)
    if (-not (Test-HarnessFeatureLine $Line)) { throw "-Line must be feature/<name> (the line this branch belongs to), got '$Line'" }
    Initialize-HarnessIdentity
    Assert-PushUrl $Worktree
    $branch = (Invoke-HarnessGit @('symbolic-ref', '--quiet', '--short', 'HEAD') -Repo $Worktree -AllowFail).Out.Trim()
    if ($branch -cnotmatch '^feat/[a-z0-9][a-z0-9-]*$') { throw "Only feat/<slug> sub-branches are pushed; the current branch is '$branch'" }
    Assert-PublicText $branch 'branch name'
    $dirty =(Invoke-HarnessGit @('status', '--porcelain') -Repo $Worktree).Out.Trim()
    if ($dirty) { throw 'The working tree is not clean: commit or clean up before pushing' }
    $headSha = (Invoke-HarnessGit @('rev-parse', 'HEAD') -Repo $Worktree).Out.Trim()
    Invoke-HarnessGitLocked {
        Invoke-HarnessGit @('fetch', '--no-tags', 'origin', '+refs/heads/dev:refs/remotes/origin/dev', "+refs/heads/${Line}:refs/remotes/origin/$Line") -Repo $Worktree | Out-Null
    } | Out-Null
    $remote = (Invoke-HarnessGit @('ls-remote', '--heads', 'origin', "refs/heads/$branch") -Repo $Worktree).Out.Trim()
    $range = @($headSha, '--not', 'origin/dev', "origin/$Line")
    if ($remote) {
        $old = ($remote -split '\s+')[0]
        if ((Invoke-HarnessGit @('merge-base', '--is-ancestor', $old, $headSha) -Repo $Worktree -AllowFail).Code -ne 0) {
            throw "Remote $branch is not an ancestor of HEAD: an already pushed branch may only fast-forward, no force-push"
        }
        if ($old -eq $headSha) { return "$branch is up to date ($($headSha.Substring(0, 7))), nothing to push" }
        $range += $old
    }
    $commits = @(Get-NewCommits -Worktree $Worktree -RevArgs $range)
    if (-not $commits.Count) { throw "No new commits relative to origin/dev and origin/${Line}: nothing to push" }
    $bad = foreach ($c in $commits) {
        $p = @(Get-CommitProblems $c)
        if ($p.Count) { "$($c.Sha.Substring(0, 7)): $($p -join '; ')" }
    }
    if (@($bad).Count) { throw "Commit check failed, nothing is pushed: $(@($bad) -join ' | ')" }
    $priv = Invoke-HarnessNodeScript 'scripts/check-privacy.mjs' (@('--commits') + $range + @(Get-HarnessNeedleArgs)) -AllowFail
    if ($priv.Code -ne 0) {
        $detail = @((($priv.Out + "`n" + $priv.Err) -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 5)
        throw "Privacy check found something in the new commits, nothing is pushed: $($detail -join ' | ')"
    }
    if (-not (Get-HarnessSetting -Env 'HARNESS_GITLEAKS' -GitKey 'harness.gitleaks')) { throw 'gitleaks is not configured: set HARNESS_GITLEAKS or git config harness.gitleaks' }
    # the tool runs in the repository root of this checkout, the commits are those of the worktree: the path must not depend on where it runs
    $scanDir = [IO.Path]::GetFullPath($Worktree, (Get-Location -PSProvider FileSystem).ProviderPath)
    $scan = Invoke-HarnessNodeScript 'scripts/check-secrets.mjs' (@('--repo', $scanDir, '--commits') + $range) -AllowFail
    # it says whether gitleaks found something or did not finish, and shows gitleaks' own output (run with --redact, it holds no secret)
    if ($scan.Code -ne 0) { throw "Secret scan of the new commits, nothing is pushed: $(($scan.Out + "`n" + $scan.Err).Trim())" }
    # exactly the commit that was checked: HEAD could have moved in the meantime
    Invoke-HarnessGit @('push', 'origin', "${headSha}:refs/heads/$branch") -Repo $Worktree | Out-Null
    "Pushed $branch at $($headSha.Substring(0, 7))"
}

function Invoke-SelfTest {
    $cases = New-HarnessCases
    $goodUrl = 'https://DLsnows@github.com/synchain-oss/reaper-harness.git'
    $me = 'DLsnows'
    $mail = 'noreply@synchain.ca'
    $goodMsg = "feat(example): add the example module`n`nBody text.`n`nSigned-off-by: DLsnows <noreply@synchain.ca>"
    $makeCommit = { param($author = "$me|$mail", $committer = "$me|$mail", $parents = 'b' * 40, $message = $goodMsg)
        $a = $author -split '\|'; $c = $committer -split '\|'
        "$RecordSep$('c' * 40)$FieldSep$($a[0])$FieldSep$($a[1])$FieldSep$($c[0])$FieldSep$($c[1])$FieldSep$parents$FieldSep$message" }
    $state = @{ Branch = 'feat/example'; Dirty = ''; Remote = ''; Ancestor = 0; Leaks = 0; LeakErr = ''; Privacy = 0; Token = 0; Login = 'DLsnows'; Url = $goodUrl; FetchUrl = $goodUrl; Log = (& $makeCommit) }
    # git remote get-url without --all answers with the first URL only: the fake answers the way git does
    $urlAnswer = { param($argv, $value) if ($argv -contains '--all') { $value } else { @($value -split "`n")[0] } }
    $log = [System.Collections.Generic.List[string]]::new()
    $headSha = 'a' * 40
    $routes = [ordered]@{
        '^gh auth token --user DLsnows$' = { @{ Code = $state.Token; Out = $(if ($state.Token) { '' } else { 'tok-selftest' }); Err = '' } }
        '^gh api user --jq \.login$'     = { $state.Login }
        'remote get-url --push'          = { param($argv) & $urlAnswer $argv $state.Url }
        'remote get-url'                 = { param($argv) & $urlAnswer $argv $state.FetchUrl }
        'symbolic-ref'                   = { @{ Code = $(if ($state.Branch) { 0 } else { 1 }); Out = $state.Branch; Err = '' } }
        'status --porcelain'             = { $state.Dirty }
        'rev-parse HEAD'                 = { $headSha }
        ' fetch '                        = { '' }
        'ls-remote'                      = { $state.Remote }
        'merge-base'                     = { @{ Code = $state.Ancestor; Out = ''; Err = '' } }
        ' log --format='                 = { $state.Log }
        'check-privacy\.mjs --commits'   = { @{ Code = $state.Privacy; Out = $(if ($state.Privacy) { '[stand-in] finding' } else { '' }); Err = '' } }
        'check-secrets\.mjs --repo'      = { @{ Code = $state.Leaks; Out = ''; Err = $state.LeakErr } }
        ' push '                         = { '' }
    }
    $savedLeaks = $env:HARNESS_GITLEAKS
    $savedToken = $env:GH_TOKEN
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "harness-push-selftest-$PID"
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        $env:HARNESS_GITLEAKS = 'gitleaks-fake'
        # the message rules (check-commits.mjs through lib/maint.mjs) run for real with a needle file of the self-test; only the
        # scan of the history by the privacy tool is faked, as there is no real history behind the fake commits
        New-HarnessSelfTestNeedles -Directory $tmp | Out-Null
        Set-HarnessFake (New-HarnessFake -Routes $routes -Log $log)
        $lockNames = [System.Collections.Generic.List[string]]::new()
        Set-HarnessLockImpl { param($name, $sb) $lockNames.Add($name); & $sb }
        # a refusal comes back as text: a run that was meant to pass then turns its own case red, by name
        $run = { $log.Clear(); try { Invoke-Push -Worktree 'wt' -Line 'feature/example' } catch { "threw: $($_.Exception.Message)" } }
        $r = & $run
        $push = @($log | Where-Object { $_ -match ' push ' })
        Add-HarnessCase $cases 'new branch: pushes the checked commit to refs/heads/feat/<slug> after the secret scan of only the new commits' $false (-not (
                $r -match '^Pushed' -and $push.Count -eq 1 -and $push[0] -match "push origin ${headSha}:refs/heads/feat/example$" -and
                @($log | Where-Object { $_ -match "check-secrets\.mjs --repo \S*wt --commits $headSha --not origin/dev origin/feature/example$" }).Count -eq 1))
        Add-HarnessCase $cases 'the secret scan gets the absolute path of the worktree: it runs in another directory' $false (-not @($log | Where-Object { $_ -match 'check-secrets\.mjs --repo (\S+) --commits' -and [IO.Path]::IsPathFullyQualified($Matches[1]) }).Count)
        # the scans of CI go through the same script, so its verdict and its log options hold there too
        $ciLines = @(Get-Content -LiteralPath (Join-Path (Get-HarnessRepoRoot) '.github/workflows/ci.yml'))
        Add-HarnessCase $cases 'CI scans the pull request commits with the same script' $false (@($ciLines | Where-Object { $_ -match 'node scripts/check-secrets\.mjs --commits "\$BASE_SHA\.\.\$HEAD_SHA"' }).Count -ne 1)
        Add-HarnessCase $cases 'CI scans the pushed commits with the same script' $false (@($ciLines | Where-Object { $_ -match 'node scripts/check-secrets\.mjs --commits "\$BEFORE\.\.\$AFTER"' }).Count -ne 1)
        Add-HarnessCase $cases 'CI does not run gitleaks over commits on its own' $false (@($ciLines | Where-Object { $_ -match '--log-opts=|\$HARNESS_GITLEAKS"? git ' }).Count -ne 0)
        $first = { param($pattern) for ($k = 0; $k -lt $log.Count; $k++) { if ($log[$k] -match $pattern) { return $k } }; -1 }
        Add-HarnessCase $cases 'identity, push URL, commit check, privacy and gitleaks all come before the push' $false (-not (
                $env:GH_TOKEN -eq 'tok-selftest' -and (& $first '^gh api user') -ge 0 -and (& $first 'remote get-url --push') -gt (& $first '^gh api user') -and
                (& $first 'remote get-url --all') -gt (& $first '^gh api user') -and
                (& $first ' log --format=') -gt (& $first 'remote get-url --push') -and (& $first ' log --format=') -gt (& $first 'remote get-url --all') -and
                (& $first 'check-privacy.mjs --commits') -gt (& $first ' log --format=') -and
                (& $first 'check-secrets\.mjs --repo') -gt (& $first 'check-privacy.mjs --commits') -and (& $first ' push origin ') -gt (& $first 'check-secrets\.mjs --repo')))
        Add-HarnessCase $cases 'origin/dev and the feature line are fetched, under the git lock, before the new-commit range is taken' $false (-not (
                (& $first 'fetch --no-tags origin \+refs/heads/dev:refs/remotes/origin/dev \+refs/heads/feature/example:refs/remotes/origin/feature/example$') -ge 0 -and
                (& $first 'fetch --no-tags') -lt (& $first ' log --format=') -and $lockNames -contains 'git'))
        Add-HarnessCase $cases 'the new-commit range excludes origin/dev and the feature line' $false (@($log | Where-Object { $_ -match "check-privacy\.mjs --commits $headSha --not origin/dev origin/feature/example --needles" }).Count -ne 1)

        foreach ($id in @(
                @{ Label = 'gh credential resolves to another account'; Key = 'Login'; Value = 'someone-else' },
                @{ Label = 'no gh credential for the maintainer on this machine'; Key = 'Token'; Value = 1 },
                @{ Label = 'push URL without the maintainer user name'; Key = 'Url'; Value = 'https://github.com/synchain-oss/reaper-harness.git' },
                @{ Label = 'push URL with another account'; Key = 'Url'; Value = 'https://someone@github.com/synchain-oss/reaper-harness.git' },
                @{ Label = 'push URL pointing at another repository'; Key = 'Url'; Value = 'https://DLsnows@github.com/someone/reaper-harness.git' },
                @{ Label = 'a second push URL pointing at another repository'; Key = 'Url'; Value = "$goodUrl`nhttps://DLsnows@github.com/someone/reaper-harness.git" },
                @{ Label = 'no push URL at all'; Key = 'Url'; Value = '' },
                @{ Label = 'fetch URL pointing at another repository'; Key = 'FetchUrl'; Value = 'https://DLsnows@github.com/someone/reaper-harness.git' },
                @{ Label = 'a second fetch URL pointing at another repository'; Key = 'FetchUrl'; Value = "$goodUrl`nhttps://DLsnows@github.com/someone/reaper-harness.git" },
                @{ Label = 'no fetch URL at all'; Key = 'FetchUrl'; Value = '' })) {
            $saved = $state[$id.Key]; $state[$id.Key] = $id.Value; $log.Clear()
            Add-HarnessCase $cases "wrong identity, no push: $($id.Label)" $true ((Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' }) -and -not @($log | Where-Object { $_ -match ' push |check-secrets|check-privacy' }).Count)
            $state[$id.Key] = $saved
        }
        & $run | Out-Null
        Add-HarnessCase $cases 'push command has no force and no --no-verify' $false (@($log | Where-Object { $_ -match ' push .*(--force|-f\b|--no-verify|\+HEAD|\+[0-9a-f]|--mirror)' }).Count -gt 0)

        $state.Remote = "$('b' * 40)`trefs/heads/feat/example"
        & $run | Out-Null
        Add-HarnessCase $cases 'already pushed: only the increment is checked and scanned' $false (@($log | Where-Object { $_ -match "check-secrets\.mjs --repo \S*wt --commits $headSha --not origin/dev origin/feature/example $('b' * 40)$" }).Count -ne 1)
        $state.Ancestor = 1
        Add-HarnessCase $cases 'remote is not an ancestor (would need force)' $true (Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' })
        $state.Ancestor = 0
        $state.Remote = "$headSha`trefs/heads/feat/example"
        $log.Clear(); $msg = Invoke-Push -Worktree 'wt' -Line 'feature/example'
        Add-HarnessCase $cases 'remote already at HEAD: nothing to push, no push command' $false (-not ($msg -match 'up to date' -and -not @($log | Where-Object { $_ -match ' push ' }).Count))
        $state.Remote = ''

        # the verdict on the output of gitleaks has its own cases, with the real tool, in scripts/check-secrets.mjs --self-test
        foreach ($scanCase in @(
                @{ Label = 'gitleaks reported findings'; Code = 1; Err = 'gitleaks reported findings: Finding:     REDACTED' },
                @{ Label = 'gitleaks did not finish'; Code = 1; Err = 'gitleaks did not finish normally (it logged an error under exit code 0, the range was not scanned): ERR [git] fatal' },
                @{ Label = 'the script itself failed'; Code = 64; Err = 'usage: check-secrets.mjs' })) {
            $state.Leaks = $scanCase.Code; $state.LeakErr = $scanCase.Err; $log.Clear()
            $scanRefused = Get-ThrownMessage { Invoke-Push -Worktree 'wt' -Line 'feature/example' }
            Add-HarnessCase $cases "secret scan refused ($($scanCase.Label)): no push, and the message says what it said" $true ([bool]$scanRefused -and $scanRefused.Contains($scanCase.Err) -and -not @($log | Where-Object { $_ -match ' push ' }).Count)
        }
        $state.Leaks = 0; $state.LeakErr = ''
        $env:HARNESS_GITLEAKS = $null
        $withoutLeaks = [ordered]@{ ' config --get harness\.gitleaks' = { @{ Code = 1; Out = ''; Err = '' } } }
        foreach ($k in $routes.Keys) { $withoutLeaks[$k] = $routes[$k] }
        Set-HarnessFake (New-HarnessFake -Routes $withoutLeaks -Log $log)
        $log.Clear()
        $unconfigured = Get-ThrownMessage { Invoke-Push -Worktree 'wt' -Line 'feature/example' }
        Add-HarnessCase $cases 'gitleaks not configured: no push, and the reason is the missing setting' $true ([bool]$unconfigured -and $unconfigured -match 'gitleaks is not configured' -and -not @($log | Where-Object { $_ -match ' push ' }).Count)
        Set-HarnessFake (New-HarnessFake -Routes $routes -Log $log)
        $env:HARNESS_GITLEAKS = 'gitleaks-fake'
        $state.Privacy = 1; $log.Clear()
        Add-HarnessCase $cases 'privacy finding in the new commits: no push' $true ((Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' }) -and -not @($log | Where-Object { $_ -match ' push |check-secrets' }).Count)
        $state.Privacy = 0

        $commitCase = {
            param($label, $record, $expectBad)
            $state.Log = $record; $log.Clear()
            $thrown = Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' }
            Add-HarnessCase $cases "commit check: $label" $expectBad ($(if ($expectBad) { $thrown -and -not @($log | Where-Object { $_ -match ' push ' }).Count } else { $thrown }))
        }
        & $commitCase 'a clean commit passes' (& $makeCommit) $false
        & $commitCase 'author is someone else' (& $makeCommit -author 'Someone|someone@example.com') $true
        & $commitCase 'author has the right name but another email' (& $makeCommit -author "$me|other@example.com") $true
        & $commitCase 'committer is someone else' (& $makeCommit -committer 'Someone|someone@example.com') $true
        $zeroWidth = [string][char]0x200B
        & $commitCase 'author name with a zero-width space behind it' (& $makeCommit -author "$me$zeroWidth|noreply@synchain.ca") $true
        & $commitCase 'author email with a zero-width space behind it' (& $makeCommit -author "$me|noreply@synchain.ca$zeroWidth") $true
        & $commitCase 'committer name with a zero-width space behind it' (& $makeCommit -committer "$me$zeroWidth|noreply@synchain.ca") $true
        & $commitCase 'committer email with a zero-width space behind it' (& $makeCommit -committer "$me|noreply@synchain.ca$zeroWidth") $true
        & $commitCase 'no Signed-off-by' (& $makeCommit -message "feat(example): add it`n`nBody.") $true
        & $commitCase 'Signed-off-by of someone else' (& $makeCommit -message "feat(example): add it`n`nSigned-off-by: Someone <someone@example.com>") $true
        & $commitCase 'AI attribution trailer' (& $makeCommit -message "$goodMsg`nCo-Authored-By: A Name <a@example.com>") $true
        & $commitCase 'a trailer other than Signed-off-by' (& $makeCommit -message "feat(example): add it`n`nReviewed-by: Someone`nSigned-off-by: DLsnows <noreply@synchain.ca>") $true
        & $commitCase 'subject without type(scope)' (& $makeCommit -message "add the example module`n`nSigned-off-by: DLsnows <noreply@synchain.ca>") $true
        & $commitCase 'merge commit needs no subject or sign-off' (& $makeCommit -parents "$('b' * 40) $('d' * 40)" -message "Merge branch 'feature/example' into feat/example") $false
        & $commitCase 'merge commit by someone else' (& $makeCommit -parents "$('b' * 40) $('d' * 40)" -author 'Someone|someone@example.com' -message "Merge branch 'feature/example' into feat/example") $true
        & $commitCase 'one bad commit among good ones' ((& $makeCommit) + (& $makeCommit -author 'Someone|someone@example.com')) $true
        $state.Log = ''
        Add-HarnessCase $cases 'no new commits relative to origin/dev and the feature line: nothing to push' $true (Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' })
        $state.Log = (& $makeCommit)

        foreach ($notLine in @('', 'dev', 'prod', 'feat/example', 'Feature/Example', "feature/example$([char]0x200B)")) {
            $log.Clear()
            Add-HarnessCase $cases "not a feature line: '$notLine'" $true ((Get-ThrownMessage { Invoke-Push -Worktree 'wt' -Line $notLine }) -match '^-Line must be feature/<name>' -and $log.Count -eq 0)
        }
        $log.Clear()
        Invoke-Push -Worktree 'wt' -Line 'feature/other-2' | Out-Null
        Add-HarnessCase $cases 'a second feature line: the range is taken against that line' $false (@($log | Where-Object { $_ -match "check-secrets\.mjs --repo \S*wt --commits $headSha --not origin/dev origin/feature/other-2( $('b' * 40))?$" }).Count -ne 1)
        foreach ($b in 'feature/example', 'dev', 'prod', 'main', 'fix/example', 'feat/Bad_Name', 'feat/Example') {
            $state.Branch = $b
            Add-HarnessCase $cases "branch $b is refused" $true (Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' })
        }
        $state.Branch = 'feat/r' + 'h-03-x'; $log.Clear()
        $cardBranch = Get-ThrownMessage { Invoke-Push -Worktree 'wt' -Line 'feature/example' }
        Add-HarnessCase $cases 'a branch name that fails the public-text gate: no push' $true ($cardBranch -match '^branch name failed the public-text check' -and -not @($log | Where-Object { $_ -match ' push ' }).Count)
        $state.Branch = ''
        Add-HarnessCase $cases 'detached HEAD' $true (Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' })
        $state.Branch = 'feat/example'; $state.Dirty = ' M x.txt'
        Add-HarnessCase $cases 'working tree is not clean' $true (Test-Throws { Invoke-Push -Worktree 'wt' -Line 'feature/example' })
        $state.Dirty = ''
        $selfText = Get-Content -Raw -LiteralPath $PSCommandPath
        Add-HarnessCase $cases 'source hygiene: push.ps1' $false (@(Get-HarnessSourceProblems -Text $selfText -Name 'push.ps1').Count -gt 0)
    } catch {
        # a crash does not hide what already turned red by name
        Write-HarnessFailedCases $cases
        throw
    } finally {
        Set-HarnessFake $null
        Set-HarnessLockImpl $null
        Set-HarnessNeedles
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        $env:HARNESS_GITLEAKS = $savedLeaks
        $env:GH_TOKEN = $savedToken
    }
    Complete-HarnessSelfTest $cases 'push'
}

# only the last value is the exit code: a stray object from the self-test would turn exit into an array and report 0
if ($SelfTest) { exit [int]@(Invoke-SelfTest)[-1] }
$target = if ($Repo) { $Repo } else { (Get-Location).Path }
Write-Output (Invoke-Push -Worktree $target -Line $Line)
