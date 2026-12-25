# Notes: what is known of REAPER for macOS

**Not a validation of the harness.** It refuses to run on macOS and was not used here. These notes, of 2026-12-25, say what
the code written for macOS rests on, so that it can be checked and repeated. They come from three places.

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

- Whether the titles of these windows are those REAPER has on Windows, at which level its render window is, and whether
  REAPER has windows between the levels of modal panels and pop-up menus that hold nothing up.
- Whether a line with nothing but a time stamp keeps REAPER for macOS from loading that VST plugin. It does on Windows, and
  others have found it to on macOS; neither the session nor the published files show it.
- Whether REAPER takes the time of the bundle or of a file in it. The bundle is what others found and what the harness uses.
- How REAPER reads a plugin path with other letters than ASCII on macOS. The harness reads it as UTF-8, as REAPER 7.82 does on
  Windows ([record](2026-12-25-paths-beyond-ascii.md)).
- Whether a plugin in a private directory is found by `vstpath_arm64` alone: in that session it was installed.
- How long macOS takes to write a crash report, and whether REAPER sets the rate of the output device when it opens a project.
- Other versions of macOS and REAPER, and Macs with an Intel processor.
