-- Data shim: shared reader for the data files the installed addons keep as plain text in the WoW folder.
-- Nothing is bundled. A file is read once, lazily, on the first lookup that needs it (core.get_file_size, then core.read_file on
-- "<root><addon>/<file>", the root found once per addon from M.ROOTS); a record is found with one plain string.find on "\n<id>\t" and decoded on its own.
-- A missing addon, an unreadable or oversized file, or text that does not carry the expected chunk marker answers nil, and one
-- line per addon is written to the log (never one per call). No os / io library: the Sylvanas sandbox has neither.
local M = {}

M.ROOT = "_forever_/Interface/AddOns/"
-- 2026-12-05 (in-game: "data shim: LibForeverData: addon data not found (_forever_/Interface/AddOns/...)" with the files on
-- disk): the folder the game's file sandbox calls "the World of Warcraft folder" was never proven. Each addon's folder is
-- looked for under these roots in turn (its .toc or the asked file answers with a size, or with bytes from
-- core.read_file_partial); the first root that answers is kept per addon and logged once, or every root tried is logged.
M.ROOTS = { M.ROOT, "Interface/AddOns/", "_forever_\\Interface\\AddOns\\", "Interface\\AddOns\\",
    "../_forever_/Interface/AddOns/", "C:/Program Files (x86)/World of Warcraft/_forever_/Interface/AddOns/" }
-- Largest data file the shim reads. The biggest installed file is LibForeverData Spawns.lua (about 1.2 MB); core.read_file has no
-- documented size limit, so anything beyond this is treated as a wrong file and refused.
M.MAX_BYTES = 32 * 1024 * 1024

local find, sub, gsub, char, format, gmatch = string.find, string.sub, string.gsub, string.char, string.format, string.gmatch
local tonumber, tostring, type, pcall = tonumber, tostring, type, pcall

local S = { texts = {}, tried = {}, said = {}, roots = {} }

--- Log `msg` once per `key` (an addon name, or "err:<provider>"); later calls with the same key are silent.
function M.say(key, msg)
    if S.said[key] then return end
    S.said[key] = true
    if type(core) == "table" and type(core.log) == "function" then pcall(core.log, "[mfpp] data shim: " .. tostring(msg)) end
end

--- A path the game's file sandbox answers for: a size above 0, or some bytes from core.read_file_partial (the size call
--- may answer 0 for a file it can read).
function M.readable(path)
    if type(core) ~= "table" then return false end
    if type(core.get_file_size) == "function" then
        local ok, size = pcall(core.get_file_size, path)
        if ok and type(size) == "number" and size > 0 then return true end
    end
    if type(core.read_file_partial) == "function" then
        local ok, s = pcall(core.read_file_partial, path, 0, 16)
        if ok and type(s) == "string" and #s > 0 then return true end
    end
    return false
end

--- The root (one of M.ROOTS) an addon's folder is read from, found once per addon; nil when no root answers (then the
--- roots tried are logged once). `file` (under the addon folder) is probed besides the addon's .toc.
function M.root(addon, file)
    local hit = S.roots[addon]
    if hit ~= nil then return hit or nil end
    local tried = {}
    for i = 1, #M.ROOTS do
        local base = M.ROOTS[i] .. addon .. "/"
        if M.readable(base .. addon .. ".toc") or (file and M.readable(base .. file)) then
            S.roots[addon] = M.ROOTS[i]
            if type(core) == "table" and type(core.log) == "function" then
                pcall(core.log, "[mfpp] data shim: addon folder of " .. addon .. " read from '" .. M.ROOTS[i] .. "'")
            end
            return M.ROOTS[i]
        end
        tried[#tried + 1] = "'" .. M.ROOTS[i] .. "'"
    end
    S.roots[addon] = false
    M.say(addon, addon .. ": addon data not found (" .. addon .. "/" .. tostring(file) .. "; roots tried: " .. table.concat(tried, ", ") .. ")")
    return nil
end

--- The text of one data file of an addon ("LibForeverData", "Data/Quests.lua"), read once. nil when the addon or file is absent,
--- cannot be read, is oversized, or does not contain `marker` (plain text) - one log line per addon.
function M.text(addon, file, marker)
    local key = addon .. "/" .. file
    local hit = S.texts[key]
    if hit then return hit end
    if S.tried[key] then return nil end
    S.tried[key] = true
    if type(core) ~= "table" or type(core.get_file_size) ~= "function" or type(core.read_file) ~= "function" then return nil end
    local root = M.root(addon, file)
    if not root then return nil end
    local path = root .. key
    local okz, size = pcall(core.get_file_size, path)
    if not okz then M.say(addon, addon .. ": cannot check " .. path .. " (" .. tostring(size) .. ")") return nil end
    if type(size) ~= "number" or size <= 0 then
        -- the size call may answer 0 for a file it can read: some bytes from read_file_partial count, the size is unknown
        if not M.readable(path) then M.say(addon, addon .. ": addon data not found (" .. path .. ")") return nil end
        size = 0
    end
    if size > M.MAX_BYTES then M.say(addon, addon .. ": " .. path .. " is larger than expected, ignored") return nil end
    local okr, s = pcall(core.read_file, path)
    if not okr or type(s) ~= "string" or #s == 0 then M.say(addon, addon .. ": could not read " .. path) return nil end
    if marker and not find(s, marker, 1, true) then M.say(addon, addon .. ": unexpected file layout in " .. path .. ", ignored") return nil end
    S.texts[key] = s
    return s
end

--- A whole number id usable in a record search, or nil.
function M.int(id)
    id = tonumber(id)
    if not id or id ~= id or id % 1 ~= 0 or id < 0 or id > 2147483647 then return nil end
    return id
end

--- The payload (text after "<id>\t" up to the line end) of one record, or nil. `lo` / `hi` bound the search (Spawns.lua runs).
function M.record(s, id, lo, hi)
    local _, e = find(s, format("\n%d\t", id), lo or 1, true)
    if not e or (hi and e >= hi) then return nil end
    return sub(s, e + 1, (find(s, "\n", e + 1, true) or (#s + 1)) - 1)
end

--- "a;b;;c" -> { "a", "b", "", "c" }, n (empty fields kept).
function M.fields(payload)
    local out, n = {}, 0
    for f in gmatch(payload .. ";", "([^;]*);") do n = n + 1 out[n] = f end
    return out, n
end

--- "a,b,,c" -> { "a", "b", "c" } (empty entries dropped).
function M.list(str, sep)
    local out = {}
    for e in gmatch((str or "") .. sep, "([^" .. sep .. "]*)" .. sep) do
        if e ~= "" then out[#out + 1] = e end
    end
    return out
end

--- "a:b:c" -> { "a", "b", "c" } (empty fields kept).
function M.colon(str)
    local out = {}
    for e in gmatch((str or "") .. ":", "([^:]*):") do out[#out + 1] = e end
    return out
end

--- %XX escapes turned back; nil for "" or nil.
function M.unesc(s)
    if s == nil or s == "" then return nil end
    if find(s, "%", 1, true) then s = gsub(s, "%%(%x%x)", function(h) return char(tonumber(h, 16)) end) end
    return s
end

--- tonumber, nil for ""/garbage.
function M.num(s)
    if s == nil or s == "" then return nil end
    return tonumber(s)
end

function M.reset()
    S.texts, S.tried, S.said, S.roots = {}, {}, {}, {}
end

return M
