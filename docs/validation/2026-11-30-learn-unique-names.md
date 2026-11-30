# Validation: learning adds a plugin only by a name REAPER shows once, on REAPER 7.82

Notes on the rule that [learning](../SAFETY.md#learning-the-plugin-blocks) (with its parameter sweeps) and the
`instances` kind add a plugin under test by name only when REAPER's list of installed effects shows that name once,
the rule the [class listing](../USAGE.md#listing-classes) already followed, on a real REAPER on 2026-11-30. The notes
say whether a normal learn and render through ZL Equalizer 2 still passes and costs the same, what the harness and
REAPER did with a second file of the same plugin under another bundle name (two shapes), and what a name shown twice
did: the learn row, the exit code and which binaries REAPER loaded. What the outcomes mean is in
[RESULTS.md](../RESULTS.md). It follows the [record of plugin classes](2026-11-30-plugin-classes.md), whose class
listing the rule comes from.

## Setup

| | |
|---|---|
| Plugin | ZL Equalizer 2, VST3, bundle version 1.4.2 with `moduleinfo.json` (one Audio Module Class), binary hash prefix `dc75178195be`, unpacked statically from its public release package into a plugin directory made for the runs (nothing installed, no installer run, no binary run outside REAPER); it says nothing about which plugins a machine has |
| Copies | `ZL Equalizer 2 Twin.vst3`: the bundle copied byte for byte, the binary inside renamed to match (hash prefix `dc75178195be`, as the original); and a second copy of that with one byte of the class table of its binary changed (the last byte of the class ID, `32` to `33`) and the same change to the `CID` of its `moduleinfo.json` (binary hash prefix `1c888049fc22`). Both are test copies made for this check, kept only in the work directory of the check |
| Host | REAPER 7.82 x64, Dummy Audio device, a private configuration directory, REAPER's default preferences |
| System | Windows 10 |
| Harness | the feature branch's commit `b3b2126fc097eab0828d0d44ae169012f2178f62`, which every result file of the head runs names as `toolCommit`; the commit that adds these notes changes documents only. The base is the commit `08490745ebbf` that the branch started from, run from a detached copy of its tree |
| Runs | 13 calls of `run.ps1` (12 started REAPER: 19 starts in all), each given the lock that other GUI tests on the same machine take next to the default GUI lock; every render call with `-NoNegative` |

The stimulus of every render is the harness's own test signal (the defaults of [signal](../CONFIG.md#signal)): 4 s at
48000 Hz, stereo, float32, on one track with the plugin alone, the default `sr` 48000 and `block` 512, offline, one
`render` scenario with `compare: "dry"`, `maxDiffDb: "report"`, `notSilent` and `keep`. Every plugin has its `class`
written as the class listing prints it (`ZL Equalizer 2`, `ZL`, `ABCDEF019182FAEB5A6C697545717532`, and `...533` for
the changed copy). Every configuration has `"schema": 1`.

## Outcome

| Item | Call | Exit code | Rows | Round |
|---|---|---|---|---|
| a | the original, head, twice | 0 | `learn` and 1 render: PASS | PASS, 19.1 s (4 starts) and 15.1 s (3 starts) |
| a | the same on `0849074` | 0 | `learn` and 1 render: PASS | PASS, 15.4 s, 3 starts |
| b | the original and the copy as two configured plugins of one class, `-List classes` | 3 | none: SKIPPED, nothing started | 1.7 s |
| b | only the copy; the original sat in the private plugins directory from earlier runs: `-List classes` | 2 | `classes`: INCOMPLETE | INCOMPLETE, 3.6 s, 1 start |
| b | the same, a render | 2 | `learn`, the render: INCOMPLETE | INCOMPLETE, 8.3 s, 1 start |
| b | only the original, the copy left in the private plugins directory by the call above: `-List classes`, then a render | 2 | INCOMPLETE each | 14.7 s and 32 s, 1 start each |
| b | only the copy with the changed class ID: `-List classes` | 2 | `classes`: INCOMPLETE | INCOMPLETE, 9.7 s, 1 start |
| b | the same, a render, twice | 2 | `learn`, the render: INCOMPLETE | INCOMPLETE, 27 s and 8.7 s, 1 start each |
| b | the same render on `0849074` | 1 | `learn`: FAIL, the render INCOMPLETE | FAIL, 8.1 s, 1 start |
| after | the original again, with the changed copy left | 2 | `learn`, the render: INCOMPLETE | INCOMPLETE, 7.8 s, 1 start |

## a. A normal learn and render

ZL Equalizer 2 alone, with its class, one render against the dry render. On the head:

```
  [PASS] learn  6.7 s  1 plugin variants learned; every tested binary loaded from the private copy (module list ...)
  [PASS] zleq  8.2 s  identical=yes lag=0 maxdiff=-inf ... reported: bit-identical
round 1/1: PASS, 15.1 s, REAPER started 3 times, module check PASS, default resource directory unchanged
```

| Tree | Learn row | Render row | Round | Starts |
|---|---|---|---|---|
| head, first call | 11 s | 7.9 s | 19.1 s | 4: the evaluation reminder ended the first launch and it was done again (`retries`: `license-nag`) |
| head, second call | 6.7 s | 8.2 s | 15.1 s | 3 |
| `0849074`, one call | 7 s | 8.2 s | 15.4 s | 3 |

- `facts.modules` is `Proven` and `facts.binaries` is `Private` on every learn row, and the render is bit-identical
  (ZL Equalizer 2 at its defaults does not change the signal, as in the earlier records).
- The counting pass costs nothing visible: the learn row of the head without a retry is 6.7 s against 7 s on the base
  commit, and the render rows are 7.9 to 8.2 s on both. One call each is not a statistic; the run-to-run spread
  (11 s with the reminder retry, 6.7 s without) is far wider than the 0.3 s between the two commits. The pass itself
  was not timed apart.

## b. A second file of the same plugin

**First shape: two plugins of one class.** The original (`eq`) and the copy (`twin`), both with the same `class`, in
one configuration, `-List classes`. The call is refused before REAPER starts, exit 3, 1.7 s, and writes a result file
with no row:

```
SKIPPED: plugins eq and twin have the same name in REAPER (VST3: ZL Equalizer 2 (ZL)); they cannot be told apart
```

So the shape of two configured plugins with one name cannot reach the learn step: the preflight, which compares the
names of the classes the configuration asks for, refuses it first. The private plugins directory was not changed by
that call.

**Only the copy configured, the original already there.** The original from earlier runs sat in the private plugins
directory (the same class ID, the same binary). The copy was configured alone and installed by the harness beside it.

- `-List classes` is INCOMPLETE, `twin: REAPER listed no class of it` (the raw output of the step has `classes=0`):
  no entry of REAPER's list names the copy's file.
- The render call: `learn` is INCOMPLETE, 8.1 s, `not the private copy: twin was loaded from <path>, not from the
  private copy`, with `facts.modules` `Unseen`, `facts.binaries` `Unseen` for the copy and `learned` 0; the render row
  is INCOMPLETE, `not run: learning saw a tested binary loaded from outside the private copy (see the learn row)`; the
  exit code is 2. The module check is PASS with `foreign` empty and `otherPlugins` 1: one plugin binary other than the
  tested one was loaded. The raw output of the learn step shows what happened: the name was added (`fx1_idx=0`,
  `VST3: ZL Equalizer 2 (ZL)`, 614 parameters) and its `fx_ident` names the original's file, with the class ID
  `ABCDEF019182FAEB5A6C697545717532`.
- The other way round, with the original configured alone and the copy left in the private plugins directory by the
  call above: `-List classes` is INCOMPLETE (`eq: REAPER listed no class of it`, 14.3 s), and the render call has an
  INCOMPLETE `learn` (31.6 s, loaded from outside the private copy, `otherPlugins` 1) whose `fx_ident` names the
  copy's file.

So REAPER showed that name once, not twice. The count was 1, the rule had nothing to refuse, the add by name loaded
the file the configuration did not name, and the proof that was there before (`fx_ident`, the module list) made the
row INCOMPLETE, in both directions. The binary of the two files is the same (hash prefix `dc75178195be`), so no other
code ran in this check. In both directions the file the call had just installed, which the harness has REAPER scan
afresh at each launch, was the one not listed, and the file left from the earlier call was listed and loaded. That
fits REAPER keeping one entry for two files of one class ID, but it is a reading of four calls: why that file was
kept was not looked into, and the scan cache was not opened.

**The copy with another class ID, so that REAPER shows the name twice.** The copy whose class ID ends in `33`, alone
in the configuration, the original (`...32`) in the private plugins directory.

- `-List classes` (9.7 s) is INCOMPLETE and prints, for the copy: `REAPER shows the name 'VST3: ZL Equalizer 2 (ZL)'
  for another installed effect too, so it was not added (REAPER could load that one)`. The step's raw output lists
  the copy (its own file in `c1_ident`) with `c1_shared=1` and nothing else: it was not added. REAPER shows that name
  for the copy's entry and for at least one more (the original's, as the last call below shows).
- The render call, on the head, exit 2: `learn` is INCOMPLETE (26.5 s the first time, 8.4 s when repeated) with

  ```
  twin : REAPER shows the name 'VST3: ZL Equalizer 2 (ZL)' for another installed effect too, so it was not added
  (REAPER could load that one); the module list never showed ZL Equalizer 2 Twin.vst3 loaded, so the private copy
  is not proven
  ```

  and the render row INCOMPLETE, `not run: learning the plugin blocks it needs did not succeed (see the learn row)`.
  The raw output of the learn step has `fx1_shared=1`, `fx1_idx=-1` and no other key of the entry. **Neither binary
  was loaded**: the module check is PASS with `foreign` empty and `otherPlugins` 0, and `facts.modules` is `Unseen`.
  Both calls gave the same rows; the 26.5 s of the first is the one learn row of this check that took long, and what
  took the time was not looked into.
- On `0849074`, the same call: `learn` is FAIL, 7.9 s, exit 1, `twin has no VST3 fx_ident; twin : the saved block has
  class ID , moduleinfo.json says ABCDEF019182FAEB5A6C697545717533`. The driver had added the name (`fx1_idx=0`, the
  name as shown, an empty `fx_ident`, 3 parameters: only the ones REAPER gives every effect), so there was an instance
  and no plugin behind it. Which of the two entries REAPER chose for the name, and why the instance is empty (the
  changed class table of the copy is one possible reason), was not looked into. The module check there is PASS,
  `otherPlugins` 0.
- The change on the head is the one the rule asks for: nothing was added, the row is INCOMPLETE (nothing was tried)
  instead of FAIL, the reason names the name, and no code of either file ran.

The effect lasts as long as the copy stays in the private plugins directory: the original, configured alone and run
as in item a after these calls, gave `eq : REAPER shows the name ... too, so it was not added ...`, INCOMPLETE, 7.8 s,
exit 2, with the same two sentences as above. A plugin of one configuration is refused for what another configuration
left in the private plugins directory, which is what the rule is for.

## Every run

- REAPER 7.82 x64 in every result; `toolCommit` `b3b2126fc097` in all but the two calls of the base commit
  (`08490745ebbf`). Every result lists both GUI locks.
- The default resource directory is unchanged: the harness's own check says `unchanged` true with 2413 entries,
  nothing changed or unreadable, in all 12 rounds, and a listing of it with sizes and times taken before the first
  call, after the last, and before and after each of the 13 calls is the same: 2413 entries, SHA-256 prefix of the
  listing `f94cb843a0b2` (also the value of the [earlier record](2026-11-30-plugin-classes.md)).
- The module check passed in every round with `foreign` empty. `otherPlugins` is 1 in the two rounds of the
  same-class copy (the other file was loaded) and 0 in every other round. `reaperProcessesLeft` was 0 and
  `stillRunning` false in every round, and no `reaper.exe` was running after any call.
- The scan cache of REAPER was not opened by anyone. The results and the console files show `<path>` where a path of
  the machine would be.

## Timing

- Learn row of a normal ZL Equalizer 2 learn: 6.7 and 7 s (11 s with the reminder retry); with the name refused 7.6
  to 8.4 s, once 26.5 s; with the add loaded from the other file 8.1 s and 31.6 s. `-List classes`: 3.6 to 14.3 s.
- A render row of 4 s of audio: 7.9 to 8.2 s. A refused call: 1.7 s.

## Side effects

- The plugin directories given to the runs hold the original and the two copies; they stay with the notes of the
  work, outside the repository, and are deleted at the end.
- The harness installs every configured bundle into the private plugins directory. It replaces a bundle of the same
  name and removes the resources an earlier install copied, but it removes no bundle of another name. So the copy of
  the last render call (class ID `...33`) was still there after the last call, and it made every learn
  of ZL Equalizer 2 in that configuration INCOMPLETE (last paragraph of section b) until it was removed by hand
  afterwards. Nothing was installed on the machine and no downloaded binary was started outside REAPER.

## Known limitations

- One machine, one REAPER version, one Windows version; one plugin; the Dummy Audio device only, a 4 s test signal in
  offline renders. The sweeps of a parameter listing and the `instances` kind were not run on a real REAPER here; the
  learn step and the class listing were.
- Two files of one plugin with one class ID were listed as one entry (section b), so the count cannot tell them
  apart, and the `fx_ident` proof is what catches the add of the wrong one: an older build of a plugin that kept its
  class ID, left in the private plugins directory, is not seen by the count on this REAPER. The case the count does
  see, one name shown by two entries, was reached with a test copy whose class ID was changed by one byte, not with a
  real second build of any plugin; no real plugin was met that REAPER shows twice.
- The reading that REAPER keeps one entry per class ID is from three calls and no look at its scan cache or its list;
  which of two files it keeps was seen to be the one the harness had not just installed, nothing more.
- A plugin REAPER leaves out of its list altogether (zero counts) was not met here either; the rule adds it as
  before and the `fx_ident` proof decides, as the earlier record says.
