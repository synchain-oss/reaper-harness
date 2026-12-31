# Usage

Windows only, PowerShell 7.4 or later, an installed REAPER 7 (x64) and a REAPER licence under REAPER's own terms. The
scripts start on Linux and macOS too, but refuse to run REAPER there ([SAFETY.md](SAFETY.md#windows-only)). The harness
drives REAPER in a real desktop session; run it on a machine you are logged in to, not over SSH or as a scheduled task,
and not on hosted CI runners. The self-test (`-SelfTest`) needs no REAPER and runs on any Windows machine; a
[part of it](#self-test) needs no Windows either.

## 1. Create a private configuration directory

```powershell
pwsh doctor.ps1 -CfgDir D:\reaper-harness\cfg -Init
```

This creates the directory with a minimal `reaper.ini` (dummy audio device, version check off), an empty `plugins`
directory and the sentinel file. It only takes over a directory that does not exist, an empty one or one it
initialised before (whose `reaper.ini` it leaves alone; the run itself writes the keys it needs into it). It never
accepts anything under `%APPDATA%` (see [SAFETY.md](SAFETY.md)). Use one directory per machine and keep it for later
runs: the scan cache in it makes later starts fast.

The first launch in a new directory makes REAPER scan the plugin path. With the scan shield (see SAFETY.md) it does
not load third-party plugins, but it still lists them, which can take a minute on a machine with many plugins.

The real path of the directory, with every link in it followed, may only have plain ASCII characters. In any other
(`D:\é\cfg`) REAPER 7.82 does not find the plugins under test, so `doctor.ps1` and `run.ps1` refuse it (exit 64).

## 2. Write a configuration

Start from the minimal configuration under [Listing parameters](#listing-parameters) and see [CONFIG.md](CONFIG.md)
for the format. `tests/fixtures/config.json` is a fuller example that refers to other files in its folder. Check yours
without REAPER:

```powershell
pwsh doctor.ps1 -Config my-plugin.json
```

## 3. Check the machine

```powershell
pwsh doctor.ps1 -CfgDir D:\reaper-harness\cfg -Config my-plugin.json -PluginDir D:\build\VST3
```

`-PluginDir` holds the `.vst3` bundles and files named in the configuration, and their resources. This runs the same
preflight as `run.ps1` and never starts REAPER: REAPER found (`-ReaperExe`, default
`%ProgramFiles%\REAPER (x64)\reaper.exe`), every plugin there with a Windows binary and a known class (from a
readable `moduleinfo.json` or its `class`, [CONFIG.md](CONFIG.md#class)), every resource there and fit to go beside
it, no other `reaper.exe` running, no skip marker present. Where `ProgramFiles` is not set there is no default, and
`-ReaperExe` has to be given (exit 64 without it, for `run.ps1` too).

### Listing parameters

To write `params` and `variants` ([CONFIG.md](CONFIG.md#variants)) you need the exact names of a plugin's parameters
and the normalized values that give the display texts you want. `run.ps1 -List params` reads them from REAPER:

```powershell
pwsh run.ps1 -List params -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results
pwsh run.ps1 -List params -ListPlugin eq -ListParam "Band 1 Gain" -ListValues 0,0.5,1 -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results
```

A listing is a run of one round that starts REAPER once, under every guard of a run (the private configuration
directory, the GUI locks, the module check, the default resource directory listed before and after): it installs the
plugins of the configuration (or those `-ListPlugin` names), adds each on a track of its own and saves the project as
learning does, then reads every parameter of each: its index, name, normalized value, display text and REAPER's
identifier. No scenario and no negative case runs. `doctor.ps1` still never starts REAPER. The configuration must be
complete and valid, layouts and scenarios included, though none of them runs; a minimal one:

```json
{
  "schema": 1,
  "name": "my-eq-listing",
  "plugins": { "eq": { "bundle": "My EQ.vst3" } },
  "layouts": { "one": { "tracks": [ { "name": "Voice", "source": true, "fx": [ { "plugin": "eq" } ] } ] } },
  "scenarios": [ { "id": "device", "kind": "device", "layout": "one" } ]
}
```

The console shows the `learn` and `params` rows and a line per plugin
(`eq: 214 parameters (3 of them REAPER's own, 205 settable), 3 names used more than once`); the result file is
`<time>-<config name>-<build label>-list-params.json`, with the listing in its `listing` field
([RESULTS.md](RESULTS.md#parameter-listing)).

A sweep (`-ListParam` for one name, `-ListParamFile` for up to 32) sets each named parameter, on an instance of its
own added for it with every other parameter at its default, to each value of `-ListValues` (default
`0,0.25,0.5,0.75,1`) and reads back the value REAPER took and the display text it shows. To turn that into `params`,
use the name as the key, a value's `readNormalized` as `normalized` and its `display` as `display` (when
`displayUsable`). With every other parameter at its default, a value can read otherwise in a chain where parameters
depend on each other; learning reads every setting back, and says so when it does not take.

Some parameters cannot go into `params`, and `settable` is false for them:

- a name used by more than one parameter: learning sets the first of them, so the others have `sameNameAs` (the index
  of the first) and are not settable;
- REAPER's own parameters: REAPER adds `Bypass`, `Wet` and `Delta` at the end of every plugin; REAPER 7.82 gives them the
  identifiers `<index>:bypass`, `<index>:wet` and `<index>:delta`, and a plugin's own parameters `<index>:<number>`
  ([validation record](validation/2026-11-20-param-listing.md)). A parameter is `host` when its identifier is
  `:bypass`, `:wet` or `:delta` (case-sensitive) with nothing or its own index in front (`612:wet` of parameter 612,
  not `5:wet` of parameter 6); a parameter without an identifier is `host` when it is one of the last three and they
  are named exactly `Bypass`, `Wet` and `Delta` (`hostBy` says which rule applied). REAPER's own are set through
  `bypass` of a variant, not through `params`;
- a name longer than 128 characters or with a control character, a name or display text with a path in it (masked),
  and a parameter that could not be read cleanly (`problem`).

Listing and sweeps run in the learn launch, within `limits.learnTimeoutSec` ([CONFIG.md](CONFIG.md#limits)): raise it
for a plugin with thousands of parameters or a large sweep. Measured on REAPER 7.82: the launch of a listing took 6.1 to 7.3 s
for plugins with 17, 86 and 614 parameters, with a sweep of two or three parameters at five values too, about as long as
a learn launch of the same plugin with no listing; a launch that REAPER's evaluation reminder ended was done once more and
took 10.1 to 13.8 s ([validation record](validation/2026-11-20-param-listing.md)). A plugin with thousands of parameters was not listed.

### Listing classes

A plugin without `moduleinfo.json` (a bundle without it, or a single `.vst3` file) and a bundle with several classes
need their `class` in the configuration ([CONFIG.md](CONFIG.md#class)). `run.ps1 -List classes` shows the classes
REAPER finds in them:

```powershell
pwsh run.ps1 -List classes -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results
pwsh run.ps1 -List classes -ListPlugin comp -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results
```

Like a parameter listing it is a run of one round, under every guard of a run, and no scenario runs; it has one launch
and no learn. The VST3 plugins of the configuration (or those `-ListPlugin` names; a JSFX there is a usage error) are
installed with their resources as for a run; a plugin with neither `moduleinfo.json` nor `class` is accepted for this
listing only (a run and `-List params` refuse it). REAPER starts on an empty project; the driver goes through REAPER's
list of installed effects, keeps only the entries whose file is the private copy of a plugin being listed, adds each
on a track of its own by the name REAPER shows (as learning does), reads that name, its `fx_ident` and its parameter
count, and removes it again. No other entry is selected or asked for, also not one another configuration left in the
private plugins directory. A name is not a file, though: a kept entry whose name REAPER shows for another installed
effect too (case aside; one of the machine, or another plugin file in the private plugins directory, such as an older
build) is not added, since REAPER could load that one for the name and its code would run. That class is not listed
and the plugin is INCOMPLETE. Otherwise no other entry has that name, and its `fx_ident` is still checked.
`-ListParam`, `-ListParamFile`, `-ListValues`, `-Only`, `-Tags`, `-Rerun`, `-NoNegative` and `-Repeat` are refused
with it. The launch runs within `limits.learnTimeoutSec` ([CONFIG.md](CONFIG.md#limits)): each class takes about half a second plus its
load time in it, so raise it when listing many classes.

The console shows the `classes` row and, per class, a line to copy into the configuration:

```
    comp: "class": {"name":"Comp (Wide)","vendor":"Some Vendor","cid":"3E7A1C5B9D2F4860A1B3C5D7E9F10243"}, 21 parameters
```

`, the class this configuration uses` ends the line of the class the configuration (its `class` or
`moduleinfo.json`) names; when it names a class and none of those listed is that one (a `cid` that is not the
plugin's, say), a line `<id>: none of these is the class this configuration uses (cid ...)` follows them. The listing
does not judge that: a run with that class would. An entry REAPER shows under another prefix, such as `VST3i:` for an
instrument, cannot be configured, and its line says so. A plugin REAPER did not list is INCOMPLETE: REAPER was seen
to leave a plugin of the private plugins directory out of its list, for reasons not known, so a plugin missing from
it is never taken to have no class. A class whose name REAPER shows for another installed effect too is not added, and
its plugin's line says so (`<id>: REAPER shows the name '...' for another installed effect too, so it was not added
(REAPER could load that one)`); a class added from another file than the private copy is not listed either. In both
cases the plugin is INCOMPLETE. The result file is `<time>-<config name>-<build label>-list-classes.json`, with the
listing in its `listing` field ([RESULTS.md](RESULTS.md#class-listing)); the exit code is 0 when every plugin was
listed and 2 when one was not.

Measured on REAPER 7.82: the one launch took 7.6 s for three plugins (a bundle with 23 parameters, a single file with
33, a bundle with 614) and 4.0 s for the single file alone with `-ListPlugin`; a launch that REAPER's evaluation
reminder ended and that was done once more took 21.2 s ([validation record](validation/2026-11-30-plugin-classes.md)).

## 4. Run

```powershell
pwsh run.ps1 -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results
```

| option | |
|---|---|
| `-Only <regex>` | run only scenarios (and negative cases) whose id matches; picking nothing is a usage error |
| `-NoNegative` | leave out all negative cases, the built-in ones included (faster, but proves less) |
| `-Tags <tag,tag...>` | run scenarios with any of the given tags |
| `-Rerun failed` | run scenarios last recorded as FAIL or INCOMPLETE |
| `-Repeat <n>` | run the whole set n times in a row (rounds); a changed default resource directory stops all further rounds |
| `-BuildLabel <label>` | `[0-9A-Za-z._-]{1,40}`, goes into the result file name; default: from the sha256 of the plugin binaries |
| `-SkipMarker <file>` | repeatable; while any of these files exists the suite is SKIPPED and REAPER is never started |
| `-ExtraGuiLock <Local\name>` | repeatable; GUI locks to take in addition to `Local\ReaperHarness-gui` before every launch |
| `-KeepWork` | keep the projects, renders and driver files of green rounds (rounds that are not green are always kept) |
| `-ReaperExe <path>` | another REAPER |
| `-List params` | list the parameters of the plugins instead of testing ([listing parameters](#listing-parameters)); with it `-Only`, `-Tags`, `-Rerun`, `-NoNegative` and `-Repeat` are usage errors, and without it every other `-List...` option is |
| `-List classes` | list the classes REAPER shows for the VST3 plugins ([listing classes](#listing-classes)); with it `-Only`, `-Tags`, `-Rerun`, `-NoNegative`, `-Repeat`, `-ListParam`, `-ListParamFile` and `-ListValues` are usage errors; `-ListPlugin` works with it |
| `-ListPlugin <ids>` | the plugins to list, ids separated by commas; default: every plugin of the configuration |
| `-ListParam <name>` | the exact name of one parameter to sweep; needs exactly one plugin in `-ListPlugin` |
| `-ListParamFile <file>` | the names of 1 to 32 parameters to sweep, one a line (UTF-8); instead of `-ListParam` |
| `-ListValues <values>` | the normalized values of a sweep, separated by commas: 1 to 101, each from 0 to 1 and given once; default `0,0.25,0.5,0.75,1` |

Once, before the first round: the plugin bundles are copied into the private `plugins` directory and the plugin
path and the scan shield are written (with a `transport` scenario, its block probe and feed JSFX are copied into the
private `Effects/reaper-harness/` too). Each round: learning proves the private copies are what REAPER loads and
learns every plugin setting the scenarios use, in launches of at most `limits.learnBatchSize` settings
([CONFIG.md](CONFIG.md#limits), one row each); then every scenario runs, then the negative cases. Before the first
launch one line says how many scenarios and negative cases were picked (after matrix and variant expansion) and how
many plugin settings are learned in how many launches. Measured on REAPER 7.82: a learn launch took 5.5 to 5.6 s with
one setting, 5.6 to 5.7 s with 8 and 6.1 s with 32 (JSFX; [validation
record](validation/2026-11-19-param-variants.md)). A launch that REAPER's evaluation licence reminder ended is done once more, through every guard
again ([SAFETY.md](SAFETY.md#dialogs)). The work files of a round go to `<ResultDir>/work/<time>-run<n>/`;
the result file is `<ResultDir>/<time>-<config name>-<build label>.json` ([RESULTS.md](RESULTS.md)). Renders of
scenarios with `keep` ([CONFIG.md](CONFIG.md#keep)) go to `<ResultDir>/renders/<time>/run<n>/`, with a
`manifest.jsonl` that describes each of them ([RESULTS.md](RESULTS.md#kept-renders)); they are not work files, and
nothing removes them. They take room: 180 s of stereo float32 at 48 kHz are about 69 MB, so 200 kept
[variants](CONFIG.md#variants) of such a file are about 14 GB a round.

While a run is going on, do not use REAPER on the same machine: the run refuses to start next to a running
`reaper.exe`, but cannot stop you from starting one in the middle. Create one of your skip markers first if you
need to.

The work directory of a round holds every render of the round until the round ends: about the scenarios x their
renders (two for a `repeat` or a compare variant, one for `dry` and `none`, plus one dry reference per layout and
setting) x the size of one render. A [tail](CONFIG.md#tails) of 60 s adds about 23 MB to each render of stereo float32
at 48 kHz.

### Picking scenarios

`-Only <regex>` matches expanded scenario ids, including negative cases. `-Tags <tag,tag...>` picks scenarios
carrying any given tag. Separate tags with commas or spaces and quote a space-separated list. Repeated tags are
deduplicated. An empty list, an invalid tag, or a tag absent from the expanded configuration is a usage error.
Together, `-Only` and `-Tags` pick only scenarios that match both. Built-in negatives have no tags, so any tag
filter leaves them out. `-NoNegative` removes all negative cases. A selection that picks nothing at this stage
is a usage error.

`-Rerun failed` then limits the selection to ids last recorded as FAIL or INCOMPLETE, including built-in
negatives. Removed or renamed ids are reported and ignored. If no recorded failure matches the current selection,
it says so and runs the whole selection instead, as if `-Rerun` were not given (`selection.rerun` still says
`failed`): an exit code of 0 always comes from scenarios that ran, and the record does not know which build of the
plugins it saw. If the record is missing or unreadable, run once without `-Rerun`. A sequence of runs with tags, a
fix and reruns on a real REAPER is in a [validation record](validation/2026-12-03-rerun-and-tags.md).

The harness keeps one record per configuration path in `<CfgDir>/Data/reaper-harness/rerun/<key>.json`. The key
is the SHA-256 hash of the lowercased absolute configuration path. Each completed run updates just the selected
ids, so a partial run preserves earlier results for the other ids. Listings and SKIPPED runs leave the record
untouched. One bad round is enough to mark an id for rerun. A missing row or requested round counts as INCOMPLETE.
The module check, default resource directory check and leftover process checks affect every selected row of the
round. A failure in another scenario's row has no effect on that id.

The record lock, like the GUI lock, is per Windows session: two sessions writing the same record at the same time
can lose one run's statuses. If a run is stopped after the result file is written and before the record is
replaced, the record keeps the earlier statuses; run once without `-Rerun` to refresh it.

### Is the plugin deterministic?

A small scenario of its own renders the same project twice and says whether the two renders are bit-identical,
without failing when they are not:

```json
{ "id": "verb-repeat", "kind": "render", "layout": "voice", "compare": "repeat", "maxDiffDb": "report", "notSilent": true, "keep": true }
```

`notSilent` matters here: two silent renders (a source that did not play, a plugin that muted, an FX that did not load)
are bit-identical too and would read as a deterministic plugin; with it they FAIL. Otherwise the row passes either
way. Its line ends `; reported: bit-identical`, or `; reported: not bit-identical, residual ...` with the residual
peak, its RMS against the reference, where it is largest and where the first difference is;
`facts.comparison` of the row has the numbers ([RESULTS.md](RESULTS.md#a-row-scenarios)), and with `keep` the
manifest line has them too, with both renders when they differ ([CONFIG.md](CONFIG.md#keep)). One identical pair says
something about that pair only: a plugin that draws random numbers can render identically once and differently the next
time (Airwindows Consolidated at its default state was identical in 4 of 13 pairs, [validation
record](validation/2026-11-22-repeat-report-tail.md#2-a-repeat-that-reports-airwindows-consolidated-at-its-default-state)),
so render the pair more than once, in scenarios of their own or in more runs, before calling a plugin deterministic.
Keep it out of a scenario with many [variants](CONFIG.md#variants): each variant renders twice. The comparer looks for the best lag by
going over the two files 2 x `limits.lagSearch` + 1 times (129 times at the default 64), which takes time on long
files; the residual itself is measured at the expected lag, so `limits.lagSearch` 0 gives the same residual sooner,
its best lag then reading 0. Measured on two renders of 180 s, stereo, float32, 48 kHz: the comparison took about 28 s at
the default and 1.5 s with `lagSearch` 0 ([validation record](validation/2026-11-22-repeat-report-tail.md)). The example
[file-source-variants](../examples/file-source-variants/reaper-harness.json) has such a scenario, next to five
variants of a plugin compared with dry and a render with a tail.

### Testing a plugin's own probe

A test build that reads a script and writes what it saw into a directory gets both through
[probe variables](CONFIG.md#probes): the harness copies the script for the render, makes a new empty directory, and
afterwards moves what the plugin wrote there to `renders/<run stamp>/run<round>/<id>.out/`, with or without `keep`.
Only the scenarios with `probe` give the plugin its variables; every other launch takes them out of what it inherits,
even when they are set in your shell. The example [plugin-probe](../examples/plugin-probe/reaper-harness.json) renders
two recordings at `1x` and `online`, each with its script and a shifted one as a variant. A render at `1x` takes as
long as the recording (180 s took about 185 s as a row, [validation record](validation/2026-11-23-plugin-probe.md)): a
4-minute recording needs `limits.renderTimeoutSec` above 240. PASS says the render passed its
audio criteria and at least `min` files were collected; what the files say is for you to read.

## Exit codes

| code | |
|---|---|
| 0 | PASS: every row of every round passed |
| 1 | FAIL, also when the result file could not be written |
| 2 | INCOMPLETE: some row could not run or could not be checked, the run stopped on an unexpected error or was stopped (Ctrl+C) before it had a verdict, or the result file of anything but a FAIL could not be written; this is never a PASS |
| 3 | SKIPPED: the suite did not run (the reasons are printed and in the result file) |
| 64 | refused by a guard (a run on a platform other than Windows too), or a usage error (including any problem in the configuration); nothing was started |

A listing (`-List params`) exits like a run: 0 when every plugin was listed cleanly, 1 when a swept name is not a
parameter of the plugin or learning failed, 2 when a plugin could not be listed or read cleanly.

An option given without its value (`-Config` or `-List` as the last argument, for example) never reaches the tool:
PowerShell refuses it (`Missing an argument for parameter ...`) and exits 1, not 64. Nothing was started and no result
file was written.

`doctor.ps1` exits 0 when ready, 2 when the check itself stopped on an unexpected error or was stopped, 3 when `run.ps1` would be SKIPPED, 64 when refused.

After Ctrl+C, `run.ps1` (the self-test included), `doctor.ps1` and `report.ps1` print `INCOMPLETE: stopped before it was
finished` and exit 2; a run that had printed its verdict already keeps the code of the verdict. That is the exit code of
a PowerShell started for the script (`pwsh run.ps1 ...`). At a prompt, or in a script of yours that calls them, PowerShell
stops your command as well and does not set `$LASTEXITCODE`: go by the last line there. A REAPER the run had started is
ended. When that fails, a line before the last one names the process.

## Acceptance report

```powershell
pwsh report.ps1 -Result D:\reaper-harness\results\<time>-my-plugin-<label>.json -Out report.md
pwsh report.ps1 -Result <result.json> -Baseline D:\reaper-harness\baseline [-UpdateBaseline]
```

`report.ps1` reads one result file and writes a short Markdown report: what did not pass, and which screenshots look
different from the ones you accepted before. It never starts REAPER and never reads or writes the default resource
directory. It writes `-Out` when requested and updates the baseline only with `-UpdateBaseline` and a PASS report.
The full detail stays in the result file ([RESULTS.md](RESULTS.md)).

| option | |
|---|---|
| `-Result <file>` | required result JSON from a run, outside the default REAPER resource directory |
| `-Expect <id,id...>` | extra scenario ids that must have a result row in every round |
| `-Out <file.md>` | write the report to a Markdown file; the console gets the first line and the exit code |
| `-MaxLines <n>` | 10 to 1000, default 40: the report never has more lines |
| `-Baseline <dir>` | the screenshots are compared with the baseline kept there |
| `-UpdateBaseline` | make the screenshots of a PASS report the new baseline; needs `-Baseline` |
| `-Threshold <percent>` | decimal from 0 to 100, default 5; use a dot for decimals |
| `-Tolerance <n>` | integer from 0 to 255, default 24; a pixel changes if any channel differs by more than this |

`-Out` uses UTF-8 without a BOM and LF line endings. Its parent directory must exist. The file must end in `.md`, be
outside the baseline and the default REAPER resource directory, and be separate from the result file. Links and
junctions at the output path are refused. A listing, a result from another tool or schema, and invalid JSON are
usage errors. A missing option value is handled by PowerShell's parameter binder, which exits with code 1.

```text
# reaper-harness FAIL · my-plugin · build abc123
- scenarios: 1 PASS, 1 FAIL, 0 INCOMPLETE · 2 rounds · 25 s · REAPER started 6 times
- tool 0.2.1 0123456789ab · started 2026-11-01T09:12:44.1234567Z · r2.json
- picked: -Tags ui
- screenshots: 1 compared with baseline 20261203-064401-199, 1 changed over 5% (tolerance 24)

## Not passed (1)
- scn-a FAIL (runs 1, 2 of 2): armed: the window of gain was held 1000 of 2000 ms

## Screenshots to look at (1)
- `scn-a/armed-0.png` · 41.00% (run 1), 43.50% (run 2) · rounds differ · now renders/20261101-091244/run2/scn-a.shots/armed-0.png · baseline 20261203-064401-199/scn-a/armed-0.png
```

The scenario counts are of ids, not of rows: an id is the worst status of its rounds. The first line of each entry
under "Not passed" is the problem of its first row with that status, in the words of the result file, and says in
which rounds the id was not PASS. A scenario of the result's selection or of `-Expect` that has no row in some round
is INCOMPLETE ("no result row"). A round whose own checks failed has a line of its own (`- round 1 FAIL: ...`): the
module check, a changed default resource directory, a REAPER process left behind, a REAPER that could not be ended, or
a stop of the rounds. Text taken from the result is shown on one line with drive, UNC and POSIX paths replaced by `<path>`
(whatever follows a path on its line goes with it, as in the result file) and cut at 300 characters.

`-MaxLines` is a hard cap. The header comes first; the lines left go one at a time to "Not passed" and "Screenshots to
look at" in turn, and a section that is cut ends its heading with `(k more in the result file)` or `(k more not
shown)`. With no room at all for a heading the section is left out, and the screenshots line of the header still says
how many changed.

Screenshots are named `<scenario id>/<file>` and compared pixel by pixel with `<baseline>/<generation>/<key>`. One is
listed when more than `-Threshold` percent of its pixels changed, when the baseline has no image of it (100%), when
its size differs (100%, both sizes given), when it could not be decoded (the reason given), when its file is missing
or is not the file the result recorded (its SHA-256), and, with several rounds, when round 2 or later differs from
round 1. A key first seen in a later round is listed as `not in run 1`. The most changed come first. Identical
files are reported as unchanged without decoding. Other comparisons decode non-interlaced 8-bit RGB or RGBA PNGs
with at most 50 million pixels and check the chunk CRCs and zlib checksum. Images over 64 MiB and paths through
links in the screenshot or baseline tree are listed as unusable for comparison.

The header counts keys that could be compared with the baseline in at least one round and keys that exceeded the
threshold against it. It also counts keys with a comparison problem, including those without a baseline image.
**Changed screenshots never change the exit code**.

The baseline is a directory of your own that is neither inside a git working tree, nor a link or junction, nor the
default resource directory (exit 64: screenshots stay on this machine and out of every repository). It holds
`current.txt`, one line with the name of the current generation, and a directory per generation named
`<yyyyMMdd-HHmmss-fff>` for the UTC time of the update, each with `<scenario id>/<file>.png`. Without the baseline
directory, or without `current.txt` in it, there is no baseline yet, and the report says so. A `current.txt` that does
not hold one generation name, or that names no plain directory of the baseline, is a usage error (exit 64). With
`-UpdateBaseline`, a PASS report makes a new generation from the images in round 1, verifies the written images by
SHA-256, carries over the images of scenarios this run did not pick, and moves `current.txt` last. For any other
verdict, the header says `baseline not updated: ...` and nothing is written to the baseline. The comparison with the
old baseline is still shown. The updater holds an exclusive lock on `update.lock` in the baseline root and checks that
`current.txt` still names the generation the report used. If publication fails, the update removes its own staging or
generation directory and keeps the previous pointer. Old generations are kept until you remove them.

Two things a plugin project reported from runs of its own plugin; those runs are not recorded in this repository. An
editor may need a few seconds after its window opens before its page shows, so take the shots after that: with a
web-view editor, `at` of 3000 ms or more was late enough. And with the defaults (`-Tolerance 24`, `-Threshold 5`), 13
transport scenarios of that plugin gave no false change from one run to the next. What is recorded here is a run of
the report on a real REAPER, with a baseline made, one image of it edited by hand and a `-Repeat 2` run, in a
[validation record](validation/2026-12-03-acceptance-report.md): one scenario, two images, three runs, no false
change.

| code | |
|---|---|
| 0 | PASS: the result and every scenario of the report passed |
| 1 | a FAIL, in the result's verdict or in any scenario |
| 2 | INCOMPLETE, including missing evidence, an unexpected error, or a failed update |
| 3 | a SKIPPED result with no FAIL |
| 64 | guard refusal or usage error |

A FAIL row gives exit 1 even when the result says PASS or SKIPPED. A SKIPPED scenario counts as INCOMPLETE. A SKIPPED
result has no rows because nothing ran: the scenarios it was to run are listed as INCOMPLETE with `no result row`, but
the code stays 3, as `run.ps1` gave for that run. Treat 3 as "not run", never as passed. As with `run.ps1`, PowerShell
refuses an option given without its value and exits 1.

## Self-test

```powershell
pwsh run.ps1 -SelfTest [-ExtraGuiLock Local\Other-gui]
pwsh run.ps1 -SelfTest -Portable
```

Well over 1500 cases, a few minutes, no REAPER. It runs everything against a fake `%APPDATA%` in a scratch directory
under the system temporary directory and compares a listing of the real default resource directory before and
after. Some cases show real message boxes for a moment; they take the GUI locks like a real run. The path of the
temporary directory may only have plain ASCII characters, 59 at most; set `TMP` (`TMPDIR` on Linux and macOS)
to such a directory for the call when yours is another.
`-CollisionSample <file.ps1>` additionally checks that a script you know to have a case collision is caught.

The full self-test is refused on Linux and macOS (exit 64). `-Portable` runs the groups that need nothing of Windows, on
every platform: paths, masking, the configuration, the comparer, projects, learning and more. It needs no desktop, takes
no GUI lock and does not look at the default resource directory. It says nothing about the guards, the watchdog, the
locks, the dialogs or `report.ps1`, so on Windows it does not replace the full self-test. CI runs it on Linux. On a
Mac it was run once, in a private copy without the refusal: 20 cases failed because of the self-test itself, which has been
changed since and not been run there again ([record](validation/2026-12-25-reaper-on-macos.md)).

The last line says what ran and where, for example `reaper-harness self-test, portable part, on Linux: passed (1500 cases
ran, 0 failed, 18 not run for real on this platform; ...)`. A case about something this machine or platform does not have
keeps its line, which says `not run for real`, and is counted there. Each portable group has a number of cases that must
have run for real (`PortableGroups` in `tests/SelfTest.psm1`): fewer is a failure, so a group cannot disappear unseen.
