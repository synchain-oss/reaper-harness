# Changelog

What each version of reaper-harness changed. Before 1.0 the command line may change between versions. The
configuration file and the result file are versioned on their own by their `schema` number: a change to either format
stays backward compatible or raises that number, and the entry of that version says how to migrate.

## Unreleased

Configuration `schema: 1`, result file `schema: 1`: the result file only gains fields. A round that was PASS can now be
INCOMPLETE (exit code 2), see Fixed.

### Added

- LUNA preview: `luna.ps1` lets a LUNA you opened export audio with and without your plugins and compares the files
  ([LUNA.md](docs/LUNA.md)). It is a command of its own with its own configuration and results (`luna-preview-1`), Windows
  only, and no part of a REAPER verdict. It needs your own copy of the LUNA Builder SDK and the pinned luna-tools. So far
  it was tried with LUNA 3.1.4 on one Windows PC; the configuration and the results may still change.
- `moduleCheck` in the result file has `scanned`, `unscanned` and `unseen`: how many launches had their module list
  read, which launches with a tested binary did not, and which binaries a list never showed
  ([RESULTS.md](docs/RESULTS.md)).
- `platform` in the result file: the system, its version and the architecture the run was on, without a machine name
  ([RESULTS.md](docs/RESULTS.md)).
- `run.ps1 -SelfTest -Portable`: the part of the self-test that runs on every platform, without a desktop, a GUI lock or
  the default resource directory ([USAGE.md](docs/USAGE.md#self-test)). CI runs it on Linux. A group that ran fewer cases
  than it should fails it, and fails the full self-test too.
- `LuaStep` of the extension API takes an optional `-Plugins`, the ids of the plugins a step loads. Extensions need no
  change as long as the module lists can be read ([EXTENDING.md](docs/EXTENDING.md#run)).

### Changed

- `run.ps1` and `doctor.ps1` start on Linux and macOS, and there refuse with a clear message (exit 64) whatever starts
  REAPER or has to stay out of its default resource directory ([SAFETY.md](docs/SAFETY.md#windows-only)). Before, they
  ended with a PowerShell error (exit 1) before their first line. `doctor.ps1 -Config` works there. `report.ps1` refuses
  there the same way (exit 64; before, an unexpected error, exit 2).
- The self-test says at once (exit 64) when the path of the temporary directory has more than 59 characters or others than
  plain ASCII; set `TMP` (`TMPDIR` on Linux and macOS) to another one for the call. Before, a group of cases ended with an
  error half way when it was too long.
- The last line of the self-test names the platform and says how many cases ran, failed and did not run for real there.
- Paths are taken apart with the separators of the platform the tool runs on. On Windows nothing changes.
- A run that waits for a GUI lock says which one and for how long at most, and Ctrl+C ends that wait at once. Before, it
  waited without a word and could not be stopped until the lock was free or the time was up.
- The scenario id `crash-report` is refused, on every platform: it is the id of a row the tool writes now. Rename the
  scenario.
- `LunaConfig`, `LunaJudge`, `LunaSuite`, `LunaTools`, `MacFiles`, `MacProcess` and `MacWindows` are names of the harness's
  own modules now, on every platform. A configuration with an extension module of such a name is refused (exit 64); rename the file.

### Fixed

- `run.ps1`, its self-test, `doctor.ps1` and `report.ps1` end with exit code 2 when they are stopped with Ctrl+C before
  they came to a verdict. They ended with 0, which means PASS.
- Ctrl+C during a run ends the REAPER that run had started, or says which process may still be running. Before, REAPER
  stayed open.
- A run whose modules hand back no exit code says INCOMPLETE and ends with 2. It ended with 0.
- An empty `-ReaperExe` is a usage error (exit 64) that says so. `run.ps1` and `doctor.ps1` took it for an unexpected
  error (exit 2).
- The root of a drive (`D:\`) is no longer taken for the current directory of that drive. When the tool was started from
  inside the work directory, a launch could be handed the root as a path inside it; as `-CfgDir`, the current directory
  was checked and used instead. The same root in `vstpath64` of the private configuration is now the root for the scan
  shield too, which had looked for untested plugins in the current directory.
- A directory in `vstpath64` of the private configuration with other letters than ASCII in its name (`D:\Plugins é`) is
  shielded like any other. It was looked for under a garbled name and not found, so REAPER loaded what was in it, and
  nothing said so. A path there that is not UTF-8 ends the run as INCOMPLETE and says so.
- A `-CfgDir` with other characters than plain ASCII in its real path is refused by `doctor.ps1` and `run.ps1` (exit 64).
  REAPER does not find the plugins under test in such a directory, and the run said FAIL: the plugin did not load. Make
  the directory again at another place.
- The module check of a round no longer says PASS when nobody looked. A launch with a tested plugin binary whose module
  list was never read makes the round INCOMPLETE and is named; so does one that never showed its binary and showed
  another, untested plugin binary instead
  ([SAFETY.md](docs/SAFETY.md#a-launch-nobody-looked-into)).
- macOS and Linux paths are masked in result files, console text and dialog titles, as Windows paths were. They were
  written as they stood, with the user name in them. Where a path is recognised, and what is not, is in
  [RESULTS.md](docs/RESULTS.md).
- Without `ProgramFiles` in the environment, `run.ps1` and `doctor.ps1` say that `-ReaperExe` is missing (exit 64)
  instead of failing before they start; with `-ReaperExe`, or when it is not needed, they run.
- The SCVB example no longer fails now and then on `routing-repeat`. It asked for vocal stems that are identical in two
  renders, but how many blocks a track passes through before the output plugin takes over differs from render to render.
  The residual of these stems is now reported; the master is judged as before
  ([INTEGRATING.md](docs/INTEGRATING.md)).

## v0.2.1 (2026-12-03)

The third preview release, with #31 to #33 and #36. Configuration `schema: 1`, result file `schema: 1`, as in v0.2.0:
the new configuration key `tags` is optional and the result file only gains `selection`. A v0.2.0 configuration runs
as before, except for these, each with what to change: a send whose `to` names its track in another case is refused
before REAPER starts (write the track's name exactly; before, the send was left out of the project without a word); a
`parent` in another case was refused before too and now says why (write the parent's name exactly); a name or
reference that matched another only through an ignorable character, such as a soft hyphen, no longer matches it and is
refused like any other unknown name (write it exactly as the name it refers to); an extension that registers the kind
`learn`, `internal`, `params` or `classes` is refused (rename the kind: these are the kinds of the rows the harness
writes itself). One change needs nothing: every completed run, except a listing or a SKIPPED run, records the statuses
of its scenarios for `-Rerun failed` in a file of the private configuration directory, which REAPER never reads.
`report.ps1`, `-Tags` and `-Rerun` are new. The entries below give the details.

### Added

- Scenario tags and `-Tags` for selecting groups, plus `-Rerun failed` for selecting previously failed or
  incomplete scenarios. Results record the options and the scenario ids picked.
- `report.ps1`: one result file as a short Markdown report: what did not pass (a scenario with no row is INCOMPLETE,
  `-Expect` adds ids to look for) and the screenshots that changed against a baseline kept on your machine, with
  `-Out`, `-MaxLines`, `-Baseline`, `-UpdateBaseline`, `-Threshold` and `-Tolerance`. Exit codes 0 PASS, 1 FAIL,
  2 INCOMPLETE, 3 SKIPPED, 64 refused or usage error. Only a PASS report can update the baseline. Changed
  screenshots never change the code. The report never starts REAPER. The default resource directory is refused for
  `-Out` and `-Baseline`, and a git working tree is refused for `-Baseline`
  ([USAGE.md](docs/USAGE.md#acceptance-report)).

### Fixed

- Configuration validation uses ordinal string comparisons so ignorable characters cannot make distinct values match.
- An extension cannot register `learn`, `internal`, `params` or `classes`, the kinds of the rows the harness writes
  itself. `report.ps1` tells those rows apart by their kind, so a scenario of such a kind was reported as missing.
- Runs that end before picking scenarios preserve the existing rerun record, including when that record is corrupt.
- A send that names a track in another case is refused; before, the send was left out of the project without a word.
  A folder parent in another case was refused before too, and the message now gives the reason. Projects match send
  targets and stem tracks ordinally.

## v0.2.0 (2026-11-30)

The second preview release, with #15 to #25. Configuration `schema: 1`, result file `schema: 1`, as in v0.1.0: the new
configuration keys are optional and the result file only gains keys. A v0.1.0 configuration and its extensions run as
before, except for these, each with what to change: the scenario ids `learn` and `round-error` are refused (rename the
scenario); one plugin setting asked to show two display texts is refused (ask for one of them); a plugin bundle that
holds a link or junction is SKIPPED (copy the files themselves into the bundle); a plugin whose name REAPER shows for
another installed effect too is not added and its learn is INCOMPLETE (remove the other effect of that name: an older
build left in the private plugins directory under another name, or a plugin installed on the machine that REAPER lists
under the same name; the harness removes neither); an extension's launch does not start REAPER (INCOMPLETE) when an
environment value it sets is not a full path inside the work directory or its name is on the deny list (set only such
values). Three changes need nothing: no launch inherits the declared report names from your shell, more than 32 plugin
settings are learned in several launches (`limits.learnBatchSize`), and the learn launch reads each latency a second
after setting the parameters. The entries below give the details.

- Learning, the sweeps of `-List params` and the `instances` kind add a plugin under test by name only when REAPER's
  list of installed effects does not show that name for another effect too (case aside), the rule `-List classes`
  follows: adding by such a name could instantiate the other effect (one of the machine, or another build left in the
  private plugins directory that REAPER lists apart) and run its code before `fx_ident` could show it. Such a plugin
  is not added: its learn row is INCOMPLETE, not FAIL (FAIL when another setting of that launch failed), and says so,
  and `-List params` does not list it; the sweeps check the same count before their own adds as a second line, and
  `instances` stops before its first cycle (INCOMPLETE). A name the list does not show at all is added as before, and
  `fx_ident` and the module list decide (also for an effect of another name REAPER's loose matching picks). Each
  launch counts the names once, in memory only. REAPER lists two files of one class ID as one entry, which the count
  cannot see: the proof catches an add of the other file, as before. A copy under another name left in the private
  plugins directory stays until removed by hand, and keeps that plugin's learn INCOMPLETE while REAPER shows its name
  twice. Configuration and result file stay `schema: 1`.
- `dataSha256` next to `sha256` for every kept file a manifest line describes (`output`, `stems`, `comparison.first`
  and its stems, and so the row's `facts.kept`): all 64 hex digits of the SHA-256 of the payload of its `data` chunk
  exactly as stored, taken in the same pass over the samples as its peak. Two renders of the same samples share it,
  while their whole-file `sha256` differ (REAPER writes the time of the render into the file), so it can be compared
  across runs straight from the manifests; `docs/RESULTS.md` shows how to recompute it with the Python standard
  library. Null when `sha256` is, or when the file could not be read as a WAV. It covers the sample bytes alone, so
  compare `frames`, `channels`, `sampleRate` and `format` too; lines written by earlier versions have no `dataSha256`
  key, read a missing one like null. The manifest and the result stay `schema: 1`.
- Plugins without `moduleinfo.json`, with several classes, or as a single file. `bundle` names a `.vst3` entry of
  `-PluginDir`, a bundle directory or (new) a single `.vst3` file, which is its own binary; the result's `plugins`
  says which (`layout`). A link or junction there is refused, also anywhere inside a bundle: a bundle that holds one
  (a linked `Contents/Resources`, say) was copied through it before and is now SKIPPED in the preflight; copy the
  files themselves. `class` (`name`, `vendor`, `cid`) on a VST3 plugin
  names the class to test: optional with one Audio Module Class in `moduleinfo.json` (it must be that one), required
  with several (`cid` picks one) and without `moduleinfo.json`; a class that does not fit is refused before REAPER
  starts, naming the field. Messages and the result say where the class came from (`classFrom`: `moduleinfo` or
  `config`); `version` is null without `moduleinfo.json`. VST3 instruments are not supported.
- `resources` on a VST3 plugin: 1 to 8 files or directories of `-PluginDir` copied beside the private copies, checked
  by their hash after copying, each recorded in the result's `plugins` (`name`, `files`, `bytes`, `sha256`). A name
  ending in `.` or a space is a usage error. One that is missing (as an entry of exactly its name), is or holds a
  link, holds a `*.dll`, `*.vst3` or `*.clap`, holds a directory that cannot be listed, or holds more than 2000 files,
  more than 2000 directories or 256 MiB is refused before REAPER starts; the check stops going through a resource as
  soon as either count is past 2000. Each install first removes the resources an earlier one copied.
- `run.ps1 -List classes` (with `-ListPlugin` if wanted): one guarded launch with no learn that goes through REAPER's
  list of installed effects (`EnumInstalledFX`), keeps only the entries whose file is the private copy of a plugin
  being listed, adds each once by the name REAPER shows (as learning does) and reads its name, `fx_ident` and
  parameter count. Per plugin its classes, with a line to copy into `class`; a plugin REAPER did not list is
  INCOMPLETE. Nothing else of REAPER's list is selected, asked for or written, not even how many entries it has or a
  plugin another configuration left in the private plugins directory, and the scan cache is not read. A kept entry
  whose name REAPER shows for another installed effect too (case aside; one of the machine, or another plugin file in
  the private plugins directory, such as an older build) is not added, since REAPER could load that one for the name:
  its class is not listed and the plugin is INCOMPLETE. The driver counts the names for that in memory only. Otherwise
  no other entry has that name, and its `fx_ident` is still checked. The result file ends `-list-classes.json`. The
  configuration and the result stay `schema: 1`.
- `windows.capture` on a transport state with `holdMs`: 1 to 8 rising offsets in ms of the hold, none after `holdMs`,
  at most 32 shots a scenario, none in a negative case (refused before REAPER starts otherwise). At each, a PNG of the
  client area of the first held window of the state, the plugin's floating window of this REAPER, taken by the harness
  with `PrintWindow` during that launch only. The line adds ` shots=T/N`, the state's facts `shots` (per shot its
  offset, the hold and wall-clock times it was asked at, the file's path, size and hash, the image size, where the
  plugin's view is and the DPI); the images move to `renders/<run stamp>/run<round>/<id>.shots/` with or without
  `keep`, but nothing is read from a shot directory whose capture service did not stop in time or that was replaced by
  a link or junction (the row is INCOMPLETE and says so), and the harness writes nothing through such a link. A shot
  not taken makes the state INCOMPLETE, a FAIL stays FAIL, and nothing in an image is judged. The step's time limit
  grows by 10 s a shot. A configuration without `capture` is as before and never loads the capture code. The
  configuration and the result stay `schema: 1`.
- `windows.holdMs` on a transport state (0 … 60000, default 0) keeps each floating window open for ten turns of the
  message loop and at least that many ms of message-loop time (a turn counts at most 100 ms) before it is closed, so
  that an editor that needs seconds to start, a web view for one, has them. A window that closes itself ends its hold.
  The state's line adds ` held=<shortest>/<holdMs>ms` and its facts `win_held`: a shorter hold is FAIL, none reported
  INCOMPLETE. `count` × `holdMs` over 600000 in one state is refused before REAPER starts, and the step's time limit
  grows by three times the holds. Whether the editor started is judged by the state's report criteria, as before. A
  state without `holdMs` is as before. The configuration stays `schema: 1`.
- `probe` on a VST3 plugin declares environment variables of a test build whose values are paths the harness makes
  for one render: `{ "file": "<path>" }` gets a copy of a file of the configuration directory (at most 1 MiB, hashed
  before REAPER starts and copied for each launch), `{ "dir": true }` a new empty directory in the work directory.
  `probe` on a `render` scenario (`true`, or overrides; a variant may override the scenario's) sets them for that
  scenario's own render only; afterwards the files the plugin wrote into the directory are moved to
  `renders/<run stamp>/run<round>/<id>.out/` with or without `keep`: the top level only, names of letters, digits,
  `.`, `_` and `-`, at most 32 files, 4 MiB each and 16 MiB in all, at least `min` (default 1), never following a
  link. The harness never reads them. The detail adds `; probe: ...`, the row has `facts.probe` (names, sizes and
  hashes, the pid of the REAPER that rendered) and a kept render's manifest line has `probe`; a collection problem is
  INCOMPLETE. The example `plugin-probe` shows it.
- Two hardenings of every launch: each takes the declared report and probe names of the configuration out of the
  environment it inherits (unless it sets them), so a variable left in your shell reaches no REAPER; and each
  refuses, before REAPER starts, an environment value that is not a path inside the work directory or a name on the
  deny list, whoever asks for it (an extension too). A variable the configuration does not declare is inherited as
  before.
- Probe variable names have a longer deny list than report names: the families that make a runtime or a library load
  a file or take options are refused too, names starting `SSL_`, `OPENSSL_`, `CURL_`, `NODE_`, `JAVA`, `JDK_`, `PERL`,
  `RUBY`, `GIT_`, `CHROME`, `MSEDGE`, `REQUESTS_`, `HTTP` (`HTTPS_` too), `NO_PROXY` or `ALL_PROXY`, `SSLKEYLOGFILE`,
  and any name ending in `_PROXY`. At launch they apply to every name that is not a declared report name of the
  configuration (a probe variable, a name an extension asks for). `report.env` keeps the released list, so released
  configurations stay valid.
- A launch the evaluation licence reminder ended and that is not started again says why in the reason of its row:
  `; not retried: <file> of the first launch could not be deleted`, or `; not retried: the first launch wrote into
  <id>.out` (a probe directory, which a retry keeps and which must still be empty).
- Configurations and rows without `probe` are as before, except that no launch inherits the declared report and probe
  names and a launch that is not retried says why; a manifest line has `probe: null`. Configuration, result file and manifest stay `schema: 1`.
- `maxDiffDb: "report"` on a `render` scenario or on a stem measures the residual against the reference (dry, repeat
  or a compare variant) and writes it down instead of judging it: the line ends `; reported: ...`, the row has
  `facts.comparison` (whether the two are identical, the lag it was measured at and the best lag, the residual peak in
  dBFS, its RMS against the reference, where it is largest and where it starts) and a kept render's manifest line has
  `comparison`. Everything else is still judged, the two renders must have the same length, and a residual that could
  not be measured is INCOMPLETE. A kept repeat that reports keeps its first render too when the two differ
  (`keepFirst` keeps it always). A repeat that reports cannot judge plugin reports as well (a usage error). A number,
  or no `maxDiffDb`, means what it did, and judged rows are as before. Each FX of a manifest line names the `version`
  of its plugin, and a line has `comparison` (null unless reported). Configuration and result file stay `schema: 1`.
- `tailSeconds` (0 to 60) on a `render` scenario renders past the end of the longest source: every item is longer by
  the tail and plays its source once, the references get the same tail, and the master and every stem must have
  exactly the frames asked for, or the row is INCOMPLETE. The row's `facts.tail` and the manifest's `render` give the
  tail and the peak of its last 100 ms. Without `tailSeconds` projects, renders and rows are as before; a manifest
  line's `render` has `tailSeconds` 0 and `tailFrames` 0.
- `run.ps1 -List params` lists the parameters of the plugins of a configuration instead of testing: one launch of
  REAPER under every guard of a run, in which learning reads, after the save, each parameter's index, name, normalized
  value, display text and REAPER's identifier, and tells which can go into `params` (`settable`: not a name used
  twice, not one of REAPER's own Bypass, Wet and Delta, nothing masked). `-ListPlugin` picks plugins; `-ListParam` or
  `-ListParamFile` with `-ListValues` sweep parameters of one plugin on an instance of their own and read back the
  value and display text of each value. A row `params` judges the listing; the result file
  (`...-list-params.json`) holds it in `listing`, a new field that is null in every other run, so `schema` stays 1.
  The listing's `blockSha256` (the plugin's block at its defaults) equals the `blockSha256` of a kept render's manifest
  for an FX of that plugin with no `params` and no `state`, when the plugin saves the same state every time (some store
  a time or a random id).
- A track can play a WAV file of your own instead of the test signal (`layouts.<id>.tracks[].file`): pcm16, pcm24 or
  float32, 1 or 2 channels, at the rate of every scenario that uses it. It is checked before REAPER starts, copied into
  the work directory each round (the copy's hash and header checked again; a copy that cannot be read back or whose
  bytes changed takes out only the scenarios that play it), never resampled or mixed down (by the
  kinds of extensions neither), and listed with its SHA-256 in the result file (`sources`). Configuration and result
  file stay `schema: 1`.
- `keep: true` on a `render` scenario keeps its render and stems under `renders/<run stamp>/run<round>/` of the
  result directory (links and junctions resolved), whatever the verdict and never over another file, and appends a
  line per kept scenario to `renders/<run stamp>/manifest.jsonl`: the files with their full SHA-256, peak and NaN / Inf
  counts, the render settings, what each source track played, and every FX as rendered (bypass, state, the hash of its
  block in the project, the parameters and latency REAPER read back at the learn launch). The row of a kept render
  repeats its line in `facts.kept`; the result file names the manifest (`manifest`).
- The result file names the version of the harness (`toolVersion`) and the commit it ran from (`toolCommit`, read
  from its `.git` without running git; null when it cannot be read). Both are new fields: `schema` stays 1.
- The learn launch reads each plugin's latency after its parameters are set and it had a second to settle, no longer
  right after adding it.
- Parameter variants: `variants` on a `render` scenario renders it once per variant, as `<id>-<variant id>` (after a
  matrix `<id>-<matrix suffix>-<variant id>`), each with some plugins set otherwise (`fx`: a state, parameters on top
  of the layout's) or bypassed (`bypass`); `{ "id": "dry", "bypass": true }` is the dry reference as a variant, kept
  like the others. A scenario with variants must give `compare` (`"none"` to only render). The rows (`facts.variant`,
  `facts.baseScenario`) and the manifest lines (`variant`, and the display text asked for, `params[].display`) name
  the variant. Up to 1000 variants per scenario.
- Learning runs in launches of at most `limits.learnBatchSize` plugin settings (new, default 32, 1 … 256), each a
  row of its own: `learn` with one launch as before, `learn.1` … `learn.<n>` with several (facts `batch`, `batches`,
  `learned`; `variants`, `modules` and `binaries` are those of the launch). Each launch proves the binaries of its own
  plugins; a launch that failed no longer keeps the others from running, and a scenario runs when every setting it
  needs was learned. Of a launch, only the settings that failed nothing are used (not that of an offline plugin).
  `learnTimeoutSec` applies to each launch.
- `expectPdc: "report"`: the latency of such a plugin is recorded (`facts.pdc` of `device`, `savereopen` and
  `transport` rows), not judged; a missing reading is INCOMPLETE, and so is a kept render whose learn launch did not
  read it.
- Behaviour changes: the scenario ids `learn` and `round-error` are refused (they are the ids of rows the tool
  writes); one plugin setting asked to show two different display texts, anywhere in the configuration, is a usage
  error (one learned setting has one display text). Configuration and result file stay `schema: 1`.

Known limits: Windows x64 and VST3 effects only; real runs were tested on REAPER 7.82 only; each document in `docs/`
lists its own limits.

## v0.1.0 (2026-11-07)

The first preview release. Configuration `schema: 1`, result file `schema: 1`.

- Safety base: a private REAPER configuration directory that can never be the default resource directory, checked
  before every launch; listings of the default directory around every round; only the processes the tool started are
  ever ended; a GUI lock held before every launch, with `-ExtraGuiLock` to also take the lock of another tool on the
  machine; a sample-by-sample WAV comparer (#2).
- Configuration-driven scenarios (`render`, `device`, `savereopen`, `instances`), learning the plugins' blocks from
  REAPER itself, proof that REAPER loaded the private copy of each plugin, and an extension interface for product-specific
  kinds and driver steps (#4).
- Named per-instance plugin states from a template project, routing and stems, per-channel level and balance criteria,
  a delay JSFX for latency compensation tests, anticipative FX settings (#5).
- An integration guide with a complete example configuration and a validation record (#6, #7).
- The `transport` kind: transport, arm and input-monitoring states, a block-counting probe, an input feed of test
  signals or WAV files; it never records. The "Finished in" window after a render is let through, and a launch ended by
  REAPER's evaluation reminder is done once more (#8).
- Plugin self-reports read as untrusted input and judged per state or per render, opening and closing a plugin's window
  during a state, and the "Inform plug-ins of offline rendering state" preference per scenario (#9).
- The tool's own checks: CI, a review bot, privacy and commit checks, maintainer wrappers and offline self-tests
  (#1, #3).

Known limits: Windows x64 and VST3 only; real runs were tested on REAPER 7.82 only; each document in `docs/` lists its
own limits.
