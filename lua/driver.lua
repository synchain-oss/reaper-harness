-- SPDX-License-Identifier: MIT
--
-- The Lua driver of reaper-harness. The runner writes a job file (return { ... }) and passes its path in the
-- environment variable REAPER_HARNESS_JOB. The driver runs one step, writes "key=value" lines to job.result (last
-- line done=1) and quits REAPER. Errors are written as error=... before quitting; only the hang step never quits
-- (for the watchdog negative cases). Every wait yields to REAPER's message loop through a coroutine.
--   learn       open the learn project; add each plugin by name on its own track, unless REAPER shows that name for
--               another installed effect too (or take the one a state block already put there), set parameters by
--               name and read them back, save the project (the runner takes the plugin blocks from that file); for
--               a parameter listing, after the save, read every parameter of each instance and sweep the
--               parameters asked for on a fresh instance each, added by name under the same rule
--   classes     go through REAPER's installed-FX list and, for each entry whose file is the private binary of a
--               plugin being listed (and no other), add it once by its name on a track of its own and read it back,
--               unless REAPER shows that name for another installed effect too (run.ps1 -List classes)
--   device      open a project, read back the audio device block size and sample rate, the workrender setting and
--               every FX's reported latency; save a copy when asked (it shows the state each plugin holds)
--   savereopen  open a project, read its FX, then cycles times: save it as a new file, open that and read the FX again
--   instances   add and remove plugin instances many times; touch a mark file after the warm-up and at the end so
--               the runner can sample handle and memory counts there; a plugin whose name REAPER shows for
--               another installed effect too is an error before the first cycle, and nothing is added
--   transport   open a project, read it back like device, then take the tested track through a list of transport, arm
--               and monitoring states and count, per state, the blocks its FX chain is run with and what they carry
--   render      open a project, read the plugin reports once the plugins have stopped, render it, read them again
--   hang        never finishes (watchdog negative cases)
-- Extension steps: job.extensions lists Lua files; each returns a table of step name -> function(h), where h gives
-- the job and the helpers below. A step name that is already taken is an error (the runner checks the names in the
-- "-- harness-steps:" header of each file before REAPER starts; this is the second line of defence).

local job = dofile(os.getenv("REAPER_HARNESS_JOB"))
local lines = {}

local function clean(v)
    return (tostring(v):gsub("[%c]", " "))
end

local function put(key, value) lines[#lines + 1] = key .. "=" .. clean(value) end

local function flushResult()
    local part = job.result .. ".part"
    local f = assert(io.open(part, "w"))
    f:write(table.concat(lines, "\n"), "\ndone=1\n")
    f:close()
    os.remove(job.result)
    assert(os.rename(part, job.result))
end

local function touch(path)
    local f = assert(io.open(path, "w"))
    f:write("1")
    f:close()
end

local function wait(seconds)
    local untilTime = reaper.time_precise() + seconds
    while reaper.time_precise() < untilTime do coroutine.yield() end
end

local function device(attr)
    for _ = 1, 50 do
        local ok, value = reaper.GetAudioDeviceInfo(attr, "")
        if ok then return value end
        wait(0.1)
    end
    return "unavailable"
end

local function openAndWait(path)
    reaper.Main_openProject("noprompt:" .. path)
    wait(1.0) -- let the plugins instantiate before anything is read
end

local function named(track, fx, key)
    local ok, v = reaper.TrackFX_GetNamedConfigParm(track, fx, key)
    return ok and v or ""
end

local function config(name)
    local ok, v = reaper.get_config_var_string(name)
    return ok and v or "unavailable"
end

-- Plugin reports (src/Report.psm1): job.reports lists { path = the file the plugin writes, copy = prefix of the copies,
-- period = its write period in seconds }. readReports(k) takes reading k of every one: it reads the file now, then
-- after each turn of the message loop again, and takes the first content that differs (a write after this moment:
-- "changed"), or the same content once the loop has run four write periods ("quiet": a change before this moment would
-- have been written by then). The plugin's timer runs on this thread, so a turn counts at most 100 ms: a stalled main
-- thread stalls the timer too. 30 s of wall-clock time is only the limit ("stale"). With settled, a change does not end
-- the reading: only four quiet write periods do, so the plugin was not run in that time ("busy" when it never was
-- quiet). A turn where a file that was there is missing is skipped in both ways: the plugin is replacing it (docs/CONFIG.md
-- asks for a rename over it). check, when given, runs after every turn (the transport step's record check).
-- The copy goes to <copy><k>.json; the result says rep<j>_<k>=changed | quiet | missing | toolarge | stale | busy.
local REPORT_MAX = 65536
local function readCapped(path)
    local f = io.open(path, "rb")
    if not f then return nil, "missing" end
    local t = f:read(REPORT_MAX + 1) or ""
    f:close()
    if #t > REPORT_MAX then return nil, "toolarge" end
    return t, "ok"
end

local function readReports(k, settled, check)
    local reps = job.reports or {}
    local base, got, left, since, moved = {}, {}, #reps, {}, {}
    for j, r in ipairs(reps) do base[j] = { readCapped(r.path) }; since[j] = 0 end
    local loop, last = 0, reaper.time_precise()
    local deadline = last + 30
    while left > 0 and last < deadline do
        coroutine.yield()
        if check then check() end
        local now = reaper.time_precise()
        loop = loop + math.min(now - last, 0.1)
        last = now
        for j, r in ipairs(reps) do
            if not got[j] then
                local t, s = readCapped(r.path)
                if s == "missing" and base[j][2] == "ok" then
                    -- being replaced: neither a change nor quiet, read it again next turn
                elseif t ~= base[j][1] or s ~= base[j][2] then
                    if settled then base[j], since[j], moved[j] = { t, s }, loop, true else got[j] = { t, s, "changed" } end
                elseif loop - since[j] >= 4 * r.period then got[j] = { t, s, "quiet" } end
                if got[j] then left = left - 1 end
            end
        end
    end
    for j, r in ipairs(reps) do
        local g, status = got[j], moved[j] and "busy" or "stale"
        if g and g[2] ~= "ok" then status = g[2]
        elseif g then
            local f = assert(io.open(r.copy .. k .. ".json", "wb"))
            f:write(g[1])
            f:close()
            status = g[3]
        end
        put("rep" .. j .. "_" .. k, status)
    end
end

local function findParam(track, fx, name)
    for p = 0, reaper.TrackFX_GetNumParams(track, fx) - 1 do
        local _, pn = reaper.TrackFX_GetParamName(track, fx, p, "")
        if pn == name then return p end
    end
    return nil
end

local function paramText(track, fx, p)
    local _, txt = reaper.TrackFX_GetFormattedParamValue(track, fx, p, "")
    return txt
end

-- Every track and FX of the open project. reads: list of { t = track index, f = fx index, name = parameter name }
-- whose values are reported as <prefix>t<i>_fx<j>_param<k>=<normalized> and ..._display<k>=<text>.
local function putTracks(prefix, reads)
    local n = reaper.CountTracks(0)
    put(prefix .. "tracks", n)
    for t = 0, n - 1 do
        local track = reaper.GetTrack(0, t)
        local _, tname = reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "", false)
        local count = reaper.TrackFX_GetCount(track)
        put(prefix .. "t" .. t .. "_name", tname)
        put(prefix .. "t" .. t .. "_fx_count", count)
        for i = 0, count - 1 do
            local _, name = reaper.TrackFX_GetFXName(track, i, "")
            local p = prefix .. "t" .. t .. "_fx" .. i .. "_"
            put(p .. "name", name)
            put(p .. "pdc", named(track, i, "pdc"))
            put(p .. "chain_pdc_actual", named(track, i, "chain_pdc_actual"))
            put(p .. "bypassed", not reaper.TrackFX_GetEnabled(track, i))
            put(p .. "offline", reaper.TrackFX_GetOffline(track, i))
        end
    end
    for k, r in ipairs(reads or {}) do
        local track = reaper.GetTrack(0, r.t)
        local p = prefix .. "t" .. r.t .. "_fx" .. r.f .. "_"
        local idx = track and findParam(track, r.f, r.name) or nil
        if idx then
            put(p .. "param" .. k, string.format("%.9f", reaper.TrackFX_GetParamNormalized(track, r.f, idx)))
            put(p .. "display" .. k, paramText(track, r.f, idx))
        else
            put(p .. "param" .. k, "missing")
        end
    end
end

-- A text the driver reports as it is: no control character (put replaces those) and valid UTF-8
local function exact(text) return not text:find("%c") and utf8.len(text) ~= nil end

-- A parameter listing (run.ps1 -List params) of one learned instance, after the save: <key>lcount, then per parameter p
-- (0-based) <key>l<p>_name, _exact, _value (normalized), _display, _dexact and _ident (REAPER's identifier, when this
-- REAPER has TrackFX_GetParamIdent), then <key>lcount_end (the count once more: it may not change while it is read).
local function listParams(key, track, idx)
    local count = reaper.TrackFX_GetNumParams(track, idx)
    put(key .. "lcount", count)
    for p = 0, count - 1 do
        local q = key .. "l" .. p .. "_"
        local _, name = reaper.TrackFX_GetParamName(track, idx, p, "")
        put(q .. "name", name)
        put(q .. "exact", exact(name))
        put(q .. "value", string.format("%.9f", reaper.TrackFX_GetParamNormalized(track, idx, p)))
        local text = paramText(track, idx, p)
        put(q .. "display", text)
        put(q .. "dexact", exact(text))
        if reaper.TrackFX_GetParamIdent then
            local ok, id = reaper.TrackFX_GetParamIdent(track, idx, p)
            if ok then put(q .. "ident", id) end
        end
    end
    put(key .. "lcount_end", reaper.TrackFX_GetNumParams(track, idx))
end

-- A plugin under test is added by the name REAPER shows (TrackFX_AddByName), and a name is not a file: when REAPER
-- shows it for another installed effect too (one of the machine, or an older build another configuration left in the
-- private plugins directory), adding it could instantiate that effect, and its code would run. So each step that adds
-- one by name (learn and its sweeps, instances, classes) first counts how often REAPER shows each name, case aside,
-- once and before its first add: in memory only, the pass writes, adds and inserts nothing. A name counted more than
-- once is never added (sharedName). One not counted at all is added as before: REAPER was seen to leave a plugin of
-- the private plugins directory out of its list, and fx_ident shows which file was loaded. Not counted: the tool's
-- own JSFX the transport step adds by their path under the private Effects directory, and a state block, which
-- REAPER loads with the project, not by name.
local function countNames()
    local shown = {}
    local j = 0
    while true do
        local ok, name = reaper.EnumInstalledFX(j)
        if not ok then break end
        j = j + 1
        if type(name) == "string" then shown[name:lower()] = (shown[name:lower()] or 0) + 1 end
    end
    return shown
end

local function sharedName(shown, name) return (shown[name:lower()] or 0) > 1 end

-- Sweeps of entry e (e.sweep = { names, values }): per name s, a fresh instance on a track of its own at the end, so
-- every sweep starts from the defaults; <key>s<s>_idx, _name and _ident of that instance, _index of the first parameter
-- of that name (as findParam finds it) or missing, and per value v (1-based) the value set and read back as learn does:
-- _v<v>, _v<v>_display, _v<v>_dexact. The track is deleted again. With e.name shown for another effect too (shown:
-- the learn step's count) nothing is added: <key>s<s>_shared=1 and _idx=-1 for each name.
local function sweepParams(key, e, shown)
    if sharedName(shown, e.name) then
        for s in ipairs(e.sweep.names) do put(key .. "s" .. s .. "_shared", 1); put(key .. "s" .. s .. "_idx", -1) end
        return
    end
    for s, name in ipairs(e.sweep.names) do
        local q = key .. "s" .. s .. "_"
        reaper.InsertTrackAtIndex(reaper.CountTracks(0), false)
        local track = reaper.GetTrack(0, reaper.CountTracks(0) - 1)
        reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "list-sweep-" .. s, true)
        local idx = reaper.TrackFX_AddByName(track, e.name, false, -1)
        put(q .. "idx", idx)
        if idx >= 0 then
            local _, fxName = reaper.TrackFX_GetFXName(track, idx, "")
            put(q .. "name", fxName)
            put(q .. "ident", named(track, idx, "fx_ident"))
            local p = findParam(track, idx, name)
            if p then
                put(q .. "index", p)
                for v, value in ipairs(e.sweep.values) do
                    reaper.TrackFX_SetParamNormalized(track, idx, p, value)
                    put(q .. "v" .. v, string.format("%.9f", reaper.TrackFX_GetParamNormalized(track, idx, p)))
                    local text = paramText(track, idx, p)
                    put(q .. "v" .. v .. "_display", text)
                    put(q .. "v" .. v .. "_dexact", exact(text))
                end
            else
                put(q .. "index", "missing")
            end
        end
        reaper.DeleteTrack(track)
    end
end

local steps = {}

-- job.project: one track per entry, in order (named learn-<n>, or after the template track of its state), empty or
-- holding a state block; entry n is on track n whatever its name; job.fx: list of { name = the name to add
-- it by, preloaded = true when the track already holds it, params = { { name, value, display? } ... } }; job.saveAs.
-- An entry whose name REAPER shows for another installed effect too is not added (countNames): fx<n>_shared=1.
-- Reported per entry n (1-based): fx<n>_idx (-1 = REAPER could not add it, or the state block did not load),
-- fx<n>_name, fx<n>_ident, fx<n>_offline, fx<n>_nparams, and per parameter k:
-- fx<n>_p<k>=<normalized read back> or missing, fx<n>_p<k>_display=<text read back>; fx<n>_pdc once every
-- parameter is set (a latency can depend on them). An entry with list = true is listed after the save (listParams),
-- one with sweep is swept (sweepParams): the saved blocks are those of a plain learn. An error there is that entry's
-- fx<n>_lerror (listing) or fx<n>_serror (sweep, so one does not overwrite the other), not the step's. Quitting
-- then brings up the save prompt, which the runner answers No (on macOS nothing is asked, see quit).
function steps.learn()
    if job.project then
        openAndWait(job.project)
    else
        reaper.Main_OnCommand(40023, 0) -- File: New project
        wait(0.5)
    end
    local shown = countNames()
    local added = {}
    for n, e in ipairs(job.fx) do
        local track = reaper.GetTrack(0, n - 1)
        if not track then
            reaper.InsertTrackAtIndex(reaper.CountTracks(0), false)
            track = reaper.GetTrack(0, reaper.CountTracks(0) - 1)
            reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "learn-" .. n, true)
        end
        local idx
        local key = "fx" .. n .. "_"
        if e.preloaded then -- loaded with the project from its state block, not by name
            idx = (reaper.TrackFX_GetCount(track) == 1) and 0 or -1
        elseif sharedName(shown, e.name) then
            put(key .. "shared", 1)
            idx = -1
        else
            idx = reaper.TrackFX_AddByName(track, e.name, false, -1)
        end
        put(key .. "idx", idx)
        if idx >= 0 then
            local _, name = reaper.TrackFX_GetFXName(track, idx, "")
            put(key .. "name", name)
            put(key .. "ident", named(track, idx, "fx_ident"))
            added[n] = { track = track, idx = idx }
            put(key .. "offline", reaper.TrackFX_GetOffline(track, idx))
            put(key .. "nparams", reaper.TrackFX_GetNumParams(track, idx))
            for k, prm in ipairs(e.params or {}) do
                local p = findParam(track, idx, prm.name)
                if p then
                    reaper.TrackFX_SetParamNormalized(track, idx, p, prm.value)
                    put(key .. "p" .. k, string.format("%.9f", reaper.TrackFX_GetParamNormalized(track, idx, p)))
                    put(key .. "p" .. k .. "_display", paramText(track, idx, p))
                else
                    put(key .. "p" .. k, "missing")
                end
            end
        end
    end
    wait(1.0)
    for n, a in pairs(added) do put("fx" .. n .. "_pdc", named(a.track, a.idx, "pdc")) end
    reaper.Main_SaveProjectEx(0, job.saveAs, 0)
    wait(0.5)
    put("saved", reaper.file_exists(job.saveAs))
    for n, e in ipairs(job.fx) do
        if added[n] and e.list then
            local ok, err = pcall(listParams, "fx" .. n .. "_", added[n].track, added[n].idx)
            if not ok then put("fx" .. n .. "_lerror", err) end
        end
    end
    for n, e in ipairs(job.fx) do
        if added[n] and e.sweep then
            local ok, err = pcall(sweepParams, "fx" .. n .. "_", e, shown)
            if not ok then put("fx" .. n .. "_serror", err) end
        end
    end
end

-- job.binaries: the full paths of the private binaries (on macOS: bundles) of the plugins being listed; job.max: how many entries to read
-- at most. EnumInstalledFX(i) gives ok, name, ident (the plugin's file) and ends with ok false. An entry whose ident,
-- slashes made backslashes and compared without regard to case, is none of job.binaries is never added and nothing of
-- it is written, not even a count: it is the machine's, or a plugin another configuration left in the private
-- directory, whose code must not run here. Each kept entry k (1-based) gets c<k>_name and c<k>_ident; then
-- c<k>_shared when REAPER shows its name for another installed effect too (it is not added), else c<k>_idx (-1:
-- REAPER could not add it by that name); once added, c<k>_fxname, c<k>_fxident (fx_ident: file and class ID) and
-- c<k>_nparams, then it stays a moment (so the runner's module list sees it loaded) and is deleted with its track.
-- classes: how many were read; classes_capped when there were more than job.max.
function steps.classes()
    reaper.Main_OnCommand(40023, 0) -- File: New project
    wait(0.5)
    local function norm(path) return (path:gsub("/", "\\")):lower() end
    local listed = {}
    for _, path in ipairs(job.binaries) do listed[norm(path)] = true end
    -- Each kept entry is added by its name, so only when it is the one entry REAPER shows under that name
    local shown = countNames()
    local kept = 0
    local i = 0
    while true do
        local ok, name, ident = reaper.EnumInstalledFX(i)
        if not ok then break end
        i = i + 1
        if type(ident) == "string" and listed[norm(ident)] then
            if kept == job.max then
                put("classes_capped", 1)
                break
            end
            kept = kept + 1
            local q = "c" .. kept .. "_"
            put(q .. "name", name)
            put(q .. "ident", ident)
            if type(name) ~= "string" or shown[name:lower()] ~= 1 then
                put(q .. "shared", 1)
            else
                reaper.InsertTrackAtIndex(reaper.CountTracks(0), false)
                local track = reaper.GetTrack(0, reaper.CountTracks(0) - 1)
                local idx = reaper.TrackFX_AddByName(track, name, false, -1)
                put(q .. "idx", idx)
                if idx >= 0 then
                    local _, fxName = reaper.TrackFX_GetFXName(track, idx, "")
                    put(q .. "fxname", fxName)
                    put(q .. "fxident", named(track, idx, "fx_ident"))
                    put(q .. "nparams", reaper.TrackFX_GetNumParams(track, idx))
                    wait(0.5)
                    reaper.TrackFX_Delete(track, idx)
                end
                reaper.DeleteTrack(track)
            end
        end
    end
    put("classes", kept)
end

function steps.device()
    openAndWait(job.project)
    put("dev_bsize", device("BSIZE"))
    put("dev_srate", device("SRATE"))
    put("dev_mode", device("MODE"))
    put("project_srate", reaper.GetSetProjectInfo(0, "PROJECT_SRATE", 0, false))
    put("cfg_workrender", config("workrender"))
    put("cfg_runallonstop", config("runallonstop"))
    put("cfg_vstfullstate", config("vstfullstate"))
    putTracks("", job.reads)
    if job.saveAs then
        reaper.Main_SaveProjectEx(0, job.saveAs, 0)
        wait(0.5)
        put("saved", reaper.file_exists(job.saveAs))
    end
end

-- job.cycles (default 1): reports before_... once, then after<i>_... for each save and reopen.
function steps.savereopen()
    openAndWait(job.project)
    putTracks("before_", job.reads)
    for i = 1, (job.cycles or 1) do
        reaper.Main_SaveProjectEx(0, job.saveAs, 0)
        wait(0.5)
        openAndWait(job.saveAs)
        putTracks("after" .. i .. "_", job.reads)
    end
    put("saved", reaper.file_exists(job.saveAs))
end

-- job.names: plugin names to add on each cycle's track, in order; job.cycles, job.warmup, job.play, job.warmMark,
-- job.loopMark. A name REAPER shows for another installed effect too (countNames) is an error before the first cycle.
function steps.instances()
    openAndWait(job.project)
    local shown = countNames()
    for _, name in ipairs(job.names) do
        if sharedName(shown, name) then error(name .. " is shown by REAPER for another installed effect too, so it was not added", 0) end
    end
    local made = 0
    if job.warmup == 0 then -- no warm-up cycles: the first sample is taken before the first cycle
        touch(job.warmMark)
        wait(0.8)
    end
    for i = 1, job.cycles do
        reaper.InsertTrackAtIndex(reaper.CountTracks(0), false)
        local track = reaper.GetTrack(0, reaper.CountTracks(0) - 1)
        for k, name in ipairs(job.names) do
            local idx = reaper.TrackFX_AddByName(track, name, false, -1)
            if idx ~= k - 1 then error("cycle " .. i .. ": adding " .. name .. " returned " .. tostring(idx) .. ", expected " .. (k - 1)) end
        end
        if job.play then
            reaper.OnPlayButton()
            wait(0.25)
            reaper.OnStopButton()
        else
            wait(0.1)
        end
        reaper.DeleteTrack(track)
        made = made + 1
        if i == job.warmup then
            touch(job.warmMark)
            wait(0.8)
        end
    end
    put("cycles_done", made)
    put("tracks_left", reaper.CountTracks(0))
    touch(job.loopMark)
    wait(0.8)
end

-- job.track: index of the tested track; job.probe, job.feed: the names to add the block probe and the feed JSFX by
-- (no feed without job.feed); job.feedMode: the feed's Channels parameter; job.settle: device samples to let pass after
-- each change of state (default: REAPER's "run FX after stopping" time plus half a second); job.sr; job.recordDir;
-- job.states: list of { name, transport = "stop" | "play" | "pause", arm = 0 | 1, monitor = 0 | 1 | 2, samples }.
-- After the readback a clock track goes at the end (armed, recording disabled, no input, monitoring off, no master
-- send) with a block probe in gmem slot 0; a block probe goes first in the chain of the tested track (slot 1) and the
-- feed into its input chain (slot 2). Settling and windows are counted in clock samples, not in wall-clock time.
-- They write their counts one at a time on the audio thread, with value 10 of the slot, a generation, odd meanwhile: a
-- reading counts only if that was even and the same before and after it, so no half-written block is taken as evidence.
-- This step never records: no record action is called anywhere in this file, every wait checks the transport for the
-- record bit, both tracks have recording disabled and the record path is the work directory.
-- Reported per state n: st<n>_settled, st<n>_clock and _clock_samples (device blocks and samples of the window),
-- _blocks, _samples, _silent, _signal, _left, _right, _equal (the tested chain), _fed and _fed_samples (blocks and
-- frames the feed played), _playstate, _arm, _monitor and _monitoring (read back at the end of the window). A state
-- without a clean reading has no _clock up to _fed_samples, which makes it a state that was not observed. A state with
-- windows (fx, count) opens and closes that FX's floating window count times in its window: _win_open, _win_closed;
-- with windows.hold (ms) each stays open that long, and _win_held is the shortest hold of the windows that opened.
-- With windows.capture, per shot k: _shot<k> (done, err, late, gone or none), _shot<k>_held (the hold time at its
-- request, ms) and _shot<k>_wall (the wall-clock time from when the window was first seen shown to its request, ms).
-- With job.reports, reading 2n-1 of every plugin report is taken after the settle time and 2n after the window.
function steps.transport()
    openAndWait(job.project)
    put("dev_bsize", device("BSIZE"))
    put("dev_srate", device("SRATE"))
    put("dev_mode", device("MODE"))
    put("cfg_workrender", config("workrender"))
    put("cfg_runallonstop", config("runallonstop"))
    put("cfg_vstfullstate", config("vstfullstate"))
    local after = config("runafterstop")
    put("cfg_runafterstop", after)
    putTracks("", job.reads)
    local setOk = reaper.GetSetProjectInfo_String(0, "RECORD_PATH", job.recordDir, true)
    local _, path = reaper.GetSetProjectInfo_String(0, "RECORD_PATH", "", false)
    local pathOk = setOk and path == job.recordDir
    put("record_path", pathOk and "ok" or "failed")
    -- Fail closed: without the record path in the work directory nothing is armed and the transport is never touched
    if not pathOk then error("the record path of the project could not be set to the work directory; nothing was armed") end
    local tested = reaper.GetTrack(0, job.track)
    if not tested then error("the project has no track " .. tostring(job.track)) end
    reaper.InsertTrackAtIndex(reaper.CountTracks(0), false)
    local clock = reaper.GetTrack(0, reaper.CountTracks(0) - 1)
    reaper.GetSetMediaTrackInfo_String(clock, "P_NAME", "harness-clock", true)
    for _, kv in ipairs({ { "I_RECINPUT", -1 }, { "I_RECMODE", 2 }, { "I_RECMON", 0 }, { "B_MAINSEND", 0 }, { "I_RECARM", 1 } }) do
        reaper.SetMediaTrackInfo_Value(clock, kv[1], kv[2])
    end
    reaper.SetMediaTrackInfo_Value(tested, "I_RECINPUT", -1)
    reaper.SetMediaTrackInfo_Value(tested, "I_RECMODE", 2)
    -- The tool's own JSFX, added by their path under the private Effects directory: no name count (see countNames)
    local cfx = reaper.TrackFX_AddByName(clock, job.probe, false, -1000)
    local pfx = reaper.TrackFX_AddByName(tested, job.probe, false, -1000)
    put("clock_ident", cfx >= 0 and named(clock, cfx, "fx_ident") or "")
    put("probe_idx", pfx)
    put("probe_ident", pfx >= 0 and named(tested, pfx, "fx_ident") or "")
    put("probe_fx_count", reaper.TrackFX_GetCount(tested))
    local ffx = 0
    if job.feed then
        ffx = reaper.TrackFX_AddByName(tested, job.feed, true, -1)
        if ffx >= 0 and ffx < 0x1000000 then ffx = ffx + 0x1000000 end -- the input chain is addressed from 0x1000000
        put("feed_ident", ffx >= 0 and named(tested, ffx, "fx_ident") or "")
    end
    if cfx < 0 or pfx < 0 or ffx < 0 then error("the block probes or the feed could not be added") end
    reaper.TrackFX_SetParam(clock, cfx, 0, 0)
    reaper.TrackFX_SetParam(tested, pfx, 0, 1)
    if job.feed then
        reaper.TrackFX_SetParam(tested, ffx, 0, 2)
        reaper.TrackFX_SetParam(tested, ffx, 1, job.feedMode)
    end
    reaper.gmem_attach("ReaperHarness")
    local CLOCK, TESTED, FEED = 0, 16, 32
    for i = 0, 47 do reaper.gmem_write(i, 0) end
    reaper.gmem_write(FEED + 11, -2) -- the feed writes its file_open result here when it first runs
    local function int(x) return math.floor(x + 0.5) end
    local function noRecord()
        if reaper.GetPlayState() & 4 ~= 0 then
            reaper.OnStopButton()
            error("the transport showed the record state; stopped")
        end
    end
    local function waitSamples(n)
        local start = reaper.gmem_read(CLOCK + 1)
        local deadline = reaper.time_precise() + 3 * n / job.sr + 10
        while reaper.gmem_read(CLOCK + 1) - start < n do
            noRecord()
            if reaper.time_precise() > deadline then
                error("the device clock stopped: " .. int(reaper.gmem_read(CLOCK + 1) - start) .. " of " .. n .. " samples")
            end
            coroutine.yield()
        end
        noRecord()
        return reaper.gmem_read(CLOCK + 1) - start
    end
    local SNAP_TRIES = 1000 -- bounded: this spins on the main thread
    local function snap(base)
        for _ = 1, SNAP_TRIES do
            local g = reaper.gmem_read(base + 10)
            if g % 2 == 0 then
                local v = {}
                for i = 0, 15 do v[i] = reaper.gmem_read(base + i) end
                if reaper.gmem_read(base + 10) == g then return v end
            end
        end
    end
    local function transport(want)
        local ps = reaper.GetPlayState()
        if want == "stop" then
            if ps ~= 0 then reaper.OnStopButton() end
        elseif want == "play" then
            if ps & 1 == 0 or ps & 2 ~= 0 then reaper.OnPlayButton() end
        elseif want == "pause" then
            if ps & 2 == 0 then reaper.OnPauseButton() end
        end
    end
    -- Yields until done() is true; false after 10 s of wall-clock time (a limit only)
    local function until10(done)
        local limit = reaper.time_precise() + 10
        while not done() do
            noRecord()
            if reaper.time_precise() > limit then return false end
            coroutine.yield()
        end
        return true
    end
    -- Shots of a held window (src/Capture.psm1 answers them): w.capture lists { at = ms of the hold, req, done, err }.
    -- In the first window of the state that opened, when the hold time reaches the next offset (never later than
    -- w.hold) the driver writes that request and keeps turning the message loop, the window open, until the harness
    -- has written the done or the err file, at most 10 s of wall-clock time (a limit only); only then comes the next.
    -- got[k]: done, err, late (no answer in time) or gone (the window went away first); none for a shot never asked
    -- for (the window did not open, or the request could not be written). at[k]: the hold time at the request in ms;
    -- wall[k]: the wall-clock time from when the window was first seen shown to the request, in ms. shoot returns
    -- whether a shot is pending or still to come.
    local function exists(path)
        local f = io.open(path, "rb")
        if f then f:close() return true end
        return false
    end
    local function shoot(cap, ms, w)
        local s = cap.list[cap.k]
        if not s then return false end
        if cap.since then
            if exists(s.done) then cap.got[cap.k] = "done"
            elseif exists(s.err) then cap.got[cap.k] = "err"
            elseif reaper.time_precise() - cap.since > 10 then cap.got[cap.k] = "late"
            else return true end
            cap.k, cap.since = cap.k + 1, nil
            return cap.list[cap.k] ~= nil
        end
        if ms >= math.min(s.at, w.hold) then
            local f = io.open(s.req, "w")
            if not f then cap.k = cap.k + 1 return cap.list[cap.k] ~= nil end
            f:write("1")
            f:close()
            local now = reaper.time_precise()
            cap.at[cap.k], cap.wall[cap.k], cap.since = int(ms), int((now - cap.seen) * 1000), now
        end
        return true
    end
    -- Opens and closes the floating window of FX w.fx of the tested track w.count times; each step is checked with
    -- TrackFX_GetFloatingWindow, and the editor gets ten turns of the message loop in between (a web view, for one,
    -- builds itself asynchronously). With w.hold (ms) a window stays open for ten turns and at least that much time of
    -- the message loop: wall-clock time, but a turn counts at most 100 ms as in readReports (a stalled main thread
    -- stalls the editor too). A window gone on its own ends its hold at once. The third result is the shortest hold of
    -- the windows that opened, in ms (0 when none did). With w.capture the hold also runs on while a shot is pending
    -- or still to come (shoot); the fourth result is what became of the shots, nil when no window opened.
    local function windows(w)
        local opened, closed, held, cap = 0, 0, nil, nil
        local function shown() return reaper.TrackFX_GetFloatingWindow(tested, w.fx) ~= nil end
        for _ = 1, w.count do
            reaper.TrackFX_Show(tested, w.fx, 3)
            if until10(shown) then
                opened = opened + 1
                if w.hold then
                    local shots = (opened == 1 and w.capture) and { list = w.capture, k = 1, at = {}, wall = {}, got = {}, seen = reaper.time_precise() } or nil
                    local more = shots ~= nil
                    local turns, loop, last = 0, 0, reaper.time_precise()
                    while (turns < 10 or loop * 1000 < w.hold or more) and shown() do
                        if shots then more = shoot(shots, loop * 1000, w) end
                        coroutine.yield()
                        noRecord()
                        turns = turns + 1
                        local now = reaper.time_precise()
                        loop = loop + math.min(now - last, 0.1)
                        last = now
                    end
                    held = math.min(held or math.huge, loop * 1000)
                    if shots then
                        -- The window went away first: a pending shot whose answer is there already counts as
                        -- answered; what is still pending or still to come is gone
                        if shots.since then shoot(shots, 0, w) end
                        for k = shots.k, #shots.list do shots.got[k] = "gone" end
                        cap = shots
                    end
                else
                    for _ = 1, 10 do coroutine.yield() noRecord() end
                end
                reaper.TrackFX_Show(tested, w.fx, 2)
                if until10(function() return not shown() end) then closed = closed + 1 end
            end
            coroutine.yield()
            noRecord()
        end
        reaper.TrackFX_Show(tested, w.fx, 2)
        return opened, closed, held or 0, cap
    end
    local settle = job.settle or int(((tonumber(after) or 4000) + 500) * job.sr / 1000)
    put("settle", settle)
    local done = 0
    for n, st in ipairs(job.states) do
        reaper.SetMediaTrackInfo_Value(tested, "I_RECARM", st.arm)
        reaper.SetMediaTrackInfo_Value(tested, "I_RECMON", st.monitor)
        transport(st.transport)
        local p = "st" .. n .. "_"
        put(p .. "settled", int(waitSamples(settle)))
        readReports(2 * n - 1, false, noRecord)
        local c0, t0, f0 = snap(CLOCK), snap(TESTED), snap(FEED)
        local w0 = reaper.gmem_read(CLOCK + 1)
        if st.windows then
            local o, c, h, cap = windows(st.windows)
            put(p .. "win_open", o)
            put(p .. "win_closed", c)
            if st.windows.hold then put(p .. "win_held", int(h)) end
            for k in ipairs(st.windows.capture or {}) do
                put(p .. "shot" .. k, cap and cap.got[k] or "none")
                if cap and cap.at[k] then put(p .. "shot" .. k .. "_held", cap.at[k]) end
                if cap and cap.wall[k] then put(p .. "shot" .. k .. "_wall", cap.wall[k]) end
            end
        end
        local ran = reaper.gmem_read(CLOCK + 1) - w0
        if ran < st.samples then waitSamples(st.samples - ran) end
        local c1, t1, f1 = snap(CLOCK), snap(TESTED), snap(FEED)
        if c0 and t0 and f0 and c1 and t1 and f1 then
            put(p .. "clock", int(c1[0] - c0[0]))
            put(p .. "clock_samples", int(c1[1] - c0[1]))
            for i, key in ipairs({ "blocks", "samples", "silent", "signal", "left", "right", "equal" }) do put(p .. key, int(t1[i - 1] - t0[i - 1])) end
            put(p .. "fed", int(f1[0] - f0[0]))
            put(p .. "fed_samples", int(f1[1] - f0[1]))
        end
        put(p .. "playstate", reaper.GetPlayState())
        put(p .. "arm", int(reaper.GetMediaTrackInfo_Value(tested, "I_RECARM")))
        put(p .. "monitor", int(reaper.GetMediaTrackInfo_Value(tested, "I_RECMON")))
        put(p .. "monitoring", int(reaper.GetMediaTrackInfo_Value(tested, "B_RECMON_IN_EFFECT")))
        readReports(2 * n, false, noRecord)
        done = n
    end
    reaper.OnStopButton()
    reaper.SetMediaTrackInfo_Value(tested, "I_RECARM", 0)
    reaper.SetMediaTrackInfo_Value(clock, "I_RECARM", 0)
    put("states_done", done)
    put("feed_handle", int(reaper.gmem_read(FEED + 11)))
    put("feed_channels", int(reaper.gmem_read(FEED + 12)))
    put("feed_rate", int(reaper.gmem_read(FEED + 13)))
end

-- render (a render scenario that judges plugin reports): opens the project, waits out run FX after stopping, takes
-- reading 1 once every report has stayed the same for four write periods (the plugin was not run in that time), renders
-- with the project's own settings (File: Render project, using the most recent render settings, auto-close render
-- dialog: 42230; measured on REAPER 7.82, the call returns when the file is written and no deferred script runs while it
-- renders) and takes reading 2. With Run FX when stopped off nothing else runs the plugin in between (docs/CONFIG.md).
-- Its waits do not look for the record bit: this step arms no track and never starts the transport.
function steps.render()
    openAndWait(job.project)
    put("dev_bsize", device("BSIZE"))
    put("dev_srate", device("SRATE"))
    put("cfg_workrender", config("workrender"))
    put("cfg_runallonstop", config("runallonstop"))
    put("cfg_vstfullstate", config("vstfullstate"))
    wait(((tonumber(config("runafterstop")) or 4000) + 500) / 1000)
    readReports(1, true)
    reaper.Main_OnCommand(42230, 0)
    readReports(2)
end

function steps.hang()
    while true do wait(0.5) end
end

local builtin = {}
for name in pairs(steps) do builtin[name] = true end

local function loadExtensions()
    local helpers = { job = job, put = put, wait = wait, touch = touch, device = device, openAndWait = openAndWait, putTracks = putTracks, findParam = findParam, paramText = paramText }
    for _, path in ipairs(job.extensions or {}) do
        local chunk = assert(loadfile(path))
        local added = chunk()
        if type(added) ~= "table" then error("extension " .. path .. " did not return a table of steps") end
        for name, fn in pairs(added) do
            if builtin[name] or steps[name] then error("extension step '" .. tostring(name) .. "' is already defined") end
            if type(fn) ~= "function" then error("extension step '" .. tostring(name) .. "' is not a function") end
            steps[name] = function() return fn(helpers) end
        end
    end
end

local function run()
    loadExtensions()
    local step = steps[job.step]
    if not step then error("no such step: " .. tostring(job.step)) end
    step()
end

-- File: Quit REAPER. A modified project brings up the save prompt, and on Windows the runner answers No. On macOS nobody
-- does: there job.harnessBlank is an empty project, opened first without a question, so that nothing is left to be saved. The
-- plugins of the project before get a moment to go away, but only the coroutine can wait.
local function quit(canWait)
    if job.harnessBlank then
        reaper.Main_openProject("noprompt:" .. job.harnessBlank)
        if canWait then wait(1.0) end
    end
    reaper.Main_OnCommand(40004, 0)
end

local co = coroutine.create(function()
    local ok, err = pcall(run)
    if not ok then put("error", tostring(err)) end
    flushResult()
    quit(true)
end)

local function pump()
    local ok, err = coroutine.resume(co)
    if not ok then
        put("error", "driver: " .. tostring(err))
        pcall(flushResult)
        quit(false)
    elseif coroutine.status(co) ~= "dead" then
        reaper.defer(pump)
    end
end

pump()
