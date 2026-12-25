# LUNA preview

`luna.ps1` tests VST3 plugins in LUNA on Windows: LUNA exports audio with and without your plugins, and the harness
compares the files sample by sample.

**This is a preview.** It was tried with LUNA 3.1.4 on one Windows PC
([validation record](validation/2026-12-23-luna-preview.md)); its self-test runs against a stand-in for luna-tools. Expect
surprises, and expect the configuration and the results to change. It is a command of its own: its results are never part
of a REAPER verdict, and `report.ps1` does not read them.

## What you need

- Windows, PowerShell 7.4 or later, and Node 22 or later.
- LUNA, installed, open and signed in. The harness never starts, clicks, closes or ends it.
- Your own copy of the LUNA Builder SDK, from its vendor. It is proprietary and not part of this repository.
- [luna-tools](https://github.com/synchain-oss/luna-tools), exactly the commit that `luna-tools.lock.json` names. Every
  file it runs (`package.json`, `bin/` and `src/`) is checked, at the start and again before every call; one that differs,
  is missing or was added is refused:

  ```sh
  git clone https://github.com/synchain-oss/luna-tools
  git -C luna-tools checkout <the commit in luna-tools.lock.json>
  ```

- Your plugins, built, and the same build installed in `%CommonProgramFiles%\VST3` or in a folder below it, such as one of
  your company. A bundle that is there twice is INCOMPLETE. The harness reads that folder and writes nothing there. Start
  LUNA after the last change to it, whichever plugin it was about: LUNA may still use an older build of one it loaded
  before.
- LUNA has to have found your plugins: it does not list a newly installed one before a scan for VST3 plugins, which you
  start in its settings, under Plug-Ins.

Save and close your session in LUNA first. While a session of yours is open nothing is run.

## Running it

```powershell
pwsh luna.ps1 -Config luna.json -LunaTools ..\luna-tools -LunaSdk <SDK>\dist -ResultDir results -PluginDir build
```

| Option | Meaning |
|---|---|
| `-Config <luna.json>` | required; see below |
| `-LunaTools <directory>` | required; the checkout of luna-tools |
| `-LunaSdk <directory>` | required; the `dist` directory of the SDK, not the one above it. It is handed over in the environment, never on a command line |
| `-ResultDir <directory>` | required; must not be in the default REAPER resource directory |
| `-PluginDir <directory>` | the directory with the `.vst3` bundles you built, not the folder they are installed in. Without it nobody knows which build was tested, and the run is INCOMPLETE at best |
| `-Node <file>` | the Node executable, if it is not on the path |
| `-AllowSound` | also makes the realtime exports the configuration asks for. **LUNA plays them through its own output, and the volume or mute of Windows may not change that.** Turn down your speakers and take off your headphones |
| `-SkipMarker <file>` | while this file exists, nothing is run; when it appears during a run, that ends before the next export. For several files repeat the option |
| `-ExtraGuiLock <Local\name>` | one more GUI lock to take besides `Local\ReaperHarness-gui`, which every REAPER run of the harness takes too. For several locks repeat the option |

Write option names in full. An option it does not have, one without its value, one given twice or two paths joined by a
comma is a usage error (64). A PowerShell older than 7.4 does not start the script and ends with 1, without a last line
that starts with `LUNA PREVIEW: `.

Leave LUNA alone during a run. Ctrl+C is fine, also while it waits for a lock another test holds: luna-tools then closes
and deletes its scratch session, which can take some minutes, and the result is still written, with what luna-tools said
about that. The exit code is 2, or 1 when a row was FAIL already; a run that was closing, with every row judged, ends with
what it came to. Please do not end the window instead. Called with `pwsh -Command` or from another script, PowerShell itself
decides the exit code after Ctrl+C: go by the last line and `result.json` there.

## The configuration

[`examples/luna-preview/luna.json`](../examples/luna-preview/luna.json) is a complete one. Anything unknown, missing or of
the wrong type is a usage error, before LUNA is asked anything.

| Key | Meaning |
|---|---|
| `schema` | `"luna-preview-1"` |
| `source` | what LUNA plays: `{ "seconds": 1 to 120 }` for noise the harness generates, the same every time, or `{ "file": "<WAV below the directory of the configuration>" }`, with samples of 16, 24 or 32 bit integer or 32 bit float. LUNA gets a copy, so that every export is made from the same sound |
| `plugins` | your name for a plugin → `lunaId`, the ID LUNA lists it under (see below), and `bundle`, the name of its `.vst3` without a folder |
| `checks` | a list; each has an `id`, its `plugins` in the order they are inserted, and `expect` |

With LUNA open, this command of luna-tools lists the plugins whose name holds a word, each with its ID:

```powershell
node ..\luna-tools\bin\luna-tools.mjs plugins <word> --sdk <SDK>\dist
```

Names of plugins and checks are lower case letters, digits and `-`, at most 63 characters. A check has these keys:

| Key | Meaning |
|---|---|
| `expect` | exactly one of the three below |
| `expect.same: true` | the export is the same as without the plugins, sample for sample |
| `expect.changedAtLeastDb` | the greatest difference of a sample is at least this many dBFS (-300 to 0) |
| `expect.differenceAtMostDb` | it is at most this many dBFS |
| `silent` | only with `changedAtLeastDb`: `true` means that the export **has to be** silent. Without it a silent export is never PASS |
| `repeatIdentical` | default `true`: two exports with the plugins have to be identical. Set it to `false` for a plugin that is random on purpose: both exports are then judged by `expect`, and the worse one counts |
| `realtime` | default `false`: also compare realtime exports with the offline one. Needs `-AllowSound` |
| `realtimeHeadSec` | default 0, at most 5 and shorter than the source: leaves out the start of the realtime exports, for plugins that settle when playback starts. The greatest difference in it is reported, and a NaN in it still counts |

## What happens

1. Everything that can be wrong without LUNA is checked: options, configuration, luna-tools, Node.
2. If a skip marker exists or REAPER is running, nothing is run. Then the GUI locks are taken and held to the end.
3. LUNA is asked for its version and its open sessions, and whether it lists each plugin under exactly the ID given.
4. The installed bundles are compared with your build.
5. The control: two exports without a plugin. They have to be identical, as long as the source, and must not be silent.
6. The counter-examples: the control one sample late, and 6 dB quieter. If the judge does not call both different, no
   verdict of this run could be trusted, so there is none.
7. Each check: two offline exports with its plugins. Then, only with `-AllowSound`, the realtime ones: two without a
   plugin for all checks together, and two for each check.
8. LUNA is asked again: is anything of this run left, and is it still the same version? The installed bundles are read
   again too. When one was changed during the run, nobody knows which build an export was made with, so no verdict of its
   checks stands, a FAIL neither.

Every export makes a scratch session of its own and deletes it. LUNA has 60 s to load its plugins. After an
error that is only about one plugin or one export the run goes on, and the rows that need that export are INCOMPLETE; when
only the second export of a check failed, `expect` still judges the first one. Any other error ends the run.

## Outcomes

The last line on screen starts with `LUNA PREVIEW: `.

| Outcome | Exit code | Meaning |
|---|---|---|
| PASS | 0 | every row is PASS |
| FAIL | 1 | something was compared and is not as expected |
| INCOMPLETE | 2 | something could not be carried out or shown, or the run ended early. Never counted as PASS |
| SKIPPED | 3 | nothing was run: a skip marker, a running REAPER, LUNA not running or not reachable, or a session of yours open in it |
| | 64 | a usage error, or refused. Nothing was created in LUNA, and there is no result |

A row that is `not asked for` (realtime without `-AllowSound`) is counted on the last line and changes nothing else.

| Row | PASS | Otherwise |
|---|---|---|
| `installed` | what is installed is the build in `-PluginDir`, file by file, and LUNA was started after the last change to it and to the VST3 folder | INCOMPLETE, as when the bundle says in its `moduleinfo.json` that it has other classes than `lunaId` names; with a `-PluginDir` the checks of that plugin are not carried out |
| `control` | two exports without a plugin are identical, with sound and as long as the source | INCOMPLETE, and so is every check |
| `counter-examples` | both were judged different, for the right reason | INCOMPLETE, and so is every check |
| `load` | LUNA loaded every plugin without an error, both times | INCOMPLETE |
| `compare` | `expect` is met | FAIL; INCOMPLETE when there was nothing that could be compared |
| `repeat` | both exports with the plugins are identical | FAIL, or INCOMPLETE as above |
| `realtime` | see below | |
| `cleanup` | nothing of the run is left, and LUNA says the same version as at the start | INCOMPLETE, as after Ctrl+C, when LUNA is not asked any more; when something is left, with the command to run by hand |

LUNA's realtime export drops out by itself now and then, without any plugin too. So a difference alone proves nothing:

| Realtime exports | Outcome |
|---|---|
| neither one without a plugin equals the offline one | INCOMPLETE |
| the first one with the plugins equals the offline one | PASS |
| the same, but what was compared is silent, and the check does not say `silent: true` | INCOMPLETE |
| the first differs, the second is equal | INCOMPLETE |
| both differ from the offline one, and from each other | INCOMPLETE |
| both differ in exactly the same way, and both without a plugin are good | FAIL |
| the same, but only one without a plugin is good, or the two offline exports of the check are not identical | INCOMPLETE |

## Results

`<ResultDir>/luna-preview/<time>-<8 random characters>/` holds `summary.md`, `result.json` (`schema` is
`luna-preview-1`) and, only if a row is not PASS, `exports/` with the files of those rows. They hold no local path and
no text of LUNA or luna-tools, only numbers, versions and sentences of the harness. The audio itself is yours: look at
it before you hand it to somebody. A plugin is recorded by its bundle name, its number of files and the start of a
SHA-256 over all of them.

## What it cannot tell

- **Which file LUNA loaded.** It compares the installed bundle with the build, and the start of LUNA with the last change
  to the bundle and to the VST3 folder. It cannot see a second copy of the plugin elsewhere that LUNA uses under the same
  ID, nor a file replaced inside a bundle by a tool that also takes over the times of the directories, as
  `robocopy /DCOPY:DAT` does. Install a build by replacing the whole bundle, or start LUNA again. Folders behind a link in
  the VST3 folder are not searched.
- **Whether `lunaId` and `bundle` are the same plugin**, unless the ID ends with a class ID and the bundle has a
  `moduleinfo.json` to compare it with. If you mix up two plugins, the build of one is checked and the sound of the other.
- **Whether the plugin was in the way of the sound at all.** LUNA says that it loaded, not that it ran. An export that did
  not go through it meets `same` and most limits of `differenceAtMostDb`. Give such a plugin a second check with
  `changedAtLeastDb`, if it has one it can meet.
- **How a plugin sounds.** It compares samples. `changedAtLeastDb` says that something changed, not that it is right. A
  plugin that does nothing with its default settings meets `same`, and there is no way to set a parameter yet.
- **Parameters, presets, the plugin's window, recording or a saved session.** Plugins run with the settings they have when
  LUNA inserts them.
- **That a realtime export is right**, when it says INCOMPLETE. Run it again; if it stays, listen to the kept files.
- **Anything on macOS.** The command refuses there.

## When something is left behind

An export that was cut off hard can leave a scratch session open in LUNA. The harness never removes it by itself. The
`cleanup` row then names the command: `luna-tools clean`, with the `--scratch-dir` of that run. It is written for
PowerShell. If there is no result to read it from, look for a directory that starts with `reaper-harness-luna-` in your
temp directory. Until it is removed the next run is INCOMPLETE, or SKIPPED.
