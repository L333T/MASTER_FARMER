-- ============================================================================
-- Intelligent Ally - ialog.lua
-- Session log: scripts_log/intelligent_ally/session_<date>_<time>.log
-- ============================================================================
-- 1.5.1: what the bot decided and why - orders accepted / rejected (and the
-- names that were trusted), who it follows and how that unit was found, why
-- per event; a repeated line (same key) at most every `gap` seconds.
-- core.write_log_file appends a line at a time.
-- ============================================================================

local L = {}

local FOLDER = "auto_bg"
local MAX_LINES = 20000
local path = nil
local lines = 0
local last = {}            -- key -> time of its last line

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function open()
    if path or type(core.write_log_file) ~= "function" then return path end
    local name = "session"
    local ok, lt = pcall(function() return core.get_local_time() end)
    if ok and type(lt) == "table" and lt.year then
        name = string.format("session_%04d-%02d-%02d_%02d-%02d-%02d", lt.year, lt.month or 0, lt.day or 0,
            lt.hour or 0, lt.min or lt.minute or 0, lt.sec or lt.second or 0)
    end
    pcall(function() core.create_log_folder(FOLDER) end)
    path = FOLDER .. "/" .. name .. ".log"
    pcall(function() core.create_log_file(path) end)
    return path
end

---Write one line. `key`/`gap`: a line with this key at most every gap s.
function L.write(key, gap, fmt, ...)
    local t = now()
    if key then
        if last[key] and (t - last[key]) < (gap or 5) then return end
        last[key] = t
    end
    if lines >= MAX_LINES then return end
    local ok_s, text = pcall(string.format, fmt, ...)
    text = ok_s and text or tostring(fmt)
    local p = open()
    if not p then return end
    lines = lines + 1
    pcall(core.write_log_file, p, string.format("t=%.2f  %s\n", t, text))
end

---Always written (no throttle).
function L.info(fmt, ...) L.write(nil, nil, fmt, ...) end

function L.path() return path end

return L
