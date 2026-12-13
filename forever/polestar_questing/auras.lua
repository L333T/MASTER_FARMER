-- ============================================================================
-- Master Farmer - Polestar Questing
-- Aura queries - one implementation, used by every rotation
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- Everything in this project asked about auras the same way:
--
--     if unit:has_debuff(CORRUPTION_IDS) ~= true then recast() end
--
-- which answers yes or no and nothing else. Two things follow from that, and
-- both cost uptime on every single mob.
--
-- 1. A DoT is only ever refreshed AFTER it has fallen off. The bot notices on
--    the tick after expiry, casts, and the mob spends that whole window with
--    no DoT on it. The same is true of every self buff: Mana Shield came back
--    a beat after it dropped, not before.
--
-- 2. Nothing could act on how long is left. "Refresh at three seconds" is not
--    expressible when the only answer is a boolean.
--
-- common/modules/buff_manager answers with remaining, stacks and duration,
-- and caches so that asking once per frame per unit is not a pile of game API
-- calls. This wraps it so callers get a uniform table, and falls back to the
-- old boolean calls when the module is not there.
--
-- WHY NOT A TIMER OF OUR OWN
--   buffs.lua used to reason that a self-kept timer drifts, is wrong after a
--   dispel it never hears about, and needs a duration table per rank. All of
--   that is still true. `remaining` here is the GAME's number, read fresh, so
--   it has none of those problems - it is the direct question, just with more
--   than one bit of answer.
--
-- CACHING AND STALENESS
--   A cached answer can be up to its cache duration old, which matters right
--   after casting: read "not active" from a stale entry and the bot recasts
--   something it just cast. Callers that act on the result are gated by their
--   own cooldowns (buffs.lua holds 1.2s between casts), which is longer than
--   the cache window used here. DEFAULT_MS is deliberately short for that
--   reason rather than tuned for the fewest API calls.

---@type izi_api
local izi = require("common/izi_sdk")

local auras = {}

-- Short enough that a buff cast this second is not still reported missing on
-- the next attempt, long enough that a rotation asking about six auras in one
-- frame does not make six trips into the game.
local DEFAULT_MS = 200

local NONE = { is_active = false, active = false, remaining = 0, stacks = 0, duration = 0 }

local function safe(fn)
    local ok, res = pcall(fn)
    if ok then
        return res
    end
    return nil
end

-- The module is resolved once and remembered, including the failure. Retrying
-- a require that has already failed, once per aura check per frame, is its own
-- performance problem.
local bm = nil
local bm_tried = false

local function manager()
    if bm_tried then
        return bm
    end
    bm_tried = true
    local ok, mod = pcall(require, "common/modules/buff_manager")
    if ok and type(mod) == "table" then
        bm = mod
    else
        bm = nil
    end
    return bm
end

--- Normalise to the shape callers read, whatever the source gave us.
local function shape(data)
    if type(data) ~= "table" then
        return nil
    end
    local active = data.is_active
    if type(active) ~= "boolean" then
        return nil
    end
    return {
        is_active = active,
        active = active,          -- both spellings, so call sites read naturally
        -- audit 1.19.0: buff_manager answers remaining in MS (.api buff_manager.lua);
        -- every *_expiring caller compares it with seconds
        remaining = (tonumber(data.remaining) or 0) / 1000,
        stacks = tonumber(data.stacks) or 0,
        duration = tonumber(data.duration) or 0,
    }
end

--- A result built from the old boolean calls, for a build with no buff_manager.
---
--- `remaining` is reported as a large number rather than 0 when the aura IS
--- up. Zero would read as "about to expire" to every caller that compares
--- against a threshold, and would turn a missing module into a permanent
--- refresh loop. Unknown time left must not look like no time left.
local function from_boolean(up)
    if up then
        return { is_active = true, active = true, remaining = math.huge, stacks = 1, duration = 0 }
    end
    return { is_active = false, active = false, remaining = 0, stacks = 0, duration = 0 }
end

local function ids_of(spec)
    if type(spec) == "table" then
        return spec
    end
    if type(spec) == "number" then
        return { spec }
    end
    return nil
end

-- ============================================================================
-- QUERIES
-- ============================================================================

--- Buff data for `unit`: { is_active, remaining, stacks, duration }.
---
--- `spec` is an array of spell ids (every rank of the same buff is fine - the
--- first one present answers) or a buff_db enum key.
function auras.buff(unit, spec, cache_ms)
    if not unit or spec == nil then
        return NONE
    end

    local m = manager()
    if m then
        local got = shape(safe(function()
            return m:get_buff_data(unit, spec, cache_ms or DEFAULT_MS)
        end))
        if got and got.is_active then
            return got
        end
        -- "Not active" is confirmed below before it is believed (2.40.0):
        -- buff_manager answering false for ids it does not track made a buff
        -- that WAS up read as missing, and it was re-cast every global.
        local ids_c = ids_of(spec)
        if got and not (ids_c and safe(function() return unit:has_buff(ids_c) end) == true) then
            return got
        end
    end

    local ids = ids_of(spec)
    if not ids then
        return NONE
    end
    return from_boolean(safe(function() return unit:has_buff(ids) end) == true)
end

--- Debuff data for `unit`. Same shape as auras.buff.
function auras.debuff(unit, spec, cache_ms)
    if not unit or spec == nil then
        return NONE
    end

    local m = manager()
    if m then
        local got = shape(safe(function()
            return m:get_debuff_data(unit, spec, cache_ms or DEFAULT_MS)
        end))
        if got and got.is_active then
            return got
        end
        local ids_c = ids_of(spec)
        if got and not (ids_c and safe(function() return unit:has_debuff(ids_c) end) == true) then
            return got
        end
    end

    local ids = ids_of(spec)
    if not ids then
        return NONE
    end
    return from_boolean(safe(function() return unit:has_debuff(ids) end) == true)
end

--- Either kind, for callers that do not care which it is.
function auras.aura(unit, spec, cache_ms)
    if not unit or spec == nil then
        return NONE
    end

    local m = manager()
    if m then
        local got = shape(safe(function()
            return m:get_aura_data(unit, spec, cache_ms or DEFAULT_MS)
        end))
        if got and got.is_active then
            return got
        end
        local ids_c = ids_of(spec)
        if got and not (ids_c and (safe(function() return unit:has_buff(ids_c) end) == true
            or safe(function() return unit:has_aura(ids_c) end) == true)) then
            return got
        end
    end

    local ids = ids_of(spec)
    if not ids then
        return NONE
    end
    -- has_buff first, then has_aura: a build that has only one of them still
    -- answers, and the project's own call sites already pair them this way.
    if safe(function() return unit:has_buff(ids) end) == true then
        return from_boolean(true)
    end
    return from_boolean(safe(function() return unit:has_aura(ids) end) == true)
end

-- ============================================================================
-- CONVENIENCE
-- ============================================================================

--- Is this buff up at all? The straight replacement for has_buff.
function auras.buff_up(unit, spec, cache_ms)
    return auras.buff(unit, spec, cache_ms).is_active
end

--- Is this debuff up at all? The straight replacement for has_debuff.
function auras.debuff_up(unit, spec, cache_ms)
    return auras.debuff(unit, spec, cache_ms).is_active
end

--- Is this aura up at all, buff or debuff?
function auras.aura_up(unit, spec, cache_ms)
    return auras.aura(unit, spec, cache_ms).is_active
end

--- Should this buff be (re)cast - missing, or with less than `secs` left?
---
--- This is the whole point of the module. `secs` of 0 or nil means "only when
--- it is actually gone", which is exactly the old behaviour, so a caller that
--- does not want early refresh is not forced into it.
function auras.buff_expiring(unit, spec, secs, cache_ms)
    local d = auras.buff(unit, spec, cache_ms)
    if not d.is_active then
        return true
    end
    if type(secs) ~= "number" or secs <= 0 then
        return false
    end
    return d.remaining < secs
end

--- Should this debuff be (re)applied - missing, or with less than `secs` left?
function auras.debuff_expiring(unit, spec, secs, cache_ms)
    local d = auras.debuff(unit, spec, cache_ms)
    if not d.is_active then
        return true
    end
    if type(secs) ~= "number" or secs <= 0 then
        return false
    end
    return d.remaining < secs
end

--- Same, for an aura of either kind.
function auras.aura_expiring(unit, spec, secs, cache_ms)
    local d = auras.aura(unit, spec, cache_ms)
    if not d.is_active then
        return true
    end
    if type(secs) ~= "number" or secs <= 0 then
        return false
    end
    return d.remaining < secs
end

--- True when the build has a real buff_manager behind these calls, so a caller
--- can tell "lots of time left" from "we cannot see the clock".
function auras.has_timings()
    return manager() ~= nil
end

-- 2026-12-06 BUFFS BY NAME (WoW Forever): proc auras whose ids are unconfirmed (Fingers of Frost, Missile Barrage, Arcane
-- Blast). game_object:get_buffs() -> buff[] { buff_name, buff_id, count } (live stub game_object.lua class buff; core.lua
-- alias buff_table). enUS names. The first id seen per name goes to the action log once, so it can be recorded in
-- docs/API_REQUESTS.md and replace the name match.
auras._named_seen = {}
-- 0.1.99 / PP 0.2.82 (user 2026-12-13, Forever aura ids): a named proc aura also matches these ids
auras.NAME_IDS = {
    ["Fingers of Frost"] = { 400669, 400670 },
    ["Missile Barrage"] = { 400588, 401736, 44401 },
}

-- 0.1.61 (R9, API audit 2026-12-09): the aura rows of a unit through the IZI buff_manager's cache
-- (common/modules/buff_manager, colon API: get_buff_cache / get_debuff_cache(unit) -> buff_manager_cache_data[]
-- { buff_id, buff_name, count, expire_time (core.game_time() ms), duration, is_undefined }, up to 100-600 ms old).
-- The game_object's own get_buffs / get_debuffs (the same row fields) only when the module cannot be loaded.
local function rows(unit, cache_fn, raw_fn)
    if not unit then return nil end
    local m = manager()
    if m and type(m[cache_fn]) == "function" then
        local ok, list = pcall(m[cache_fn], m, unit)
        if ok and type(list) == "table" then return list end
    end
    local ok, list = pcall(function() return unit[raw_fn](unit) end)
    if ok and type(list) == "table" then return list end
    return nil
end
--- Buff rows of `unit` ({ buff_id, buff_name, count, expire_time, ... }), or nil.
function auras.buff_rows(unit) return rows(unit, "get_buff_cache", "get_buffs") end
--- Debuff rows of `unit`, or nil.
function auras.debuff_rows(unit) return rows(unit, "get_debuff_cache", "get_debuffs") end

function auras.buff_stacks_named(unit, name)
    if not unit or type(name) ~= "string" then return 0 end
    local list = auras.buff_rows(unit)
    if type(list) ~= "table" then return 0 end
    for i = 1, #list do
        local b = list[i]
        local by_id = false
        local ids = auras.NAME_IDS[name]
        if type(b) == "table" and ids then
            for k = 1, #ids do if b.buff_id == ids[k] then by_id = true break end end
        end
        if type(b) == "table" and (b.buff_name == name or by_id) then
            if auras._named_seen[name] == nil then
                auras._named_seen[name] = b.buff_id or false
                local okE, el = pcall(require, "errorlog")
                if okE and type(el) == "table" and type(el.trail) == "function" then
                    pcall(el.trail, "rotation", "buff %q seen: id %s, %s stacks", name, tostring(b.buff_id), tostring(b.count))
                end
            end
            local n = tonumber(b.count) or 0
            return n > 0 and n or 1
        end
    end
    return 0
end

return auras
