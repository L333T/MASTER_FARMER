-- Auto Dungeon 0.59.0 SESSION LOG (user 2026-12-06: "Add an Auto Dungeon session log saved to disk. Mage engine causing
-- disconnection"). Until now Auto Dungeon only printed to the in-game console, so a disconnect left nothing to read.
--
-- One plain-text file per session in <loader>/scripts_log/auto_dungeon/session_<date>_<time>.log (core.create_log_folder,
-- core.create_log_file, core.write_log_file - live stub core.lua 846 / 871 / 899; write_log_file appends in the
-- background, call order kept per file). Lines are buffered and written at most every FLUSH_S, and always on stop.
--   HH:MM:SS  t=<game s>  [category] message
-- * The same message repeated in a row is written once, then "(repeated N times)" when it changes.
-- * Every RATE_S a "rate" line counts what went to the game in that window (casts, facing turns, walk stops, channel
--   cancels; send_rate.lua feeds it) and what the send guard held back. A disconnect is visible as the last rate
--   lines before the file ends without "session stop".
-- * A file holds MAX_LINES lines, then continues in _partN.
-- host: now() game seconds, clock() -> "HH:MM:SS", date() -> "YYYY-MM-DD", fs = {create_folder, create_file, write}
-- (all optional; a missing writer turns the log off once, never an error per line).
local M = {}

M.FOLDER = "auto_dungeon"
M.FLUSH_S = 1.0
M.RATE_S = 5.0
M.MAX_LINES = 20000

local host, st = {}, nil

local function fresh()
    return {path = nil, base = nil, part = 1, lines = 0, buf = {}, last_flush = nil, off = false,
        last_msg = nil, repeats = 0, counts = {}, held = {}, rate_at = nil, started = false}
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

local function open()
    if st.path or st.off then return st.path ~= nil end
    if not (host.fs and type(host.fs.write) == "function") then st.off = true return false end
    fs("create_folder", M.FOLDER)
    local stamp = (tostring(call(host.date) or "date") .. "_" .. tostring(call(host.clock) or "time")):gsub("[^%w_%-]", "-")
    st.base = M.FOLDER .. "/session_" .. stamp
    st.path = st.base .. ".log"
    if not fs("create_file", st.path) then st.off, st.path = true, nil return false end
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
    end
    st.lines = st.lines + 1
    st.buf[#st.buf + 1] = line
end

local function stamp(cat, msg)
    return string.format("%s  t=%.2f  [%s] %s", tostring(call(host.clock) or "--:--:--"), now(), tostring(cat), tostring(msg))
end

local function close_repeat()
    if st.repeats > 0 then push(stamp("log", "(repeated " .. st.repeats .. " times) " .. st.last_msg)) end
    st.repeats = 0
end

--- One line. Newlines inside the message are flattened.
function M.line(cat, msg)
    if st.off then return end
    msg = tostring(msg):gsub("[\r\n]+", " | ")
    local key = tostring(cat) .. "|" .. msg
    if key == st.last_msg then st.repeats = st.repeats + 1 return end
    close_repeat()
    st.last_msg = key
    push(stamp(cat, msg))
    M.flush(false)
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

--- Written on unload / Stop: a file that ends without this line ended with the game (crash or disconnect).
function M.stop(text)
    if not st.started then return end
    close_repeat()
    st.last_msg = nil
    M.line("log", "session stop " .. tostring(text or ""))
    M.flush(true)
    st.started = false
end

function M.path() return st.path end
function M.reset() st = fresh() end

return M
