-- Polestar Questing 0.1.88 / Party 0.2.70 STEP DEATH LIMIT (log 2026-12-11 22:15 - 12-12 06:03, three clients): a level 36 Mage
-- died 53 times on ONE Polestar step ("Collect Stolen Shipment", the Bloodscalp camp in Stranglethorn) between 00:46 and 06:00 -
-- death zones armed (the user's slider wants 10 deaths in an hour) and lapsed again, the step stayed, the bot came back each time.
-- Deaths are now counted per guide step (guide.context_key): LIMIT deaths on the same step within WINDOW s ask Polestar to skip
-- that step (guide.skip_current) once the player is alive again. A level step ("xp": Reach level N) is never skipped - skipping
-- it only sends the character to harder quests; the death zones and the rest rules handle it.
local M = { LIMIT = 3, WINDOW = 2700, NEVER = { xp = true } }

local rec = { key = nil, times = {}, pending = nil }

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "death", fmt, ...) end
end

local function clock()
    local okz, izi = pcall(require, "common/izi_sdk")
    if okz and type(izi) == "table" and type(izi.now) == "function" then
        local ok, t = pcall(izi.now)
        if ok and type(t) == "number" then return t end
    end
    return 0
end

local function step_key()
    local g = package.loaded["quest/guide"]
    if type(g) ~= "table" or type(g.context_key) ~= "function" then return nil end
    local ok, k = pcall(g.context_key)
    return ok and k or nil
end

local function goal_kind()
    local q = package.loaded["quest/engine"]
    if type(q) ~= "table" or type(q.current_kind) ~= "function" then return nil end
    local ok, k = pcall(q.current_kind)
    return ok and k or nil
end

--- death.lua, at the death: counts it against the live step.
function M.note_death(now)
    now = tonumber(now) or clock()
    local key = step_key()
    if key == nil then return end
    if key ~= rec.key then rec.key, rec.times, rec.pending = key, {}, nil end
    local keep = {}
    for _, t in ipairs(rec.times) do if now - t <= M.WINDOW then keep[#keep + 1] = t end end
    keep[#keep + 1] = now
    rec.times = keep
    local kind = goal_kind()
    trail("death %d on this guide step (%s goal) in %d min", #keep, tostring(kind or "?"), math.floor(M.WINDOW / 60))
    if #keep >= M.LIMIT and not M.NEVER[tostring(kind)] then
        rec.pending = { key = key, n = #keep, kind = kind }
    end
end

--- death.lua, alive again: a step that killed the player LIMIT times is skipped (once). True when Polestar moved on.
function M.after_revive()
    local p = rec.pending
    if not p then return false end
    rec.pending = nil
    if step_key() ~= p.key then return false end          -- the guide moved on by itself
    local g = package.loaded["quest/guide"]
    if type(g) ~= "table" or type(g.skip_current) ~= "function" then return false end
    local why = string.format("died %d times on this step within %d min", p.n, math.floor(M.WINDOW / 60))
    local ok, moved = pcall(g.skip_current, why)
    if ok and moved == true then
        rec.key, rec.times = nil, {}
        trail("step skipped: %s", why)
        pcall(function() require("actlog").console_warn("[Master Farmer - Polestar] " .. why .. " - skipped it in Polestar.") end)
        return true
    end
    trail("step skip refused after %d deaths on it", p.n)
    return false
end

function M.reset() rec.key, rec.times, rec.pending = nil, {}, nil end
function M._state() return rec end

return M
