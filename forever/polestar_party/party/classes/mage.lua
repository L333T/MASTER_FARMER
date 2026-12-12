-- ============================================================================
-- Master Farmer - Polestar Party
-- Mage class module
-- ============================================================================
-- ClassModule shape (party/classes.lua):
--   name          display name
--   supports(me)  true when `me` is this class: a roster Member (party/roster: Member.class is the class token, "MAGE") or the
--                 local player's game object (the class gate in party/classes.lua passes that; it reads get_class())
--   rotation      the rotation table: the product's existing rotations/mage.lua, loaded on first use (the module is required by
--                 the class gate before the product's other modules are, so nothing of the product is required at load)
--   party_buffs(me, members) -> { { spell_id, target_guid }, ... }
--                 Arcane Intellect for every member of `members` (Member[]) that does not have it, one entry per member in `members` order.
--                 Each entry is { spell_id, target_guid } by position AND as the fields spell_id / target_guid. The
--                 caller (Task 12's tick) decides when to cast (out of combat, mana, one per tick) and casts it with the product's
--                 own spell calls; nothing is cast here. Empty for a player who is not a Mage.
--     * the ids are Polestar's (Polestar/QoL/ClassSpells.lua MAGE, "Arcane Intellect" ranks 1-5; 0.2.59, user 2026-12-11 "DO NOT
--       implement any TBC code": the TBC rank 6 27126 and Arcane Brilliance rank 2 27127 are gone); the rank is the highest one this mage
--       knows (spellbook.family) whose learn level the member's level reaches - a high rank is refused for a low-level member
--       (smart.lua, buff randoms). A member of unknown level gets rank 1. Arcane Intellect not in the spellbook: empty.
--     * "has it" is the product's check: the aura ids of every rank and of Arcane Brilliance (auras.buff_up), and the aura NAME
--       as smart.lua's RANDOM.has_named reads it (a buff of a rank this mage does not know, e.g. a higher-rank buff from another
--       mage, is still the buff - the cast would be refused as "a more powerful spell is already active"). buffs.lua holds no name
--       check of its own (its upkeep moved to smart.lua), and smart.lua's is a file-local function of a shared file, so the few
--       lines are repeated here.
--     * only members that can be cast on now: online, a valid living game object (in object range), within BUFF_RANGE of me.
-- ============================================================================

local MAGE_CLASS_ID = 8      -- the class id the product's rotation table uses for MAGE (rotation.lua); the class gate passes a game object
local MAGE_TOKEN = "MAGE"    -- Member.class (party/roster)

local BUFF_RANGE = 30        -- yards from me to the member (Arcane Intellect range; smart.lua RANDOM.RANGE)

-- { spell id, learn level }: the "Arcane Intellect" ranks 1 to 5 (ids pinned by tests)
local ARCANE_INTELLECT = { { 1459, 1 }, { 1460, 14 }, { 1461, 28 }, { 10156, 42 }, { 10157, 56 } }
-- Arcane Brilliance (23028): a member with it has the buff too
local ARCANE_BRILLIANCE = { 23028 }
local BUFF_NAMES = { ["Arcane Intellect"] = true, ["Arcane Brilliance"] = true }

local mage = { name = "Mage", ARCANE_INTELLECT = ARCANE_INTELLECT }

-- the existing rotation, loaded when first read
local rotation_cache = nil
mage.rotation = setmetatable({}, { __index = function(_, key)
    if rotation_cache == nil then
        local ok, mod = pcall(require, "rotations/mage")
        rotation_cache = (ok and type(mod) == "table") and mod or false
    end
    return rotation_cache and rotation_cache[key] or nil
end })

local reported = {}
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] mage " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        if pcall(errorlog.error, "mage." .. where, tostring(err)) then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, msg) end
end

local function indexable(v)
    local t = type(v)
    return t == "table" or t == "userdata"
end

--- A call on a unit, guarded: the value or nil.
local function call(unit, method, ...)
    if not indexable(unit) then return nil end
    local ok, value = pcall(function(...) return unit[method](unit, ...) end, ...)
    if ok then return value end
    report("unit." .. method, value)
    return nil
end

--- True when `me` is a Mage: a Member (class token) or the local player's game object (class id). Anything else is false.
function mage.supports(me)
    if not indexable(me) then return false end
    local okc, token = pcall(function() return me.class end)
    if okc and type(token) == "string" then return token == MAGE_TOKEN end
    local ok, class_id = pcall(function() return me:get_class() end)
    return ok and class_id == MAGE_CLASS_ID
end

--- The rank ids this mage knows, as a set, or nil when the spellbook has no Arcane Intellect (or cannot be read).
local function known_ranks()
    local ok, book = pcall(require, "spellbook")
    if not ok or type(book) ~= "table" or type(book.family) ~= "function" then return nil end
    local okf, fam = pcall(book.family, "Arcane Intellect")
    if not okf or type(fam) ~= "table" then return nil end
    local set = {}
    for _, id in ipairs(type(fam.ranks) == "table" and fam.ranks or {}) do set[id] = true end
    if type(fam.id) == "number" then set[fam.id] = true end
    return next(set) ~= nil and set or nil
end

--- The highest known rank id a member of `level` can take, or nil.
local function rank_for(known, level)
    local reach = type(level) == "number" and level or 1
    local best
    for _, r in ipairs(ARCANE_INTELLECT) do
        if known[r[1]] and r[2] <= reach then best = r[1] end
    end
    return best
end

--- Does this unit have Arcane Intellect or Arcane Brilliance, by id (any rank) or by buff name?
local function has_buff(unit)
    local okA, auras = pcall(require, "auras")
    if okA and type(auras) == "table" and type(auras.buff_up) == "function" then
        local ids = {}
        for _, r in ipairs(ARCANE_INTELLECT) do ids[#ids + 1] = r[1] end
        for _, id in ipairs(ARCANE_BRILLIANCE) do ids[#ids + 1] = id end
        local ok, up = pcall(auras.buff_up, unit, ids)
        if ok and up == true then return true end
        if not ok then report("auras.buff_up", up) end
    end
    local list = call(unit, "get_buffs")
    if type(list) == "table" then
        for i = 1, #list do
            local b = list[i]
            if indexable(b) and BUFF_NAMES[b.buff_name] then return true end
        end
    end
    return false
end

function mage.party_buffs(me, members)
    local out = {}
    if not mage.supports(me) or type(members) ~= "table" then return out end
    local mine = type(me) == "table" and me.unit or nil
    if call(mine, "is_valid") ~= true then return out end
    local known = known_ranks()
    if not known then return out end
    for _, m in ipairs(members) do
        local unit = type(m) == "table" and m.online ~= false and m.unit or nil
        if unit ~= nil and call(unit, "is_valid") == true and call(unit, "is_dead_or_ghost") ~= true
            and call(unit, "is_dead") ~= true then
            local guid = call(unit, "get_guid")
            local d = call(mine, "distance_to", unit)
            local spell_id = rank_for(known, m.level)
            if type(guid) == "string" and guid ~= "" and type(d) == "number" and d <= BUFF_RANGE and spell_id
                and not has_buff(unit) then
                out[#out + 1] = { spell_id, guid, spell_id = spell_id, target_guid = guid }
            end
        end
    end
    return out
end

return mage
