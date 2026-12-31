[中文说明](README.zh-CN.md)

# reaper-harness

> Tests your VST3 effect inside a real REAPER on Windows, with nobody at the keyboard, and gives every test a verdict.

<p align="center"><img src="docs/images/readme/real-run.gif" alt="REAPER driven by reaper-harness: a plugin window opens and closes during playback, a four-track project is reopened, a realtime render draws its waveform, and a track with the effect is added and removed." width="820"></p>
<p align="center"><sub>A real run in REAPER 7.82, cut and sped up: 1 plugin window opens and closes, 2 project saved and reopened, 3 realtime render, 4 instances added and removed. The effect under test is the harness's own small JSFX delay, not a VST3 plugin.</sub></p>

If you develop a VST3 effect, you open the DAW after every build and check the same things by hand: the plugin window, a reopened project, the renders, the reported latency. reaper-harness does these checks for you. You describe the plugin and the tests in one JSON file and run one command.

[Website](https://www.synchain.ca/) · [Releases](https://github.com/synchain-oss/reaper-harness/releases) · [Quick start](#quick-start) · [Use it in your plugin project](docs/INTEGRATING.md)

**State:** preview. The newest release is [v0.2.1](https://github.com/synchain-oss/reaper-harness/releases/tag/v0.2.1). The `dev` branch has work that is not released yet, including a preview command for tests in the LUNA DAW, so far tried on one Windows PC ([details](#state-and-limits)). Windows x64 and VST3 effects only; macOS is in development and runs are refused there today.

## Why reaper-harness

- **It runs a real host by itself.** One command starts REAPER as often as the tests need and closes it again. In the run shown on this page it started REAPER 18 times and finished in 153.8 seconds.
- **It finds what you cannot hear.** Renders are compared sample by sample. In that run the built-in demo delay was set not to report its 64 samples of latency, and that was caught. By default, every round also proves that a shift of a single sample is noticed.
- **It checks what only shows up inside a host.** Some problems appear only once a host has loaded the plugin: during playback, when a project is saved and reopened, when instances are added and removed many times. Five kinds of test cover them ([What it tests](#what-it-tests)).
- **It tests the build you just made.** REAPER can load an installed release with the same name instead of your new build, and a render does not show which one it was. The harness checks which file REAPER really loaded. When it cannot prove it, the round does not count as passed.
- **It stays separate from the REAPER you work in.** It uses a private configuration of its own and a dummy audio device, ends only the REAPER it started, and checks before and after every round that your own REAPER settings folder has not changed.
- **Its verdicts are clear.** A test that could not run or could not be judged is reported as such and does not count as passed. By default, every round also runs built-in counter-examples (`-NoNegative` turns them off) that have to go wrong in the expected way, which shows that the checks themselves still work.

## How it works

1. **Describe.** One JSON file per plugin project lists your plugins, the track layouts and the tests.
2. **Run.** Run one command; you can leave the desk. The harness builds the REAPER projects, starts REAPER, renders and compares.
3. **Read.** Each test gets a verdict on the console and in a result file that a script can read. A short report in Markdown is one more command.

<p align="center"><img src="docs/images/readme/real-result.png" alt="Terminal text of a reaper-harness run: the learn step and five scenarios PASS, latency-missing FAIL with lag 64, eight built-in negative cases PASS, REAPER started 18 times in 153.8 s." width="820"></p>
<p align="center"><sub>Console output of that run, colours added and long lines shortened. The one FAIL is deliberate: a delay that does not report its 64 samples of latency. The rows that start with neg- are built-in counter-examples: each one passes only when it ends with the outcome expected for it (FAIL, INCOMPLETE, SKIPPED or REFUSED).</sub></p>

## What it tests

| kind | |
|---|---|
| `render` | renders a layout (tracks, folders, sends, pan and mute, FX chains with parameters set by name or named plugin states, a test signal or a WAV file of your own per track) and compares it with a dry render, a repeat render or a variant (another block size, render mode, bypass or layout), or judges it on its own: bit-identical, or within a residual, or with the residual only measured and reported, at an expected lag, with peak, silence and per-channel level and balance checks; up to 60 s rendered past the end of the sources (a tail); the master and any track as a stem of its own, kept on request; one scenario as many parameter variants (plugin parameters, states, bypass), each a scenario of its own; a test build of a plugin can be given files and a directory of its own, whose files are collected |
| `device` | the dummy device runs at the configured block size, sample rate and anticipative FX setting; every FX is loaded, not offline, reports the expected latency, reads back its parameters and holds the state it was given |
| `savereopen` | saving and reopening, once or many times, keeps every FX, parameter and state, and the reopened project renders bit-identically |
| `instances` | adding and removing instances many times does not grow handles or memory beyond limits |
| `transport` | takes a track through transport (stop, play, pause), record arm and input monitoring states and checks in each whether its FX chain is run and what reaches it from an input fed by the tool, optionally opening and closing the plugin's window meanwhile, held open and captured as images; nothing is ever recorded |

A small JSFX that ships with the tool delays the signal and reports the delay as latency (or not), so plugin delay
compensation can be tested without depending on the effects that come with REAPER; two more count the blocks a chain
is run with and feed a track's input for `transport`. A test build of a plugin can [report counts of its own](docs/CONFIG.md#reports),
such as whether the host told it a render was offline; they are judged next to the audio. A render scenario can
[keep its render and stems](docs/CONFIG.md#keep) next to the result file, with a manifest line saying what each file
is, what each track played and every FX as rendered, for analysis outside the tool. Extensions add
product-specific kinds and driver steps ([docs/EXTENDING.md](docs/EXTENDING.md)).

A plugin under test can be a VST3 bundle or a single `.vst3` file. One without `moduleinfo.json`, or a bundle with
several classes, names its [class](docs/CONFIG.md#class) in the configuration; `run.ps1 -List classes` shows the
classes REAPER finds, each as a line to copy. Files or folders a plugin needs beside it go along as its
[resources](docs/CONFIG.md#resources).

## State and limits

- **Releases.** v0.2.1 is the newest release and the third preview ([CHANGELOG.md](CHANGELOG.md)). It has no installer
  and no binary: you clone the tag. The `dev` branch holds work that is not released yet and has no version number
  of its own; the changelog lists it under Unreleased.
- **Platform.** Windows x64 only. Real runs were tested with REAPER 7.82 on Windows 10.
- **Plugins.** VST3 effects only. VST3 instruments are not supported, and VST2, CLAP and AU plugins cannot be
  configured.
- **macOS.** In development, runs are refused today.
- **LUNA preview.** A command of its own (`luna.ps1`): LUNA exports audio with and without your plugins, and the
  harness compares the files sample by sample. It exists only on `dev`, not in v0.2.1. So far it was tried with
  LUNA 3.1.4 on one Windows PC ([how to use it](docs/LUNA.md)).
- **Formats.** The configuration and the result file both carry `schema: 1`: a change to either format stays backward
  compatible or raises that number, and the changelog says how to migrate. The command line may still change between
  0.x versions.
- **Local only.** It drives an installed copy of REAPER 7 in a real desktop session; you need a REAPER licence under
  REAPER's own terms. It is not meant for hosted CI runners. Its self-test needs no REAPER and runs on any Windows
  machine; a part of it also runs on Linux.

## Quick start

Requirements: Windows 10 or 11, PowerShell 7.4+, REAPER 7 (x64). The harness itself needs no installation: clone the repository and run it.

```powershell
# get the tool (a plain clone is dev, the newest state; for the newest release run: git checkout v0.2.1)
git clone https://github.com/synchain-oss/reaper-harness.git D:\tools\reaper-harness
cd D:\tools\reaper-harness

# once: a private configuration directory (never under %APPDATA%)
pwsh doctor.ps1 -CfgDir D:\reaper-harness\cfg -Init

# check a configuration and the machine (never starts REAPER)
pwsh doctor.ps1 -CfgDir D:\reaper-harness\cfg -Config my-plugin.json -PluginDir D:\build\VST3

# list the parameters of the plugins (one REAPER launch, no scenario run)
pwsh run.ps1 -List params -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results

# list the classes REAPER shows for the plugins (one REAPER launch, no scenario run)
pwsh run.ps1 -List classes -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results

# run
pwsh run.ps1 -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results

# a short Markdown report of a result file, with the screenshots that changed against a baseline (never starts REAPER)
pwsh report.ps1 -Result D:\reaper-harness\results\<result>.json -Baseline D:\reaper-harness\baseline

# the self-test of the harness itself (no REAPER needed)
pwsh run.ps1 -SelfTest
```

`my-plugin.json` is your configuration: start from the minimal one in
[docs/USAGE.md](docs/USAGE.md#listing-parameters) and see [docs/CONFIG.md](docs/CONFIG.md) for the format.
[tests/fixtures/config.json](tests/fixtures/config.json) is a fuller example that refers to other files in its folder. Close your own REAPER before a run; while another REAPER is running, the whole run is
SKIPPED.

Use `-Tags` to select tagged scenarios or `-Rerun failed` to rerun failures and incomplete scenarios.
See [picking scenarios](docs/USAGE.md#picking-scenarios).

Exit codes: 0 PASS, 1 FAIL, 2 INCOMPLETE, 3 SKIPPED, 64 refused or usage error.

`report.ps1` turns one result file into a short report of what did not pass and which screenshots changed
([acceptance report](docs/USAGE.md#acceptance-report)); it exits 0 all PASS, 1 FAIL, 2 INCOMPLETE, 3 SKIPPED,
64 refused or usage error.

## Using it in your plugin project

Keep the harness as a separate clone pinned to one commit, and keep only your configuration (plus a template
project and extension modules, if you need them) in your own repository; do not copy the harness into it.
[docs/INTEGRATING.md](docs/INTEGRATING.md) walks through it step by step with a complete example
([examples/scvb/](examples/scvb/)): getting the tool, the private configuration directory, writing the
configuration, plugin states from a template project, reading the results, the skip-marker and GUI-lock
conventions, and what never to do.

## Technical details

- **From configuration to verdict.** The harness builds the REAPER projects from the configuration, drives REAPER
  through a Lua script, renders, and compares the renders sample by sample.
- **Isolation.** The private configuration directory cannot be REAPER's default resource directory: when it could be,
  the harness refuses to start.
- **Build check.** Every round proves from two sources, the module list of the REAPER process and REAPER's own
  `fx_ident`, that the plugin binaries loaded are the private copies of your build.
- **Outcomes.** PASS, FAIL, INCOMPLETE (no conclusion), SKIPPED or REFUSED. INCOMPLETE does not count as PASS. By
  default, the built-in negative cases prove in every round that the comparer, the watchdog and the guards still work.

## Documentation

- [CHANGELOG.md](CHANGELOG.md): what each version changed
- [docs/INTEGRATING.md](docs/INTEGRATING.md): using it in your plugin project, with a worked example
- [docs/USAGE.md](docs/USAGE.md): running it, options, exit codes
- [docs/CONFIG.md](docs/CONFIG.md): the configuration file; `schema/config.schema.json` is its JSON Schema
- [docs/SAFETY.md](docs/SAFETY.md): what it guarantees and why
- [docs/RESULTS.md](docs/RESULTS.md): the result file
- [docs/EXTENDING.md](docs/EXTENDING.md): extension modules and Lua steps
- [docs/LUNA.md](docs/LUNA.md): the LUNA preview

REAPER is a trademark of Cockos Incorporated. This project is not affiliated with or endorsed by
Cockos.

## License

MIT, see [LICENSE](LICENSE).

## More from Synchain

reaper-harness is made by [Synchain](https://www.synchain.ca/), a collaboration platform for music and audio production
that runs in the browser. Related: [SCVB](https://github.com/synchain-oss/scvb), the plugins of the worked example in
[examples/scvb/](examples/scvb/), and [luna-tools](https://github.com/synchain-oss/luna-tools), which the LUNA preview
uses.
