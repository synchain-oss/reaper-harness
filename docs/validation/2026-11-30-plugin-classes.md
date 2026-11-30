# Validation: plugin classes, single-file plugins and resource folders on REAPER 7.82

Notes on running the [class listing](../USAGE.md#listing-classes) (`run.ps1 -List classes`), a plugin that is a single
`.vst3` file, a plugin bundle without `moduleinfo.json`, a configured [class](../CONFIG.md#class) and the
[resources](../CONFIG.md#resources) of a plugin on a real REAPER on 2026-11-30. The notes say what REAPER listed for
three public third-party plugins and what the harness printed and wrote for it, whether anything outside those plugins
reached the result or the console, whether a render through each plugin with its class copied from the listing learns
and passes, what a plugin does to its resource folder and what the next install does to it, how often a reverb renders
the same audio twice, which configurations are refused before REAPER starts, and what the launches cost. What the
outcomes mean is in [RESULTS.md](../RESULTS.md). It follows the [record of parameter
listing](2026-11-20-param-listing.md) and the [record of reported residuals and render
tails](2026-11-22-repeat-report-tail.md).

## Setup

| | |
|---|---|
| Plugins | Dragonfly Hall Reverb 3.2.10 (public win64 package), a bundle without `moduleinfo.json`, binary hash prefix `a39e9d41da8e`; Squeezer 2.5.4 (public win64 package, the stereo build), a single file `Squeezer (Stereo x64).vst3` of 3578880 bytes without `moduleinfo.json`, hash prefix `c960939d5a38`, and its folder `squeezer` of 68 files (659626 bytes) that it looks for beside the file; ZL Equalizer 2, VST3, bundle version 1.4.2 with `moduleinfo.json` (one Audio Module Class), hash prefix `dc75178195be` |
| Third-party plugins | the three above, unpacked statically from their public release packages into a plugin directory made for the runs (nothing installed, no installer run, no binary run outside REAPER), used only for this check; they say nothing about which plugins a machine has. Airwindows Consolidated, ZL Compressor and one more bundle of earlier work sat in the private plugins directory throughout and were not in any configuration |
| Host | REAPER 7.82 x64, Dummy Audio device, a private configuration directory, REAPER's default preferences |
| System | Windows 10 |
| Harness | the feature branch's commit `f9d0d2d3d703df43afa3ef02d3a6284fd1e94f85`, which every result file names as `toolCommit`; the commit that adds these notes changes documents only |
| Runs | eight calls of `run.ps1` that started REAPER (42 starts in all: three class listings, one parameter listing, three calls of one round with renders and one call of three rounds), each given the lock that other GUI tests on the same machine take next to the default GUI lock; eleven calls that were refused before REAPER started (section 4) |

The stimulus of every render is the harness's own test signal: 4 s at 48000 Hz, stereo, float32, an impulse at 0.25 s
and seeded noise at -20 dBFS (the defaults of [signal](../CONFIG.md#signal)), on one track with the plugin alone, the
default `sr` 48000 and `block` 512, offline. No file source was used. Every configuration has one layout per plugin
and `"schema": 1`.

## Outcome

| Item | Call | Exit code | Rows | Round |
|---|---|---|---|---|
| 1 | `-List classes`, three plugins, no `class` on any | 0 | `classes`: PASS (3 plugins, 3 classes) | PASS, 21.3 s, 2 starts, 1 retry |
| 1 | the same with all three `class` written and one of them with a cid that is not the plugin's | 0 | PASS (3 classes) | PASS, 7.8 s, 1 start |
| 1 | `-List classes -ListPlugin comp` (the single file with its resource) | 0 | PASS (1 class) | PASS, 4.1 s, 1 start |
| 2 | a render through each plugin with its class, compared with the dry render, `-NoNegative` | 0 | `learn`, 3 renders: all PASS | PASS, 43.1 s, 7 starts |
| 3 | `-List params` on the reverb | 0 | `learn`, `params`: PASS | PASS, 9.1 s, 1 start |
| 3 | `-Repeat 3` of a repeat scenario with two variants and a size scenario with three variants, `-NoNegative` | 0 | per round `learn` and 5 renders: all PASS | PASS, 39.6 s, 36.1 s and 43.5 s, 8 starts each |
| 4 | three configurations the preflight refuses | 3 | none: SKIPPED, nothing started | 2.2 to 2.3 s |
| 4 | one malformed `class`, and seven option combinations | 64 | none | 1.2 to 2.2 s |
| 5 | the compressor alone, no `resources`, then again after the folder was removed by hand | 0 | `learn`, 1 render: PASS | PASS, 20.3 s and 17.5 s, 3 starts each |
| 7 | a bundle with several classes | not done | none was found (section 7) | |

## 1. `-List classes` on three plugins with no class

The configuration has the three plugins as `verb` (the reverb, a bundle), `comp` (Squeezer, a file, with
`"resources": ["squeezer"]`) and `eq` (ZL Equalizer 2), no `class` on any of them, one layout and one `device`
scenario that does not run. The call exits 0 and prints:

```
listing the classes REAPER shows for 3 plugins in one launch
  [retry] classes: the evaluation licence reminder ended the launch; starting it once more
  [PASS] classes  21.2 s  3 plugins listed, 3 classes
    verb: "class": {"name":"Dragonfly Hall Reverb","vendor":"Michael Willis and Rob vd Berg","cid":"445046206173636C3172666400000000"}, 23 parameters
    comp: "class": {"name":"Squeezer (Stereo)","vendor":"Martin Zuther","cid":"56535473717A7273717565657A657220"}, 33 parameters
    eq: "class": {"name":"ZL Equalizer 2","vendor":"ZL","cid":"ABCDEF019182FAEB5A6C697545717532"}, 614 parameters, the class this configuration uses
round 1/1: PASS, 21.3 s, REAPER started 2 times, module check PASS, default resource directory unchanged
```

| Plugin | `layout` | `reaperName` | `cid` | `params` | `selected` |
|---|---|---|---|---|---|
| `verb` | `bundle` | `VST3: Dragonfly Hall Reverb (Michael Willis and Rob vd Berg)` | `445046206173636C3172666400000000` | 23 | null |
| `comp` | `file` | `VST3: Squeezer (Stereo) (Martin Zuther)` | `56535473717A7273717565657A657220` | 33 | null |
| `eq` | `bundle` | `VST3: ZL Equalizer 2 (ZL)` | `ABCDEF019182FAEB5A6C697545717532` | 614 | true |

- One class per plugin, each `PASS`; `name` and `vendor` are the `reaperName` split at its last ` (`. The vendor of
  the reverb contains the word `and`, and the class name of the file is `Squeezer (Stereo)`, not its file name
  `Squeezer (Stereo x64)`: the line to copy has to be read from the listing, not written from the file name.
- `selected` is null for the two plugins that name no class and true for the one whose `moduleinfo.json` names it;
  the class ID of ZL Equalizer 2 is the one `moduleinfo.json` lists. The `plugins` of the result file has `name`,
  `version`, `classId` and `classFrom` null for the reverb and the file, and `VST3: ZL Equalizer 2 (ZL)`, `1.4.2`,
  `ABCDEF019182FAEB5A6C697545717532` and `moduleinfo` for ZL; `layout` is `bundle`, `file`, `bundle`; the file's
  `resources` is `squeezer`, 68 files, 659626 bytes, `sha256` `468fe01ea1b1`.
- The two class IDs of the plugins without `moduleinfo.json` read as text: `DPF ascl1rfd` followed by four zero
  bytes, and `VSTsqzrsqueezer ` with a trailing space. They were made from names, not drawn as random numbers, and
  REAPER's list of installed effects has no class ID (the driver reads it from `fx_ident` once the class is added).
- The module check says `no tested binary was loaded from anywhere but the private copy in 2 launches`, `foreign`
  empty and `otherPlugins` 0. A plugin of the listing is PASS only when the module list showed its binary loaded from
  the private copy, and all three are. The first launch was ended by REAPER's evaluation reminder and started again as
  designed (`retries`: `license-nag`), which is why there are two launches.
- **Nothing outside the three reached the result or the console.** Airwindows Consolidated, ZL Compressor and one
  more bundle of earlier work were in the private plugins directory beside the three (REAPER lists at least the first
  two, as an earlier probe on this REAPER showed), and the machine has its own installed plugins besides. The result
  file and the console have 0 occurrences of the names of those bundles, and no number that counts entries (the
  listing has `plugins` 3, `listed` 3, `classes` 3). The module list the result keeps shows no plugin module other
  than the three private copies in either launch (`otherPlugins` 0: no other `.vst3` or `.clap` file was loaded), so
  none of them was added or run. Their files in the private plugins directory have the same names, sizes and
  last-write times before and after the call (Airwindows Consolidated 6 entries, ZL Compressor 8, the third bundle
  likewise), so nothing was written to them either.
- With the classes written (second row of the outcome table, `class` on all three, the cid of the reverb changed by
  its last digit) the listing printed the class of `comp` and `eq` with `, the class this configuration uses`
  (`selected` true), the class of `verb` without it (`selected` false) and the line
  `verb: none of these is the class this configuration uses (cid 445046206173636C3172666400000001)`, as
  [USAGE.md](../USAGE.md#listing-classes) says; the listing does not judge the wrong cid, a run with it would.
  `-ListPlugin comp` listed that one plugin only, its `plugins` has one entry, and the module list showed no other
  plugin module.

## 2. A render through each plugin, with the classes of section 1

The same three plugins with `class` copied from the lines of section 1 (`name`, `vendor` and `cid` as printed; ZL
Equalizer 2 too, though its `moduleinfo.json` would do), one layout and one `render` scenario each, `compare: "dry"`,
`maxDiffDb: "report"`, `notSilent`, `keep`, and `-NoNegative`. The round is PASS, 43.1 s, 7 starts (one learn launch
and one render each of the dry reference and the plugin), and:

| Row | Seconds | Detail (shortened) |
|---|---|---|
| `learn` | 8.4 | 3 plugin variants learned; every tested binary loaded from the private copy (module list and `fx_ident`); `facts.modules` `Proven`, `facts.binaries` all `Private` |
| `r-verb` | 10.8 | not bit-identical, residual -13.18 dBFS against the dry render, peak -1.96 |
| `r-comp` | 11.3 | not bit-identical, residual -9.34 dBFS, peak -3.63 |
| `r-eq` | 12.3 | bit-identical (ZL Equalizer 2 at its defaults does not change the signal) |

| Plugin | `layout` | `classFrom` | `classId` | `version` | `resources` |
|---|---|---|---|---|---|
| `verb` | `bundle` | `config` | `445046206173636C3172666400000000` | null | none |
| `comp` | `file` | `config` | `56535473717A7273717565657A657220` | null | `squeezer`: 68 files, 659626 bytes, `468fe01ea1b1` |
| `eq` | `bundle` | `moduleinfo` | `ABCDEF019182FAEB5A6C697545717532` | `1.4.2` | none |

- The names in the result (`plugins[].name`, the manifest's `fx[].name`) are `VST3: <name> (<vendor>)` of the
  configured class for the first two, and the learn row proves it: REAPER showed that name when the plugin was added
  and its `fx_ident` named the private binary and the configured class ID. The manifest's `fx[].version` is null for
  the first two and `1.4.2` for ZL.
- The resource evidence was checked against the source by a script: the sorted lines `<path>\t<sha256 of the file>\n`
  of the 68 files of `squeezer` in the plugin directory hash (SHA-256) to a value that starts with `468fe01ea1b1`,
  with 68 files and 659626 bytes, as the result says.
- **The folder sits beside the private file.** The listing of the private plugins directory after the call has
  `Squeezer (Stereo x64).vst3` (3578880 bytes) and `squeezer\` next to it, with the same `doc` and `skins` the source
  has. After the launches it has one file more than the source: `skins\default_skin.ini`, 16 bytes, which the plugin
  wrote (section 5). The hash of the result is that of the copy as installed.
- Each render is the plugin's, not a dry one: the reverb and the compressor changed the signal (the largest
  difference from the dry render is at the impulse, 0.25 s), and the compressor renders the same with and without its
  folder to within 4.3e-7 (section 5).

## 3. Repeat determinism of the reverb, and three sizes

`-List params` on the reverb with its class (round 9.1 s, 1 start) lists 23 parameters: `Buffer Size`, `Sample Rate`,
`Dry Level`, `Early Level`, `Late Level`, `Size`, `Width`, `Predelay`, `Diffuse`, `Low Cut`, `Low Cross`, `Low Mult`,
`High Cut`, `High Cross`, `High Mult`, `Spin`, `Wander`, `Decay`, `Early Send`, `Modulation`, and REAPER's `Bypass`,
`Wet` and `Delta` (marked `host`, not settable). The modulation ones are `Spin` (default 0.33), `Wander` (0.375) and
`Modulation` (0.15).

One configuration, three rounds in one call (`-Repeat 3`, `-NoNegative`): scenario `verb-repeat` with
`compare: "repeat"`, `maxDiffDb: "report"`, `notSilent`, `keep`, `keepFirst` and two variants, `default` (as written)
and `mod0` (`Spin`, `Wander` and `Modulation` at 0, read back as `0.000000`); scenario `verb-size` with
`compare: "none"`, `keep` and three variants that set `Size` to 0.1, 0.5 and 0.9. All 15 rows are PASS, and the three
rounds ended PASS, with the module check PASS in each.

| Round | `default`: the pair of renders | `mod0`: the pair of renders |
|---|---|---|
| 1 | not bit-identical, residual -27.74 dBFS (rms -17.23 dB against the first), first difference at frame 224 | not bit-identical, -64.72 dBFS (rms -54.27 dB), frame 223 |
| 2 | not bit-identical, -32.13 dBFS (rms -21.05 dB), frame 224 | **bit-identical** |
| 3 | not bit-identical, -25.02 dBFS (rms -12.25 dB), frame 224 | not bit-identical, -46.22 dBFS (rms -35.46 dB), frame 223 |

- At its default settings the reverb was bit-identical in 0 of 3 pairs. With its modulation parameters at 0 it was
  identical in 1 of 3, and the other two pairs differ by less than the default does (-64.72 and -46.22 dBFS against
  -25.02 to -32.13) but by far more than rounding noise. So setting those three parameters to 0 did not make it render
  the same audio twice in 2 of 3 pairs; what else varies was not looked into.
- The numbers were reproduced with a script that read the kept pairs (`-first` and the second render of each): the
  largest absolute difference of every pair, as dBFS, and the first differing frame equal the result's to every digit
  shown. The bit-identical pair is the same audio (equal data chunk) and its two files differ in one byte, at offset
  383 of the header, so their `sha256` differ, as [CONFIG.md](../CONFIG.md#variants) says of REAPER's render time.
- Three sizes: the read-back is `readNormalized` 0.100000001, 0.500000000 and 0.899999976 with `readDisplay`
  `15.000000`, `35.000000` and `55.000000`. In every round the three outputs differ, by the manifest's file `sha256`
  and by the hash of the data chunk read by the script (round 1: data hashes `f77ae9a2adc5`, `147397a821b7` and
  `841c398270f9`, file hashes `b26349f22b99`, `952926500abe` and `9efdf40ab521`; peaks -1.94, -1.76 and -1.86 dBFS).
  The same size does not give the same file in two rounds (round 1, 2 and 3 data hashes of `Size` 0.1 are all
  different: `f77ae9a2adc5`, `0de88b2b3630`, `26bcb67500ee`), which is what the repeat pairs say.
- One pair says something about that pair only ([USAGE.md](../USAGE.md#is-the-plugin-deterministic)): three pairs per
  setting is what was rendered here, not a statistic.

## 4. Refusals before REAPER starts

Each configuration was given to `run.ps1` with the private configuration directory, the plugin directory and a new
empty result directory. No `reaper.exe` was running before or after any call, a listing of the private configuration
directory by name, size and time was equal before and after, and so was one of the default resource directory.

| Configuration | Exit code | Message |
|---|---|---|
| the reverb with no `class` (a normal run) | 3 | `SKIPPED: plugin verb: DragonflyHallReverb.vst3 has no Contents\Resources\moduleinfo.json, so its class must be configured (run.ps1 -List classes lists the classes REAPER shows)` |
| ZL Equalizer 2 with `class.vendor` `ZL Audio` | 3 | `SKIPPED: plugin eq: ZL Equalizer 2.vst3 class.vendor 'ZL Audio' differs from moduleinfo.json's 'ZL' (it lists ABCDEF019182FAEB5A6C697545717532)` |
| `resources: ["bad-res"]`, a folder holding an empty file `x.dll` | 3 | `SKIPPED: plugin eq: resource bad-res holds bad-res/x.dll, which REAPER would load as a plugin from the private plugins directory` |
| `class.cid` of 31 hex digits | 64 | `USAGE: config has 1 problem(s): config.plugins.verb.class.cid: '445046206173636C317266640000000' does not match ^[0-9A-Fa-f]{32}$` |

The first three are preflight reasons: the run ends SKIPPED (`REAPER started 0 times`) and writes a result file with
the reason in `skipReasons` and no launch; they took 2.2 to 2.3 s. The malformed `class` is a usage error found while
the configuration is read: no result file, 2.0 s. The folder with `x.dll` was not copied: the private configuration
directory has no `bad-res` and its listing is the same before and after.

Seven command lines with `-List classes` or `-List`, each on the three-plugin configuration of section 1, exit 64
within 1.2 to 2.2 s with no REAPER and no result file: `-NoNegative` (`-NoNegative does not go with -List: a listing
runs no scenario, and runs once`), `-Only` and `-Repeat` likewise, `-ListValues 0,1` (`-ListValues does not go with
-List classes: it is for a parameter sweep`), `-ListParam Size` likewise, `-ListPlugin nosuch` (`-ListPlugin: the
configuration has no plugin 'nosuch'`) and `-List banana` (`-List: only "params" or "classes" can be listed`).

## 5. Resources cleanup

The compressor alone, with its class and no `resources`, after the runs of section 2 had copied `squeezer` into the
private plugins directory (the listing before the call has `squeezer` with 69 files in 8 directories: the 68 files of
the source and the one the plugin wrote). The call is PASS (20.3 s, 3 starts, module check PASS, `resources` empty in
the result), and the listing after it has `squeezer` with only `skins\default_skin.ini` in it, 16 bytes: the 68 files
the harness had copied are gone, and the plugin loaded and rendered (`peak=-3.63`, residual -9.34 dBFS against the dry
render, as in section 2). The one file left is the plugin's own: the same 16 bytes (UTF-16 text `Default`, with its
byte order mark) that it had written into the copy beside the folder's files after the launches of section 2. It makes
the folder and its `skins` directory by itself when it runs with none: a second call of the same configuration, after
the folder had been removed from the private plugins directory by hand, did the same. So the install removes what it
copied and not what the plugin makes after it. The first call printed two `libpng` warnings (`iCCP: known incorrect
sRGB profile`) among its console lines; the second did not, and none of the six other calls that started REAPER did
either. They are not explained.

The compressor's render with the folder (section 2) differs from the two renders without it by 4.2e-7 and 4.3e-7
(-127.6 and -127.4 dBFS), and the two renders without it differ from each other by 4.2e-7 (-127.5 dBFS): the folder
makes no difference to the audio beyond the difference between two renders in the same state. What it changes in the
plugin's editor was not looked at here.

## 6. Every run

- REAPER 7.82 x64 in every result (`reaper`), PASS in all eight calls that started it; `toolCommit` `f9d0d2d...` in
  every result file.
- The default resource directory is unchanged: the harness's own check says `unchanged` true with 2413 entries,
  nothing changed or unreadable, in every round of every call (10 rounds), and a listing of it with sizes and times
  taken before the first call and after the last (and before and after every call) is the same: 2413 entries, SHA-256
  prefix of the listing `f94cb843a0b2`.
- The module check passed in every round, with `foreign` empty and `otherPlugins` 0; `reaperProcessesLeft` was 0 and
  `stillRunning` false in every round, and no `reaper.exe` was running after any call. Every result lists both GUI
  locks.
- The scan cache of REAPER was not opened by anyone (the checks of this record compared listings of the directories
  by name, size and time). No file of any result or console has a path of the machine.
- None of the three plugins showed a dialog of its own; the only retry was REAPER's evaluation reminder in the first
  call.

## 7. A bundle with several classes

Not done. The search was time-boxed to about half an hour and found no public Windows VST3 release of a bundle with
several Audio Module Classes that fits (a `.zip` under 300 MB, with `moduleinfo.json`):

- LSP Plugins is the usual example of one bundle with many classes, but none of its 51 GitHub releases (1.1.5 to
  1.2.37, 1466 assets) has a Windows, `.exe` or `.zip` asset (Linux and BSD archives, source and documentation only).
- Two public `.zip` packages were fetched to look, unpacked statically (no entry with `..` or a drive, nothing run)
  and deleted after reading their file lists: sfizz 1.2.3 for Windows x64 (8.3 MB; a DLL, two executables and import
  libraries, no VST3 bundle) and Surge XT 1.3.4 for Windows x64, plug-ins only (49 MB; two separate bundles,
  `Surge XT.vst3` and `Surge XT Effects.vst3`, neither with a `moduleinfo.json`). Neither was loaded in REAPER.
- The several-class rules of `class` (required, selected by its cid, the cids listed when it is missing or unknown)
  therefore rest on the self-test's fake bundles, not on a real bundle. REAPER's behaviour for such a bundle (how many
  entries `EnumInstalledFX` gives, how `fx_ident` tells them apart) is not measured.

## Timing

- A `-List classes` launch: 7.6 s for three plugins (a bundle of 23 parameters, a file of 33, a bundle of 614) and
  4.0 s for the file alone; 21.2 s for the first call, where REAPER's evaluation reminder ended the launch and it was
  done again. Whole calls, with the two listings of the default resource directory: 27.7 s, 12.4 s and 8.3 s.
- A render row of 4 s of audio: 10.8 to 12.4 s for the reverb and the compressor with a dry reference (two renders
  each), 3.6 to 4.5 s for one render of a size variant; the learn row 6.4 to 9.1 s for 1 to 5 plugin settings. A round
  of the repeat configuration took 36.1 to 43.5 s with 8 starts; the call of three rounds 123.5 s.
- Refusals: 1.2 to 2.3 s.

## Side effects

- The plugin directory given to the runs holds copies of the three plugins and of `squeezer` (the originals were not
  changed) and a folder `bad-res` with one empty file for section 4. The result files, configurations and console
  files stay with the notes of the work, outside the repository.
- Nothing was installed on the machine and no downloaded binary was started outside REAPER. The copies the runs added
  to the private plugins directory (the two plugins that were not there, `squeezer` and what the plugin wrote in it)
  were removed after the last call; ZL Equalizer 2 and the other bundles already there were left.

## What the documents say now

The documents said what the runs found: one class per plugin in the listing, `selected` null when nothing names the
class, the lines printed, the refusal reasons and their exit codes, the message of `-List classes` with a sweep
option, and that no other plugin is added. Two things were added: [CONFIG.md](../CONFIG.md#class) now says what the
class IDs and names of the plugins without `moduleinfo.json` looked like and that the line to copy comes from the
listing, and [CONFIG.md](../CONFIG.md#resources) says that a plugin may write into its resource folder, that the
recorded hash is that of the copy as installed and that the install removes what it copied only;
[USAGE.md](../USAGE.md#listing-classes) gains the measured times and a row for `-List classes` in the table of
options.

## Known limitations

- One machine, one REAPER version, one Windows version; the Dummy Audio device only, at 48 kHz and block 512, a 4 s
  test signal in offline renders; no file source and no `transport` scenario was run with these plugins.
- Three plugins, each with one class; a bundle with several classes, a `VST3i:` instrument and a plugin that shows a
  dialog of its own on first load were not met. The statement that a listing shows an instrument with `name` and
  `vendor` null rests on the self-test.
- Three pairs per setting for the reverb: no statement beyond "not identical, and not made identical by its
  modulation parameters at 0". Why it differs was not looked into.
- REAPER listed every plugin that was asked for in all three listings (3 of 3, 3 of 3 and 1 of 1). A plugin REAPER
  leaves out of its list (seen once for one bundle in an earlier probe on this REAPER) was not met again, so the
  INCOMPLETE for a plugin that is not listed was not seen on a real REAPER. The content of REAPER's scan cache was not
  looked at, as the rules say.
- The two `libpng` messages of one call and a stale `squeezer\skins\default_skin.ini` left by the plugin itself are
  observed, not explained.
