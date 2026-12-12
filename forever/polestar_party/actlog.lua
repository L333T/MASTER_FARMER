-- ============================================================================
-- Master Farmer - Polestar Questing
-- actlog.lua - the one debug log (0.1.48), written for Claude to read
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Folder: Polestar_Questing
-- ============================================================================
-- 0.1.48 (user: "replace the logic for logging game play and errors, using an intelligent method that will
-- give Claude better information for implementing logic changes; remove all other logging logic and GUI
-- elements and replace with a GUI option named 'Debug Logging'").
--
-- ONE SWITCH. "Debug Logging" (mfz_debug_logging, Settings tab). Off: nothing is written to disk; a Lua error is
-- still reported once to the console (core.log_error). On: one session file,
--     scripts_log/mfz_debug/session_<date>_<time>.jsonl
-- plus a summary written when the session ends (Stop / unload):
--     scripts_log/mfz_debug/session_<date>_<time>_summary.json
-- The old Action Log / Verbose boxes, the flight recorder (flightrec.lua) and the spell sequence file
-- (Record Spell Sequence) are gone; what they recorded now feeds the layers below.
--
-- THREE LAYERS, so a log answers "what happened, why, and what led up to it" without a flood:
--   1. EVENTS (written): decisions and outcomes - goals, walks, fights, loot, vendor, rest, deaths, warnings.
--      {"n":42,"t":812.31,"ts":"09:14:02","cat":"quest","ev":"goal","msg":"...","d":{...}}
--   2. DETAIL (memory only): the fine trail - code stages, per-tick beats, debug gate lines (why it did not eat,
--      who owns the walk), each native call sent (cast, AXIOM move, loot, turn ...), rotation decisions (each spell
--      tried and why it failed). Kept in a ring of DETAIL_N entries; written only as the "before" list of an
--      INCIDENT, so the seconds before a problem are always there in full and quiet minutes cost nothing.
--   3. STATE (on change): the bot's context (position, map, step, goal, status, target, hp/mana, combat) sampled
--      every STATE_GAP s and written only when a key changed (with the changed keys named), at least every
--      HEARTBEAT s. Settings are snapshotted in the header and every change is written (setting/changed).
--
-- INCIDENTS: a Lua error, a warning, and any event whose ev / cat means trouble (stuck, walk_failed, stall, died,
-- gave_up, timeout, refused, error ...) or a user mark. Each is written as ev "incident" with kind, the context
-- snapshot, the last stages and the detail ring since the previous incident. The session summary lists every
-- incident with its line number, the distinct errors with counts, events per category, and seconds per status
-- text - read the summary first, then jump to the incident lines.
--
-- COST: lines are buffered and written at most every FLUSH_GAP s (an incident flushes at once), identical events
-- in a row collapse into one "repeated" count, each category is rate limited. Nothing here throws: a failed write
-- turns the file off for the session.
-- ============================================================================

local actlog = {}

local FOLDER = "mfz_debug"
local SCHEMA = 2
local MAX_LINES = 8000          -- lines per file, then _part2 ...
local FLUSH_GAP = 2.0
local STATE_GAP = 5.0           -- context sampled this often
local HEARTBEAT = 60.0          -- a state line at least this often while running
local SETTINGS_GAP = 5.0        -- settings compared this often
local DUP_WINDOW = 2.0
local RATE_PER_S = 25
local DETAIL_N = 160            -- detail ring size
local BEFORE_N = 60             -- detail entries written with one incident
local INCIDENT_GAP = 20.0       -- the same incident key is dumped in full at most this often
local INCIDENTS_KEPT = 200      -- incident index in the summary
local MAX_DEPTH, MAX_ITEMS, MAX_STR = 4, 40, 400
local STAGES = 48

actlog.FOLDER, actlog.DETAIL_N, actlog.BEFORE_N = FOLDER, DETAIL_N, BEFORE_N

-- ev / cat words that make an event an incident
local TROUBLE_EV = {
    stuck = true, walk_failed = true, failed = true, fail = true, died = true, death = true, dead = true,
    gave_up = true, giveup = true, timeout = true, timed_out = true, refused = true, error = true, warn = true,
    stall = true, stalled = true, blocked = true, abort = true, aborted = true, unreachable = true, lua_error = true,
}
local TROUBLE_CAT = { error = true, stall = true, death = true, user = true }

local state

local function fresh()
    return {
        opened = false, disabled = false, path = nil, base = nil, part = 1, lines = 0,
        seq = 0, buf = {}, buf_n = 0, last_flush = -1e9,
        dup = nil, rate = {}, counts = {}, errors = 0, warns = 0, marks = 0,
        seen_err = {}, seen_err_n = 0, err_list = {},
        stage_ring = {}, stage_n = 0, stage_head = 0,
        detail = {}, detail_head = 0, detail_n = 0, detail_seq = 0, detail_dumped = 0,
        incidents = {}, incident_n = 0, incident_last = {},
        ctx_fn = nil, env_fn = nil, env_pending = false, extra_fn = nil,
        meta = {}, started_t = nil, stopped = false,
        last_state_t = -1e9, last_state_written = -1e9, last_ctx = nil,
        settings = nil, last_settings_t = -1e9,
        status_t = nil, status_text = nil, status_secs = {},
        console_seen = {},
    }
end
state = fresh()

-- ----------------------------------------------------------------------------
-- helpers (nothing here may throw)
-- ----------------------------------------------------------------------------
local function now_s()
    local ok, t = pcall(function() return core.time() end)
    if ok and type(t) == "number" then return t end
    return 0
end

local function wall()
    local ok, t = pcall(function() return core.get_local_time() end)
    if ok and type(t) == "table" then
        return string.format("%02d:%02d:%02d", tonumber(t.hour) or 0, tonumber(t.minute) or 0, tonumber(t.second) or 0),
            string.format("%04d-%02d-%02d", tonumber(t.year) or 0, tonumber(t.month) or 0, tonumber(t.day) or 0)
    end
    return "??:??:??", "????-??-??"
end

--- Text without WoW escape codes (colours, textures, links).
local function clean(s)
    if type(s) ~= "string" then return s end
    s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|cn[%w_]+:", "")
    s = s:gsub("|r", ""):gsub("|T.-|t", ""):gsub("|A.-|a", ""):gsub("|H.-|h", ""):gsub("|h", "")
    return s
end

local ESC = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function jstr(s)
    s = clean(tostring(s))
    if #s > MAX_STR then s = s:sub(1, MAX_STR) .. "..." end
    s = s:gsub('[%c"\\]', function(c) return ESC[c] or string.format("\\u%04x", c:byte()) end)
    return '"' .. s .. '"'
end

local function jnum(n)
    if n ~= n or n == math.huge or n == -math.huge then return "null" end
    if n == math.floor(n) and math.abs(n) < 1e15 then return string.format("%d", n) end
    local s = string.format("%.3f", n)
    s = s:gsub("0+$", ""):gsub("%.$", "")
    return s
end

local encode
encode = function(v, depth)
    local t = type(v)
    if t == "string" then return jstr(v) end
    if t == "number" then return jnum(v) end
    if t == "boolean" then return v and "true" or "false" end
    if t == "nil" then return "null" end
    if t == "table" then
        if depth >= MAX_DEPTH then return '"<depth>"' end
        local n = #v
        local out, count = {}, 0
        if n > 0 then
            for i = 1, math.min(n, MAX_ITEMS) do out[#out + 1] = encode(v[i], depth + 1) end
            if n > MAX_ITEMS then out[#out + 1] = jstr("<+" .. (n - MAX_ITEMS) .. " more>") end
            return "[" .. table.concat(out, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do
            if type(k) == "string" or type(k) == "number" then keys[#keys + 1] = tostring(k) end
        end
        table.sort(keys)
        for _, k in ipairs(keys) do
            count = count + 1
            if count > MAX_ITEMS then out[#out + 1] = jstr("_more") .. ":true" break end
            local val = v[k]
            if val == nil then val = v[tonumber(k)] end
            if type(val) ~= "function" and type(val) ~= "userdata" and type(val) ~= "thread" then
                out[#out + 1] = jstr(k) .. ":" .. encode(val, depth + 1)
            end
        end
        return "{" .. table.concat(out, ",") .. "}"
    end
    return jstr("<" .. t .. ">")
end
actlog.encode = function(v) return encode(v, 0) end

-- ----------------------------------------------------------------------------
-- the switch
-- ----------------------------------------------------------------------------
local function gui_flag(id, default)
    local g = package.loaded["gui"]
    if type(g) == "table" and type(g.is_on) == "function" then
        local ok, v = pcall(g.is_on, id)
        if ok and v ~= nil then return v == true end
    end
    return default
end

--- Debug Logging is ticked (and the file has not failed). Off until the GUI says otherwise.
function actlog.enabled() return not state.disabled and gui_flag("debug_logging", false) end
--- Kept for call sites that gate debug detail: the same switch.
function actlog.verbose() return actlog.enabled() end

-- ----------------------------------------------------------------------------
-- file
-- ----------------------------------------------------------------------------
local function open()
    if state.opened then return state.path ~= nil end
    state.opened = true
    if type(core) ~= "table" or type(core.write_log_file) ~= "function" or type(core.create_log_file) ~= "function" then
        state.disabled = true
        return false
    end
    pcall(function() core.create_log_folder(FOLDER) end)
    local ts, date = wall()
    state.base = FOLDER .. "/session_" .. (date .. "_" .. ts):gsub(":", "-")
    state.path = state.base .. ".jsonl"
    local ok = pcall(core.create_log_file, state.path)
    if not ok then state.disabled, state.path = true, nil return false end
    return true
end

local function write_raw(path, text)
    if state.disabled or not text or text == "" or not path then return false end
    local ok = pcall(core.write_log_file, path, text)
    if not ok then state.disabled = true end
    return ok
end

local function roll_over()
    state.part = state.part + 1
    local nxt = state.base .. "_part" .. state.part .. ".jsonl"
    if not pcall(core.create_log_file, nxt) then return false end
    write_raw(state.path, encode({ n = state.seq, cat = "log", ev = "continues", d = { file = nxt } }, 0) .. "\n")
    state.path, state.lines = nxt, 0
    return true
end

local function flush(force)
    if state.buf_n == 0 or not state.path then return end
    local t = now_s()
    if not force and (t - state.last_flush) < FLUSH_GAP and t >= state.last_flush then return end
    state.last_flush = t
    local body = table.concat(state.buf, "\n", 1, state.buf_n) .. "\n"
    state.buf, state.buf_n = {}, 0
    write_raw(state.path, body)
end
actlog.flush = flush

local function push(line)
    if state.disabled or not state.path then return end
    if state.lines >= MAX_LINES then
        flush(true)
        if not roll_over() then return end
    end
    state.lines = state.lines + 1
    state.buf_n = state.buf_n + 1
    state.buf[state.buf_n] = line
end

-- ----------------------------------------------------------------------------
-- detail ring (layer 2)
-- ----------------------------------------------------------------------------
local function detail_push(kind, text)
    if not actlog.enabled() then return end
    state.detail_seq = state.detail_seq + 1
    state.detail_head = (state.detail_head % DETAIL_N) + 1
    state.detail[state.detail_head] = { state.detail_seq, tonumber(string.format("%.2f", now_s())), kind, text }
    if state.detail_n < DETAIL_N then state.detail_n = state.detail_n + 1 end
end

--- Detail entries since the previous incident dump (newest last), at most BEFORE_N.
local function detail_since_dump()
    local out = {}
    local n = math.min(state.detail_n, BEFORE_N)
    for i = n, 1, -1 do
        local idx = ((state.detail_head - i) % DETAIL_N) + 1
        local e = state.detail[idx]
        if e and e[1] > state.detail_dumped then
            out[#out + 1] = string.format("%.2f %s %s", e[2], tostring(e[3]), tostring(e[4] or ""))
        end
    end
    state.detail_dumped = state.detail_seq
    return out
end

--- A fine trail line: kept in memory, written with the next incident.
function actlog.detail(kind, text)
    if state.disabled then return end
    pcall(detail_push, tostring(kind or "detail"), text ~= nil and tostring(text) or nil)
end

--- 0.2.69 / 0.1.87: when each kind of native call was last sent (core.time s), kept whether the log is on or off.
local last_call = {}

--- Seconds since the newest call of any of `kinds` (a list of note kinds), or nil when none was sent.
function actlog.since(kinds)
    local newest = nil
    for _, k in ipairs(type(kinds) == "table" and kinds or { kinds }) do
        local t = last_call[tostring(k)]
        if t and (newest == nil or t > newest) then newest = t end
    end
    if newest == nil then return nil end
    local d = now_s() - newest
    return d >= 0 and d or 0
end

--- A native call the product sent (cast, AXIOM move, loot, key ...): a detail entry.
function actlog.note(kind, detail)
    last_call[tostring(kind)] = now_s()
    if state.disabled then return end
    pcall(detail_push, "call", tostring(kind) .. (detail ~= nil and (" " .. tostring(detail)) or ""))
end

-- ----------------------------------------------------------------------------
-- stages (errors carry the last ones)
-- ----------------------------------------------------------------------------
function actlog.stage(tag)
    state.stage_head = (state.stage_head % STAGES) + 1
    state.stage_ring[state.stage_head] = tag
    if state.stage_n < STAGES then state.stage_n = state.stage_n + 1 end
end

local function recent_stages(max)
    local out = {}
    local n = math.min(state.stage_n, max or STAGES)
    for i = 1, n do
        local idx = ((state.stage_head - i) % STAGES) + 1
        out[#out + 1] = state.stage_ring[idx]
    end
    return out
end

-- ----------------------------------------------------------------------------
-- events (layer 1)
-- ----------------------------------------------------------------------------
local function emit_line(cat, ev, msg, d, extra)
    state.seq = state.seq + 1
    local ts = wall()
    local head = string.format('{"n":%d,"t":%s,"ts":%s,"cat":%s,"ev":%s', state.seq,
        jnum(tonumber(string.format("%.2f", now_s())) or 0), jstr(ts), jstr(cat), jstr(ev))
    if msg ~= nil then head = head .. ',"msg":' .. jstr(tostring(msg)) end
    if d ~= nil then head = head .. ',"d":' .. encode(d, 1) end
    if extra then
        local keys = {}
        for k in pairs(extra) do keys[#keys + 1] = k end
        table.sort(keys)
        for _, k in ipairs(keys) do head = head .. "," .. jstr(k) .. ":" .. encode(extra[k], 1) end
    end
    push(head .. "}")
    state.counts[cat] = (state.counts[cat] or 0) + 1
    return state.seq
end

local function close_dup()
    local d = state.dup
    if d and d.count > 1 then
        emit_line("log", "repeated", d.msg, { of = d.cat .. "/" .. d.ev, times = d.count, first_t = d.first_t })
    end
    state.dup = nil
end

local function rate_ok(cat)
    local r = state.rate[cat]
    local sec = math.floor(now_s())
    if not r or r.sec ~= sec then
        if r and r.dropped > 0 then emit_line("log", "dropped", nil, { cat = cat, count = r.dropped, second = r.sec }) end
        r = { sec = sec, n = 0, dropped = 0 }
        state.rate[cat] = r
    end
    r.n = r.n + 1
    if r.n > RATE_PER_S then r.dropped = r.dropped + 1 return false end
    return true
end

local function snapshot()
    if type(state.ctx_fn) == "function" then
        local ok, ctx = pcall(state.ctx_fn)
        if ok and type(ctx) == "table" then return ctx end
        return { ctx_error = tostring(ctx) }
    end
    return {}
end

local function is_trouble(cat, ev)
    if TROUBLE_CAT[cat] then return true end
    if TROUBLE_EV[ev] then return true end
    return false
end

--- Write an incident: the event itself plus context, stages and the detail trail before it.
local function incident(kind, cat, ev, msg, d)
    close_dup()
    local key = tostring(cat) .. "|" .. tostring(ev) .. "|" .. tostring(msg or ""):gsub("%d+", "#")
    local t = now_s()
    local last = state.incident_last[key]
    local full = last == nil or (t - last) >= INCIDENT_GAP
    local n
    if full then
        state.incident_last[key] = t
        n = emit_line(cat, ev, msg, d, { incident = kind, ctx = snapshot(), stages = recent_stages(16),
            before = detail_since_dump() })
    else
        n = emit_line(cat, ev, msg, d, { incident = kind, again = true })
    end
    state.incident_n = state.incident_n + 1
    if #state.incidents < INCIDENTS_KEPT then
        state.incidents[#state.incidents + 1] = { n = n, t = tonumber(string.format("%.1f", t)), kind = kind,
            what = cat .. "/" .. ev, msg = msg }
    end
    flush(true)
end

--- Record one event. cat / ev are short lowercase words; msg is one sentence; d is a table of detail.
function actlog.event(cat, ev, msg, d)
    if state.disabled or not actlog.enabled() or not state.path then return end
    cat, ev = tostring(cat or "log"), tostring(ev or "event")
    if msg ~= nil and type(msg) ~= "string" then msg = tostring(msg) end
    if is_trouble(cat, ev) then
        incident(ev == "warn" and "warning" or ev, cat, ev, msg, d)
        return
    end
    local t = now_s()
    local key = cat .. "|" .. ev .. "|" .. tostring(msg)
    local dup = state.dup
    if dup and dup.key == key and (t - dup.last_t) <= DUP_WINDOW and d == nil then
        dup.count, dup.last_t = dup.count + 1, t
        return
    end
    close_dup()
    local critical = cat == "quest" or cat == "skip" or (cat == "nav" and (ev == "request" or ev == "arrived"))
    if not critical and not rate_ok(cat) then return end
    state.dup = d == nil and { key = key, count = 1, cat = cat, ev = ev, msg = msg, first_t = t, last_t = t } or nil
    emit_line(cat, ev, msg, d)
    flush(false)
end

function actlog.eventf(cat, ev, fmt, ...)
    if state.disabled then return end
    local ok, text = pcall(string.format, fmt, ...)
    actlog.event(cat, ev, ok and text or tostring(fmt))
end

function actlog.warn(cat, msg, d)
    state.warns = state.warns + 1
    actlog.event(cat, "warn", msg, d)
end

-- ----------------------------------------------------------------------------
-- context and errors
-- ----------------------------------------------------------------------------
function actlog.set_context(fn) state.ctx_fn = fn end
function actlog.set_env(fn) state.env_fn = fn state.env_pending = fn ~= nil end
function actlog.set_extra(fn) state.extra_fn = fn end

local function default_env()
    local function g(f) local ok, v = pcall(f) if ok then return v end return nil end
    local env = {
        game_version = g(function() return core.get_game_version() end),
        exact_version = g(function() return core.get_exact_game_version() end),
        map_id = g(function() return core.get_map_id() end),
        map = g(function() return core.get_map_name() end),
        axiom = g(function() return require("movement/axiom").version() end),
    }
    local me = g(function() return require("common/izi_sdk").me() end)
    if me then
        env.class_id = g(function() return me:get_class() end)
        env.race_id = g(function() return me:get_race_id() end)
        env.level = g(function() return me:get_level() end)
    end
    return env
end

local function err_key(where, err)
    return tostring(where) .. "|" .. (tostring(err):gsub("%d+", "#"))
end

--- A Lua error. Always reported once to the console; with Debug Logging on, an incident with the traceback.
function actlog.error(where, err, tb)
    local key = err_key(where, err)
    local n = (state.seen_err[key] or 0) + 1
    if state.seen_err[key] == nil then
        state.seen_err_n = state.seen_err_n + 1
        if state.seen_err_n > 500 then state.seen_err, state.seen_err_n, state.err_list = {}, 1, {} end
        state.err_list[#state.err_list + 1] = { key = key, where = tostring(where), err = tostring(err) }
        pcall(function()
            core.log_error("[Master Farmer - Polestar Questing] " .. tostring(where) .. ": " .. tostring(err)
                .. (state.path and ("  (debug log: scripts_log/" .. state.path .. ")") or ""))
        end)
    end
    state.seen_err[key] = n
    state.errors = state.errors + 1
    if state.disabled or not actlog.enabled() or not state.path then return end
    if n > 1 then
        -- the same error: written in full once, then as a count every 50th time
        if n % 50 == 0 then emit_line("error", "repeat", tostring(err), { where = where, times = n }) flush(true) end
        return
    end
    local trace = {}
    for l in tostring(tb or err):gmatch("[^\n]+") do
        trace[#trace + 1] = l
        if #trace >= 24 then break end
    end
    incident("lua_error", "error", "lua_error", tostring(err), { where = where, trace = trace })
end

local function traceback(err)
    local dbg = rawget(_G, "debug")
    if type(dbg) == "table" and type(dbg.traceback) == "function" then
        local ok, tb = pcall(dbg.traceback, tostring(err), 2)
        if ok and type(tb) == "string" then return tb end
    end
    return tostring(err)
end

--- Run fn(...) and record anything it throws. Returns ok, first result.
function actlog.guard(where, fn, ...)
    local args = { n = select("#", ...), ... }
    local tb = nil
    local unpack = table.unpack or unpack
    local ok, res = xpcall(function() return fn(unpack(args, 1, args.n)) end, function(e)
        tb = traceback(e)
        return e
    end)
    if not ok then actlog.error(where, res, tb) end
    return ok, res
end

--- A moment the person at the keyboard wants Claude to look at.
function actlog.mark(note)
    state.marks = state.marks + 1
    if not actlog.enabled() or not state.path then return end
    incident("mark", "user", "mark", tostring(note or "marked"))
end

-- ----------------------------------------------------------------------------
-- console lines (core.log / log_warning / log_error call sites)
-- ----------------------------------------------------------------------------
-- The console keeps every message; the log gets it as an event (cat = the word before the first colon).
local function console_event(level, text)
    text = tostring(text or "")
    local body = text:gsub("^%[Master Farmer[^%]]*%]%s*", "")
    local cat, rest = body:match("^(%l[%l_]*):%s+(.*)$")
    if not cat or #cat > 12 then cat, rest = "console", body end
    if level == "info" then
        actlog.event(cat, "log", rest)
    elseif level == "warn" then
        state.warns = state.warns + 1
        actlog.event(cat, "warn", rest)
    else
        state.errors = state.errors + 1
        actlog.event(cat, "error", rest)
    end
end

function actlog.console(text) pcall(core.log, text) pcall(console_event, "info", text) end
function actlog.console_warn(text) pcall(core.log_warning, text) pcall(console_event, "warn", text) end
function actlog.console_error(text) pcall(core.log_error, text) pcall(console_event, "error", text) end

--- The action the bot reports it is performing: an event (never a console line).
function actlog.action(text) actlog.event("action", "do", text) end

-- ----------------------------------------------------------------------------
-- settings (header snapshot + changes)
-- ----------------------------------------------------------------------------
local function read_settings()
    local g = package.loaded["gui"]
    if type(g) ~= "table" or type(g.get_menu) ~= "function" then return nil end
    local ok, menu = pcall(g.get_menu)
    if not ok or type(menu) ~= "table" or type(menu.order) ~= "table" or type(menu.get) ~= "function" then return nil end
    local out = {}
    for _, rec in ipairs(menu.order) do
        local kind = rec.kind
        if type(rec.id) == "string" and (kind == "checkbox" or kind == "slider_int" or kind == "slider_float"
            or kind == "combobox") then
            local okv, v = pcall(menu.get, menu, rec.id)
            if okv and v ~= nil then
                if kind == "combobox" and type(rec.items) == "table" and type(v) == "number" and rec.items[v] ~= nil then
                    v = tostring(rec.items[v])
                end
                out[rec.id] = v
            end
        end
    end
    return out
end
actlog._read_settings = read_settings

local function settings_tick(t)
    if (t - state.last_settings_t) < SETTINGS_GAP then return end
    state.last_settings_t = t
    local now = read_settings()
    if not now then return end
    local before = state.settings
    state.settings = now
    if not before then return end
    local changed = {}
    for k, v in pairs(now) do
        if before[k] ~= v then changed[k] = { from = before[k], to = v } end
    end
    if next(changed) then emit_line("setting", "changed", nil, changed) end
end

-- ----------------------------------------------------------------------------
-- state on change (layer 3)
-- ----------------------------------------------------------------------------
-- keys whose change is worth a line; pos counts only after MOVE_YD
local WATCH = { "map", "zone", "guide", "step", "goal", "status", "target", "in_combat", "dead", "mounted",
    "started", "mode", "owner", "walk" }
local MOVE_YD = 40

local function ctx_changes(prev, ctx)
    if not prev then return { "first" } end
    local out = {}
    for _, k in ipairs(WATCH) do
        if ctx[k] ~= prev[k] then out[#out + 1] = k end
    end
    local a, b = prev.pos, ctx.pos
    if type(a) == "table" and type(b) == "table" and type(a.x) == "number" and type(b.x) == "number" then
        local dx, dy = a.x - b.x, (a.y or 0) - (b.y or 0)
        if dx * dx + dy * dy >= MOVE_YD * MOVE_YD then out[#out + 1] = "pos" end
    end
    return out
end

local function status_account(t, ctx)
    local s = type(ctx) == "table" and ctx.status or nil
    if type(s) == "string" then s = s:gsub("%d+", "#"):sub(1, 60) end
    if state.status_t and state.status_text then
        state.status_secs[state.status_text] = (state.status_secs[state.status_text] or 0) + (t - state.status_t)
    end
    state.status_t, state.status_text = t, s
end

local function state_tick(t)
    if (t - state.last_state_t) < STATE_GAP then return end
    state.last_state_t = t
    close_dup()
    local ctx = snapshot()
    status_account(t, ctx)
    local changes = ctx_changes(state.last_ctx, ctx)
    local beat = (t - state.last_state_written) >= HEARTBEAT
    if #changes > 0 or beat then
        local d = { changed = #changes > 0 and changes or nil }
        if beat then
            local kb = nil
            local okg, c = pcall(collectgarbage, "count")
            if okg and type(c) == "number" then kb = math.floor(c) end
            d.heap_kb = kb
            if type(state.extra_fn) == "function" then
                local ok, e = pcall(state.extra_fn)
                if ok and type(e) == "table" then d.extra = e end
            end
        end
        emit_line("state", #changes > 0 and "change" or "heartbeat", nil, d, { ctx = ctx })
        state.last_state_written = t
    end
    -- a running bot whose context did not change for 20 s while not moving / fighting: an incident
    if state.last_ctx and #changes == 0 and type(ctx) == "table" and ctx.started == true and ctx.moving ~= true
        and ctx.in_combat ~= true and type(ctx.status_age) == "number" and ctx.status_age >= 20
        and (t - (state.last_stall or -1e9)) >= 30 then
        state.last_stall = t
        incident("stall", "stall", "status_stale",
            string.format("nothing changed for %d s: %s", ctx.status_age, tostring(ctx.status)))
    end
    if #changes > 0 then state.last_ctx = ctx end
    if not state.last_ctx then state.last_ctx = ctx end
end

-- ----------------------------------------------------------------------------
-- session
-- ----------------------------------------------------------------------------
local HOW_TO_READ = "Master Farmer debug log, JSON Lines. Read the _summary.json first (incidents with line n, "
    .. "distinct errors, seconds per status), then jump to the incident lines. Fields: n=line, t=game seconds, "
    .. "ts=local time, cat=part of the bot (cat names match modules: nav=movement/nav.lua, quest=quest/engine.lua, "
    .. "guide=quest/guide.lua, rest=resting.lua, vendor=vendor.lua, combat=smart.lua / rotations), ev=what happened, "
    .. "msg=one sentence, d=detail. Lines with 'incident' are problems: they carry ctx (the bot's state), stages "
    .. "(code stages, newest first) and before (the fine trail since the previous incident, oldest first: "
    .. "'call' = a native call sent, 'stage'/'beat' = the update tick, 'rotation' = each spell tried and why it "
    .. "failed, other kinds = debug gate lines). state/change lines are written only when the context changed and "
    .. "name the keys in d.changed; state/heartbeat every 60 s. setting/changed = a GUI value changed (header.d.settings "
    .. "has them all). log/repeated = the line before happened N times."

--- Open the session file and write the header. meta = { product, version }. Only while Debug Logging is on.
function actlog.start(meta)
    state.stopped = false
    if type(meta) == "table" then state.meta = meta end
    if not state.env_fn then state.env_fn, state.env_pending = default_env, true end
    if state.started_t or not actlog.enabled() then return end
    if not open() then return end
    state.started_t = now_s()
    local ts, date = wall()
    local env = {}
    if type(state.env_fn) == "function" then
        local ok, e = pcall(state.env_fn)
        if ok and type(e) == "table" then env = e end
    end
    state.settings = read_settings()
    state.last_settings_t = state.started_t
    local header = { schema = SCHEMA, kind = "master_farmer_debug_log", date = date,
        product = state.meta.product or "Polestar Questing", version = state.meta.version,
        how_to_read = HOW_TO_READ, env = env, settings = state.settings }
    state.seq = state.seq + 1
    push(string.format('{"n":%d,"t":%s,"ts":%s,"cat":"log","ev":"header","d":%s}', state.seq, jnum(now_s()),
        jstr(ts), encode(header, 0)))
    flush(true)
end

local function summary(why)
    local t = now_s()
    status_account(t, snapshot())
    local errs = {}
    for _, e in ipairs(state.err_list) do
        errs[#errs + 1] = { where = e.where, err = e.err, times = state.seen_err[e.key] or 1 }
    end
    table.sort(errs, function(a, b) return a.times > b.times end)
    local secs = {}
    for k, v in pairs(state.status_secs) do secs[#secs + 1] = { status = k, s = math.floor(v + 0.5) } end
    table.sort(secs, function(a, b) return a.s > b.s end)
    while #secs > 25 do table.remove(secs) end
    local cats = {}
    for k, v in pairs(state.counts) do cats[k] = v end
    return { why = tostring(why or "stop"), file = state.path, seconds = math.floor(t - (state.started_t or t)),
        lines = state.seq, errors = state.errors, distinct_errors = errs, warnings = state.warns, marks = state.marks,
        incidents = state.incidents, incident_count = state.incident_n, categories = cats, status_seconds = secs }
end
actlog._summary = summary

--- Periodic work from the update tick: open / close with the switch, settings, state, flush.
function actlog.tick(now)
    local t = type(now) == "number" and now or now_s()
    local on = actlog.enabled()
    if on and not state.started_t then
        actlog.start(state.meta)
    elseif not on and state.started_t then
        actlog.stop("debug logging turned off")
        state.opened, state.path = false, nil
        return
    end
    if not on or state.disabled or not state.path then return end
    if state.env_pending and type(state.env_fn) == "function" and (t - (state.started_t or t)) >= 1 then
        state.env_pending = false
        local ok, e = pcall(state.env_fn)
        if ok and type(e) == "table" then emit_line("log", "env", nil, e) end
    end
    settings_tick(t)
    state_tick(t)
    flush(false)
end

--- Session summary (Stop / unload / switch off): the last line, and a _summary.json beside the log.
function actlog.stop(why)
    if state.stopped or not state.started_t then return end
    state.stopped = true
    close_dup()
    for cat, r in pairs(state.rate) do
        if r.dropped > 0 then emit_line("log", "dropped", nil, { cat = cat, count = r.dropped, second = r.sec }) r.dropped = 0 end
    end
    local s = summary(why)
    emit_line("log", "session_end", s.why, s)
    flush(true)
    if state.base and not state.disabled then
        local sp = state.base .. "_summary.json"
        if pcall(core.create_log_file, sp) then write_raw(sp, encode(s, 0) .. "\n") end
    end
    state.started_t = nil
    state.detail, state.detail_head, state.detail_n, state.detail_dumped = {}, 0, 0, state.detail_seq
end

function actlog.path() return state.path and ("scripts_log/" .. state.path) or nil end
function actlog.count() return state.seq end
function actlog.error_count() return state.errors end

--- For tests.
function actlog._reset() state = fresh() end
function actlog._state() return state end

return actlog
