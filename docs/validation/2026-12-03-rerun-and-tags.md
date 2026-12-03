# Validation: scenario tags, `-Tags` and `-Rerun failed` on REAPER 7.82

Notes on the options that pick scenarios, on a real REAPER on 2026-12-03: whether `-Tags` runs only the scenarios that
carry a tag, whether the record of the last statuses that a run leaves in the private configuration directory has the
shape and the merge behaviour [USAGE.md](../USAGE.md#picking-scenarios) describes, whether `-Rerun failed` runs exactly
the scenarios last recorded as FAIL or INCOMPLETE and nothing else, whether a rerun with nothing to do starts nothing
and leaves no result file, whether the [`selection`](../RESULTS.md#top-level) field of the result file says what was
picked, and which of the usage errors reach the console with exit code 64. What the outcomes mean is in
[RESULTS.md](../RESULTS.md); the keys are in [CONFIG.md](../CONFIG.md#scenarios).

## Setup

| | |
|---|---|
| Plugins | none from outside the tool: the JSFX `harness-pdc-delay` shipped with it, file hash prefix `58d74ae36d7d`, at 64 samples (`expectPdc` 64); the plugin directory given to the runs is empty |
| Host | REAPER 7.82 x64, Dummy Audio device, a private configuration directory, REAPER's default preferences |
| System | Windows 10 |
| Harness | the feature's working tree on top of the commit `44a2a28b364a`, which every result file names as `toolCommit` (the field does not see changes that are not committed); the tree had passed its self-test before these runs, which were not part of it |
| Runs | 15 calls of `run.ps1`, one at a time, each with `-NoNegative` and the lock that other GUI tests on the same machine take next to the default GUI lock; 6 of them started REAPER (18 starts in all), the other 9 never did |

The configuration has `"schema": 1` and three `render` scenarios on one layout, a source track `Voice` with the JSFX
on it, a 3 s test signal (the other defaults of [signal](../CONFIG.md#signal): 48000 Hz, stereo, float32, `sr` 48000,
`block` 512, offline). Each judges its render on its own (`compare: "none"`, `notSilent`) and has a peak ceiling. The
test signal starts with a full-scale impulse, so its peak is 0.00 dBFS in every render here:

| Scenario | `tags` | Criterion | Outcome |
|---|---|---|---|
| `a-quick` | `["quick"]` | `peakMaxDb` 6 | passes |
| `b-slow` | `["slow"]` | `peakMaxDb` 6 | passes |
| `c-quick-fail` | `["quick"]` | `peakMaxDb` -20, later 6 | fails with `failed: peak 0.00 dBFS above -20.00`, passes after the edit |

The edit of `c-quick-fail` changed that one number in the same file at the same path, and back again before step 6.
`doctor.ps1 -Config` on it said `[OK]` (1 plugin, 1 layout, 3 scenarios), and with the configuration directory and the
plugin directory too it said `ready: run.ps1 can run`, exit 0 both times, without starting REAPER.

## Outcome

Wall time is the whole call, from the listing of the default resource directory before it to the one after it. The
round time is the one the console prints.

| Step | Options | Exit code | Scenarios that ran | Round |
|---|---|---|---|---|
| A1 | none | 1 | `a-quick` PASS, `b-slow` PASS, `c-quick-fail` FAIL | FAIL, 19.8 s (24.9 s wall), 5 starts (the licence reminder ended the first learn launch, which was done again) |
| A2 | `-Tags quick` | 1 | `a-quick` PASS, `c-quick-fail` FAIL | FAIL, 12.4 s (16.3 s wall), 3 starts |
| A3 | `-Rerun failed` | 1 | `c-quick-fail` FAIL | FAIL, 9.4 s (13.7 s wall), 2 starts |
| A4 | `-Rerun failed`, after the edit | 0 | `c-quick-fail` PASS | PASS, 9.5 s (13.4 s wall), 2 starts |
| A5 | `-Rerun failed` | 0 | none | no round, 1.8 s wall, no start |
| A6a | none, after the edit back | 1 | `a-quick` PASS, `b-slow` PASS, `c-quick-fail` FAIL | FAIL, 15.5 s (19.9 s wall), 4 starts |
| A6b | `-Rerun failed -Tags slow` | 0 | none | no round, 1.5 s wall, no start |
| A6c | `-Rerun failed -Tags quick` | 1 | `c-quick-fail` FAIL | FAIL, 9.5 s (13.3 s wall), 2 starts |
| A7 | seven usage errors (section 7) | 64 | none | no round, 1.0 to 1.9 s wall, no start |

Every round that ran had its module check PASS (no plugin binary to check, only JSFX; each JSFX found at its private
path), `reaperProcessesLeft` 0 and `stillRunning` false, and the default resource directory unchanged.

## 1. A full run records the statuses (A1)

- `selection` of the result file: `only` null, `tags` `[]`, `rerun` null, `noNegative` true, `repeat` 1, `scenarios`
  `["a-quick","b-slow","c-quick-fail"]`. The rows have the keys `id, kind, status, seconds, detail, facts`: no `tags`.
- The record, `<CfgDir>/Data/reaper-harness/rerun/<key>.json`, now exists, the only file in that directory (no
  temporary file beside it). Its name is 64 lower-case hex digits and equals the SHA-256 of the UTF-8 bytes of the
  absolute configuration path in lower case, computed apart from the tool. It is 455 bytes of UTF-8 with no byte order
  mark, with line feeds and no carriage return, and holds `schema` 1, `config` (the configuration's `name`),
  `updatedUtc` and `scenarios`, three entries sorted by id, each with `id`, `status` and `startedUtc`:
  `a-quick` PASS, `b-slow` PASS, `c-quick-fail` FAIL. It has no path and no row text.

## 2. `-Tags quick` (A2)

- The console says `2 scenarios and 0 negative cases picked`; the rows are `learn`, `a-quick` and `c-quick-fail`;
  `b-slow` did not run. `selection.tags` is `["quick"]`, `selection.scenarios` is `["a-quick","c-quick-fail"]`.
- The record keeps `b-slow` as A1 left it, PASS with the `startedUtc` of A1, while the two entries that ran have the
  `startedUtc` of A2: the merge keeps what a run did not pick. `c-quick-fail` is still FAIL.

## 3. `-Rerun failed` (A3)

- The console names the one scenario, `-Rerun failed: running c-quick-fail`, and then `1 scenarios and 0 negative
  cases picked`. Only `c-quick-fail` ran, with the same FAIL and reason; `selection.rerun` is `"failed"`, `tags` `[]`,
  `scenarios` `["c-quick-fail"]`. The other two entries of the record are as before.

## 4. After the fix (A4)

- The same line, `-Rerun failed: running c-quick-fail`; `c-quick-fail` PASS with `peak=0.00`, exit 0, `selection`
  as in A3. The record has the three scenarios PASS and the new `startedUtc` on `c-quick-fail` only.

## 5. Nothing to rerun (A5)

- The only line is `-Rerun failed: nothing to run: no scenario was FAIL or INCOMPLETE in the last recorded run of
  this configuration`, exit 0, 1.8 s wall.
- `reaper.exe` counted 0 before and 0 after; the result directory the call was given was not created, so there is no
  result file and no empty directory; the record has the same SHA-256 and the same modification time as before.

## 6. `-Rerun failed` with `-Tags` (A6)

- A6a: after the edit back to -20 and one plain run, `c-quick-fail` is FAIL in the record again and the other two PASS
  (the `startedUtc` of all three are those of A6a).
- A6b, `-Rerun failed -Tags slow`: the only line is `-Rerun failed: nothing to run: no scenario picked by -Only/-Tags
  was FAIL or INCOMPLETE in the last recorded run of this configuration`, exit 0, 1.5 s wall, no start, no result
  directory, the record byte for byte as before. `b-slow` carries the tag and passed; `c-quick-fail` failed but is not
  tagged `slow`.
- A6c, `-Rerun failed -Tags quick`: `-Rerun failed: running c-quick-fail`; only it ran (FAIL), `selection.tags`
  `["quick"]`, `selection.rerun` `"failed"`.

## 7. Usage errors (A7)

Each call exited 64 within 1.0 to 1.9 s, with no `reaper.exe` before or after, no result directory and the record as it
was:

| Call | Console |
|---|---|
| `-Tags nosuchtag` | `USAGE: -Tags: the configuration has no scenario tagged 'nosuchtag'` |
| `-Tags Quick` | `USAGE: -Tags: 'Quick' must match ^[a-z0-9][a-z0-9._-]{0,31}$` |
| `-Tags ''` (given, empty) | `USAGE: -Tags: '' must match ^[a-z0-9][a-z0-9._-]{0,31}$` |
| `-Rerun Failed` | `USAGE: -Rerun: only "failed" is supported` |
| `-Rerun failed -List params` | `USAGE: -NoNegative does not go with -List: a listing runs no scenario, and runs once` |
| `-Tags quick -List classes` | the same line |
| `-Rerun failed`, a configuration (a copy of the first at another path) with no record | `USAGE: -Rerun failed: no earlier run of this configuration is recorded in this configuration directory` |

The two `-List` calls were refused, but for the `-NoNegative` every call here carries: the options of a listing are
checked in the order `-Only`, `-NoNegative`, `-Repeat`, `-Tags`, `-Rerun`, so the first one found is named. That
`-Tags` and `-Rerun` are refused with `-List` on their own was not shown on a real call, since a call without
`-NoNegative` was not made (the refusal is a case of the self-test).

## Side effects

- REAPER's default resource directory was unchanged: the harness's own check says `unchanged` true (2413 entries,
  nothing changed or unreadable) in all 6 rounds, and a listing with sizes and times taken before the first call, after
  the last, and around each of the 15 calls is the same: 2413 entries, SHA-256 prefix of the listing `f94cb843a0b2`
  (also the value of the [earlier records](2026-11-30-learn-unique-names.md)).
- The module check passed in every round. `reaperProcessesLeft` was 0 and `stillRunning` false in every round; the
  count of `reaper.exe` was 0 before and after every call and after the last, and no drive substitution was left.
- Every result file lists both GUI locks, the default one and the other test's. The results and the console files hold
  no path of the machine. The one new file the runs left in the private configuration directory is the record; it
  stays there with the configuration, the results and the scripts, outside the repository.

## What the documents say now

Nothing changed: the behaviour is the one [USAGE.md](../USAGE.md#picking-scenarios),
[CONFIG.md](../CONFIG.md#scenarios) and [RESULTS.md](../RESULTS.md#top-level) describe, in the steps above.

## Known limitations

- One machine, one REAPER version, one Windows version; one configuration of three scenarios with the tool's own JSFX,
  Dummy Audio at 48 kHz, a 3 s test signal in offline renders.
- Tags on a configuration negative case, the built-in negatives being left out by `-Tags`, `-Only` together with
  `-Tags`, a path-masked `selection.only`, `-Repeat` above 1 (one bad round of several), a matrix or variant carrying
  its source's tags, a corrupt record, a record that cannot be written and two runs on one record at once were not
  tried here; the self-test has them. The rows tainted by a round's own checks were not provoked either.
- A SKIPPED run and a listing leaving the record alone were not tried on a real REAPER.
- `-Tags` and `-Rerun` with `-List` on their own were not tried (section 7).
