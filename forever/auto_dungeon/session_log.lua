-- Auto Dungeon SESSION LOG.
-- 0.59.0 (user 2026-12-06: "Add an Auto Dungeon session log saved to disk."): one plain-text file per session in
-- <loader>/scripts_log/auto_dungeon/session_<date>_<time>.log (core.create_log_folder, core.create_log_file,
-- core.write_log_file - live stub core.lua; write_log_file appends in the background, call order kept per file).
-- 0.71.0 (user 2026-12-12: "use better logging for debugging, format to get the best claude ai results when read by
-- claude ai"): format v2 - every line has the same machine-readable shape, the file opens with a legend that explains
-- it, events carry key=value fields, STATE snapshots show what the character saw, and a summary closes the file.
--
--   <HH:MM:SS> t=<game seconds> <LEVEL> <category>[.<event>] | <message or key=value fields>
--
-- * LEVEL: INFO, WARN (unexpected but handled), ERROR (a code error / refused call), STATE (periodic snapshot).
-- * Field values: numbers plain (2 decimals at most), booleans true/false, positions (x,y,z), strings quoted when
--   they hold a space, "=" or "|". Keys are sorted, so the same event always reads the same way.
-- * The same line repeated in a row is written once, then "(repeated N times)" when it changes.
-- * Every RATE_S a "rate" line counts what went to the game in that window (send_rate.lua feeds it).
-- * Buffered, written at most every FLUSH_S and always on stop. A file holds MAX_LINES lines, then continues in
--   _partN. A file that does not end with "session stop" ended with the game (crash or disconnect).
-- host: now() game seconds, clock() -> "HH:MM:SS", date() -> "YYYY-MM-DD", fs = {create_folder, create_file, write}
-- (all optional; a missing writer turns the log off once, never an error per line).
local M = {}

M.FORMAT = 2
M.FOLDER = "auto_dungeon"
M.FLUSH_S = 1.0
M.RATE_S = 5.0
M.MAX_LINES = 20000
-- categories logged at WARN / ERROR when no level is given
M.LEVELS = { error = "ERROR", cancel = "WARN", ["buff.miss"] = "WARN", ["blizzard.partial"] = "WARN", ["blizzard.never"] = "WARN",
    warn = "WARN", ["nav.stuck_detected"] = "WARN", ["nav.path_failed"] = "WARN", ["nav.failed"] = "WARN" }

M.LEGEND = {
    "# Auto Dungeon session log, format v2 (written for reading by people and by AI assistants)",
    "# Line:   <HH:MM:SS> t=<game seconds> <LEVEL> <category>[.<event>] | <message or key=value fields>",
    "# LEVEL:  INFO normal | WARN unexpected but handled | ERROR code error or refused call | STATE periodic snapshot",
    "# Values: numbers plain; booleans true/false; positions (x,y,z) in yards; strings quoted when they hold spaces",
    "# Categories:",
    "#   context   who / where: version, class, spec, level, map (once at start and on every map change)",
    "#   state     snapshot every few seconds: hp/mp in %, role, phase, target, pack size, tank distance, movement, cast",
    "#   act       what the character is doing, written when the kind of activity changes (follow, attack, rest...)",
    "#   aoe.*     area spells: aoe.cast (spell id, hits), aoe.wait (why a Blizzard did not start), aoe.step_out",
    "#   blizzard.*  each Blizzard channel to its end: blizzard.full or blizzard.partial (elapsed s, reason)",
    "#   kick.*    interrupts: kick.sent (caster, spell, ms left, owner or backup)",
    "#   buff.*    buffs: buff.cast (spell, rank, target), buff.skip (a same-type buff at least as strong is held)",
    "#   range.*   range.need: a cast attempt sent nothing, the target stood past every offered spell's range (walking in)",
    "#   target.*  target.switch when the attacked enemy changes, with the reason",
    "#   nav.*     AXIOM walk trouble while our walk runs: nav.stuck_detected / stuck_recovered / deviation_detected /",
    "#             path_failed / failed (walk kind, our position, goal and tank distance in yd)",
    "#   cancel    our own cast / channel cancel and why;  rate  game calls sent in the last window",
    "#             (nav_stop_by_<file>:<line> = the code line that asked for each walk stop)",
    "#   buff.miss a party buff sent twice never showed on the member: held for that member (hold_s)",
    "#   error     a code error (reported once per site);  log  session start / stop / summary",
    "# Reading tips: grep one category ('aoe.' / 'blizzard.' / 'WARN' / 'ERROR'); the STATE line just before an",
    "# event shows the situation it was decided in; a file without 'session stop' ended with the game.",
}

local host, st = {}, nil

local function fresh()
    return {path = nil, base = nil, part = 1, lines = 0, buf = {}, last_flush = nil, off = false,
        last_msg = nil, last_line = nil, repeats = 0, counts = {}, held = {}, rate_at = nil, started = false,
        events = {}, warn = 0, error = 0}
end
st = fresh()

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a = pcall(fn, ...)
    if ok then return a end
    return nil
end
local function now() return tonumber(call(host.now)) or 0 end

function M.bind(t)
    host = t or {}
end

local function fs(name, ...)
    local f = host.fs and host.fs[name]
    if type(f) ~= "function" then return false end
    local ok = pcall(f, ...)
    return ok
end

local function legend()
    return table.concat(M.LEGEND, "\n") .. "\n"
end

local function open()
    if st.path or st.off then return st.path ~= nil end
    if not (host.fs and type(host.fs.write) == "function") then st.off = true return false end
    fs("create_folder", M.FOLDER)
    local stamp = (tostring(call(host.date) or "date") .. "_" .. tostring(call(host.clock) or "time")):gsub("[^%w_%-]", "-")
    st.base = M.FOLDER .. "/session_" .. stamp
    st.path = st.base .. ".log"
    if not fs("create_file", st.path) then st.off, st.path = true, nil return false end
    if not fs("write", st.path, legend()) then st.off = true return false end
    return true
end

local function write(text)
    if not open() then return end
    if not fs("write", st.path, text) then st.off = true end
end

function M.flush(force)
    if #st.buf == 0 then return end
    local t = now()
    if not force and st.last_flush and t >= st.last_flush and t - st.last_flush < M.FLUSH_S then return end
    st.last_flush = t
    local body = table.concat(st.buf, "\n") .. "\n"
    st.buf = {}
    write(body)
end

local function push(line)
    if st.off then return end
    if st.lines >= M.MAX_LINES then
        M.flush(true)
        st.part = st.part + 1
        local nxt = st.base .. "_part" .. st.part .. ".log"
        if not fs("create_file", nxt) then st.off = true return end
        st.path, st.lines = nxt, 0
        fs("write", st.path, legend())
    end
    st.lines = st.lines + 1
    st.buf[#st.buf + 1] = line
end

--- one value as text: numbers with at most 2 decimals, positions as (x,y,z), strings quoted when needed
local function value_text(v)
    local kind = type(v)
    if kind == "number" then
        if v ~= v then return "nan" end
        if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
        return (string.format("%.2f", v):gsub("0+$", ""):gsub("%.$", ""))
    elseif kind == "boolean" then
        return tostring(v)
    elseif (kind == "table" or kind == "userdata") then
        local ok, x, y, z = pcall(function() return v.x, v.y, v.z end)
        if ok and type(x) == "number" and type(y) == "number" then
            return string.format("(%.1f,%.1f,%.1f)", x, y, type(z) == "number" and z or 0)
        end
        return kind
    elseif v == nil then
        return "nil"
    end
    local s = tostring(v):gsub("[\r\n]+", " / ")
    if s == "" or s:find("[%s=|\"]") then return '"' .. s:gsub('"', "'") .. '"' end
    return s
end
M.value_text = value_text

--- key=value pairs, keys sorted
function M.fields_text(fields)
    if type(fields) ~= "table" then return value_text(fields) end
    local keys = {}
    for k in pairs(fields) do keys[#keys + 1] = tostring(k) end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        local v = fields[k]
        if v == nil then v = fields[tonumber(k)] end
        parts[#parts + 1] = k .. "=" .. value_text(v)
    end
    return table.concat(parts, " ")
end

local function stamp(level, cat, msg)
    return string.format("%s t=%.2f %s %s | %s", tostring(call(host.clock) or "--:--:--"), now(),
        level, tostring(cat), tostring(msg))
end

local function close_repeat()
    if st.repeats > 0 and st.last_line then
        push(stamp(st.last_line.level, st.last_line.cat, "(repeated " .. st.repeats .. " times) " .. st.last_line.msg))
    end
    st.repeats = 0
end

local function emit(level, cat, msg)
    if st.off then return end
    cat = tostring(cat)
    msg = tostring(msg):gsub("[\r\n]+", " | ")
    level = level or M.LEVELS[cat] or M.LEVELS[cat:match("^[^%.]+") or ""] or "INFO"
    if level == "WARN" then st.warn = st.warn + 1 elseif level == "ERROR" then st.error = st.error + 1 end
    if level ~= "STATE" and cat ~= "rate" and cat ~= "log" then st.events[cat] = (st.events[cat] or 0) + 1 end
    local key = level .. "|" .. cat .. "|" .. msg
    if key == st.last_msg then st.repeats = st.repeats + 1 return end
    close_repeat()
    st.last_msg, st.last_line = key, { level = level, cat = cat, msg = msg }
    push(stamp(level, cat, msg))
    M.flush(false)
end

--- One free-text line (newlines flattened). The level follows the category (M.LEVELS), else INFO.
function M.line(cat, msg)
    emit(nil, cat, msg)
end

--- A structured event: name such as "aoe.cast", fields as key=value. level optional (INFO / WARN / ERROR).
function M.event(name, fields, level)
    emit(level, name, M.fields_text(fields or {}))
end

--- A STATE snapshot (the caller decides how often).
function M.state(fields)
    emit("STATE", "state", M.fields_text(fields or {}))
end

--- Who and where (version, class, spec, level, map...): at start and whenever it changes.
function M.context(fields)
    emit("INFO", "context", M.fields_text(fields or {}))
end

--- Counts one thing sent to the game (`held` = the send guard refused it).
function M.count(kind, held)
    local t = held and st.held or st.counts
    t[kind] = (t[kind] or 0) + 1
end

local function rate_text(t)
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. t[k] end
    return #parts > 0 and table.concat(parts, " ") or "none"
end

--- Per-tick upkeep: the rate line every RATE_S and the buffered flush.
function M.tick(extra)
    if st.off then return end
    local t = now()
    if not st.rate_at or t < st.rate_at then st.rate_at = t end
    if t - st.rate_at >= M.RATE_S then
        if next(st.counts) or next(st.held) or extra then
            local text = string.format("%.0f s: sent %s; held %s", t - st.rate_at, rate_text(st.counts), rate_text(st.held))
            if extra then text = text .. "; " .. tostring(extra) end
            M.line("rate", text)
        end
        st.counts, st.held, st.rate_at = {}, {}, t
    end
    M.flush(false)
end

function M.start(text)
    if st.started then return end
    st.started = true
    st.rate_at = now()                -- the first rate window starts with the session
    M.line("log", "session start " .. tostring(text or ""))
    M.flush(true)
end

--- How many of each event / category this session wrote, and the WARN / ERROR totals.
function M.summary_text()
    return "events: " .. rate_text(st.events) .. "; warn=" .. st.warn .. " error=" .. st.error
end

--- Written on unload / Stop: the summary, then the stop line (a file that ends without it ended with the game).
function M.stop(text)
    if not st.started then return end
    close_repeat()
    st.last_msg = nil
    M.line("log", "summary " .. M.summary_text())
    st.last_msg = nil
    M.line("log", "session stop " .. tostring(text or ""))
    M.flush(true)
    st.started = false
end

function M.path() return st.path end
function M.reset() st = fresh() end

return M
