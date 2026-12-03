# Validation: the acceptance report (`report.ps1`) on shots of a real REAPER 7.82

Notes on running [`report.ps1`](../USAGE.md#acceptance-report) over the result files of real runs on 2026-12-03: a
[transport state](../CONFIG.md#transport) that holds the floating window of an open-source plugin for 4 s and takes
two shots of it is run three times through `run.ps1`, and the result files are read by the report with no baseline, with
a baseline made by `-UpdateBaseline`, with a baseline in which one image was edited by hand, and with `-Repeat 2`. The
notes say what the report printed and returned each time, whether the baseline directory and its pointer are as
described, whether the images in it are the ones the result names, how much of the edited image the report said had
changed, and which usage errors reach the console with exit code 64 and leave nothing behind. What the outcomes mean is
in [RESULTS.md](../RESULTS.md).

## Setup

| | |
|---|---|
| Plugin | ZL Equalizer 2 1.4.2 (open source), VST3, Windows x64, binary hash prefix `dc75178195be` (the `buildLabel` of every result), from a private copy of its bundle in the plugin directory given to the runs; nothing was installed on the machine, and the notes say nothing about which plugins a machine has |
| Host | REAPER 7.82 x64, Dummy Audio device at 48 kHz and block 512, a private configuration directory, REAPER's default preferences with Run FX when stopped on; the display at 96 DPI |
| System | Windows 10 |
| Harness | commit `7de0f5d46ce7`, which every result file names as `toolCommit`: no code was changed or left uncommitted during the runs, only these notes and their link in USAGE.md were written; the self-test was not part of these runs |
| Runs | three calls of `run.ps1` that start REAPER, one at a time, each with `-NoNegative` and the lock that other GUI tests on the same machine take next to the default GUI lock (the third with `-Repeat 2`); twelve calls of `report.ps1`, which never start REAPER |

The configuration has `"schema": 1`, one plugin `eq`, one layout `one` with a source track `Vox` that has the plugin
once, and one `transport` scenario `eq-window` of one state. The state has no `expect` and no report fields: a state
with `windows` and without `expect` is only recorded, and a scenario needs one of the two in at least one state:

```json
{ "name": "hold", "transport": "stop", "arm": false, "monitor": "off",
  "windows": { "plugin": "eq", "count": 1, "holdMs": 4000, "capture": [500, 3000] } }
```

`doctor.ps1 -Config` said `[OK]` (1 plugin, 1 layout, 1 scenario), and with the configuration directory and the plugin
directory too it said `ready: run.ps1 can run`, exit 0 both times, without starting REAPER.

The baseline root was a directory of its own outside every working tree and outside the default resource directory; it
did not exist before the first update. The edited baseline of section 4 was a second root made by copying the
generation.

## Outcome

Wall time is the whole call, from the listing of the default resource directory before it to the one after it. The
round time is the one the console prints.

| Step | Call | Exit code | What happened |
|---|---|---|---|
| 1 | `run.ps1` | 0 | `eq-window` PASS, held 4005 of 4000 ms, `shots=2/2`; round PASS, 22.6 s (26.2 s wall), 3 starts (the licence reminder ended the first learn launch, which was done again) |
| 1 | `report.ps1 -Baseline <root>` | 0 | header `screenshots: 2 in the result, no baseline yet`; nothing was made in the baseline root, which did not exist |
| 2 | `report.ps1 -Baseline <root> -UpdateBaseline` | 0 | the same report, then `baseline updated: 20261203-121748-955`; the root holds that generation, `current.txt` and `update.lock` |
| 3 | `run.ps1` | 0 | `eq-window` PASS, held 4020 ms, `shots=2/2`; round PASS, 19.5 s (23 s wall), 2 starts |
| 3 | `report.ps1 -Baseline <root>` | 0 | `2 compared with baseline 20261203-121748-955, 0 changed over 5%`; with `-Threshold 0` the same, `0 changed over 0%` |
| 4 | `report.ps1 -Baseline <edited root>` | 0 | `1 changed over 5%`; `eq-window/hold-500.png` listed at 12.56%; with `-Threshold 0` the same line |
| 5 | `run.ps1 -Repeat 2` | 0 | two rounds, `eq-window` PASS in both (held 4015 and 4004 ms, `shots=2/2` each); 19.6 s and 18.9 s, 4 starts (42 s wall) |
| 5 | `report.ps1 -Baseline <root>` | 0 | `2 rounds`, `2 compared with baseline 20261203-121748-955, 0 changed over 5%` |
| 5 | `report.ps1 -Baseline <edited root>` | 0 | `1 changed over 5%`; the key listed with `12.56% (run 1), 12.56% (run 2)` and no `rounds differ` |
| 6 | `report.ps1 -Out <file>.txt` | 64 | `USAGE: -Out must end in .md`; no file made |
| 6 | `report.ps1 -Baseline <a path in the working tree>` | 64 | `REFUSED: -Baseline is inside a git working tree ...`; nothing made at that path |
| 6 | `report.ps1 -Out <file>.md` | 0 | one console line; the file holds the report |
| 6 | `report.ps1 -UpdateBaseline` alone | 64 | `USAGE: -UpdateBaseline needs -Baseline` |

## 1. The first report: no baseline yet

The first run made one row, PASS in 13.4 s:

```
hold: blocks=422/422 silent=422 signal=0 left=0 right=0 same=0 transport=stop monitoring=0 windows=1/1 of 1 held=4005/4000ms shots=2/2
```

The report of its result file, given a baseline root that did not exist:

```
# reaper-harness PASS · accept-report-1 · build dc75178195be
- scenarios: 1 PASS, 0 FAIL, 0 INCOMPLETE · 1 round · 22.6 s · REAPER started 3 times
- tool 0.2.0 7de0f5d46ce7 · started 2026-12-03T17:16:39.8491599Z · 20261203-121704-accept-report-1-dc75178195be.json
- screenshots: 2 in the result, no baseline yet
```

Exit 0, in 1.3 s; the baseline root was still not there afterwards. The result named both shots: 600 x 398 pixels at 96
DPI, `view` at 0, 27, 600 x 371 (REAPER's row of controls 27 pixels high), taken at holds of 510 and 3006 ms for the
offsets 500 and 3000, `wallMs` 511 and 3007. The two files have the same size (30736 bytes) and the same `sha256`.

## 2. Making the baseline

The same result file with `-UpdateBaseline` printed the same four lines and a fifth, `- baseline updated:
20261203-121748-955`, exit 0. The baseline root then held:

| Entry | |
|---|---|
| `20261203-121748-955/eq-window/hold-500.png`, `hold-3000.png` | the generation; 30736 bytes each |
| `current.txt` | 20 bytes: the 19 characters of the generation's name and one LF, no BOM |
| `update.lock` | 0 bytes, the updater's lock file |

The SHA-256 of both images of the generation, computed apart from the tool, begins `fb9e0c3ba295b274`, the `sha256` of
both shots in the result file; the result's own paths of those shots, hashed on disk, give the same.

## 3. A second real run

The report of the second run's result file against that baseline said `2 compared with baseline 20261203-121748-955, 0
changed over 5%`, exit 0. With `-Threshold 0` it said `0 changed over 0%`. No key was listed either time, and the
report printed no percent for a key that was not listed.

The percent of every key is 0: the four images of the baseline and of this run are byte for byte the same file (the
same `sha256`, `fb9e0c3ba295b274`), which the report takes as unchanged without decoding. The window did not change
from the shot at 500 ms to the one at 3000 ms, nor from one run to the next: it showed REAPER's row of controls and,
below it, the plugin's spectrum analyser view with its grid and scales and no curve (the track gets no input in this
state); nothing in it moved. Neither an animation nor a caret was seen. Of the 8 shots in the three runs, all 8 have
that one hash.

## 4. An image edited by hand

A copy of the generation was made in a second root with its own `current.txt` (the same generation name, the same one
line); the real baseline was not touched (its files read the same afterwards). In the copy of `hold-500.png` a block of
200 x 150 pixels at (100, 100) was painted magenta by a script that decodes the PNG, paints, and writes a valid one
(`zlib`, CRCs); 30000 of 238800 pixels, 12.56%. `hold-3000.png` was left as it was. The report of the result of step 3 against
the second root:

```
- screenshots: 2 compared with baseline 20261203-121748-955, 1 changed over 5% (tolerance 24)

## Screenshots to look at (1)
- `eq-window/hold-500.png` · 12.56% · now renders/20261203-121759/run1/eq-window.shots/hold-500.png · baseline 20261203-121748-955/eq-window/hold-500.png
```

Exit 0 (the run PASS, the changed image not affecting the code). The percent is the painted share to the two decimals
shown, a figure known independently of the tool. `hold-3000.png` was not
listed. With `-Threshold 0` the line read `1 changed over 0%` and the listing was the same. Both paths of the listing
are relative to the result directory and the baseline root; no path of the machine is in it.

## 5. `-Repeat 2`

Two rounds, 4 starts, each round PASS with `shots=2/2`. The two shots of round 1 and the two of round 2 have the
same `sha256` as the baseline's. The report against the real baseline said `2 rounds` and `0
changed over 5%` with no section of screenshots. Against the edited baseline it said `1 changed over 5%`, and the key
was listed once with the percent of each round, `12.56% (run 1), 12.56% (run 2)`; as the rounds were identical it did
not say `rounds differ`. A round that differs from round 1 was not met in these runs (section 3), so the wording of
`rounds differ` was not seen on a real result.

## 6. Usage errors and `-Out`

None of these started REAPER; each read the result of step 3.

- `-Out` to a file ending in `.txt`: `USAGE: -Out must end in .md`, exit 64, no file made.
- `-Baseline` at a path inside the working tree: `REFUSED: -Baseline is inside a git working tree (a .git entry in it
  or in a parent): screenshots stay on this machine and out of every repository`, exit 64, and nothing was made at
  that path.
- `-UpdateBaseline` without `-Baseline`: `USAGE: -UpdateBaseline needs -Baseline`, exit 64.
- `-Out` to a `.md` file, with the edited baseline: the console had one line, `# reaper-harness PASS · accept-report-1
  · build dc75178195be (exit 0)`, and the file the report of section 4. It is 553 bytes, valid UTF-8, no BOM, no CR, 7
  LF, ending in an LF; its only bytes above 127 are the 10 middle dots (`·`) of the header lines.

## Side effects

- REAPER's default resource directory was unchanged: the harness's own check says `unchanged` true (2413 entries,
  nothing changed or unreadable) in all four rounds, and a listing with sizes and times taken before the first call and
  after the last, and around each of the three runs, is the same: 2413 entries, SHA-256 prefix of the listing
  `f94cb843a0b2` (also the value of the [earlier records](2026-12-03-rerun-and-tags.md)). `report.ps1` was never given a
  path in it.
- The module check passed in every round (no tested binary was loaded from anywhere but the private copy, in 3, 2, 2
  and 2 launches), `reaperProcessesLeft` was 0 and `stillRunning` false in every round; the count of `reaper.exe` was 0
  before and after every call and after the last, and no drive substitution was left. The runner looked before every
  run and would not have started one with another `reaper.exe` present.
- Every result file lists both GUI locks, the default one and the other test's.
- The report never wrote anything but the baseline root (the one generation, `current.txt`, `update.lock`) and the one
  `.md` file it was asked for; nothing was made by the refused calls. The report and the runs wrote nothing in the
  working tree; the files of this record and of its link in USAGE.md are the only new text there.
- The images show what the plugin drew in its window and were looked at once; they stayed in the result directory and
  the baseline root, outside the repository. The results, the console files, the configuration and the scripts stay
  with the notes of the work. No result or console file holds a path of the machine.

## What the documents say now

The documents were found right in every respect these runs reached: the header lines, `no baseline yet`, the update
line, the generation directory, `current.txt` and its single line, the `-Threshold` count, the percent of a listed
key with the percent of each round, the `-Out` file's format and the exit codes 0 and 64. [USAGE.md](../USAGE.md#acceptance-report)
links to these notes.

## Changes after these runs

The review of the change made three changes after these runs, which the runs did not exercise; the self-test covers
them:

- a result that says SKIPPED makes the report exit 3, not 2, unless a check failed;
- `-UpdateBaseline` writes nothing unless the report is PASS, and the header then says `baseline not updated: ...`;
- a new generation is named by the UTC time of the update. The name above, `20261203-121748-955`, is the local time
  of the machine, as the code of `7de0f5d46ce7` made it.

Every report above was PASS or a usage error, so the first two change none of its outcomes.

## Known limitations

- One machine, one REAPER version, one Windows version, one display scale (96 DPI); the Dummy Audio device only, at 48
  kHz and block 512; transport `stop`, unarmed, monitoring off, one plugin whose editor is not a web view.
- Every real image here was the same file. The comparison that decodes two images was exercised on one hand-made
  difference only (a solid block on a copy of a real shot); a real difference between runs, a changed size, a corrupt
  file, `not in run 1`, and `rounds differ` on a real result were not met, and nor was a window that animates or has
  a caret. The sentence of [USAGE.md](../USAGE.md#acceptance-report) that 13 transport scenarios of one plugin gave no
  false change from run to run rests on other runs; these show it for one scenario and two images over three runs.
- The report was not run on a FAIL, an INCOMPLETE, a SKIPPED or a listing result, with `-Expect`, `-MaxLines` or
  `-Tolerance`, or with a result of several scenarios; the self-test has them. A second `-UpdateBaseline` (a second
  generation, the carry-over of other scenarios, an update refused) was not made here, and nor were a baseline that is a
  link or a result in the default resource directory.
- The built-in negative cases were not run (`-NoNegative` on all three calls).
- The images and the baseline are not part of the repository.
