# Validation: the hash of the sample data of a kept file on REAPER 7.82

Notes on the field [`dataSha256`](../RESULTS.md#the-hash-of-the-sample-data) of the
[manifest](../RESULTS.md#kept-renders) on a real REAPER on 2026-11-30: whether the first and the second render of a
reported repeat, which are two different files, share it when the row says they are identical, whether `facts.kept` of
the row carries the values of the manifest, whether a computation written apart from the tool, from the description in
RESULTS.md alone, gives the value of the manifest and the whole-file `sha256` for every kept file, what separates two
files of identical audio, and what the field does for renders that are not identical. What the field means is in
[RESULTS.md](../RESULTS.md). It follows the [record of reported residuals and render
tails](2026-11-22-repeat-report-tail.md), whose reported repeats it builds on.

## Setup

| | |
|---|---|
| Plugins | none (a track without FX); the JSFX `harness-pdc-delay` shipped with the tool, file hash prefix `58d74ae36d7d`; ZL Equalizer 2, VST3, bundle version 1.4.2, hash prefix `dc75178195be`; Airwindows Consolidated, VST3, bundle version 1.2026.320, hash prefix `c76102f6d5c3` |
| Third-party plugins | the two above, unpacked from their public release packages into the plugin directories given to the runs, only for this check; nothing was installed on the machine, and they say nothing about which plugins a machine has |
| Host | REAPER 7.82 x64, Dummy Audio device, a private configuration directory, REAPER's default preferences |
| System | Windows 10 |
| Harness | the feature branch's commit `78ca0208c991eaab3d30645ef0edcadadf2f1783`, which every result file and manifest line names as `toolCommit`; the commit that adds these notes changes documents only |
| Runs | four calls of `run.ps1` with `-NoNegative`, one round each, each given the lock that other GUI tests on the same machine take next to the default GUI lock; 21 starts of REAPER in all |

The stimulus of every render is the harness's own test signal: 4 s at 48000 Hz, stereo, float32 (the defaults of
[signal](../CONFIG.md#signal)), on one source track `Voice`, the default `sr` 48000 and `block` 512, offline; no file
source. Every scenario is a render with `compare: "repeat"`, `maxDiffDb: "report"`, `notSilent`, `keep` and
`keepFirst` (so both renders of the pair are kept) and, but in the last call, `stems: ["Voice"]`. Every configuration
has `"schema": 1`.

## Outcome

| Call | Layouts | Exit code | Rows | Round |
|---|---|---|---|---|
| 1 | no FX; the JSFX delaying by 64 samples, its delay reported as PDC (`pdc` 64) | 0 | `learn`, 2 scenarios: all PASS | PASS, 30.2 s, 6 starts (the licence reminder ended the first learn launch, which was done again), module check: no plugin binary to check (only JSFX) |
| 2 | ZL Equalizer 2 at its defaults | 0 | `learn`, 1 scenario: all PASS | PASS, 28.0 s, 3 starts, module check PASS |
| 3 | ZL Equalizer 2 with band 1 on at +15 dB (`Filter Status0` `On`, `Gain0` `15.00`) | 0 | `learn`, 1 scenario: all PASS | PASS, 16.3 s, 3 starts, module check PASS |
| 4 | Airwindows Consolidated at its default state, four scenarios, no stems | 0 | `learn`, 4 scenarios: all PASS | PASS, 49.5 s, 9 starts, module check PASS |

Calls 1 and 2 are the check. Call 3 is a control that the field tells renders of different audio apart, call 4 a
control for repeats that are not identical.

## 1. Repeats that are identical

Every row of calls 1 to 3 reads `identical=yes ... reported: bit-identical` for the master and for the stem, and the
`comparison.master` and `comparison.stems[0]` of its manifest line have `identical` true, `maxDiff` 0 and every other
residual field null. The files are 192000 frames, 2 channels, 48000 Hz, float32 (1536692 bytes each). Prefixes of 12
hex digits:

| Scenario | Layout | `sha256` of the second render | `sha256` of the first | `dataSha256` of both |
|---|---|---|---|---|
| `plain-repeat` | no FX | `db61738c81be` | `857e0af35a78` | `66bb30408adf` |
| `jsfx-repeat` | the JSFX, 64 samples | `f9f4b730fe4a` | `15a16a9f8bd9` | `66bb30408adf` |
| `zleq-repeat` | ZL Equalizer 2, defaults | `e84241f08af0` | `1ac5e471c3e1` | `66bb30408adf` |
| `zleq-on-repeat` | ZL Equalizer 2, +15 dB | `64e4d7f63b05` | `f4f13a498acd` | `121ceeb33f55` |

- In all four, `output` and `comparison.first` have different `sha256` and the same `dataSha256`, and the stem of each
  (the layout has one track) has the `sha256` and the `dataSha256` of its master, in the second render and in the
  first: the stem file of a one-track layout is byte for byte the master, as in the earlier records.
- `facts.kept` of every row has the same four descriptions as the manifest line (`output`, its stem,
  `comparison.first` and its stem) with the same `sha256` and `dataSha256`; only the paths differ, by the part up to
  the manifest's directory. All 16 `dataSha256` are 64 lower-case hex digits.
- The three renders that leave the test signal as it is, with no FX, with the JSFX whose 64 samples REAPER compensates
  and with ZL Equalizer 2 at its defaults, have one `dataSha256`: their stored sample bytes are the same. The render
  with band 1 on has another (`121ceeb33f55`) and a peak of 1.306309 dB against 0 dB, so the field tells these two
  sets of samples apart as well.

## 2. What differs between the two files of a pair

For the four pairs of calls 1 to 3 the first and the second file have the same length and the same chunks: `fmt ` of
18 bytes, `bext` of 602, `junk` of 28 and `data` of 1536000 (192000 frames of 8 bytes, an even length, so no pad
byte), in that order, with the `data` chunk starting at byte 692. They differ in 1 to 3 bytes, all of them in the
`bext` chunk at offsets 380 to 383: the last digits of the 8 bytes of its origination time, which read `07-13-47` in
the first render of `plain-repeat` and `07-13-51` in the second. The time is the clock time of the render, in whole
seconds; the pairs were rendered 4, 4, 7 and 4 s apart (each render is a launch of REAPER). The samples of a pair, the
bytes from 692 on, are the same. A pair rendered within one second was not made, so it is not known whether such a
pair would share the whole-file hash as well.

## 3. Renders that are not identical

Call 4 has four scenarios of one configuration, with a plugin whose two renders are sometimes not identical (the
[earlier
record](2026-11-22-repeat-report-tail.md#2-a-repeat-that-reports-airwindows-consolidated-at-its-default-state)):

| Scenario | Row | `dataSha256` of the second | `dataSha256` of the first |
|---|---|---|---|
| `aw-repeat-1` | not bit-identical, residual -25.81 dBFS, best lag 63 | `fd1aa9919c1f` | `e4e3829a0022` |
| `aw-repeat-2` | not bit-identical, residual -26.51 dBFS, best lag -63 | `e89816a234fe` | `eb9827195549` |
| `aw-repeat-3` | bit-identical | `e4e3829a0022` | `e4e3829a0022` |
| `aw-repeat-4` | not bit-identical, residual -30.66 dBFS, best lag 1 | `a836950e5201` | `a19d44110449` |

- `dataSha256` is equal in the one pair the row calls identical and different in the three it does not; the whole-file
  `sha256` differs in all four (`bacd31f060e1` and `e6760ef66c8c`, `a82206fd6f9c` and `a07e91f8148e`, `8f18116e8e04`
  and `2d60ee22c825`, `873f9e6bf8d9` and `1565ea9d7d44`).
- Of the eight renders, the first render of `aw-repeat-1` and both renders of `aw-repeat-3` share `e4e3829a0022`,
  across two scenarios of one run, so those three hold the same samples; the other five have each a `dataSha256` of
  their own. Why they differ was not looked into.

## 4. The recomputation apart from the tool

A script written for this check (Python 3.11 with `-I`, standard library only, kept outside the repository and outside
any download directory), from the description in RESULTS.md alone: it reads the result file and the manifest it names,
walks the RIFF chunks from the start of every file of every manifest line (`output`, `stems`, `comparison.first` and
its `stems`) to the first `data` chunk (an odd chunk is followed by a pad byte), hashes the payload of the length the
chunk declares, a megabyte at a time, and hashes the whole file.

- All 24 kept files of the four manifests (16 of calls 1 to 3 and 8 of call 4): the recomputed `sha256` and
  `dataSha256` equal the manifest's, 48 values in all, and the payload length is `frames` times the block align (8),
  with the channels and the rate of the `fmt ` chunk equal to the entry's. 176 checks in all and no difference; they
  include the `facts.kept` descriptions, the 64 lower-case hex digits, and the relation of every first and second
  render of the sections above (different `sha256`, and equal `dataSha256` exactly when the row says identical).
- The Python sketch of RESULTS.md itself, extracted from the file unchanged and run over the same 24 files, gives the
  `dataSha256` of the manifest for every one of them.

## Side effects

- REAPER's default resource directory was unchanged: the harness's own check says `unchanged` true (2413 entries,
  nothing changed or unreadable) in all four rounds, and a listing taken before the first call and after the last one,
  and one around each call, are identical.
- The module check passed in every round: for the VST3 runs, no tested binary was loaded from anywhere but the private
  copy and no other plugin module; for call 1, there was no plugin binary to check. `reaperProcessesLeft` was 0 and
  `stillRunning` false in every round, and no `reaper.exe` was running after the last call.
- Every result file lists both GUI locks, the default one and the other test's. The result files, manifests, kept
  renders, configurations and the script stay with the notes of the work, outside the repository.

## What the documents say now

[RESULTS.md](../RESULTS.md#the-hash-of-the-sample-data) says what these runs found about the two files of a pair, with
a link to this record. Nothing else in the documents changed: the field behaves as they describe it.

## Known limitations

- One machine, one REAPER version, one Windows version; the Dummy Audio device only, at 48 kHz and block 512, a 4 s
  test signal in offline renders, stereo float32 files only. Other formats (pcm16, pcm24, pcm32, float64, mono) and a
  file with a padded odd-length chunk before `data` are covered by the self-test, not by these runs.
- Four settings of three plugins; a stem of more than one track, a render with a tail and a render at another `sr`
  were not looked at. A render that is not identical was met for one plugin only (three pairs of four), and its cause
  was not looked into.
- Two renders made within the same second were not tried (section 2).
- A file in the format `RF64` was not met: REAPER wrote ordinary RIFF files in every run here.
