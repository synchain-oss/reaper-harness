# Contributing to reaper-harness

reaper-harness runs unattended REAPER host tests for VST3 plugins on Windows. It runs on the user's own desktop,
next to their everyday REAPER setup and installed plugins, so its safety rules matter more than any feature. Issues
and pull requests in English or Chinese are welcome; the maintainer answers in the language you use. The rules below
are authoritative in English.

Scope: macOS (VST3 first, Audio Units later) is in development, and runs are refused there today. The LUNA preview
([docs/LUNA.md](docs/LUNA.md)) has so far been tried with LUNA 3.1.4 on one Windows PC. The rules for both are in
[docs/SAFETY.md](docs/SAFETY.md#macos-and-luna); please open an issue before you work on either.

## 1. Code of conduct

The project follows the code of conduct of the synchain-oss organisation
([synchain-oss/.github](https://github.com/synchain-oss/.github)). Report problems to **contact@synchain.ca**.

## 2. Developer Certificate of Origin

Every commit needs a `Signed-off-by:` line in **your own name and email**, which certifies the
[Developer Certificate of Origin](https://developercertificate.org/):

```sh
git commit -s
```

The last line of your pull request description is the same `Signed-off-by:` line. There is no CLA. Contributions
are accepted under the project licence, MIT.

## 3. How to contribute

- Fork the repository, create a branch with any name except a long-lived one (`dev`, `prod`, `feature/...`), and open
  the pull request against **`dev`**.
- Fork pull requests run only the checks that need no secrets: the personal-data scan runs its generic rules only,
  and there is no AI review of fork pull requests yet (see section 7). Workflows from first-time contributors wait
  for a maintainer's approval.
- For anything bigger than a fix, open an issue first so the design can be agreed before you write the code.
- Commit subjects and pull request titles use `type(scope): description`, with type one of feat, fix, docs, test,
  refactor, perf, ci, build, chore, style, revert, harden, release or merge; for example
  `fix(compare): count NaN samples separately`.
- No AI attribution of any kind in commits or pull request text: `Signed-off-by:` is the only trailer.
- Security problems: do not open a public issue; see [SECURITY.md](SECURITY.md).

## 4. Checks

All repository checks run on Node 22 (the exact version is in `.node-version`) with built-in modules only:

```sh
node --test "scripts/**/*.test.mjs"        # every self-test, plus the mutation check of the privacy rules
node scripts/check-spdx.mjs                # SPDX header on every source file
node scripts/check-workflows.mjs           # workflow hardening; runs actionlint when HARNESS_ACTIONLINT points at it
node scripts/check-sdk.mjs                 # no files of the LUNA Builder SDK
node scripts/check-privacy.mjs --needles-file <your needle file>     # or --needles ci-optional
node scripts/check-commits.mjs commits --range origin/dev..HEAD --tier fork --needles ci-optional
```

- Every check prints only positions and redacted fragments, and exits with 0 (pass), 1 (findings) or 64 (usage
  error). Each one has a `--self-test` with bad and good cases; removing any criterion must turn a case red.
- Every new code, script, workflow and hook file carries the line `SPDX-License-Identifier: MIT` in a comment within
  its first five lines (`scripts/check-spdx.mjs` has the exact list of file types). Markdown and JSON files need no
  header: `LICENSE` covers the whole repository.
- The personal-data scan (`check-privacy.mjs`) has generic rules for local paths, personal email addresses, host
  names, internal planning numbers and AI attribution. A needle file of your own (one string per line, never
  committed) adds the personal strings that must not appear. Without one, pass `--needles ci-optional`: the scan runs
  the generic rules only and says so; the maintainer's CI adds the rest.
- The SDK check (`check-sdk.mjs`) looks for paths named like the LUNA Builder SDK, for package manifests and for copyright
  notices. If you have the SDK on your machine, keep it outside the repository and name its folder in `HARNESS_LUNA_SDK`
  or `git config harness.lunaSdk`: only then are files without such a sign compared with it too. A false positive has no
  exemption: rename the file for `sdk-name`, reword the text for the other rules.

The harness's own self-test needs PowerShell 7.4 or later and no REAPER. CI runs both:

```sh
pwsh run.ps1 -SelfTest                     # everything, on Windows; the dialog cases need a desktop (job self-test-windows)
pwsh run.ps1 -SelfTest -Portable           # the part that needs no Windows, on any platform (job self-test-linux)
```

- A change to `src/`, `tests/` or an entry script needs the full one. A new case in a portable group runs on Linux as well;
  one about something only Windows has goes through `Get-WindowsCase`, which keeps its line there and counts it as not run.
  Raise the group's number in `PortableGroups` (`tests/SelfTest.psm1`) by the cases that run everywhere.

The maintainer scripts have self-tests of their own (job self-test-maintainer). They are offline and need the Node of
`.node-version`. Run both after a change to `scripts/maintainer/`, or to a check script it uses:

```sh
pwsh scripts/maintainer/self-test.ps1                  # -Only push,pr-open runs just those
pwsh scripts/maintainer/lib/mutation-check.ps1 -Check  # every entry of the mutation table still matches the code
```

## 5. Changes that will be rejected

- **Touching REAPER's default resource directory.** The harness only ever starts REAPER with `-cfgfile` pointing at
  its private configuration directory, asserts that before every launch, refuses a directory that resolves into the
  default one, and compares an inventory of the default directory before and after every round.
- **Ending or driving processes and windows the harness did not start.** It ends only the PID it launched and only
  handles that PID's windows.
- **Weakening the verdicts.** INCOMPLETE is never PASS; built-in and configured negative cases must turn red for the
  expected reason.
- **Personal data in results or logs.** No local paths, user names, host names or lists of installed plugins.
- **Opening runs on another platform without its guards.** Every guard written for Windows needs an equivalent there that
  has self-test cases and was proven on a real machine first.
- **Anything of the LUNA Builder SDK.** It is proprietary: no file of it, no copied code or documentation, no names of its
  files. Get your own copy from its vendor.
- **Unhardened workflows.** No `pull_request_target` or `workflow_run`; remote actions pinned to a 40-character SHA;
  untrusted text only through `env:`.

## 6. Review process

### 6.1 Who reviews

- `claude-pr-review` (`.github/workflows/claude-review.yml` with `scripts/review-bot.mjs`) reviews every pull request
  from this repository that is not a draft and not from dependabot, on every push. It is not a required check, but
  the merge criteria require it to succeed on the current head.
- Two pr-agent reviews (`pr-agent.yml` on pull requests into `dev`, `pr-agent-claude.yml` on every base) and the
  manual fallback `deepseek-review.yml` only comment. Their conclusions are not part of the merge criteria, but every
  comment gets an answer.
- The reviewer reads its material from `.harness-review/` (written by `review-bot.mjs prepare`: `round.json`,
  `pr.diff`, `pr.json`, and from round 2 on `incremental.diff`, `previous-review.md` and `disposition.md`). From
  round 2 on it only reviews what changed since the head of the latest usable summary (one whose last line is the
  footer), after reading the disposition summary posted after it; with no usable summary yet it reviews everything.
- Grades: 【红旗】 (red flag, blocks the merge), 【重要】 (important), 【建议】 (suggestion). Red flags and important
  findings are only given for problems the pull request introduces.

### 6.2 Machine-readable markers

These formats are parsed by the review bot and the maintainer scripts. They are part of the public process and do
not change; a new format would get a new version number.

| Marker | Where | Format |
| --- | --- | --- |
| Head mark | first line of every review summary | `<!-- harness-review-head sha=<40 hex> bot=<lower-case name> -->` |
| Footer | last line of every usable review summary, exactly once | `<!-- harness-review v1 red=N important=N suggest=N -->` |
| Posted record | job log and step summary of the review run | `harness-review-posted id=<comment id> sha256=<64 hex>` |
| Agent mark | first line of every maintainer-side agent comment | `<!-- harness-agent v1 role=<role> kind=<kind> round=N head=<7 hex> [bot-run=<run id>] [in-reply-to=<id>[,<id>...]] -->` |

- **Head mark.** `sha` is the pull request head the summary reviewed, `bot` is `claude` for `claude-pr-review`. Only
  the first line counts, and only on a comment by `github-actions[bot]`: a mark anywhere else is not a summary.
- **Footer.** `red`, `important` and `suggest` are decimal counts of the top-level `- ` items in the 【红旗】,
  【重要】 and 【建议】 sections. The workflow counts the sections itself; if the counts disagree, the footer is
  missing or there are contradicting footers, the summary is posted without any footer, marked unusable, and the
  check fails. The merge criteria read nothing but this line.
- **Posted record.** `id` is the summary's comment id and `sha256` the hash of its UTF-8 body as posted, so a later
  reader can tell whether the summary was edited afterwards.
- **Agent mark.** `role` is one of `impl`, `review`, `orchestrator`. `kind` is one of `disposition` (the disposition
  summary of a review round), `reply` (an answer to one comment or thread), `note` (anything else) and `pr-body` (the
  pull request description). `round` is the review round the comment belongs to (0 before the first review), `head`
  the first seven hex digits of the head it refers to, `bot-run` the run id of the review it answers, `in-reply-to`
  the comment ids it answers. Optional keys come in this order, separated by single spaces. The review bot only
  takes a `kind=disposition` comment as the disposition summary when it comes after the latest review summary, is
  not written by a bot account and its author has write access to the repository.
- **Disposition summary.** A `kind=disposition` comment contains a Markdown table with the columns
  `级别 | 位置 | 摘要 | 处置` (in Chinese, like the comments). The `处置` cell starts with one of `已修`, `修复`,
  `采纳`, `不改`, `不采纳`, `挂账`, `暂不`, `维持`. A 【红旗】 or 【重要】 row whose `处置` starts with `不改`,
  `不采纳`, `挂账`, `暂不` or `维持` needs a waiver recorded by the maintainer before the pull request is merged.
  The table has one row for every 【红旗】 and 【重要】 finding; rows with the same `位置` and `摘要` count once. The table is read
  the way Markdown renders it: a row in a code fence or an HTML comment, or indented by four columns, does not count, and a
  header row needs the delimiter row right below it. Such a row whose `处置` does not start with `已修`, `修复` or `采纳`, that goes on to say the
  fix is not done (`修复中`, `采纳但不修`, `采纳，后续再做`), or that has no commit hash in that cell or to its right, also
  needs a maintainer waiver. A commit hash stands on its own, not as part of a longer word, of a file name or of a link other than
  `/commit/`, and has both a letter and a digit: write a short hash that happens to be only digits or only letters longer.
  For one finding, the row of the highest round and the row posted last must both show it as handled.
- Text written by a model never carries these markers: before posting, the bot breaks up any `<!--` in the summary.

### 6.3 Merge criteria

Each feature gets its own new integration branch, `feature/<name>`, opened from the latest `dev`. Several can exist side by
side; there is no permanent shared `feature/v1`. `scripts/maintainer/new-line.ps1 -Line feature/<name>` shows what it would
create, and `-Apply` creates it. `CLAUDE.md` says who may do that.
Work happens on `feat/<slug>`, taken from its `feature/<name>` and sent back to that same branch by pull request.

A pull request into a `feature/<name>` is merged (squash), by an AI agent too, when all of these hold on its current head:

- the required checks `branch-gate` and `harness-gate` passed;
- `claude-pr-review` succeeded, and the latest review summary's head mark names the current head and its footer
  reads `red=0 important=0` (a red flag or important finding is either fixed or explicitly waived by the maintainer);
- every comment, review, review thread and bot finding has been answered.

The rulesets of `feature/**`, `dev` and `prod` enforce `branch-gate` and `harness-gate` on GitHub (recorded in
`.github/required-checks.json` and `.github/rulesets/`); whoever merges checks the other criteria on every merge
(`scripts/maintainer/pr-merge.ps1 -Check`).

Pull requests that change the review and merge machinery itself (the paths in `scripts/lib/infra-paths.mjs`) are
merged by the maintainer only. Only the maintainer merges `feature/<name>` into `dev` and `dev` into `prod`, creates
tags and changes repository settings. A finished feature line may be deleted. To bring a
line up to date, `dev` is merged into a `feat/<slug>` taken from that line; the maintainer merges that pull request with a
merge commit instead of a squash. `branch-gate` refuses it when the commits taken from `dev` include some by dependabot
or an outside contributor; the maintainer decides what to do then.

## 7. Not done yet

These parts of the process are planned but do not exist yet:

- an AI review of fork pull requests triggered by a maintainer comment (until then fork pull requests are reviewed by
  the maintainer);
- a release workflow, a build workflow and a formatting check (there is nothing to build: the harness is PowerShell,
  Lua and C# compiled at run time);
- runs on macOS.

## 8. Maintenance

reaper-harness has a single maintainer and is maintained on a best-effort basis. Expect a first response within
about a week (security issues: see [SECURITY.md](SECURITY.md)). Every comment on a pull request gets an answer,
including those from review bots.

## 9. Labels

The vocabulary is [`.github/labels.json`](.github/labels.json); the
[organization label standard](https://github.com/synchain-oss/ci-workflows/blob/main/labels/README.md) says when to use
each label. Do not create labels outside the vocabulary.

- External contributors do not need to set labels; the maintainer does it during triage.
- The maintainer and AI agents opening an issue or a pull request set exactly one `type/` and one `prio/` label, and do
  not add `status/needs-triage`. A review finding deferred to a later issue also gets `source/review`.
- `area/safety` marks work that touches a safety invariant (see [docs/SAFETY.md](docs/SAFETY.md)); it does not mean the
  change is approved. `type/security` is only for vulnerabilities and hardening; report vulnerabilities privately first
  (see [SECURITY.md](SECURITY.md)).
- AI agents only propose `prio/P0`, `flag/release-blocker` and `type/security`; the maintainer sets them. One already set
  on the linked issue may be copied. A proposal for any of the three adds `status/needs-decision` and is written in the
  text. When proposing P0, leave out `prio/` (the only exception to "exactly one"); when proposing `type/security`, use the
  closest other `type/`.
- The maintainer scripts cannot open issues or set labels yet. Until they can, AI agents name the labels in their hand-off
  and the maintainer sets them.
- The comment that goes with `status/in-progress` names the branch or pull request, never a machine or host name.
- A release waits while an open issue or pull request has `flag/release-blocker` or `prio/P0`. Open issues and pull
  requests with `status/needs-decision` are read first too: one may propose P0 or a release blocker.
