# Safety

The harness starts a real REAPER on your desktop many times in a row. These are the rules it keeps so that this
never changes your own REAPER setup, never hides a failure, and never tests something else than the build you
pointed it at. Every rule has self-test cases (`pwsh run.ps1 -SelfTest`) that turn red when the rule is removed.

## Windows only

The rules below are written for Windows: where the default resource directory is, drive types, file identities, link
counts, the locks, the watchdog. None of them has been shown to hold on Linux or macOS. So there the tool refuses (exit
64, `REFUSED: reaper-harness runs REAPER on Windows only: ...`) whatever starts REAPER or has to stay out of the default
resource directory: a run or a listing, `doctor.ps1` with `-CfgDir`, a report and the full self-test. That comes before any
lock, any start and any change to the private directory, is checked again before every single start, and has no switch
to override it. `doctor.ps1` with `-Config` alone, `run.ps1 -WriteSchema` and the
[portable part of the self-test](USAGE.md#self-test) need none of these rules and work there.
Local paths in what they and the refusals print there are masked by the one rule for every platform
([RESULTS.md](RESULTS.md)).

Paths are taken apart with the separators of the platform: both slash kinds on Windows, `/` alone elsewhere, where a
backslash is a legal character of a name. The commands of PowerShell read it as a separator there all the same, so a
path with one names two places, and what is proven about one says nothing about the other: off Windows it is refused
before its links are resolved. Case is judged by which mistake does no harm. Whether a path is in a directory that must
not be touched is asked without regard to case on every platform. Whether it stays inside the directory it has to be in
(extensions, kept files, the values of a launch) is asked with regard to case everywhere but on Windows.

## macOS and LUNA

On macOS nothing can be run today, and this section says what has to hold first. The LUNA preview has a command, tried so
far with one version of LUNA on one Windows PC ([record](validation/2026-12-23-luna-preview.md)); what it keeps to is listed
below, each point with what checks it.

**macOS** (VST3 first, Audio Units later) is in development. What the rules below ask for holds on every platform. How
they are kept is partly written for Windows. That includes the default resource directory, drives, file identities and
link counts, the locks, noticing a REAPER that is already running, finding windows by process ID, the watchdog, and
reading the module list of the REAPER process. Every guard written for Windows, named here or not, needs an equivalent
on macOS, with self-test cases and proven on a real Mac, before the refusal above is lifted there. The outcomes, the
masking of results and logs and the checks of the configuration are the same everywhere.

Written so far, with self-test cases that run on Linux too, but not reached by any run. The self-test was run once on a
Mac, where not every case passed yet. That, and what is known of REAPER there, is in
[these notes](validation/2026-12-25-reaper-on-macos.md):

- The default resource directory is `~/Library/Application Support/REAPER`. The private one may not be in it, nor where
  it leads when it is a link (a synchronised directory, for one), nor anywhere in
  `~/Library`, `~/Desktop`, `~/Documents` or `~/Downloads`: macOS asks the user before a program may read the last three,
  and a REAPER that is not let in does not find its private configuration and uses the default one. It has to be on the
  volume of the home directory, so not on an external, a network or an image drive. All of that is asked of the path as
  given and after expanding links, by path without regard to case and by file identity (volume and inode), and what
  cannot be read is refused. Hard links and symbolic links in it are refused as on Windows. *Cases: `mac files:`.*
- `~` is the home directory macOS has for the account. A `HOME` or a `CFFIXED_USER_HOME` that leads to another directory
  is refused: REAPER gets them too, and which one it would use for its default resource directory is not known.
  *Cases: `mac files:`.*
- REAPER is started through `/usr/bin/open`, which does not say which process came of it. It is found in the list of
  processes by the full path of the private configuration file in its command line, never by its name, and not mistaken
  for a process it started itself. While any process carries that path no other REAPER is started. When none comes, or
  two do, or the list cannot be read, it counts as still running: the locks stay held and nothing more is started. An
  `open` that does not end is ended, and what it had started is looked for all the same. REAPER is
  ended by its process ID, after asking again whether that process still carries the path and started when ours did, and
  is only gone when nothing carries the path any more, also when it ended by itself. When the start is stopped half way
  (Ctrl+C), what came of it is waited for and ended, or it is said that a REAPER may be running. *Cases:
  `mac process:`.*
- `-ReaperExe` is the app there (`/Applications/REAPER.app` when it is not given), and the program in it has to be called
  `REAPER`: one that is already running is looked for by that name. That it is found has not been seen on a Mac yet and has
  to be before the refusal is lifted ([record](validation/2026-12-25-reaper-on-macos.md)). Its version is the one its
  `Info.plist` tells. *Cases: `mac plugin:`.*
- The private `reaper.ini` names neither an input nor an output, and REAPER takes its silent device then (Dummy Audio).
  No device of the Mac is opened: its rate belongs to every program there, and for an input macOS would ask the user.
  The silent device is asked for the rate and the block size of the scenario. Asked that way, it was seen at 48000 Hz with
  blocks of 512 only ([notes](validation/2026-12-25-reaper-on-macos.md)). Until others have been measured on a real Mac,
  only what does not play through it can be run: offline renders, also at 1x, and saving and reopening. Any other scenario
  that is picked is a usage error that names it (`device`, `transport`, `instances`, online renders, renders with a
  `report`, kinds of an extension); none is left out in silence. A scenario that asks for another block size than the
  default, for itself or for what it is compared with, is refused the same way: no other was seen there. Another rate is
  not refused: an offline render has the one its project sets, and saving and reopening reads states back without
  playing. What the silent device does when it is asked for another rate has not been measured. Neither the manifest of
  kept renders nor a parameter listing says at which rate and block size a plugin was learned, and the manifest has no
  block size. *Cases: `mac run:`.*
- What a plugin is loaded from is proven as on Windows: by the files the process has loaded, which `/usr/sbin/lsof`
  tells there, and by what REAPER says it added. A VST3 plugin is a bundle; its program is the one its `Info.plist`
  names, in `Contents/MacOS`, and goes by the bundle too, because the AU of the same product can have a program of the
  same name. A bundle that does not name one is refused, and so is a single file. Another bundle of the same name counts
  as loaded from elsewhere (`Foreign`) whatever its program is called, and the round is INCOMPLETE. Another library in the
  private bundle is not counted among the other plugins, and is no proof either. An answer of `lsof` without a file of
  the process is no list, so nothing is proven by it. *Cases: `mac plugin:`.*
- The scan shield covers what REAPER for macOS could look into: the plugin path of the private `reaper.ini`
  (`vstpath_arm64`), and `Audio/Plug-Ins/VST3` and `VST` in `/Library` and in `~/Library`. Every `*.vst3`, `*.vst` and
  `*.dylib` there gets its line in `reaper-vstplugins_arm64.ini`, for each way REAPER could spell its name, with the time
  of the bundle itself in whole seconds. Directories that are links are followed, bundles are not looked into, and the
  private plugins directory is last in the path. A directory that is there and cannot be listed is counted once as not
  shielded. A Mac without Apple silicon is refused: what REAPER calls these there is not known. On one Mac such lines,
  written by another script, kept REAPER from scanning any other plugin. In the one round that was tried there with the
  lines of the harness, 23 more plugins were scanned, and it is not known which: that has to be known before the refusal
  is lifted ([record](validation/2026-12-25-reaper-on-macos.md)). *Cases: `mac scan:`.*
- REAPER for macOS loads Audio Units it does not know as well, also when only a VST3 is tested. Each unit that a
  `*.component` in `Audio/Plug-Ins/Components` (in `/Library` and `~/Library`) lists in its `Info.plist` gets a line in
  `reaper-auplugins_arm64.ini` and one in `reaper-auplugins_arm64-bc.ini`. Only the `Info.plist` is read. What REAPER wrote
  there stays. A unit whose name or codes cannot be written down is counted as not shielded in the result. Audio Units
  that come inside an app, and those of macOS itself (`/System/Library/Components`), are in none of these directories:
  they are not shielded, REAPER looks at those of macOS, and the result does not count them. *Cases: `mac scan:`.*
- There is no exit code for a process started that way. A launch is a good one when REAPER ended by itself, macOS wrote no
  new crash report about it, and what the launch should have left is there: the result the driver writes last, a render
  whose file is finished. Of the crash reports (`~/Library/Logs/DiagnosticReports`) only the names of those that start with
  `REAPER` are read. A list that cannot be read proves nothing, so the launch is no good one. The report of a
  small program was there after 1.5 s; how long macOS takes for REAPER is not known: one that comes late
  counts for the launch after it. After the last launch of a round it is waited for a few seconds, and one that comes then
  makes the round INCOMPLETE, as does a list that cannot be read then; one that comes later still is not seen. *Cases: `mac process:`, `render files:`, `mac run:`.*
- Dialogs are found by the process ID in the list macOS has of the windows on the screen: those of REAPER from the level
  of modal panels (8) up to that of pop-up menus (101), where menus and tooltips begin. They are judged by their titles as
  [below](#dialogs), the evaluation reminder with its one new start too, but nothing is clicked or closed there. So the
  save prompt would be a stuck dialog like any other; it does not come up, because the driver changes to an empty project
  before it quits, which asks nothing. macOS tells the titles only to a program that may record the screen (the terminal
  the harness runs in). Without that a dialog cannot be told from a window that shows progress: REAPER is left to its time
  limit, and the reason says that there was one. When the windows cannot be listed at all, over a remote login for one,
  nothing is started, and a launch it happens to is ended. A dialog on another desktop (Space) is not in the list, and is
  left to the time limit too. Shots of a window are refused. The levels were seen on one Mac; a message box and the save
  prompt have no title there. That the empty project keeps the save prompt away has not been seen with the harness on a Mac
  yet, and has to be before the refusal is lifted. *Cases: `mac process:`, `mac run:`.*
- The locks are files; see [Only its own processes](#only-its-own-processes-one-gui-run-at-a-time).

**LUNA preview** ([LUNA.md](LUNA.md)). LUNA is a program you opened yourself, not one the harness started, so the
preview stays within these limits. The self-test cases behind them start with `luna run:`, `luna-tools:`, `luna judge:`,
`luna config:` or `wiring:`; none of them can reach a real LUNA, because a run only takes the pinned luna-tools as its
program and the self-test does not have it.

- **It reaches LUNA only through `luna.ps1`, and only by luna-tools**, over the SDK connection. Every file luna-tools
  runs (`package.json`, `bin/`, `src/`) has to have the SHA-256 in `luna-tools.lock.json`; one that differs, is missing,
  was added or is a link is refused (64). They are compared again before every call, and a change ends the run as
  INCOMPLETE. The harness opens no connection of its own and never gives luna-tools another address. *Cases: one change
  to the checkout each, one while the run waits for the lock and one between two calls; no address in the LUNA modules;
  `run.ps1`, `doctor.ps1`, `report.ps1` and the REAPER modules do not know LUNA.*
- **It creates and removes only its own scratch sessions.** A session of yours that is open skips the whole run (3). A
  scratch session that is left behind, or may be, is INCOMPLETE and stays: the run names the command and never runs it.
  *Cases: a session open at the start or opened just before the first export; everything that can be left behind;
  `clean` is never called.*
- **luna-tools is asked to stop, not ended**, when it takes too long, after Ctrl+C and after an error: it still has to
  close and delete its session. Only after ten minutes more is it ended, by its own process object, and that counts as
  something left behind. *Cases: a stand-in that stops when asked, one that never does, and a run stopped in the middle
  of an export, while luna-tools cleans up after its time limit, and while the run closes: it still gives back the GUI
  locks and writes its result. One that waits for a lock stops at once and gives back the one it had. In LUNA a real
  Ctrl+C was tried in the middle of an export, after which the exit code was 2.*
- **It never clicks, closes or ends LUNA and never changes its settings.** It asks luna-tools for `status`, `plugins`
  and `render` and nothing else. Of the LUNA process it reads the time it was started, and in the VST3 folder it only
  reads. *Cases: any other command is refused before anything is started; the LUNA modules and `luna.ps1` hold no call
  that starts, ends or closes a process or reaches a window, but for the pinned ones to Node and luna-tools, and no call
  of a program by its name, its path or a variable.*
- **It only runs when you call it, and its results are files of their own**, never part of a REAPER verdict. Each run
  has a directory of its own below `-ResultDir`, which may not be a link that leads out of it. *Cases: `report.ps1`
  refuses such a result; two runs that overlap; a link there from the start and one that comes later.* Like a REAPER run
  it holds the GUI locks from start to end and does nothing while a skip marker exists or REAPER is running. *Cases: one
  each, before, while waiting and in the middle.*
- **A realtime export plays sound, so it needs `-AllowSound`**, and a warning comes first. *Cases: without the switch no
  such export is asked for, and the runner refuses one; the warning comes before the first.*
- **What LUNA and luna-tools say is not trusted.** Only listed fields of the right type and range are taken over. The only
  text among them is the version of LUNA and of the SDK, when it looks like one; no message, no path and no name. *Cases: one broken answer each; all results and all screen output of the self-test's runs
  are searched for local paths and for the texts of the stand-in.*
- **The LUNA Builder SDK is proprietary and never enters the repository.** You get your own copy from its vendor. It is
  handed over in the environment of luna-tools, never on a command line. `scripts/check-sdk.mjs` checks the repository.

## Your REAPER configuration is never touched

REAPER does not fail on a `-cfgfile` path that does not exist: it silently falls back to its default resource
directory, `%APPDATA%\REAPER`, and writes your own configuration. So before every single launch:

1. `-CfgDir` must be an explicit absolute path starting with a drive letter. `\\?\` prefixes, `\\.\` device paths,
   UNC paths and admin shares such as `\\localhost\C$\` name the same directory in ways string comparison cannot
   see, so they are refused. The drive must be local: a mapped network drive can lead back to this very machine, and
   a drive of unknown type, or one whose type cannot be read, proves nothing, so they are refused too. Both the path
   as spelled and the path after expanding links have to pass, because a link can lead to either. A subst drive stands
   for a local directory and stays allowed; rule 3 still sees where it points.
2. The path, after expanding `..`, junctions and symbolic links, must not be under `%APPDATA%`.
3. The directory itself and every parent up to the drive root is compared with `%APPDATA%` by file identity
   (volume serial number and file ID): this catches 8.3 short names, subst drives and any other spelling. A path
   whose identity cannot be read is refused: what cannot be proven is not allowed.
4. The directory must hold the sentinel file `doctor.ps1 -Init` writes, and `reaper.ini`.
5. Nothing in the directory may lead out of it, since REAPER and the harness read and write through those names. Any
   link or junction is refused. So is any file with more than one name on its volume, which is what a hard link is:
   writing it changes the file under its other name too, and that name can be anywhere and called anything, so its link
   count decides and not a search for it. A count that cannot be read is refused, and so is a directory that cannot be
   listed. The top level is checked before every start, because a link can appear at any time and that is where files
   are opened by a fixed name. The whole tree, at every level and without following a link, is walked once per process
   when the path is pinned: a configuration directory can hold thousands of entries and each start checks several
   times, so that walk is left out of the check before every start on purpose. A hard link made below the top level
   after the pin is therefore not seen by that process.

One more thing is asked, once at the start of a run and by `doctor.ps1`, before `-Init` makes anything: the real path,
with every link followed, has only plain ASCII characters. That is the path REAPER is given. This keeps nobody's files
safe; it keeps a verdict from being wrong. In a directory with `é` or a Chinese letter in its path REAPER 7.82 does not
find the private plugins directory, and the run said FAIL, that the plugin does not load, about a plugin that loads
([validation record](validation/2026-12-25-paths-beyond-ascii.md)). *Cases: `cfg path:`, `-Init entry point:`.*

`doctor.ps1 -Init` only takes over a directory that does not exist, an empty one, or one it initialised before.
A directory with content but no sentinel (for example a portable REAPER) is refused and nothing is written; there
is no switch to override that. The top level is checked by rule 5 there as well, before anything is written.

The checked ini path is pinned into a read-only constant for the rest of the process; the `-cfgfile` argument can
only come from it, and is checked again right before every start. A lint rule keeps the `-cfgfile` literal in
exactly one place in the code (`src/Host.psm1`).

The harness stores rerun statuses in `Data/reaper-harness/rerun/<key>.json` inside the pinned private
configuration directory. It is a plain JSON file REAPER never reads. Its contents have scenario ids, statuses and
timestamps and the configuration name. The filename is a hash of the configuration path.

`-ResultDir` is written during a run too (the result file, `work/`, and `renders/` for
[kept renders](#source-files-and-kept-renders)), so it is refused (exit 64) when it is the default resource directory
or below it: after expanding links, and by file identity for any other spelling. Nothing else is asked of it: unlike
`-CfgDir` it may be elsewhere under `%APPDATA%` or on a network drive, because REAPER never runs from it.

Arguments reach REAPER one by one, not as one command line, so a space in a path cannot split it and the private ini
is always the element right after `-cfgfile`. Before the start, `-ReaperArgs` holding a double quote (a caller still
quoting for itself, which would hand REAPER literal quotes) or naming the `-cfgfile` switch again is refused.

Before and after every round the harness lists `%APPDATA%\REAPER` (file sizes and write times, read only), and the
full self-test does so before and after it runs. If anything was seen to change the round is FAIL and no further round runs. A file or
directory that cannot be listed is recorded as `unreadable` (the directory itself under the name `.`), and a comparison
with anything unreadable on either side is not "unchanged", also when both listings say the same: what cannot be read
cannot be proven to have stayed as it was. The comparison names those entries. A round where that happens is
INCOMPLETE, not FAIL (nothing was seen to change, it just cannot be shown that nothing did), and no further round runs.
An entry listed once and unreadable the other time, and what was below it, counts as that same lack of evidence and not
as a change. A change anywhere else in the directory is still FAIL, whatever could not be listed next to it.

The self-test reaches a mapped network drive and a link count that cannot be read through stand-ins for the functions
that read them, and uses a real letter with nothing mounted on it. A real mapped drive changes the machine, so one is
only made on a hosted runner, where it is deleted again; everywhere else that case, like a symbolic link in a session
without the privilege for one, is counted as not run for real in the summary line. What the self-test undoes on the
machine (a deny entry, a subst drive, a mapped drive) is checked as undone, and a failure there turns a case red.

## Only its own processes, one GUI run at a time

- The watchdog ends only the process ID it started, at the time limit (`Timeout`) or at a kill point (`Killed`).
  A `reaper.exe` that was already running makes the whole suite SKIPPED: the harness does not run alongside it,
  and changes to the default resource directory could not be attributed. After a round only the processes that round
  started count, each recognised by its process ID and start time: one of them still there and reported by no launch
  makes the round FAIL. A `reaper.exe` of somebody else that appeared during the round is not looked for, since the
  locks are free between launches and it says nothing about this round, and neither is a later process that got the
  same number.
- A process the watchdog could not end is reported, not assumed gone: the launch result has `StillRunning`, true when
  the stop failed or the process was still there after the wait, and false when it is gone (a process that had already
  exited is no failure). A caller that sees `StillRunning` true records `INCOMPLETE`, does not release its GUI lock and
  does not start the next launch: that window may still be on the desktop. `Invoke-WithHarnessLocks` always releases
  when its block ends, so a caller that can start REAPER must not use it: it takes and releases the locks itself with
  `Enter-HarnessLocks` and `Exit-HarnessLocks`. The run command does just that: `Invoke-HarnessLaunch` keeps the locks
  and notes the process, every later launch of that context starts nothing and reports `Blocked`, the round is
  INCOMPLETE and no further round runs. The kernel takes the locks back when the run's process ends.
- Watching a process can fail too (its counters cannot be read, for one), and only the host knows the process at that
  point. So nothing there throws past it: the process is ended by its PID as at a timeout, the status is `Error` with
  the reason, the launch is INCOMPLETE, and a process that could not be ended is treated as above. The next launch never
  starts next to it.
- Before every launch the GUI lock has to be held: `Invoke-HarnessHost` enforces it, and without the object
  `Enter-HarnessLocks` returned for a set holding the default lock it refuses before anything starts. The other two
  checks are the job of the run command: that no other `reaper.exe` is running is checked once, before the first
  round; the default directory is listed before and after every round. A `reaper.exe` someone starts between two
  rounds of `-Repeat` is not looked for again; what it changes in the default directory while a round runs still
  shows when that round's two listings are compared, but a change made between two rounds or after the last one is
  never compared: the next round's first listing simply starts from it.
- The default lock is `Local\ReaperHarness-gui`, on Windows a kernel mutex. `-ExtraGuiLock
  <Local\name>` adds more (for example the lock another tool on the same machine uses for its GUI tests); locks can
  only be added, never removed. All locks of a set are taken in a fixed order, all or nothing, so two runs with
  different sets cannot deadlock. If they cannot be taken within `limits.lockWaitSec` the scenario is INCOMPLETE
  and REAPER is not started. Nothing ever starts REAPER without the locks. While a run waits it names the lock it waits
  for, each one once; Ctrl+C ends the wait at once and gives back the locks it had already.
- A run that is stopped while REAPER runs (Ctrl+C) ends the REAPER it started, as after a timeout: nobody would watch it
  any more, and the next run would find it. When that fails the last lines name the process. *Cases: `a run stopped while
  REAPER runs`.*
- `Local\` names only exclude within one logon session; do not run the harness from SSH, a scheduled task or
  another user's session at the same time.
- Off Windows, where nothing takes a GUI lock yet, the same names stand for files that are locked (`flock`) as long as
  they are open: `.reaper-harness/locks/reaperharness-gui.lock` in the user's home directory, the name in lower case
  without `Local\`. A named mutex of .NET would only exclude within one terminal window there. The kernel gives such a
  lock back too when its holder is killed. A lock that would keep nobody out (file locks switched off for .NET, a network
  drive without them) is found by opening the file a second time and refused, and so is a lock file that cannot be
  opened or written: neither counts as free or as busy. The files are never deleted. Runs of another user, or with
  another `HOME`, are not excluded. *Cases: `lock files:`, on every platform.*
- `-SkipMarker <file>` (repeatable): while any of these files exists, the suite is SKIPPED with zero launches. The
  marker is checked again while holding the locks, right before each launch. Use it to pause automated runs while
  someone is testing on the machine by hand.

## Dialogs

A modal dialog would stop REAPER forever. On every poll (every 250 ms) the windows of the started process ID, and
only those, are classified:

| title | action |
|---|---|
| `REAPER Query` (save changes?) | answered No |
| `Render…`, `Scanning…`, `Building peaks…` | progress windows, left alone, unless the title has `fail` or `error` in it in any case: those report trouble and do not go away on their own, so they are stuck, `unknown-dialog` |
| `VST3: …`, `VST3i: …`, `VST: …`, `VSTi: …`, `CLAP: …`, `CLAPi: …`, `JS: …` (the floating window of a plugin), `FX: …` (an FX chain window) | not a dialog, left alone (`plugin-window`): the prefix must start the title, in that case, followed by a blank. Measured on REAPER 7.82: a VST3 and a JSFX floated from one track are titled `VST3: Name (Vendor) - Track 1 [1/2]` and `JS: Name - Track 1 [2/2]`, the chain windows `FX: Track 1` and `FX: Master Track`. A dialog a plugin opens itself has a title of its own and is still `unknown-dialog`, as is `Fake VST3: x` |
| `Finished in …` (what the render window of a render started from a script turns into when it is done: `Finished in 0:06 (1.0x realtime)` on REAPER 7.82) | left alone (`render-finished`): it stays until REAPER quits and does not keep it from quitting. Only at the start of the title, in that case, with the blank, and without `fail` or `error` in it; `finished in …` or `Fake Finished in …` is `unknown-dialog` |
| `About REAPER…` (the evaluation licence reminder) | never clicked away: stuck, `license-nag` |
| `Project Load Warning`, `REAPER Error`, `Select files to save or delete`, `REAPER` (no audio device) | stuck, named |
| anything else | stuck, `unknown-dialog` with the title (paths masked) |

A stuck dialog ends the launch and the scenario is INCOMPLETE. The evaluation reminder shows up on some launches
only (about one in six in our runs). A launch it ended (by its process ID, as always) is done once more, after
deleting the files that launch was to write, so that nothing the first attempt left counts for the second: through
every guard again (the skip marker, the locks, the configuration directory), only once, and never after a process
that could not be ended. A [probe directory](#probe-variables-and-collected-files) is not deleted: it stays, the
plugin is told its path again, and it must still be empty. The probe input copy is reused as it is and hashed again
after the launch. There is no retry when one of those files cannot be deleted or the first launch wrote into its
probe directory, and the reason of the row says so (`; not retried: the first launch wrote into <id>.out`). Each
retry is listed under the round's `retries` ([RESULTS.md](RESULTS.md)). A second reminder ends the launch like any
stuck dialog; buy a licence or run again.

REAPER also looks for a new version about once a day and shows `REAPER New Version Notification` when there is one,
which would end that launch the same way. So every launch first writes `verchk=0` under `[REAPER]` in the private
`reaper.ini` (and `doctor.ps1 -Init` writes it into a new one), which turns that check off; nothing is clicked away,
and the default resource directory is not touched. Measured on REAPER 7.82: with the key a `[verchk] lastt` a week
old stays as it was and no notification comes; without it the notification shows within about 2 s.

## Nothing is recorded

The `transport` kind arms a track and turns its input monitoring on. It never records:

- the driver calls no record action: the only actions in `lua/driver.lua` are File: New project, File: Quit and, in
  its render step, the render with the project's own settings, and it has no call that records or looks an action up
  by name (the self-test reads the driver's text for both);
- recording is disabled (record mode "disabled") on both tracks it arms, the tested one and its own clock track, and
  their input is none: what the tested track gets comes from the feed JSFX in its input FX chain;
- the project's record path is set to a directory in the work directory before anything is armed, and read back; a
  path that does not read back stops the step there, before anything is armed or the transport is touched, and the row
  is INCOMPLETE;
- every wait checks the transport for the record bit, the readings of plugin reports and the turns given to an open
  editor included; seen, the transport is stopped and the row is INCOMPLETE;
- any file in that record directory after the launch makes the row FAIL, whatever its states say;
- at the end the transport is stopped and both tracks are disarmed.

On REAPER 7.82 with the Dummy device (which has no inputs) the record bit was never seen in these runs.

## Plugin reports and windows

[Reports](CONFIG.md#reports) let a test build of a plugin hand the harness a file, and `windows` opens the plugin's
editor. What keeps that contained:

- the report variable is set in the environment of the REAPER that one driver step starts, and nowhere else: not in the
  harness's own process, not for any other launch. The self-test checks both. Every other launch takes the name out of
  the environment it inherits, so a variable of that name left in your shell reaches no REAPER;
- a configuration cannot use it to change anything else: names Windows, the .NET and PowerShell runtimes, REAPER and
  what it loads (ReaScript's Python and Lua, Qt in a plugin), a plugin format or WebView2 read (`APPDATA`,
  `USERPROFILE`, `HOME`, `TEMP`, `TMPDIR`, `PATH`, anything starting `REAPER_`, `WEBVIEW2_`, `DOTNET_`, `COR_`, `VST3_`,
  `PYTHON`, `LUA_`, `QT_` and the like) are refused before REAPER starts, like the two-character names and lower case.
  This is the list of the released version; [probe variables](#probe-variables-and-collected-files) have a longer one;
- the path is a new file in the work directory for every step, deleted before the start;
- the file is what a plugin wrote, so it is read as untrusted: at most 64 KiB, strict JSON, only the declared numeric
  fields. Nothing else in it reaches a result or a log. The driver's copies of it are deleted before the step starts,
  before a retry and once they are read, or right away when the launch ends in an error before they could be read:
  whatever the outcome, none is left in the results directory. The file
  itself is a work file like the projects that hold the plugin's state: deleted when the round is green, kept under
  `work/` when it is not, so that the plugin's author can see what was written. Keep those work files out of
  repositories ([INTEGRATING.md](INTEGRATING.md));
- a file with a `pid` field that is not the REAPER of this step, a missing file and a stale one are no evidence
  (INCOMPLETE), never a PASS.

Opening an editor runs the plugin's own GUI code, in REAPER's process, under your account. Holding the window open
(`holdMs`) lets that code run for longer; nothing else changes. Shots of a held window are described
[below](#shots-of-a-held-window). The tool does not know what it writes: a plugin with a
web view, for one, keeps a cache in its user data. To keep a run off that data, start the tool with `USERPROFILE`,
`APPDATA` and `LOCALAPPDATA` pointed at a scratch profile, and `WEBVIEW2_USER_DATA_FOLDER` at a directory of it. That
is yours to do: the tool never sets them, and then its before-and-after check of the default REAPER resource directory
looks at the scratch profile, not at the real one, so run the check on the real one yourself. The configuration
directory comes from `-CfgDir` either way.

## Probe variables and collected files

[Probe variables](CONFIG.md#probes) give a test build of a plugin a file to read and a directory to write into. What
keeps that contained:

- **The values.** A configuration gives a probe variable no value of its own: the value is always a path the harness
  made for that launch. It is either a copy of a file of the configuration directory or a new empty directory in the
  work directory. The file is resolved like an extension path, is at most 1 MiB and is hashed before REAPER starts; it
  is copied for each launch, and the copy's hash must be the checked one. No text, number or other path of the
  configuration reaches an environment. What the file holds does come from the configuration directory, and a test
  build runs code of its own inside REAPER anyway: the deny list is defence in depth, not a boundary.
- **The names** follow the rules of report variables ([above](#plugin-reports-and-windows)), and no two plugin
  variables of a configuration share a name. Their deny list is longer: the families that make a runtime or a library
  load a file or take options are refused too, anything starting `SSL_`, `OPENSSL_`, `CURL_`, `NODE_`, `JAVA`, `JDK_`,
  `PERL`, `RUBY`, `GIT_`, `CHROME`, `MSEDGE`, `REQUESTS_`, `HTTP` (`HTTPS_` too), `NO_PROXY` or `ALL_PROXY`, the name
  `SSLKEYLOGFILE`, and any name ending in `_PROXY`. They matter where the content the value leads to comes from the
  configuration: a probe file variable gets a copy of a file of the configuration directory, which could be a CA
  bundle or a module path. A report variable's value is the path of a file the plugin itself writes, so keeping the
  released list for it gives up nothing, and keeps released configurations valid.
- **Which launch.** They are set for the REAPER of the launch that renders a scenario that asks for them (`probe`), and
  nowhere else: not in the harness's own process, not for the learn launch, a reference, a negative case or another
  kind. They ride on the existing guarded launch: there is no new way to start REAPER, and the launch path, the locks,
  the watchdog and the module check are unchanged.
- **Inherited variables.** Every launch takes each declared report and probe name of the configuration out of the
  environment it inherits, unless it sets that name itself, so a variable left in your shell reaches no launch. Only
  declared names are taken out, and only names that passed the deny list can be declared; any other variable is
  inherited as before.
- **The runtime check.** Extension code is PowerShell in the harness's own process, so a configuration is not the only
  caller. Every launch, whoever asks for it, checks each environment value it is to set before it takes anything: a
  full path strictly inside the work directory, under a name that passes the deny list (the job variable aside): the
  list of report variables for a declared report name of the configuration (exactly that name), the longer list of
  probe variables for every other name, a probe variable or a name an extension asks for.
  Otherwise REAPER is not started and the row is INCOMPLETE. The self-test checks which launch gets the variables,
  that inherited ones are taken out, and the runtime check.
- **The licence reminder.** A launch it ended is started once more only when its probe directory is still empty
  ([above](#dialogs)): the files of the first attempt never mix with the second's. The input copy is not made again;
  it is hashed after the launch like any copy.
- **Collection.**
  - It runs after the scenario's launches have ended, and never while a REAPER of the round may still run (one the
    watchdog could not end).
  - It looks at the top level only, never recurses and never follows a link or junction it finds there. The directory
    itself must not be one either (only an ancestor of the work directory may be); that is checked once, before the
    listing. A process that outlives REAPER and swaps the directory in that moment is not guarded against: a test
    build runs code of its own under your account anyway, and such a plugin could move the files itself.
  - A name is used anywhere only after it passes the name check.
  - At most 32 files, 16 MiB in all and 4 MiB each; nothing beyond is moved.
  - A file another process holds (a sharing violation) is tried again at most three times, 200 ms apart; any other
    error is not tried again. A file that could not be moved stays in the work directory, and one that could not be
    read back after the move has no hash; either makes the row INCOMPLETE.
  - The files go under the rules of kept renders ([below](#source-files-and-kept-renders)): under the result
    directory, links resolved, never overwritten, the run directory claimed once.
- **The files** are the plugin's and untrusted: what is in them is read only to hash it and is never printed; the
  result has their names (only names that passed the check), sizes and hashes. The plugin runs under your account, so
  they may hold anything it could read, paths of this machine among them: the harness does not mask what is in them.
  Keep them out of repositories, like the work files ([INTEGRATING.md](INTEGRATING.md)).
- **Outcomes.** A collection problem is INCOMPLETE. It never turns a FAIL into anything else.

## Shots of a held window

With `windows.capture` ([CONFIG.md](CONFIG.md#transport)) the harness saves images of a plugin's held window. What
keeps that contained:

- **Who and when.** The harness process takes the shots, on a thread of its own that runs only during the launch of a
  transport scenario that asks for shots. The host starts it right after REAPER started and stops it after that REAPER
  has exited or was ended, before the launch returns, whatever ended it; it also leaves by itself once that process is
  gone, and at the launch's time limit plus 30 s. It is compiled on first use, so a configuration without shots never
  loads it.
- **Which window.** Only top-level windows of the process the harness started, by the PID it may end and the start
  time it saw: visible, of the dialog class, with a title that starts with a plugin format's prefix (`VST3: `,
  `VST3i: `, `VST: `, `VSTi: `, `CLAP: `, `CLAPi: `, `JS: `, case-sensitive; not `FX: `, a chain window). Exactly one,
  or no shot. It never finds a process by name or by a window's title, and never looks at another process's windows,
  the screen or the desktop. Inside the window it reads only the class names and rectangles of the child windows that
  process owns, to find where the plugin's view is; apart from the request to draw below, it sends no window anything.
- **How.** `PrintWindow` with `PW_CLIENTONLY | PW_RENDERFULLCONTENT` asks the window to draw its client area into the
  harness's memory. A window in front of it is not in the image, the title bar is not either, and nothing is moved,
  resized, focused, raised, shown, clicked or typed into. This runs REAPER's and the plugin's own drawing code once
  per shot, in REAPER's process, under your account, like opening the editor; for a web view that drawing can reach
  the web view's own processes.
- **The handshake.** The driver asks for a shot with a file in the work directory that names nothing; the harness
  answers only the file names it planned, each once, and writes only those files, each through a `.part` file and a
  rename, never over a file that is there, all inside the work directory: a launch whose shot files would lie
  elsewhere is not started. The shot directory is looked at before each answer, before any window, and again right
  before each file: one that was replaced by a link or junction during the launch gets no answer at all, and no file
  is written through it; the driver reports such a shot as not answered within 10 s, and collection names the
  replaced directory. The window stays open while a request is pending, at most 10 s.
- **The images.** They show what REAPER and the plugin draw in that window, which may be anything the plugin shows: a
  file path, a user name, an account. The harness never reads or masks what is in them; the result has their names,
  sizes, hashes, pixel sizes, the view rectangle and the DPI. They are your results: moved to
  `renders/<run stamp>/run<round>/<id>.shots/` with or without `keep`, under the rules of kept renders
  ([below](#source-files-and-kept-renders)), never overwritten, never following a link, at most 64 MiB each. Nothing
  is read from a shot directory whose capture service did not stop in time (it may still be writing there; a host
  that failed with an error counts as one) or that was replaced by a link or junction: that row is INCOMPLETE and
  says so. Nothing uploads them. Keep them out of repositories, like the work files ([INTEGRATING.md](INTEGRATING.md)).
- **Outcomes.** A shot asked for and not taken makes its state INCOMPLETE with the reason; a FAIL stays FAIL. What is
  in an image is never judged: a black or an unfinished image is a taken shot.

The launch path, the locks, the watchdog and its window rule, and the module check are unchanged: the shots ride on
the guarded launch, which is no new way to start REAPER.

## Outcomes never lie in your favour

- PASS, FAIL, INCOMPLETE (no conclusion: something did not run or could not be checked), SKIPPED (the suite did not
  run at all), REFUSED (a guard said no). INCOMPLETE is never counted as PASS; an empty set of outcomes is
  INCOMPLETE; SKIPPED mixed with PASS is INCOMPLETE.
- A run that is stopped has no verdict, so it does not end like a PASS. With Ctrl+C PowerShell ends every script with 0;
  `run.ps1` (the self-test included), `doctor.ps1` and `report.ps1` set 2 on the way out and say that they were stopped.
  A run whose verdict was printed already keeps its code. What the run holds is given back as at any other end. *Cases: a
  real Ctrl+C to each of them on Windows, before the verdict and after it; what was not stopped keeps its own code; called
  by another script, the exit code of that process is left alone.*
- A handler that throws gives INCOMPLETE, never PASS. So does any other unexpected error past the guards: it is
  something that could not be done, not a criterion that was checked, so the exit code is 2 and never 1. A round that
  breaks still gets the checks of the end of a round (a change in the default resource directory, or a process it left,
  is still FAIL), and no further round runs. A guard that refuses inside a round is treated the same way: REAPER may
  have run already, so exit 64 (nothing was started) would be wrong, and leaving early would skip those checks.
- Negative cases pass only when the outcome and the reason both match (see [CONFIG.md](CONFIG.md#negative-cases)).
  The built-in ones prove the comparer, the watchdog and the entry guards in every round.
- Keeping a render never improves its outcome: a file that could not be kept or read makes the row INCOMPLETE, a FAIL
  stays FAIL, and a render with NaN or Inf is a FAIL that is kept all the same
  ([below](#source-files-and-kept-renders)).
- `maxDiffDb: "report"` is the only way a difference between two renders is never judged: every other difference
  that stays PASS is one the configuration allows in numbers (`maxDiffDb`, `lag`, the level criteria). The word is
  written in the configuration, which takes only that exact word (any other text is a usage error; in
  criteria an extension builds by hand, any other text is bound as a number, and one that is no number makes the
  scenario INCOMPLETE), and the line and the row say `reported`. Everything else is judged as before: readable,
  comparable, finite, the same frame count, peak, silence and levels. A residual that could not be measured is
  INCOMPLETE.

## Source files and kept renders

A [source file](CONFIG.md#source-files) is a file of yours, and REAPER writes peak files next to whatever it plays. So
REAPER never sees the file itself:

- its path is resolved like an extension path: relative to the configuration file and inside its directory, links and
  junctions resolved; an absolute or drive-relative path is a usage error;
- before REAPER starts, its header is read (not its samples) and its SHA-256 taken; a format, a channel count, a length
  or a rate it cannot be played at as it is, is a usage error (exit 64) and REAPER is never started;
- each round copies it into the work directory, and the copy's hash and header must be the ones checked before the
  start; otherwise, and when the copy cannot be read back, every scenario that uses the file is INCOMPLETE and the rest
  of the round goes on. A copy whose bytes are not the hashed ones is deleted, whichever names of the same content share
  it, and every one of them is INCOMPLETE; a name whose own check fails deletes only a copy it made itself. Projects name
  only the copy;
- `NewRun` refuses a file at another rate than the render or with more channels than it, for the kinds of extensions
  too: nothing is resampled or mixed down without being said.

[Kept renders](CONFIG.md#keep), the files collected from a [probe directory](CONFIG.md#probes) and the shots of a
[held window](#shots-of-a-held-window) are the only files a run leaves in `-ResultDir` besides its result file and
`work/`:

- they go to `<ResultDir>/renders/<run stamp>/`, which must be under `-ResultDir` after expanding links and junctions
  before anything is made in it, and so must each file's place; a real path that cannot be read (links in a circle) is
  refused the same way. When the directory is refused nothing of the run is kept; when a place is, that file stays in
  the work directory;
- the first scenario that keeps or collects claims that directory by creating its manifest, which must not be there
  yet: a run started in the same second finds it and keeps nothing;
- nothing is ever overwritten: a place that is taken leaves the file in the work directory;
- the manifest is masked like a result file, and names a plugin binary like it, by bundle name and 12 hex digits of
  its hash; the hashes it gives in full are of data of the run (the kept files, the source files, the configuration,
  the plugin block as the run wrote it into the project), never of an installed binary;
- the first render of a repeat is kept only when its residual is reported and the two renders differ, or when
  `keepFirst` asks for it, next to the second and under the same rules; otherwise it stays a work file;
- nothing removes these files: delete them when you are done with them.

The version of the harness in the result and the manifest is read from its own `.git` as files: `HEAD`, for a worktree
the `gitdir:` file and `commondir` (which lead to the main repository, possibly outside the harness's directory), loose
refs and `packed-refs`. git is never run and nothing is written there; anything unexpected gives null, never an error
or a path.

## The build under test is the build that ran

This is the part that is easy to get wrong. REAPER keeps one plugin per file name. When a release build of your
plugin is installed in a system VST3 directory, the private copy of your development build has the same bundle
name and the same class ID, and REAPER may load the release build instead. Nothing in the render tells you.

Measured on 2026-11-01 with REAPER 7.82 x64 (evaluation licence) on Windows 10 22H2, dummy audio device, a private
configuration directory made by `doctor.ps1 -Init`, a development build in the private plugins directory and a
release build of the same plugin (same bundle name, class ID and display name, different bytes) in
`%COMMONPROGRAMFILES%\VST3`; which file was loaded was read from the module list of the REAPER process and from
`fx_ident`:

| `vstpath64` | loaded into the REAPER process |
|---|---|
| private directory first, system directories after it (REAPER appends them itself) | the release build |
| the same, with the private binary's write time set to now | the release build |
| system VST3 directories first, **private directory last** | **the private development build** |

So with the same file name the directory scanned **last** wins, regardless of file times. REAPER appends
`%COMMONPROGRAMFILES%\VST3` and `%LOCALAPPDATA%\Programs\Common\VST3` to the path only when they are missing.
Before the first round the harness therefore writes `vstpath64` as your other entries, then both system
directories, then the private plugins directory, and removes the cache entries of the configured bundles so REAPER
scans them afresh.

That ordering is observed behaviour, not a documented promise. So it is not trusted on its own; every round also
proves which file was loaded, in two independent ways:

- **The module list of the REAPER process.** On every poll the full paths of loaded modules with the file name of a
  tested binary are collected. Each tested binary must be seen loaded, and only from its private file (compared by
  file identity). Each learn launch is judged on its own: another file with the name of any tested binary
  (`Foreign`) makes its learn row and the round INCOMPLETE and stops learning; a binary of a plugin of that launch
  never seen (`Unseen`) makes its learn row INCOMPLETE ("the private copy is not proven"). The first learn launch
  holds every plugin, so it proves every binary. Every later launch of the round is checked for `Foreign` too, and its
  list must have been read ([below](#a-launch-nobody-looked-into)).
- **`fx_ident`.** After adding each plugin the Lua driver reads `fx_ident`, which for VST3 is the full path of the
  binary followed by the class ID. It must be the private binary, and the class ID must equal the one of the class in
  use: from `moduleinfo.json`, or the configured `class` of a plugin without it ([CONFIG.md](CONFIG.md#class)).

A plugin that is a single `.vst3` file rather than a bundle is its own binary: its private copy is the file in the
private plugins directory, and REAPER 7.82 was seen to show exactly that path in the module list and in `fx_ident`, as
it shows the binary inside a bundle; the proof above is the same for both.

Plugin scanning happens in a separate process, so only launches that instantiate the plugin can show it in the
module list; the first learn launch always does (it holds every plugin), a later one only for the plugins of its
settings. If a future REAPER resolves duplicate names differently, the result is INCOMPLETE with the reason, never a
PASS about the wrong build.

The `resources` of a plugin ([CONFIG.md](CONFIG.md#resources)) are copied into the private plugins directory beside
it, so REAPER scans them like everything there: a resource that is or holds a file REAPER would load as a plugin
(`*.dll`, `*.vst3`, `*.clap`, on macOS `*.vst` and `*.dylib` too, any case) is refused before REAPER starts, as is one that is or holds a link or junction
(nothing is copied through one), and one over 2000 files, 2000 directories or 256 MiB (its walk stops as soon as a
count is past its limit, so very many directories cannot keep the preflight busy). Windows reads some names as others
(`Helper.dll.` and `Helper.dll ` as `Helper.dll`, `...` as the directory itself), so a resource name may not end in
`.` or a space, and a resource must be an entry of exactly its name in `-PluginDir`: otherwise a name that does not
look like a plugin could bring one in. A resource is copied the way a bundle is, inside the private plugins directory
only, replacing an older copy there, and the copy must have the hash of its source. An older copy is removed only by
a name Windows reads as an entry of the private plugins directory itself, never the directory or anything above it.
Each install first removes the resources an earlier install copied (their names are kept in the private
configuration directory, `Data\reaper-harness\resources.txt`), so a plugin is never tested with a resource beside it
that its configuration does not list; nothing else of the private plugins directory is removed.

### A launch nobody looked into

"No tested binary was loaded from anywhere but the private copy" needs somebody to have looked. So the round's module
check is INCOMPLETE, and names the launches, when a launch that had a tested binary to load ended without its module
list having been read once:

- A read counts when it returned a list. A read that was refused, one that came back empty (the list of a running
  process always has its executable) and a poll after the process had exited do not count.
- What a launch has to load is known before it starts: the class IDs in the project of a render, the plugins of the
  layout or the scenario for a driver step. A step of an extension that does not say so, or that names an id which is
  no plugin of the configuration ([EXTENDING.md](EXTENDING.md#run)), counts as one that loads every tested binary.
- A launch with no tested binary to load (a dry reference, a project with JSFX only, the hang step of the built-in
  negative cases) needs no list. A launch that was blocked, found the locks busy or met a skip marker started nothing
  and is not counted; its row is INCOMPLETE already.
- How the launch ended makes no difference: also one that a dialog or the watchdog ended had to be looked into.

The list is read on every poll, the first about 250 ms after the start; the shortest render rows on record took 2.5 to
3.4 s ([validation record](validation/2026-11-19-param-variants.md#7-timing)), so a launch without a single read is one
where reading does not work, not one that was too quick.

A binary that a launch had to load and that its list, though read, never showed is a different matter. It is written
down (`unseen`), the detail then opens with how many launches that was, and it does not change the status by itself: a
short render, or a cycle of an `instances` scenario (a tenth of a second), can load and drop a plugin between two
polls, so its absence says nothing about which file it was, and the learn launch, which waits for its plugins and is
INCOMPLETE for one it never saw, has proven which file that name leads to. In two full rounds of
[examples/scvb](../examples/scvb/reaper-harness.json) on REAPER 7.82, 99 launches each, every launch showed the plugins
it had to load, so an entry in `unseen` is unusual, and a PASS with one says less than one without. But when such a
launch ended on its own and its list showed another `.vst3` or `.clap` binary, one that is none of the tested ones,
that file may have been loaded in place of the private copy, and the module check is INCOMPLETE.

## Keeping other plugins out

On startup REAPER loads every plugin file it has no up-to-date cache entry for. On a machine with many plugins
that means third-party code runs inside the test process: a newly installed plugin can show an activation dialog
or hang the scan. Before the first round the **scan shield** gives each file REAPER would scan outside the private
plugins directory (`*.vst3` bundles and files, `*.dll`) an empty, current entry in the private
`reaper-vstplugins64.ini` when it has none, so REAPER treats it as "scanned, no plugin here" and never loads it.
Only the private cache is written; the plugins and the system directories are only listed. The key is the file
name with every character other than ASCII letters, digits and `.` replaced by `_`; the stamp is the binary's last
write time as FILETIME in little-endian hex. Names with non-ASCII characters have no known key and are counted as
`unshielded` in the result. The directories are read out of the private `reaper.ini` as UTF-8, the way REAPER 7.82 reads
them ([validation record](validation/2026-12-25-paths-beyond-ascii.md)); a plugin path that is not UTF-8 stops the run
before REAPER starts, because what is in such a directory could not be shielded. *Cases: `scan directories:`,
`plugin path:`.* CLAP plugins are not shielded; the result lists every `.vst3`
and `.clap` module seen loaded, so a third-party plugin in the process is visible.

## Learning the plugin blocks

A plugin block in a project without the state REAPER saved for that plugin is reported as "effect unavailable".
So no block is ever written by hand. Once per round, learning adds every plugin (and every state and parameter set
a layout or a [variant](CONFIG.md#variants) uses) by name, sets the parameters by name and reads them back, and saves
the project; the blocks REAPER wrote are what every other project of the round uses. `TrackFX_AddByName` matches
loosely (a single letter adds some plugin), so the full name `VST3: <Name> (<Vendor>)` is used and checked after
adding: the displayed name, `fx_ident` and the class ID of the saved block must all be the expected ones. A plugin
that does not load is FAIL.

A name is not a file, though: when REAPER shows the name of a plugin under test for another installed effect too (one
of the machine, or another build left in the private plugins directory that REAPER lists as an entry of its own),
adding by that name could instantiate that effect, and its code would run before anything could be checked. So every
launch that adds a plugin under test by name (learning and the sweeps of a [parameter listing](#listing-parameters),
the `instances` kind, a [class listing](#listing-classes)) first goes once through REAPER's list of installed effects
(`EnumInstalledFX`) and counts how often each name occurs, compared without regard to case, in memory only: nothing of
that pass is written. A name counted more than once is not added. Its learn row is INCOMPLETE, not FAIL, since nothing
of it was tried, and says so: `<plugin> : REAPER shows the name '<name>' for another installed effect too, so it was
not added (REAPER could load that one)`; a setting of that launch that failed keeps the row FAIL, with both named. A
parameter listing learns each plugin it lists, so such a plugin is not listed (its learn entry did not pass); the
sweeps check the same count before their own adds all the same, as a second line. `instances` stops with that error
before its first cycle (INCOMPLETE). A name not counted at all is added as before: REAPER was seen to leave a plugin
of the private plugins directory out of its list, and learning such a plugin works; the proof above (`fx_ident`, the
saved block and the module list) decides there. The count covers the same name only: an effect of another name that
REAPER's loose matching picks all the same is left to that proof after the add, as before (its code has run by then).
So is a second file of one class ID: REAPER was seen to list two files of the same plugin and class ID as one entry,
so the count cannot see them, and adding by that name loaded the other file (an older build left in the private
plugins directory, say); `fx_ident` and the module list made that row INCOMPLETE, as before. The harness replaces a
bundle of the same name and removes the resources it copied earlier, but no bundle of another name: a copy left in the
private plugins directory, under another name, stays there until you remove it, and while REAPER shows its name twice
every learn of that plugin is INCOMPLETE ([validation record](validation/2026-11-30-learn-unique-names.md)). Not
counted: the tool's own JSFX, which the transport kind adds by their path under the private `Effects` directory, and a
named state, which REAPER loads with the project, not by name.

Learning runs in launches of at most `limits.learnBatchSize` settings (default 32), one row each (`learn`, or
`learn.1` … `learn.<n>`): the first holds every plugin as configured, however many, and then the settings in the
order the scenarios first use them, those of one scenario together where they fit. Each launch goes through every
guard, lock and the watchdog like any other and is proven on its own (see above). A setting is taken only when it
failed nothing (an offline plugin is not) and its plugin was proven in that launch; the clean settings of a launch
with failed ones are taken too, and the row is FAIL. A launch that failed (a timeout, a dialog, no result) leaves its
settings unlearned and the next launch still runs. Learning stops at a tested binary from outside the private copy
(that launch takes nothing, not even its clean settings) and at an unexpected error, and then nothing that needs
learning runs; it stops at a launch that was blocked (a skip marker, a busy lock) or could not be ended as well. The
launches it did not start are INCOMPLETE rows. A scenario runs only when every setting it needs was taken; otherwise
it is INCOMPLETE and names the learn row. A kind of an extension runs only when every learn row passed.

A named state is a block REAPER saved for you (see [CONFIG.md](CONFIG.md#states)). It is not added by name: the
project the learn launch opens already holds the block, REAPER loads it as it loads any saved project, and the block
REAPER saves back must be the one it was given; a state used with parameters on top is learned on its own as well,
so this holds for every state. The track that holds a template state in the learn project is named like the template
track (the `track` field of the configuration, not read from the template), because a plugin may keep the names of
the tracks it sees in its state; any other track is `learn-<n>`. Before anything starts, the block's name and class
ID must be the plugin's (those of the class in use); a block of another plugin is a usage error. Of a template project
only that one block is read:
other tracks, other plugins and file paths in it never reach the console, the logs or the result file, and the block
itself only goes into projects in the work directory. A JSFX shipped with the tool is copied into the private
configuration directory and checked by the name REAPER shows and by its path there.

A [parameter listing](#listing-parameters) is read in the learn launch, after the project is saved; the blocks
learned are the same with or without it.

A path in a recorded title is masked from its start up to the next double quote or the end of the title: a path can hold
spaces, and a user name is often right after one. It starts at a drive letter, `\\` or `//`, or, for a POSIX path, at `~/`
or a known top directory such as `/Users/` or `/tmp/` that is not the middle of a relative path. A double quote inside a
POSIX name ends it only when a blank, a digit, punctuation or the end comes next and no `/` follows: what is left of such a
last name stays (`Open /Volumes/Jo "Ann" Doe.wav` becomes `Open <path>" Doe.wav`). A file name Lua cut short (`...` and
the end of the path) counts as a path too. Everything else that reaches a result file or the console (reasons, exception
messages, the facts of a row, the names extensions give their launches, usage errors) is masked by the same rule for
where a path starts, see [RESULTS.md](RESULTS.md). The console names the result file without its directory.

The self-test exercises this with real message boxes. A session without a desktop (a service, for example some CI
runners) cannot show them: the self-test then states that those cases did not run. The classification in the table
above is a pure function and is tested everywhere.

## Listing parameters

`run.ps1 -List params` has no launch path of its own. It is a round of the same run with only the learn launch in it:
every guard, lock, the watchdog and the module check apply, the default resource directory is listed before and
after, and `-Only`, `-Tags`, `-Rerun`, `-NoNegative` and `-Repeat` are refused with it. The driver reads the parameters
after the learn project is saved, so the blocks REAPER saved are those of a plain learn, and the listing itself only reads. A sweep
sets values only on an instance of its own, added on a track of its own at the end of the project and deleted again;
that instance must show the name of the plugin learned and an `fx_ident` naming the private copy and the class ID of
the class in use (a JSFX: its path in the private `Effects` directory), or the plugin is not listed. The project is
not saved again; REAPER's save prompt on quitting is answered No as always ([dialogs](#dialogs)).

A plugin that was not listed, or whose parameters were not all read cleanly, is INCOMPLETE, never PASS; a swept name
the plugin does not have is FAIL. An error in the listing of one plugin is that plugin's, not the learn row's.
Parameter names and display texts come from the plugin and are masked like any other text; a parameter with a path in
its name or display text is marked `masked` and is never `settable`. The listing reads nothing of REAPER's plugin
scan cache: names, class IDs and versions come from the plugin as REAPER loaded it, from `moduleinfo.json` and from
the configured `class`, as in any run.

## Listing classes

`run.ps1 -List classes` ([USAGE.md](USAGE.md#listing-classes)) is a round of the same run with one launch in it and
no learn: every guard, lock, the watchdog, the dialog handling, the time limit and the module check apply, the default
resource directory is listed before and after, and `-Only`, `-Tags`, `-Rerun`, `-NoNegative` and `-Repeat` are refused with
it, as are the options of a sweep. The plugins and their resources are installed as for a run. A plugin with neither
`moduleinfo.json` nor a configured `class` is let through the preflight for this listing only; a run and a parameter
listing still refuse it.

REAPER's plugin scan cache still never goes into results, logs or the repository. The listing does not open or read
`reaper-vstplugins64.ini` (the scan shield writes it exactly as for any run): it asks the REAPER it started, through
REAPER's own `EnumInstalledFX`, which is the list of every plugin installed on the machine. So the job names, by its
full path, the private binary of each plugin being listed (those of the configuration, or of `-ListPlugin`), and the
driver keeps only the entries whose file, slashes made backslashes and compared without regard to case, is one of
them, at most 256, and writes nothing about any other entry, not even how many there are. In PowerShell an entry that
is not the private copy of a plugin being listed (compared by file identity, as the module list is) is dropped as
well, so what reaches the result and the console are the classes of the plugins you listed, masked like any text.

Each kept entry is added on a track of its own, read (its name, `fx_ident` and parameter count) and deleted with its
track; the project is never saved. Entries are selected by the private binary, but each is added by the name REAPER
shows (`TrackFX_AddByName`), the way learning adds plugins, and a name is not a file: when REAPER shows that name for
another installed effect too (one of the machine, or another plugin file in the private plugins directory, such as an
older build another configuration left there), adding it could instantiate that effect, and its code would run. So
before adding anything the driver goes once through the whole list and counts how often each name occurs (compared
without regard to case), in memory only: nothing of that pass is written. A name REAPER shows for more than one
installed effect is not added: that class is not listed and its plugin is INCOMPLETE, saying so. Learning follows the
same rule ([above](#learning-the-plugin-blocks)). Otherwise no other entry has that name, and its `fx_ident` is still
checked: a class REAPER added from another file all the same is not listed, and its plugin is INCOMPLETE. Adding a
plugin runs its code in the REAPER process, as learning does: a third-party plugin being listed runs here as it would
in a learn launch. No other entry is selected, asked for or written: a plugin another configuration left in the
private plugins directory, or one of this configuration that `-ListPlugin` leaves out, is never asked for. A class is
listed only when it was added under the name it is listed as and its `fx_ident` names the private copy, and its plugin
is PASS only when the module list showed its binary loaded from the private copy and nowhere else. REAPER was seen to
leave a plugin of the private plugins directory out of its list, for reasons not known, so a configured plugin it did
not list is INCOMPLETE, never taken to have no class.

## No evidence is not a pass

- A render with no frames is `INCOMPLETE`, before every other criterion and with or without a tolerance: nothing was
  compared, and two empty files being bit-identical says nothing.
- A render whose data length is still the placeholder `0xFFFFFFFF` is unreadable, so `INCOMPLETE` in a comparison and on
  its own alike: the writer never came back to fill in the length, so the file is not finished, and what is in it says
  nothing about what is missing. REAPER's finished renders hold the real length.
- A `transport` state is judged on device samples, counted on an armed track of the tool's own, never on wall-clock
  time. A state whose numbers describe another state than the one asked for (the transport, the arm or the monitoring
  mode did not read back as asked, or the device ran less than the window) is `INCOMPLETE`, and so is an armed state
  whose feed played nothing in its window, a state of which the driver got no clean reading, and a row whose block probes or feed are not the tool's own copies (by
  `fx_ident`), whose probe is not first in the chain, or whose feed could not open its file or never ran although a
  state arms the track.
- A launch that had a tested binary to load and whose module list was never read makes the round `INCOMPLETE` through
  its module check, also when every row is `PASS` ([A launch nobody looked into](#a-launch-nobody-looked-into)).
- With no plugin binaries expected, the proof of which binaries were loaded is `Unseen`, not proven. A configuration
  needs at least one plugin (the schema refuses an empty `plugins`), but every one of them can be a JSFX shipped with
  the tool, and then there is no binary to prove: learning does not ask the module list at all, its facts say
  `modules: NoBinary`, and each JSFX is proven by its path in the private configuration directory (`fx_ident` and
  the saved block) instead.
- A parameter listing proves each plugin it lists, or that plugin is `INCOMPLETE`, never `PASS`: its learn entry did
  not pass, the driver stopped listing it with an error, the count of its parameters is missing, not a whole number
  or changed while it was read, a parameter has no name, an instance to sweep could not be added, is not the plugin
  learned (its name, its binary and class ID, or its JSFX path) or reports no parameter index, a swept value was not
  read back as a number from 0 to 1 with its display text, or a parameter's value is not from 0 to 1, its display
  text is missing or its name is not exact. With no plugin to list the `params` row is `INCOMPLETE` too.
- A render asked to have a tail whose master or any stem does not have exactly the frames asked for is `INCOMPLETE`:
  nothing shows that the tail was rendered.
- A residual that is only reported but could not be measured (no overlapping finite samples) is `INCOMPLETE`.
- A render that asks for a probe directory and gets fewer files than `min` (default 1) is `INCOMPLETE`, and so is one
  whose directory could not be looked at: replaced by a link or junction, more than 10000 entries, or a process of the
  round still running.
- A `transport` state that asks for shots and does not get each one is `INCOMPLETE`, with the reason per shot, and so
  is a row whose shots could not be collected: the capture service did not stop in time, the shot directory was
  replaced by a link or junction or is not there any more, or a process of the round is still running.

## The acceptance report

`report.ps1` reads the result file, its screenshots, and any requested baseline. It never starts REAPER or ends a
process, and it never reads or writes the default REAPER resource directory. It writes `-Out` and, with
`-UpdateBaseline`, the baseline directory
([USAGE.md](USAGE.md#acceptance-report)).

- `-Result`, `-Out`, and `-Baseline` use the default resource directory guard. The guard refuses paths in that
  directory and paths that point there (exit 64). It also checks the parent of `-Out`, where the report's temporary
  file is created. `-Out` requires a `.md` extension and must be outside the baseline. The output file and baseline
  root must be free of links and junctions. The baseline guard looks for a `.git` file or directory in the root
  and its ancestors, including on the resolved volume path. If it cannot prove the root is outside every working
  tree, it refuses the report.
- No local path is written to the report. Text of the result is shown with drive, UNC and POSIX paths replaced by
  `<path>`, line breaks, escape sequences and other control characters removed, and every line cut at 300 characters; the
  baseline keys are `<scenario id>/<file>`, never a path.
- The exit code never favours: it is the worst of the result's own verdict, every scenario of the report (one with no
  row is INCOMPLETE; so is any status that is not PASS, FAIL or INCOMPLETE, SKIPPED included) and a failed baseline
  update. A SKIPPED result exits 3 unless a check failed, which gives exit 1. A round whose checks are missing from
  the result or malformed, or that stopped, is INCOMPLETE too. An unreadable result or one that cannot be reduced
  gives exit 2. Screenshot changes leave the exit code unchanged.
- Image reads are limited to 64 MiB per file and refuse links anywhere under the result directory or baseline
  generation. The current shot must match the SHA-256 recorded in the result. Images with the same hash are
  unchanged. Decoding for pixel comparisons checks the PNG chunk CRCs and layout, zlib framing and exact inflated
  size, and accepts up to 50 million pixels of non-interlaced 8-bit RGB or RGBA.
- Only a PASS report can update the baseline. For other verdicts, the comparison is shown and the baseline root
  receives no writes, including the lock file. An exclusive lock covers the baseline update. The updater checks
  that the pointer still names the generation used for the comparison, writes and verifies the images in a staging
  directory, moves the directory into place, and replaces `current.txt` last. A failed update removes only its own
  staging or generation directory and gives exit 2.

## Scripts

Every script runs under `Set-StrictMode -Version Latest`. PowerShell variable names are case insensitive, so a loop
variable `$cfgDir` silently overwrites a parameter `$CfgDir`; a lint rule refuses variable names in one file that
differ only by case. Scripts and data files must not contain invisible control characters (a stray carriage
return inside a regex changes its meaning without showing in an editor or a diff). Only `src/Guard.psm1` and
`tests/SelfTest.psm1` mention `APPDATA`; this exemption and the one for `src/Host.psm1` go by the path from the
repository root, so another file of the same name has none. `.Keys` and `.Values` are never read as properties: on a dictionary with an entry named
`Keys` (a configuration key, a file name, a variable name) the property returns that entry, and a check that walks the
keys silently walks one value instead. The lint rule found exactly that in its own case scan: a script with a
variable `$keys` was not scanned at all. `.get_Keys()`, `.get_Values()` and `.GetEnumerator()` cannot be shadowed.
