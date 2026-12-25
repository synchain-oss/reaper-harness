# Validation: directories with other letters than ASCII in their names, on REAPER 7.82

Notes on how REAPER reads such a directory in two places, on 2026-12-25: in `vstpath64` of the private `reaper.ini`, which
the [scan shield](../SAFETY.md#keeping-other-plugins-out) has to read the same way, and in the path of the private
configuration directory itself (`-CfgDir`). Repeat both when the REAPER version changes.

| | |
|---|---|
| Host | REAPER 7.82 x64, Dummy Audio device, a new private configuration directory for every run |
| System | Windows 10, system code page 936 (Simplified Chinese) |
| Plugin | one VST3 plugin under development, in copies whose bundle and binary were given other names |
| Harness | before: the feature line at `b27fcc2`; after: the change these notes came with |

## A directory in `vstpath64`

Two directories outside the private one, each with one plugin nobody asked for, written into `vstpath64` as UTF-8: one
with a plain name, one with Chinese letters and an `é` in its name. The run was `-List classes` of the plugin under test.
What REAPER did with the two others is in the private `reaper-vstplugins64.ini`: an entry with nothing but a time stamp
was not loaded, one with a class ID and a name was.

| Shield | Plain directory | Directory with other letters | `unshielded` in the result |
|---|---|---|---|
| before | not loaded | **loaded**: class ID and name in the cache | 0 |
| after | not loaded | not loaded | 0 |

So REAPER reads `vstpath64` as UTF-8. The shield had read it byte by byte, looked for a directory that is not there, and
left it out without a word.

## The private configuration directory

The same configuration and plugin three times (learn, one render, save and reopen), with the private directory at three
paths. The plugin was in no other directory REAPER scans.

| Last part of `-CfgDir` | Exit code | `learn` |
|---|---|---|
| `plain cfg` | 0 | PASS, loaded from the private copy |
| `cfg é` | 1 | FAIL: the plugin did not load or is not known to REAPER |
| two Chinese letters | 1 | FAIL: the same |

The cache of the first has the plugin, that of the other two has not, though REAPER wrote it and its other files into these
directories too. With a copy of the plugin in a system VST3 directory REAPER took that one, and the module check made the
run INCOMPLETE. Why REAPER does not find the private plugins there was not looked into. A FAIL blames the plugin for the
name of a directory, so such a path is refused now
([SAFETY.md](../SAFETY.md#your-reaper-configuration-is-never-touched)).
