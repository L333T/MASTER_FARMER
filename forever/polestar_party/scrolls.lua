-- ============================================================================
-- Master Farmer - Polestar Questing
-- scrolls.lua - use the looted and deciphered scrolls in the bags (1.2.182)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- User: "Create logic to always use looted and deciphered scrolls that are in
-- the players inventory." Item ids, level needs and buff spell ids were read
-- from Wowhead's Forever item / spell tooltips (2026-11-30).
--
--   stat scrolls (any class, I-IV)  on the player when that buff is missing
--   familiar (mage)                 the best one carried, when none is out
--   imbue (mage)                    on a staff / dagger / sword with no
--                                   temporary enchant
--   Scroll of Comprehension         when it unlocks a scroll in the bags
--   Minor Evocation                 mana at or under 50 %
--   Cryoblast (both)                on the fight's enemy, never where it would
--                                   break crowd control or pull
--   Confuse Beast / Rebuke Elemental  on a fighting enemy of that kind
--
-- NOT used (each needs a choice the bot cannot make): the weapon upgrade
-- scrolls (Saber / the Blade / Wit - they transform a dungeon weapon for
-- good), Liminal Passage (teleports to a party member), Khadgar's Unlocking,
-- Polymorph: Odd Melon (crowd control is the rotation's).
--
-- NOT proven in game: that an imbue scroll takes the weapon through
-- apply_container_item_to_inventory_slot (a scroll that does not ask for a
-- target is simply used, per the stub), and how Cryoblast is aimed (on the
-- enemy first, then at its position). A use is counted only when the scroll
-- leaves the bags; TRIES failures set that scroll aside for BLOCK s.
-- ============================================================================

local M = {}

M.TRIES = 3
M.BLOCK = 600.0           -- s a scroll that would not take is set aside
M.START_WAIT = 2.0        -- s for the use to show (consumed or casting)
M.STOP_WAIT = 4.0         -- s given to the walk to stop
M.AFTER_CAST = 1.0        -- s for the bag to update after the cast ends
M.SETTLE = 10.0           -- s after a use before its buff is believed missing
M.EVO_PCT = 50            -- Minor Evocation at or under this mana %
M.EVO_MANA = 300          -- ...and at least this much mana missing
local MAINHAND = 16
local MAGE = 8
local HOUR, HALF = 3600.0, 1800.0

-- best first; spell = the buff the scroll puts on the player
M.FAMILIARS = {
    { id = 277493, level = 25, spell = 1302303 },        -- Cat (+12 Int)
    { id = 277483, level = 16, spell = 1302285 },        -- Frog (+6)
    { id = 275069, level = 5, spell = 1296202 },         -- Rat (+2)
}
M.IMBUES = {
    { id = 277502, level = 46, weapon = "staff" },       -- Precision
    { id = 277501, level = 46, weapon = "staff" },       -- Greater Frost
    { id = 277500, level = 46, weapon = "staff" },       -- Greater Flame
    { id = 277494, level = 25, weapon = "staff" },       -- Accuracy
    { id = 277495, level = 25, weapon = "staff" },       -- Quickening
    { id = 277497, level = 25, weapon = "staff" },       -- Flame
    { id = 277496, level = 25, weapon = "staff" },       -- Balefrost
    { id = 277486, level = 16, weapon = "staff" },       -- Striking
    { id = 277485, level = 16, weapon = "staff" },       -- Frost
    { id = 277487, level = 16, weapon = "staff" },       -- Baleflame
    { id = 274947, level = 5, weapon = "staff" },        -- Lesser Flame
    { id = 277498, level = 25, weapon = "dagger" },      -- Manablade
    { id = 277488, level = 16, weapon = "dagger" },      -- Iceknife
    { id = 275067, level = 5, weapon = "dagger" },       -- Chillknife
    { id = 277489, level = 16, weapon = "sword" },       -- Spark
}
-- one list per stat, best rank first: { item, level needed, buff spell }
M.STATS = {
    { { 10309, 55, 12174 }, { 4425, 40, 8117 }, { 1477, 25, 8116 }, { 3012, 10, 8115 } },    -- Agility
    { { 10308, 50, 12176 }, { 4419, 35, 8098 }, { 2290, 20, 8097 }, { 955, 5, 8096 } },      -- Intellect
    { { 10305, 45, 12175 }, { 4421, 30, 8095 }, { 1478, 15, 8094 }, { 3013, 1, 8091 } },     -- Protection
    { { 10306, 45, 12177 }, { 4424, 30, 8114 }, { 1712, 15, 8113 }, { 1181, 1, 8112 } },     -- Spirit
    { { 10307, 50, 12178 }, { 4422, 35, 8101 }, { 1711, 20, 8100 }, { 1180, 5, 8099 } },     -- Stamina
    { { 10310, 55, 12179 }, { 4426, 40, 8120 }, { 2289, 25, 8119 }, { 954, 10, 8118 } },     -- Strength
}
M.COMPREHENSION = { id = 215257, spell = 435563, bonus = 15 }
M.EVOCATION = 213564
M.CRYOBLAST = { { id = 277499, level = 46 }, { id = 217495, level = 16 } }
M.DEBUFFS = {
    { id = 277484, level = 16, spell = 1309788, kind = "BEAST", fallback = 1 },        -- Confuse Beast
    { id = 277491, level = 25, spell = 1302301, kind = "ELEMENTAL", fallback = 4,      -- Rebuke Elemental
        max_level = 50 },
}

local pending, stopping = nil, nil
local tries, blocked = {}, {}         -- item id -> failures / time it may be tried again
local held, seen = {}, {}             -- buff key -> held until / seen up at least once

local function call(obj, name, ...)
    local f = obj and obj[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, obj, ...)
    if ok then return v end
    return nil
end

local function get(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function mod(name)
    local ok, m = pcall(require, name)
    if ok and type(m) == "table" then return m end
    return nil
end

local function now()
    return tonumber(get(function() return core.time() end)) or 0
end

local function trail(fmt, ...)
    local el = mod("errorlog")
    if el and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

local function merchant_open()
    if (tonumber(get(function() return core.game_ui.get_vendor_item_count() end)) or 0) > 0 then return true end
    return get(function() return core.inventory.can_merchant_repair() end) == true
end

local function casting(player)
    return call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true
end

local function free(player)
    if call(player, "is_dead_or_ghost") ~= false then return false end
    if call(player, "is_mounted") == true or casting(player) then return false end
    local healing = package.loaded["healing"]
    if type(healing) == "table" and type(healing.is_resting) == "function" and healing.is_resting() == true then
        return false                                    -- using a scroll would end the meal
    end
    if merchant_open() then return false end            -- a bag click would SELL
    return get(function() return core.game_ui.has_cursor_item() end) ~= true
end

--- item id -> its first bag entry
local function carried(player)
    local bags = mod("bags")
    local out = {}
    if not bags then return out end
    local list = bags.list(player)
    for i = 1, #list do
        local e = list[i]
        if e.item_id and not out[e.item_id] then out[e.item_id] = e end
    end
    return out
end

--- The bag entry of scroll `id` when it may be used now, else nil.
local function ready(player, have, id, level, t)
    local e = have[id]
    if not e then return nil end
    if level and (tonumber(call(player, "get_level")) or 0) < level then return nil end
    if blocked[id] and t < blocked[id] then return nil end
    local cd = call(player, "get_item_cooldown", id)
    if type(cd) == "number" and cd > 0 then return nil end
    return e
end

--- Is the buff of `key` (any of `spells`) missing and may be put up again?
--- A client that never shows the buff gets one scroll per `length`, not one
--- every SETTLE seconds.
local function buff_wanted(player, key, spells, t)
    local auras = mod("auras")
    local up = auras and get(function() return auras.buff_up(player, spells) end)
    if up == nil then return false end                  -- unreadable: never guessed
    if up == true then
        seen[key] = true
        return false
    end
    local h = held[key]
    if not h then return true end
    if seen[key] then return t >= h.settle end
    return t >= h.full
end

local function weapon_kind(player)
    local info = call(player, "get_item_at_inventory_slot", MAINHAND)
    local item = type(info) == "table" and info.object or nil
    if not item then return nil end
    local id = tonumber(call(item, "get_item_id"))
    if not id or id <= 0 then return nil end
    local ii = get(function() return core.quests.get_item_info(id) end)
    if type(ii) ~= "table" or ii.class_id ~= 2 then return nil end
    local sub = ii.subclass_id
    local kind = (sub == 10 and "staff") or (sub == 15 and "dagger") or ((sub == 7 or sub == 8) and "sword") or nil
    return kind, item
end

--- Main hand with no temporary enchant? nil / unreadable answers false.
local function unimbued(item)
    local left = call(item, "item_enchant_expiration")
    return type(left) == "number" and left <= 0
end

--- Does a Scroll of Comprehension open an undeciphered scroll in the bags?
local function unlocks(have)
    local cs, prof = mod("comprehend"), mod("professions")
    if not cs or not prof then return false end
    local ok, known, rank = pcall(prof.known, "comprehension")
    rank = ok and known == true and tonumber(rank) or nil
    if not rank then return false end
    for id, need in pairs(cs.SCROLLS) do
        if have[id] and need > rank and need <= rank + M.COMPREHENSION.bonus then return true end
    end
    return false
end

local function evocation_wanted(player)
    local power = mod("power")
    if not power or not power.has_mana(player) then return false end
    local pct = tonumber(get(function() return power.mana_pct(player) end))
    local max = tonumber(get(function() return power.mana_max(player) end))
    local cur = tonumber(get(function() return power.mana_current(player) end))
    return pct ~= nil and max ~= nil and cur ~= nil and pct <= M.EVO_PCT and (max - cur) >= M.EVO_MANA
end

-- A use is { e = bag entry, how = "self" | "unit" | "position" | "weapon",
-- cast = s, key / spells / length = the buff it puts up, unit, label }
local function use(e, how, cast, label, extra)
    local u = extra or {}
    u.e, u.how, u.cast, u.label = e, how, cast, label
    return u
end

local function pick_out_of_combat(player, have, t)
    local mage = call(player, "get_class") == MAGE
    if mage then
        local c = M.COMPREHENSION
        local e = ready(player, have, c.id, nil, t)
        if e and unlocks(have) and buff_wanted(player, "comprehension", { c.spell }, t) then
            return use(e, "self", 3.0, "Comprehension", { key = "comprehension", length = HOUR })
        end
        e = ready(player, have, M.EVOCATION, nil, t)
        if e and evocation_wanted(player) then return use(e, "self", 4.0, "Minor Evocation") end

        local spells = {}
        for _, f in ipairs(M.FAMILIARS) do spells[#spells + 1] = f.spell end
        for _, f in ipairs(M.FAMILIARS) do
            e = ready(player, have, f.id, f.level, t)
            if e then
                if buff_wanted(player, "familiar", spells, t) then
                    return use(e, "self", 3.0, "familiar", { key = "familiar", length = HOUR })
                end
                break
            end
        end

        local kind, weapon = weapon_kind(player)
        if kind and unimbued(weapon) and not (held.imbue and t < held.imbue.settle) then
            for _, s in ipairs(M.IMBUES) do
                e = s.weapon == kind and ready(player, have, s.id, s.level, t) or nil
                if e then return use(e, "weapon", 3.0, "imbue", { key = "imbue", length = HOUR }) end
            end
        end
    end
    for n, ranks in ipairs(M.STATS) do
        local spells = {}
        for i = 1, #ranks do spells[i] = ranks[i][3] end
        for _, r in ipairs(ranks) do
            local e = ready(player, have, r[1], r[2], t)
            if e then
                if buff_wanted(player, "stat" .. n, spells, t) then
                    return use(e, "unit", 0, "stat scroll", { key = "stat" .. n, length = HALF, unit = player })
                end
                break
            end
        end
    end
    return nil
end

local function enemy_of(player)
    local u = call(player, "get_target")
    if not u or call(u, "is_valid") ~= true then return nil end
    if call(u, "is_dead") == true or call(player, "can_attack", u) ~= true then return nil end
    if call(u, "is_in_combat") ~= true then return nil end
    return u
end

--- May a 5 yd area go off on `unit`? Unknown = no.
local function area_safe(player, unit)
    local ck, tg = mod("combatcheck"), mod("targeting")
    if not ck or not tg or type(tg.area_units) ~= "function" then return false end
    local units = get(function() return tg.area_units(player) end)
    local pos = call(unit, "get_position")
    if type(units) ~= "table" or not pos then return false end
    local ok, bad = pcall(function()
        return ck.breaks_cc(unit, 5, units, nil) or ck.unpulled_near(pos, 5, units, unit)
    end)
    return ok and bad == nil
end

local function creature_is(unit, d)
    local ok, enums = pcall(require, "common/enums")
    local want = ok and type(enums) == "table" and type(enums.creature_type) == "table"
        and enums.creature_type[d.kind] or d.fallback
    return call(unit, "get_creature_type") == want
end

local function pick_in_combat(player, have, t)
    if call(player, "get_class") ~= MAGE then return nil end
    local e = ready(player, have, M.EVOCATION, nil, t)
    if e and evocation_wanted(player) then return use(e, "self", 4.0, "Minor Evocation") end
    local unit = enemy_of(player)
    if not unit then return nil end
    for _, c in ipairs(M.CRYOBLAST) do
        e = ready(player, have, c.id, c.level, t)
        if e and area_safe(player, unit) then
            local how = (tries[c.id] or 0) == 0 and "unit" or "position"
            return use(e, how, 0.5, "Cryoblast", { unit = unit })
        end
    end
    local auras = mod("auras")
    for _, d in ipairs(M.DEBUFFS) do
        e = ready(player, have, d.id, d.level, t)
        if e and creature_is(unit, d) and auras
            and get(function() return auras.debuff_up(unit, { d.spell }) end) == false
            and (not d.max_level or (tonumber(call(unit, "get_level")) or 99) <= d.max_level) then
            return use(e, "unit", 2.5, "creature debuff", { unit = unit })
        end
    end
    return nil
end

local function send(u)
    local id = u.e.item_id
    local bags = mod("bags")
    if bags then bags.invalidate() end
    local fr = package.loaded["actlog"]
    if fr then fr.note("use_item", id) end
    local ok, r = pcall(function()
        if u.how == "self" then return core.input.use_item(id) end
        if u.how == "unit" then return core.input.use_item_target(id, u.unit) end
        if u.how == "position" then return core.input.use_item_position(id, u.unit:get_position()) end
        core.input.apply_container_item_to_inventory_slot(u.e.bag, u.e.slot, MAINHAND)
        return true      -- false also means "used with no target asked": the bag count decides
    end)
    return ok and r ~= false
end

local function release()
    local mv = package.loaded["movement"]
    if type(mv) == "table" and type(mv.release) == "function" then pcall(mv.release) end
end

local function failed(id, label, t)
    tries[id] = (tries[id] or 0) + 1
    trail("%s (item %d) not used (try %d of %d)", label, id, tries[id], M.TRIES)
    if tries[id] >= M.TRIES then tries[id], blocked[id] = nil, t + M.BLOCK end
end

local function done(p, t)
    trail("%s used (item %d)", p.label, p.id)
    tries[p.id] = nil
    if p.key then held[p.key] = { settle = t + M.SETTLE, full = t + p.length } end
end

--- The scroll sent last: true while it still holds the update.
local function watch(player, t)
    local p = pending
    local bags = mod("bags")
    bags.invalidate()
    local consumed = bags.count(p.id) < p.count
    if casting(player) then
        p.cast_seen, p.t = true, t                  -- the bag may update just after the cast
        return true
    end
    -- an item leaves the bags when its cast ends, so the cast is over here
    if consumed then
        done(p, t)
    elseif t - p.t < (p.cast_seen and M.AFTER_CAST or M.START_WAIT) then
        return true
    else
        get(function() return core.input.stop_spell_target() end)
        failed(p.id, p.label, t)
    end
    pending = nil
    if p.locked then release() end
    return false
end

--- One update. True while a scroll is being used (the update is taken).
function M.tick(player)
    if not player then return false end
    if call(player, "is_dead_or_ghost") == true then
        pending, stopping, held = nil, nil, {}          -- death removes the buffs
        return false
    end
    local t = now()
    if pending then return watch(player, t) end
    if not free(player) then return false end

    local have = carried(player)
    if next(have) == nil then return false end
    local fighting = call(player, "is_in_combat") == true
    local u
    if fighting then u = pick_in_combat(player, have, t) else u = pick_out_of_combat(player, have, t) end
    if not u then
        stopping = nil
        return false
    end

    local id = u.e.item_id
    local mv = mod("movement")
    if u.cast > 0 then
        local moving = call(player, "is_moving") == true
            or (not fighting and mv and type(mv.is_moving) == "function" and mv.is_moving() == true)
        if moving then
            if fighting then return false end           -- combat movement is not interrupted
            if stopping and stopping.id == id and t - stopping.t > M.STOP_WAIT then
                stopping = nil
                blocked[id] = t + 30
                return false
            end
            if not stopping or stopping.id ~= id then stopping = { id = id, t = t } end
            if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
            return true
        end
        if mv and type(mv.prepare_cast) == "function" then pcall(mv.prepare_cast, nil, u.cast + 0.3) end
    end
    stopping = nil

    local count = mod("bags").count(id)
    if not send(u) then
        if u.cast > 0 then release() end
        failed(id, u.label, t)
        return false
    end
    pending = { id = id, count = count, t = t, key = u.key, length = u.length, label = u.label, locked = u.cast > 0 }
    return true
end

function M.reset()
    pending, stopping = nil, nil
    tries, blocked, held, seen = {}, {}, {}, {}
end

return M
