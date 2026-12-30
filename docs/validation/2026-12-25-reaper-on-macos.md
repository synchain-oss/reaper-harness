# Notes: what is known of REAPER for macOS

**Not a validation of the harness.** It refuses to run on macOS. These notes, of 2026-12-25 and 2026-12-30, say what
the code written for macOS rests on, so that it can be checked and repeated. They come from four places.

## One session on one Mac

| | |
|---|---|
| System | macOS 15.6.1 on an Apple M1 |
| Host | REAPER 7.86.0 for Apple silicon, a private `reaper.ini` given with `-cfgfile` |
| Driven by | a test script of our own, not the harness, which started REAPER more than sixty times |

- Started with `/usr/bin/open -g -n <REAPER.app> --args -newinst -noactivate -nosplash -cfgfile <private reaper.ini>`, REAPER
  used the private configuration, and the default resource directory was the same before and after.
- `open` does not say which process it started. The list `ps` gives had it by the path in its command line, every time.
- The first start took 5.5 s, later ones 1.9 to 3.4 s.
- `/usr/sbin/lsof -a -p <pid> -d txt -Fn` named the program file in the bundle of the plugin, with its whole path, in all
  12 loads that were looked at: 6 of a VST3 plugin, 6 of an Audio Unit.
- What REAPER says it added (`fx_ident`) has the path of the bundle, without the program in it, and the class ID for a
  VST3 plugin. For an Audio Unit it has only the maker and the name.
- 19 Audio Units nobody asked for had been given their lines in both Audio Unit caches before the first start. After it
  there was no new line for any of them.
- The VST caches were given lines for other plugins as well, and none was scanned. How many there were on that Mac was
  not written down, so this proves nothing about the VST shield.

## A second session on the same Mac, 2026-12-30

The same system and REAPER, driven by the same script.

- With `coreaudioindevnew` and `coreaudiooutdevnew` both `<none>`, a rate of 48000 and blocks of 512 asked for
  (`coreaudiosrate`, `coreaudiosrateuse=1`, `coreaudiobs`, `coreaudiobsuse=1`), `GetAudioDeviceInfo` gave the mode `Dummy
  Audio`, 48000 and 512, and the transport went 1.50 s in 1.5 s. With `dummy_audio=1` and no rate it was `Dummy Audio` as
  well, at 44100. The keys REAPER has for it on Windows (`[audioconfig]`, `mode=4`) gave no mode at all.
- With `<none>` as the input, `<default system devices>` as the output, and neither a rate nor a block size, REAPER put up
  a box at its start. It has no title; the person at the Mac read there that no audio device had been selected yet.
- Levels and titles of the windows: the main one 0; `About REAPER v7.86/macOS-arm64 …` 1, always there; one without a title
  2; a message box and the save prompt 8, both without a title; `ReaScript Error` 8; `Rendering to file...` 8; `Scanning VST
  plugins...` 8.
- `vstpath_arm64` alone was enough for a plugin in a private directory: the copy there was the one that was loaded.
- No other plugin was scanned while this script drove REAPER, by what the caches had before and after each start: the VST plugins had
  lines with nothing but the time of the bundle in whole seconds, and 28 Audio Units had their lines in both files.
- `lsof`, asked as above, took 0.01 to 0.02 s. The crash report of a program ended by signal 11 was there after 1.5 s.
- While REAPER ran six times with the default output and no rate asked for, the rate of that device was looked at 85 times
  and stayed 48000.

### The self-test of the harness there

The portable part of the self-test was run in a private copy in which the refusal was taken out: 2068 cases, 20 of them
failed, in 592 s. All 20 came from the cases or from how the self-test was started, none from what a case is about:

- 9 of the preflight and of plugin classes gave it a file as REAPER, where macOS has an app;
- 5 of the scan shield also counted the Audio Units that Mac has in `/Library`;
- 3 were one group that stopped, because `HOME` was set to another directory for the test, a script that was refused for
  the same reason, and the count of cases that came of it;
- 1 group stopped because one of its own directories had a path two characters too long below the temporary directory macOS
  has;
- 1 expected the block size in the manifest that has none on macOS;
- 1 started a copy of `/bin/sleep` under the name of REAPER, which was not in the list of processes.

They have been changed since, and the self-test has not been run on a Mac again.

A round was tried with that copy too. It ended INCOMPLETE at the box about the audio device described above; the configuration
the harness writes named the default output then. So nothing was rendered, and it is no record of a run. In its VST cache 83
lines had stayed as the harness writes them, and 23 more plugins had been scanned. REAPER 7.82 for Windows brings 23 VST
plugins of its own, but the names were not written down, so it is not known that these are the same.

## Caches others have published

GitHub's code search for the names of the cache files finds a few that people keep with their settings. Only the form of
the lines was looked at. Four sets of settings from Macs had 7 VST caches with 7692 lines, three had both Audio Unit caches.

| What the harness writes | In the published files |
|---|---|
| time stamps in whole seconds | all 7692 are |
| a line with nothing but a time stamp for a plugin that is to be left alone | REAPER writes such lines itself: 306 |
| names with a `_` for all but letters, digits and the dot | no name has any other character; a blank, `-`, `+`, `(` and `)` of the plugin's name are a `_` there. None had a letter beyond ASCII to compare |
| `<inst>` for Audio Units of the type `aumu`, `<!inst>` for others | so for every unit that is in both files |
| `AU "name" "name" type 8 type subtype maker`, the codes as numbers, the name in quotes only when it has a blank | one of the up to two lines REAPER has for a unit; the other has the description of the unit as the second name. All names with a blank are in quotes; a single one had none, and no quotes |

Two things came up besides. Each of the three has 29 or 30 units of macOS itself (`Apple: …`), which lie in
`/System/Library/Components`: REAPER looks at those too. And a few codes are not four printable characters; the harness writes
no line for such a unit and counts it as not shielded.

## What another tool has on record

[ReaProof](https://github.com/b451c/reaproof), an open source tool that drives REAPER on macOS, says in its source what its
authors saw with REAPER 7.75. The harness relies on three of these points:

- `open` passes its environment on to the REAPER it starts: variables set for `open` were read back there with `os.getenv`.
  The manual page open(1) says the same.
- Modal dialogs (a message box, the panel of a ReaScript error) are windows at level 8, that of modal panels. The main window
  is at 0, and some small windows REAPER keeps ready are at 1. The window of a plugin scan is at 8 as well.
- A changed project brings up the save prompt when REAPER quits, and nothing goes on until it is answered. Opening an empty
  project with `noprompt:` first avoids it.

## Not known

- Whether REAPER has windows between the levels of modal panels and pop-up menus that hold nothing up.
- Whether the silent device runs at other rates and with other blocks that are asked for.
- Which 23 plugins were scanned in the round that was tried: those REAPER brings, or some of that Mac that the harness
  does not shield. This has to be known before the refusal is lifted.
- Whether a REAPER that is running already is found by the name of its program. The one time this was tried, it was with a
  copy of another program, which was not found. This has to be known as well.
- How REAPER reads a plugin path with other letters than ASCII on macOS. The harness reads it as UTF-8, as REAPER 7.82 does on
  Windows ([record](2026-12-25-paths-beyond-ascii.md)).
- How long macOS takes to write the crash report of REAPER itself, which is a bigger one.
- Other versions of macOS and REAPER, and Macs with an Intel processor.
