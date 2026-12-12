-- ============================================================================
-- Master Farmer - Polestar Questing
-- priority.lua - the user's ROTATION ORDER and the spell sequence recorder
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================
-- 1.9.2 (ported from Forever 1.0.1; user: "Enable the spells to be used in the rotation, beside the
-- enabled spells have an option to set the rotation order by numeric value";
-- the Spell Sequence Debugger example as the model).
--
-- ORDER NUMBERS. Every Spells-tab row (class spell, racial, other castable
-- spell) has a number 1..10: the user's, else a DEFAULT taken from the role
-- order smart.lua has always used (COMBAT_ORDER: heal 1, defensive 2, interrupt 3, racials 4,
-- buffs / forms 5, seal 6 ... damage / filler 10) - so the list opens in the
-- order the bot already fought in. With "Use My Rotation Order" (mfz_rotation_order, default off)
-- on, smart.combat tries the ENABLED rows lowest number first, one callback
-- per spell, the first that casts wins the tick (the example's waterfall).
-- Each callback keeps the spell's own checks (its role condition, buff
-- missing, range, resource, GCD - smart.lua try()).
--
-- ROTATION TRAIL (0.1.48): while Debug Logging is on, each waterfall tick - the spells tried, why each failed
-- (smart.lua's why_not reason), the winner, the ready spells that lost on priority - is one line of the debug
-- log's detail trail (see below). The Record Spell Sequence box and its spell_sequence.txt file are gone.
-- ============================================================================

local M = {}

-- 1.0.2 (user: "Min. 1 Max 10"): an order number is 1..10. The defaults put
-- the built-in role order into that range (one number per role group, the
-- same order as before); spells with the same number keep their list order.
M.MIN, M.MAX = 1, 10
M.ROLE_RANK = {
    heal = 1, other_heal = 1, defensive = 2, interrupt = 3, racial = 4,
    form = 5, buff = 5, cbuff = 5, imbue = 5, seal = 6,
    resource = 7, opener = 7, execute = 7, control = 7,
    debuff = 8, totem = 8, cooldown = 8,
    aoe = 9, finisher = 9,
    damage = 10, other_dps = 10, filler = 10, other = 10,
}

local order = {}               -- spell name -> the user's number
local function clock()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local ok2, t = pcall(izi.now)
        if ok2 and type(t) == "number" then return t end
    end
    local ok3, t3 = pcall(function() return core.time() end)
    return ok3 and tonumber(t3) or 0
end

local function dirty()
    local ok, settings = pcall(require, "settings")
    if ok and type(settings) == "table" and type(settings.mark_dirty) == "function" then settings.mark_dirty() end
end

local function clamp(n)
    n = math.floor(tonumber(n) or M.MAX)
    if n < M.MIN then return M.MIN end
    if n > M.MAX then return M.MAX end
    return n
end
M.clamp = clamp

--- The default number of a row: its role group's place in the built-in order.
function M.default_of(row, index)
    local r = M.ROLE_RANK[tostring(row and row.role or "")] or M.ROLE_RANK[tostring(row and row.section or "")] or M.MAX
    return clamp(r)
end

--- The number shown / used for a row: the user's, else its default (always 1..10).
function M.number(row, index)
    local n = row and order[row.name]
    if type(n) == "number" then return clamp(n) end
    return M.default_of(row, index)
end

function M.is_custom(name) return type(order[name]) == "number" end

function M.set(name, n)
    if type(name) ~= "string" or name == "" then return end
    order[name] = clamp(n)
    dirty()
end

function M.clear(name)
    if order[name] ~= nil then order[name] = nil dirty() end
end

function M.reset_all()
    order = {}
    dirty()
end

--- The rows in rotation order: lowest number first, list order among equals.
--- `rows` is smart.rows(); `enabled(row)` filters (nil = all rows).
function M.sorted(rows, enabled)
    local tmp = {}
    for i, row in ipairs(rows or {}) do
        if not enabled or enabled(row) then
            tmp[#tmp + 1] = { row = row, n = M.number(row, i), i = i }
        end
    end
    table.sort(tmp, function(a, b)
        if a.n ~= b.n then return a.n < b.n end
        return a.i < b.i
    end)
    local out = {}
    for i = 1, #tmp do out[i] = tmp[i].row end
    return out
end

-- name=number;name=number ("%", "=", ";" escaped)
local function esc(s) return (tostring(s):gsub("[%%=;]", function(c) return string.format("%%%02X", c:byte()) end)) end
local function unesc(s) return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end
function M.serialise()
    local parts = {}
    for name, n in pairs(order) do parts[#parts + 1] = esc(name) .. "=" .. tostring(n) end
    table.sort(parts)
    return table.concat(parts, ";")
end
function M.deserialise(text)
    order = {}
    if type(text) ~= "string" then return end
    for item in text:gmatch("[^;]+") do
        local k, v = item:match("^(.-)=(%-?%d+)$")
        if k and v then order[unesc(k)] = clamp(v) end      -- an older save (up to 999) is clamped to 1..10
    end
end

-- ============================================================================
-- THE ROTATION TRAIL (0.1.48: replaces the Record Spell Sequence file)
-- ============================================================================
-- While Debug Logging is on, every waterfall tick that tried a spell becomes ONE detail entry in the debug log
-- (actlog.detail "rotation", memory only, written with the next incident):
--   "core -> Frostbolt @Kobold Miner | Fire Blast: cooldown; Frost Nova: range | skipped: Fireball"
-- so a fight that went wrong shows which spells were tried, why each failed and what won, just before it.
-- Identical ticks in a row are counted, not repeated. No file of its own.
local rec = { on = false, cur = nil, last = nil, same = 0 }
M.rec = rec

function M.recording() return rec.on end
function M.start() rec.on, rec.cur, rec.last, rec.same = true, nil, nil, 0 end
function M.stop() rec.on, rec.cur = false, nil end

--- A waterfall tick begins (action list name).
function M.begin_tick(action_list)
    if not rec.on then return end
    rec.cur = { list = action_list or "core", failed = {}, skipped = {}, n = 0 }
end

--- One callback ran: name, spell id, result, why it failed, whether it was ready (its checks passed).
function M.invoke(name, spell_id, result, why, ready)
    local cur = rec.cur
    if not rec.on or not cur then return end
    cur.n = cur.n + 1
    if result ~= true and why and not ready and #cur.failed < 8 then
        cur.failed[#cur.failed + 1] = tostring(name) .. ": " .. tostring(why)
    end
end

--- Spells that were ready this tick but lower in the order than the winner.
function M.note_skipped(name, spell_id, winner)
    local cur = rec.cur
    if not rec.on or not cur or #cur.skipped >= 6 then return end
    cur.skipped[#cur.skipped + 1] = tostring(name)
end

--- The tick ended with `winner` (nil = nothing cast); the target's name.
function M.end_tick(winner, target_name)
    local cur = rec.cur
    rec.cur = nil
    if not rec.on or not cur or cur.n == 0 then return end
    local text = string.format("%s -> %s%s", cur.list, tostring(winner or "nothing"),
        target_name and (" @" .. tostring(target_name)) or "")
    if #cur.failed > 0 then text = text .. " | " .. table.concat(cur.failed, "; ") end
    if #cur.skipped > 0 then text = text .. " | skipped: " .. table.concat(cur.skipped, ", ") end
    if text == rec.last then rec.same = rec.same + 1 return end
    local log = package.loaded["actlog"]
    if type(log) == "table" and type(log.detail) == "function" then
        if rec.same > 0 and rec.last then log.detail("rotation", "(previous x" .. (rec.same + 1) .. ")") end
        log.detail("rotation", text)
    end
    rec.last, rec.same = text, 0
end

--- Follows the Debug Logging box (gui.lua's update tick).
function M.tick(record_on)
    if record_on and not rec.on then M.start()
    elseif not record_on and rec.on then M.stop() end
end

return M
