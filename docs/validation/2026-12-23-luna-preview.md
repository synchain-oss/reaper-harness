# Validation: the LUNA preview on LUNA 3.1.4

The first runs of [`luna.ps1`](../LUNA.md) against a real LUNA, on 2026-12-23: whether the control is the same twice,
whether a plugin that changes the sound and one that does not are told apart, whether a wrong expectation is FAIL,
whether realtime exports equal the offline ones, and whether a run that cannot be trusted or is stopped says so and
leaves nothing behind. They say nothing about the quality of the plugins.

## Setup

| | |
|---|---|
| LUNA | 3.1.4.4731 on Windows 10, started for these runs, no session open; 48000 Hz, buffer 1024, an ASIO device. Not started or closed by `luna.ps1` |
| luna-tools | 0.2.0 at the pinned commit, LUNA Builder SDK 3.1.3, Node 22 |
| Harness | the feature's working tree, uncommitted, on top of `33db666a0fc4` |
| Plugins | four VST3 effects, called by what they do: `amp`, an amplifier simulation that changes the sound with its default settings; `meter`, which only measures; `send` and `return`, a pair that adds nothing with its default settings |
| Build | `-PluginDir` was a copy of the installed bundles, so the `installed` row shows here only that the comparison works |

Other programs kept the processor busy (about 90 %) during all of them.

## Outcome

| Run | Source | Checks | Exit code | Wall time |
|---|---|---|---|---|
| 1 | generated, 8 s | `meter` and `send`+`meter` expected to change the sound, `send` the same | 1 | 78 s |
| 2 | generated, 3 s, `-AllowSound` | `send`+`return` expected to change the sound, with realtime | 1 | 67 s |
| 3 | a 4 s voice recording, 24 bit, `-AllowSound` | `meter` expected to change the sound, with realtime | 1 | 71 s |
| 4 | generated, 3 s, `-AllowSound` | `amp` with `changedAtLeastDb` -40 and realtime; `amp` with `same`, wrong on purpose | 1 | 118 s |
| 5 | generated, 2 s | `amp` with `changedAtLeastDb` -40, `meter` with `same` | 0 | 71 s |
| 6, 7 | as 5 | Ctrl+C in the console during the exports | 2 | ended 4 s and 16 s after it |
| 8 | as 5 | one byte added to the build of `amp` | 2 | 49 s |
| 9 | as 5 | a scratch session of luna-tools left open on purpose | 2 | not taken |
| 10 | as 5 | LUNA closed | 3 | 15 s |

- **The control** was identical in every pair, as long as its source. Both counter-examples were judged different for
  the right reason each time.
- **A plugin that changes the sound is heard.** `amp` differed from the control by up to 0.55 dBFS. Its two offline
  exports were identical, and so was the first realtime export to them (run 4). So LUNA does send an export through
  the plugins, offline and in realtime.
- **A plugin that changes nothing is `same`.** `meter`, `send` and `return` were identical to the control, sample for sample.
- **A wrong expectation is FAIL.** In runs 1 to 3 the expectation was a mistake of ours: we expected a change from
  plugins that make none with their default settings. In run 4 it was wrong on purpose.
- **Another build** is INCOMPLETE, and none of the checks of that plugin was carried out; the check of the other one was.
- **Ctrl+C** ended the process with 2, the result was written, no session was open in LUNA afterwards and the scratch
  directory was gone. In run 6 the `cleanup` row still said that a session may be left: the harness did not read
  luna-tools' last answer after Ctrl+C. It does since, and run 7 says what luna-tools said.
- **The scratch session** of run 9 was not touched. The run made no export; `luna-tools clean` removed it afterwards.
- After every run but 9 LUNA had no session open, and the version was the same.

## Once more after the review, on 2026-12-24

The review of these changes led to fixes in how a run is stopped, in the source and in waiting for the locks. So six
runs were made with the code after those fixes, on the same PC with the same LUNA, luna-tools and plugins:

| Run | Source | Checks | Exit code | Wall time |
|---|---|---|---|---|
| 11 | generated, 2 s | as 5 | 0 | 50 s |
| 12 | generated, 3 s, `-AllowSound` | as 4, one expectation wrong on purpose | 1 | 78 s |
| 13 | as 5 | as 8, one byte added to the build of `amp` | 2 | 25 s |
| 14 | as 5 | Ctrl+C in the console during the exports | 2 | ended 6 s after it |
| 15 | as 5 | directly after the stopped run | 0 | 38 s |
| 16 | as 5 | LUNA closed | 3 | 5 s |

Each ended as the run it repeats. After run 14 the `cleanup` row was INCOMPLETE: luna-tools said that it had removed
everything it made, and LUNA is not asked once more after a stop. Run 15 found no session open and left none.

## And once more on 2026-12-25

The part that starts luna-tools was changed after that: it now compares the pinned files itself in every call, and keeps
more variables of the environment from luna-tools. The same six runs with that code, on the same PC with the same LUNA,
luna-tools and plugins:

| Run | Repeats | Exit code | Wall time |
|---|---|---|---|
| 17 | 11 | 0 | 85 s |
| 18 | 12 | 1 | 127 s |
| 19 | 13 | 2 | 34 s |
| 20 | 14, Ctrl+C in the console during the exports | 2 | ended 3 s after it |
| 21 | 15, directly after the stopped run | 0 | 61 s |
| 22 | 16, LUNA closed | 3 | 5 s |

Each ended as the run it repeats, with the same rows, and runs 17 to 19 and 21 found nothing left in LUNA at their end.

## What this does not show

- Only one PC, one version of LUNA and one device. Nothing here is about macOS.
- No realtime export dropped out in these runs, so the INCOMPLETE rows for that were not seen on a real LUNA.
- Not tried on a real LUNA: a session of the user's that is open or opened during a run, a plugin installed while LUNA
  runs, one that fails to load or takes long, and a luna-tools that has to be ended. The self-test has cases for these
  with a stand-in for luna-tools.
