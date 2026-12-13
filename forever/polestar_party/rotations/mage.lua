-- ============================================================================
-- Master Farmer - Polestar Questing
-- Mage grind filler + OOC buffs (WoW Forever)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- Spell rank-1 IDs are registered with spellbook.define. The scanner saves the
-- highest known rank and Class-tab toggles feed izi.advanced_sequence.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

---@type enums
local enums = require("common/enums")

-- 2.312.0: common/modules/spell_queue no longer loaded (unused; core API casts)

local consumables = require("data/consumables")
local gui = require("gui")
local resting = require("resting")
local racials = require("racials")
local state = require("state")
local spellbook = require("spellbook")
local auras = require("auras")
local targeting = require("targeting")

local mage = {}

-- Highest rank first. Rest eats and drinks these before any other food.
function mage.preferred_food_ids()
    return consumables.CONJURED_FOOD_ITEM_IDS
end

function mage.preferred_drink_ids()
    return consumables.CONJURED_WATER_ITEM_IDS
end

local function make(ids, track_buff, track_debuff)
    local spell = izi.spell(ids)
    if not spell then
        return nil
    end
    if track_buff and spell.track_buff then
        spell:track_buff(ids)
    end
    if track_debuff and spell.track_debuff then
        spell:track_debuff(ids)
    end
    return spellbook.watch(spell, ids, track_buff, track_debuff)
end

local frostbolt = make({ 25304, 10181, 10180, 10179, 8408, 8407, 8406, 7322, 837, 205, 116 })
local fireball = make({ 25306, 10151, 10150, 10149, 10148, 8402, 8401, 8400, 3140, 145, 143, 133 })
local arcane_missiles = make({ 25345, 10212, 10211, 8417, 8416, 5145, 5144, 5143 })
local fire_blast = make({ 10199, 10197, 8413, 8412, 2138, 2137, 2136 })
local scorch = make({ 10207, 10206, 10205, 8446, 8445, 8444, 2948 })
local pyroblast = make({ 18809, 12526, 12525, 12524, 12523, 12522, 12505, 11366 })
local flamestrike = make({ 10216, 10215, 8423, 8422, 2121, 2120 })
-- WoW Forever: Blizzard 10 (user 2026-12-05: one spell). The Forever sources list 6 ranks (10, 6141, 8427, 10185-10187,
-- docs/AUTO_DUNGEON_MAGE_ENGINE_SOURCES.md) - unresolved; best_id collects learned ranks by their shared base id, so the
-- highest learned rank is cast either way.
local blizzard = make({ 10 })
local cone_of_cold = make({ 10161, 10160, 10159, 8492, 120 })
local frost_nova = make({ 1310354, 1220855, 10230, 6131, 865, 122 }, false, true)   -- 0.2.82: + Forever ids
-- WoW Forever: the talent (1312002) is rank 1, the trainer sells ranks 2-6
local ice_lance = make({ 1240047, 1240046, 1240045, 1240044, 400640, 1312002 })
local blast_wave = make({ 11113 })
-- Ice Barrier, rank 4 down to rank 1 (WoW Forever).
--
-- The id list was already here and nothing used it - it was left behind when
-- the Class tab checkbox was removed. It is a maintained self buff now, kept
-- up alongside the armour and Arcane Intellect rather than being a rotation
-- toggle.
local ICE_BARRIER_IDS = { 13033, 13032, 13031, 11426 }
local ice_barrier = make(ICE_BARRIER_IDS, true, false)
local mana_shield = make({ 10193, 10192, 10191, 8495, 8494, 1463 }, true, false)
local ice_armor = make({ 10220, 10219, 7320, 7302 }, true, false)
local frost_armor = make({ 7301, 7300, 168 }, true, false)
local mage_armor = make({ 22783, 22782, 6117 }, true, false)
local arcane_intellect = make({ 10157, 10156, 1461, 1460, 1459 }, true, false)
local evocation = make({ 12051 }, true, false)
local counterspell = make({ 2139 })
local presence_of_mind = make({ 12043 }, true, false)
local combustion = make({ 11129 }, true, false)
local arcane_power = make({ 12042 }, true, false)
local cold_snap = make({ 12472 })          -- 11958 is Ice Block on Forever
local conjure_water = make(consumables.CONJURE_WATER_SPELL_IDS)
local conjure_food = make(consumables.CONJURE_FOOD_SPELL_IDS)

spellbook.define({
    frostbolt = 116,
    ice_barrier = 11426,
    fireball = 133,
    arcane_missiles = 5143,
    fire_blast = 2136,
    scorch = 2948,
    pyroblast = 11366,
    flamestrike = 2120,
    blizzard = 10,
    cone_of_cold = 120,
    frost_nova = 122,
    ice_lance = 1312002,
    blast_wave = 11113,
    mana_shield = 1463,
    ice_armor = 7302,
    frost_armor = 168,
    mage_armor = 6117,
    arcane_intellect = 1459,
    evocation = 12051,
    counterspell = 2139,
    presence_of_mind = 12043,
    combustion = 11129,
    arcane_power = 12042,
    cold_snap = 12472,
    conjure_water = 5504,
    conjure_food = 587,
})

local function live(key, fallback)
    local sp = spellbook.spell(key)
    if sp then
        return sp
    end
    return fallback
end

--- 0.1.50: the rotation's Counterspell spell object (highest learned rank) for counterspell.lua
function mage.counterspell() return live("counterspell", counterspell) end

function mage.class_id()
    return enums.class_id.MAGE
end

function mage.label()
    return "Mage"
end

function mage.combat_range(player)
    local bolt = live("frostbolt", frostbolt)
    if bolt and type(bolt.maximum_range) == "number" and bolt.maximum_range > 0 then
        return bolt.maximum_range
    end
    local ball = live("fireball", fireball)
    if ball and type(ball.maximum_range) == "number" and ball.maximum_range > 0 then
        return ball.maximum_range
    end
    return 30
end

-- ============================================================================
-- COMBAT MOVEMENT PROFILE
-- ============================================================================
-- Frost Nova ranks + Frostbite. A target carrying one of these is held in
-- place, which is the moment a mage wants to be walking out of melee.
local FROZEN_IDS = { 1310354, 1220855, 10230, 6131, 865, 122, 12494 }      -- 2026-12-06: + Frostbite's freeze
-- Cone of Cold ranks: a successful cast means the pack is snared right now.
local COLD_IDS   = { 10161, 10160, 10159, 8492, 120 }

local function id_in(list, id)
    if not id then return false end
    for i = 1, #list do
        if list[i] == id then return true end
    end
    return false
end

local function target_frozen(target)
    if not target then return false end
    local ranks = spellbook.ranks("frost_nova")
    if type(ranks) == "table" and #ranks > 0 then
        if auras.debuff_up(target, ranks) then
            return true
        end
    end
    return auras.debuff_up(target, FROZEN_IDS)
end

--- Rules the combat movement controller applies for this class (§17).
--- It decides WHEN to reposition (range bands, prediction, hysteresis); this
--- only answers WHETHER backing out of melee is the right play right now.
--- How far out to look for something to fight.
---
--- A caster opens from where it is already standing, so a wide
--- scan costs nothing and gives the rotation time to start a cast.
function mage.scan_range(player)
    return 35
end

function mage.combat_profile()
    return {
        name         = "mage",
        melee_danger = 8,       -- inside this, a caster is in trouble
        melee_safe   = 12,      -- walk out to here, then stop (hysteresis)
        should_retreat = function(ctx)
            local target = ctx.target
            if not target then return false end
            -- nothing is actually on us: stand and cast
            if ctx.melee_count < 1 and ctx.distance > 8 then return false end
            -- the target is held: this is the window to walk out
            if target_frozen(target) then return true end
            -- 1.16.0 (improvement 10): a slowed / held enemy still walking at
            -- us inside 8 yd - back off now, not once it is in melee
            if ctx.approaching and ctx.slowed and not ctx.casting and (ctx.distance or 99) <= 8 then return true end
            -- Cone of Cold just landed: the pack is snared, same window
            if ctx.last_spell_age and ctx.last_spell_age <= 2.0 then
                if id_in(COLD_IDS, ctx.last_spell_id) then return true end
                if id_in(FROZEN_IDS, ctx.last_spell_id) then return true end
            end
            return false
        end,
    }
end

-- ----------------------------------------------------------------------------
-- 1.7.9 POLYMORPH (user: "if the player is a Mage in combat with 2 or more
-- enemy targets at or above the player's level, always Polymorph (12825) one
-- of them while the other is being killed")
-- ----------------------------------------------------------------------------
-- In the fight's pack (targeting.combat_scan: units in combat targeting the
-- player), 2+ alive at or above the player's level and no sheep yet: one that
-- is NOT the target being killed, a Beast / Humanoid / Critter (the only
-- types Polymorph takes), at or above the player's level first, gets 12825
-- through the core API (spellcheck.core_cast: core.spell_book checks,
-- core.input.cast_target_spell). One try per unit every POLY_RETRY s; the
-- game refuses what it will not cast. targeting leaves the sheep out of the
-- attacker / pack lists while anything else fights (no hits that break it).
-- audit R1: the highest Polymorph rank the character owns (not one fixed id),
-- (core_castable probing; Blizzard and Cone of Cold use the spellbook scan: spellbook.best_id)
local POLY_IDS = { 12826, 12825, 12824, 118 }
local function poly_rank(spellcheck)
    if type(spellcheck.core_castable) ~= "function" then return nil end
    for i = 1, #POLY_IDS do
        local ok, why = spellcheck.core_castable(POLY_IDS[i], nil, { skip_casting = true, skip_gcd = true })
        if ok or why ~= "not learned" then return POLY_IDS[i] end
    end
    return nil
end
local POLY_RETRY = 4.0
local POLY_TYPES = nil
local poly_try = {}
local function polymorphable(u)
    if POLY_TYPES == nil then
        local ct = type(enums.creature_type) == "table" and enums.creature_type or {}
        POLY_TYPES = { [ct.BEAST or 1] = true, [ct.HUMANOID or 7] = true, [ct.CRITTER or 8] = true }
    end
    local ok, t = pcall(function() return u:get_creature_type() end)
    return ok and POLY_TYPES[t] == true
end
local function guid(u)
    local ok, g = pcall(function() return u:get_guid() end)
    return ok and g or nil
end
local function alive(u)
    local ok, v = pcall(function() return u:is_valid() == true and u:is_dead_or_ghost() ~= true end)
    return ok and v == true
end
local function level(u)
    local ok, v = pcall(function() return u:get_level() end)
    return ok and tonumber(v) or 0
end

--- 1.2.169: the units the area / sheep safety checks look at (targeting.area_units); the pull
--- only when that cannot be read.
--- 0.1.10 (audit L6): a unit's position, nil when it is gone (despawned / invalid) - never raises.
local function pos_of(u)
    if not alive(u) then return nil end
    local ok, p = pcall(function() return u:get_position() end)
    return ok and p or nil
end

local function area_of(player, pack)
    local ok, list = pcall(function() return targeting.area_units(player) end)
    if ok and type(list) == "table" and #list > 0 then return list end
    return pack or {}
end

-- 1.7.15 BLINK AWAY (option "Blink Away", Class tab): an enemy fighting the
-- player (the target or one of the pack) within BLINK_YD, Blink learned and
-- off cooldown (spellcheck.core_castable), not already running or resting:
-- movement.blink_away runs the turn / run / Blink / stop / face sequence. One
-- start every BLINK_GAP s at most.
local BLINK_YD, BLINK_GAP = 5, 3.0
local blink_t = -1e9
function mage.escape(player, target, pack)
    -- 0.1.46: escape.lua's AXIOM ground survey (cliffs, slopes, other mobs) for the Frost Nova walk-back and Blink
    do
        local okE, esc = pcall(require, "escape")
        if okE and type(esc) == "table" and type(esc.tick) == "function" then pcall(esc.tick, player) end
    end
    -- 0.1.53 (user 2026-12-08): keep out of melee range - kite.lua steps back while the attacker is frozen or slowed
    do
        local okK, kite = pcall(require, "kite")
        if okK and type(kite) == "table" and type(kite.tick) == "function" then
            local okt, stepped = pcall(kite.tick, player, gui)
            if okt and stepped == true then return true end
        end
    end
    if not (type(gui.is_on) == "function" and gui.is_on("blink_away")) then return false end
    if gui.is_on("rotation_only") == true then return false end      -- 0.1.32 (audit TC-01): the player steers
    -- 1.26.0 (user): no Blink Away in the water - attack, kill and loot
    local ok_sw, sw = pcall(function() return core.character.is_swimming() end)
    if ok_sw and sw == true then return false end
    local ok_m, movement = pcall(require, "movement")
    if not ok_m or type(movement) ~= "table" or type(movement.blink_away) ~= "function" then return false end
    if movement.blinking and movement.blinking() then return true end      -- the sequence owns the tick
    if (type(movement.backpedaling) == "function" and movement.backpedaling()) then return false end
    local now = izi.now()
    if now - blink_t < BLINK_GAP then return false end
    local near, near_d = nil, nil
    local function consider(u)
        if not alive(u) then return end
        local ok, d = pcall(function() return player:distance_to(u) end)
        if ok and type(d) == "number" and d <= BLINK_YD and (near_d == nil or d < near_d) then near, near_d = u, d end
    end
    if target then consider(target) end
    for i = 1, #(pack or {}) do consider(pack[i]) end
    if not near then return false end
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_castable) ~= "function" then return false end
    if spellcheck.core_castable(1953, nil) ~= true then return false end
    blink_t = now
    -- 0.1.46 (user 2026-12-08): only to a landing escape.lua checked - no cliff or drop, no slope it cannot climb, not
    -- toward another mob or attacker, the target still in casting range. None fits: no Blink Away (the rotation goes on)
    local okE, esc = pcall(require, "escape")
    local landing = okE and type(esc) == "table" and type(esc.blink_landing) == "function"
        and select(2, pcall(esc.blink_landing, player)) or nil
    if type(landing) ~= "table" then return false end
    return movement.blink_away(near, landing) == true
end

-- 2026-12-06 (Forever mage plan): the 1.7.28 Water Elemental hook (mage.pet: Waterbolt 31707, Freeze 33395) is removed -
-- Summon Water Elemental is a TBC spell, not on WoW Forever. rotation.tick treats the pet hook as optional.

-- 0.1.12 AREA SPELLS (user 2026-12-05, "this coding style for casting AoE spells"): Blizzard and Cone of Cold are
-- cast by this hook alone (catalog `module = true`), each the highest rank the spellbook scan found
-- (spellbook.best_id), when it hits at least the "Area of effect at enemies" slider's count (3 when the slider
-- cannot be read). Blizzard first, then Cone of Cold.
--   Blizzard (WoW Forever 10)   every enemy within range is tried as the centre; the one that covers the most
--                               enemies within RADIUS wins (find_best_aoe_position). Channelled 8 s: the walk is
--                               held, nothing else is cast over it, never next to a sheep, another crowd control
--                               that breaks on damage, or an enemy that is not fighting.
--   Cone of Cold (120, 8492,    the enemies within RANGE in the arc in front of the player (count_targets_in_cone:
--   10159, 10160, 10161)        spell_helper:is_spell_within_angle per enemy; when it cannot answer, the dot product
--                               of the player's facing - get_rotation, radians - with the direction to the enemy
--                               against cos(HALF) degrees). Never with a sheep in the arc. The player is never
--                               turned for it.
-- Enemies come from izi.enemies(radius) (izi_sdk: enemies around the player). Sheep never count and never centre.
local AOE = {
    N = 3,
    BLIZ = { RANGE = 30, RADIUS = 8, CHANNEL_S = 8.0, HOLD_PAD = 0.2, GAP = 1.0, SHEEP_PAD = 2 },
    -- Cone of Cold: a 10 yd cone, 90 degrees wide (the catalog's angle = 90, half 45)
    CONE = { RANGE = 10, HALF = 45, GAP = 1.0 },
    bliz_t = -1e9,           -- the last Blizzard attempt (GAP)
    bliz_cast_t = -1e9,      -- the last Blizzard that went out (the channel)
    cone_t = -1e9,           -- the last Cone of Cold attempt
}
mage.AOE = AOE

local function aoe_need()
    local ok, n = pcall(gui.slider, "sp_aoe", AOE.N)
    if ok and type(n) == "number" and n >= 1 then return math.floor(n) end
    return AOE.N
end

local function spell_on(name, gui_key)
    local ok_sm, smart = pcall(require, "smart")
    if ok_sm and type(smart) == "table" and type(smart.is_enabled) == "function" then
        if smart.is_enabled(name, gui_key == nil) then return true end
    end
    return gui_key ~= nil and type(gui.is_on) == "function" and gui.is_on(gui_key) == true
end

local function sheeped(u)
    return targeting.is_polymorphed ~= nil and targeting.is_polymorphed(u) == true
end

--- The living enemies within `radius` yd of the player that are not sheep, with their positions.
local function aoe_enemies(radius)
    local ok, list = pcall(izi.enemies, radius)
    local out = {}
    if not ok or type(list) ~= "table" then return out end
    for i = 1, #list do
        local u = list[i]
        local p = pos_of(u)
        if p and not sheeped(u) then out[#out + 1] = { unit = u, pos = p } end
    end
    return out
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
end

--- The enemy position that, as the spell's centre, covers the most enemies within spell_radius (only centres
--- within max_range of `origin`). Returns the position and the count.
local function find_best_aoe_position(spell_radius, enemies, origin, max_range)
    local best_pos, best_count = nil, 0
    for i = 1, #enemies do
        local centre = enemies[i].pos
        if not max_range or flat(origin, centre) <= max_range then
            local count = 0
            for j = 1, #enemies do
                if flat(centre, enemies[j].pos) <= spell_radius then count = count + 1 end
            end
            if count > best_count then best_pos, best_count = centre, count end
        end
    end
    return best_pos, best_count
end
mage._find_best_aoe_position = find_best_aoe_position

--- How many enemies stand within `range` yd of `origin` and within `half_angle` degrees of the player's facing.
local function count_targets_in_cone(id, player, origin, half_angle, range, enemies)
    local okr, rot = pcall(function() return player:get_rotation() end)
    rot = okr and tonumber(rot) or nil
    local dx, dy = rot and math.cos(rot), rot and math.sin(rot)
    local cos_threshold = math.cos(math.rad(half_angle))
    local count = 0
    for i = 1, #enemies do
        local e = enemies[i]
        local tx, ty = e.pos.x - origin.x, e.pos.y - origin.y
        local dist = math.sqrt(tx * tx + ty * ty)
        if dist <= range then
            local inside = nil
            local ok_s, spellcheck = pcall(require, "spellcheck")
            if ok_s and type(spellcheck) == "table" and type(spellcheck.within_angle) == "function" then
                local okw, v = pcall(spellcheck.within_angle, id, player, e.unit, origin, e.pos)
                if okw and v ~= nil then inside = v == true end
            end
            if inside == nil then
                if dist < 0.5 then
                    inside = true                       -- standing on the player: the cone hits it
                elseif dx then
                    inside = (dx * tx + dy * ty) / dist >= cos_threshold
                else
                    inside = false
                end
            end
            if inside then count = count + 1 end
        end
    end
    return count
end
mage._count_targets_in_cone = count_targets_in_cone

local function trail(fmt, ...)
    local ok_e, elog = pcall(require, "errorlog")
    if ok_e and type(elog) == "table" and type(elog.trail) == "function" then pcall(elog.trail, "act", fmt, ...) end
end

AOE.BLIZ_SETTLE = 1.5          -- 0.1.33 (audit TC-03): longest wait for the walk to stop before Blizzard
-- 0.1.63: why Blizzard was not cast, once per DECLINE_GAP s (the debug log had no answer to "Blizzard not casting")
AOE.DECLINE_GAP, AOE.decline_t = 15, -1e9
function AOE.decline(why, hits, need)
    local now = izi.now()
    if now - AOE.decline_t < AOE.DECLINE_GAP then return end
    AOE.decline_t = now
    trail("Blizzard not cast: %s - %d enemies under the best centre, need %d (the Area of effect slider; a party with 2+ frost-slowed enemies needs 2 - 0.2.51)", tostring(why),
        tonumber(hits) or 0, tonumber(need) or 0)
end
local function cast_blizzard(player, target, need, spellcheck, now)
    if not spell_on("Blizzard", "blizzard") then return false end
    if now - AOE.bliz_t < AOE.BLIZ.GAP then return false end
    if now - AOE.bliz_cast_t < AOE.BLIZ.CHANNEL_S then return false end      -- the 8 s channel
    local id = spellbook.best_id("blizzard")
    if not id then return false end
    local mypos = pos_of(player)
    if not mypos then return false end
    local B = AOE.BLIZ
    local enemies = aoe_enemies(B.RANGE + B.RADIUS)
    if #enemies < need then
        if #enemies >= 2 then AOE.decline("too few enemies in range", #enemies, need) end
        return false
    end
    local pos, hits = find_best_aoe_position(B.RADIUS, enemies, mypos, B.RANGE)
    if not pos or hits < need then
        AOE.decline("enemies too spread out", hits, need)
        return false
    end
    local around = area_of(player, {})
    for i = 1, #around do
        local u = around[i]
        if sheeped(u) then
            local sp = pos_of(u)
            if sp and flat(sp, pos) <= B.RADIUS + B.SHEEP_PAD then AOE.decline("a sheep under it", hits, need) return false end
        end
    end
    local all = {}
    for i = 1, #around do all[#all + 1] = around[i] end
    for i = 1, #enemies do all[#all + 1] = enemies[i].unit end
    local ok_ck, ck = pcall(require, "combatcheck")
    if ok_ck and type(ck) == "table" and type(ck.breaks_cc_at) == "function"
        and ck.breaks_cc_at(pos, B.RADIUS, all) then AOE.decline("crowd control under it", hits, need) return false end
    if ok_ck and type(ck) == "table" and type(ck.unpulled_near) == "function"
        and ck.unpulled_near(pos, B.RADIUS, all, target) then AOE.decline("an unpulled mob under it", hits, need) return false end
    local ok_m, movement = pcall(require, "movement")
    local held = false
    if ok_m and type(movement) == "table" and type(movement.prepare_ground) == "function"
        and not (type(gui.is_on) == "function" and gui.is_on("rotation_only")) then
        movement.prepare_ground(pos, B.CHANNEL_S + B.HOLD_PAD)
        held = true
        -- 0.1.33 (audit TC-03): the hold's stop may be deferred (awaiting path / fresh leg). This tick only asks for it;
        -- the channel goes out on a later tick once movement.is_moving() says still (an unreadable answer waits).
        -- AOE.bliz_t is not set, so the next tick comes straight back here; BLIZ_SETTLE bounds the wait.
        local okw, walking = pcall(function() return type(movement.is_moving) == "function" and movement.is_moving() end)
        if not okw or walking ~= false then
            AOE.bliz_wait = AOE.bliz_wait or now
            if now - AOE.bliz_wait <= AOE.BLIZ_SETTLE then return true end
            AOE.bliz_wait = nil
            AOE.bliz_t = now
            if type(movement.release) == "function" then pcall(movement.release) end
            return false
        end
    end
    local sent, meta = spellcheck.core_cast_position(id, pos, { stand = true })
    if sent == true then
        AOE.bliz_wait = nil
        AOE.bliz_t = now
        AOE.bliz_cast_t = now
        trail("Blizzard (%d): %d enemies under it (need %d)", id, hits, need)
        return true
    end
    -- 0.1.63 (user 2026-12-09: "Blizzard spell not casting"): the hold stops the walk and is_moving answers false at
    -- once, but the cast gate waits spellcheck.STILL_S after ANY movement - the first try was refused "core: moving",
    -- the hold released and the walk went on, every time the mage had been moving. Within BLIZ_SETTLE the refusal for
    -- movement keeps the hold and the next tick tries again.
    local why = type(meta) == "table" and tostring(meta.reason or "") or ""
    if held and why == "core: moving" then
        AOE.bliz_wait = AOE.bliz_wait or now
        if now - AOE.bliz_wait <= AOE.BLIZ_SETTLE then return true end
    end
    AOE.bliz_wait = nil
    AOE.bliz_t = now
    AOE.decline("cast refused (" .. (why ~= "" and why or "sent false") .. ")", hits, need)
    if held and type(movement.release) == "function" then pcall(movement.release) end
    return false
end

local function cast_cone(player, need, spellcheck, now)
    if not spell_on("Cone of Cold", nil) then return false end
    if now - AOE.cone_t < AOE.CONE.GAP then return false end
    local id = spellbook.best_id("cone_of_cold")
    if not id then return false end
    local mypos = pos_of(player)
    if not mypos then return false end
    local C = AOE.CONE
    local enemies = aoe_enemies(C.RANGE + 2)
    if #enemies < need then return false end
    local hits = count_targets_in_cone(id, player, mypos, C.HALF, C.RANGE, enemies)
    if hits < need then return false end
    -- a sheep in the arc would wake up
    local around = area_of(player, {})
    local sheep = {}
    for i = 1, #around do
        local p = sheeped(around[i]) and pos_of(around[i]) or nil
        if p then sheep[#sheep + 1] = { unit = around[i], pos = p } end
    end
    if #sheep > 0 and count_targets_in_cone(id, player, mypos, C.HALF, C.RANGE, sheep) > 0 then return false end
    AOE.cone_t = now
    if spellcheck.core_cast(id, player) == true then
        trail("Cone of Cold (%d): %d enemies in the cone (need %d)", id, hits, need)
        return true
    end
    return false
end

-- ----------------------------------------------------------------------------
-- 0.1.98 / PP 0.2.81 (user 2026-12-13, Frost Mage rotation as spells are available and enabled):
--   * single target: Cone of Cold at 5 stacks of Winter's Chill on the target when it is in close range (in the cone)
--   * AoE (the Area of effect slider, 3 by default): enemies packed on the Mage and not frozen - Arcane Explosion /
--     Frost Nova (smart.lua's aoe / control roles) go first and Frost Nova's walk-back steps out; then Flamestrike
--     (ticked and known) into the pack, then Blizzard, then Cone of Cold
-- ----------------------------------------------------------------------------
AOE.CHILL_STACKS = 5
AOE.CHILL_NAME = "Winter's Chill"
AOE.PACKED_YD = 8
AOE.FREEZE_IDS = { 12494, 122, 865, 6131, 10230, 1220855, 1310354 }
AOE.CHILL_ID = 12579           -- 0.2.82: Winter's Chill aura id (user 2026-12-13)
AOE.FLAME = { RANGE = 30, RADIUS = 8, GAP = 8.0, CAST_S = 3.0 }
AOE.flame_t = -1e9

--- Winter's Chill stacks on `u` (0 when absent / unreadable).
function mage.chill_stacks(u)
    local ok_a, auras = pcall(require, "auras")
    local rows = ok_a and type(auras) == "table" and type(auras.debuff_rows) == "function" and auras.debuff_rows(u) or nil
    if type(rows) ~= "table" then return 0 end
    for i = 1, #rows do
        local r = rows[i]
        if type(r) == "table" and (r.buff_id == AOE.CHILL_ID or r.buff_name == AOE.CHILL_NAME) then
            local n = tonumber(r.count) or 0
            return n > 0 and n or 1
        end
    end
    return 0
end

local function frozen_unit(u)
    local ok_a, auras = pcall(require, "auras")
    if not ok_a or type(auras) ~= "table" or type(auras.debuff_up) ~= "function" then return false end
    return auras.debuff_up(u, AOE.FREEZE_IDS) == true
end

--- Does `u` target the player?
local function targets_me(player, u)
    local ok_t, t = pcall(function() return u:get_target() end)
    if not ok_t or not t then return false end
    local ok_a, a = pcall(function() return t:get_guid() end)
    local ok_b, b = pcall(function() return player:get_guid() end)
    return ok_a and ok_b and a ~= nil and a == b
end

--- Single target: Cone of Cold on a target within the cone's reach that has 5 Winter's Chill stacks, or (0.1.99 / PP 0.2.82,
--- user 2026-12-13: "When a melee mob reaches you, hit it with Cone of Cold") a mob that reached the Mage and targets it.
local function cone_chill(player, target, spellcheck, now)
    if not spell_on("Cone of Cold", nil) then return false end
    if now - AOE.cone_t < AOE.CONE.GAP then return false end
    local ok_d, d = pcall(function() return player:distance_to(target) end)
    if not ok_d or type(d) ~= "number" or d > AOE.CONE.RANGE then return false end
    local stacks = mage.chill_stacks(target)
    local reached = targets_me(player, target)
    if stacks < AOE.CHILL_STACKS and not reached then return false end
    if cast_cone(player, 1, spellcheck, now) then
        trail("Cone of Cold: %s (%.0f yd, %d Winter's Chill)", reached and "the mob reached me" or "5 Winter's Chill stacks", d, stacks)
        return true
    end
    return false
end
mage._cone_chill = cone_chill

--- Enemies packed on the Mage (within PACKED_YD) and not frozen: Arcane Explosion / Frost Nova go first, when one of
--- them can be cast (Arcane Explosion ticked and known, or Frost Nova ticked and castable).
function mage.aoe_wait_for_nova(player, need, spellcheck)
    local near = aoe_enemies(AOE.PACKED_YD)
    local loose = 0
    for i = 1, #near do if not frozen_unit(near[i].unit) then loose = loose + 1 end end
    if loose < need then return false end
    local ok_sb, sbk = pcall(require, "spellbook")
    local ae = spell_on("Arcane Explosion", nil) and ok_sb and type(sbk.family) == "function" and sbk.family("Arcane Explosion") ~= nil
    local nova_id = spellbook.best_id("frost_nova")
    local nova = spell_on("Frost Nova", nil) and nova_id ~= nil and spellcheck.core_castable(nova_id, nil) == true
    return ae == true or nova == true
end

--- Flamestrike (ticked and known) on the centre that covers the most enemies (the AoE count), FLAME.GAP s apart.
local function cast_flamestrike(player, target, need, spellcheck, now)
    local ok_sm, smart = pcall(require, "smart")      -- listed unticked by default: only when the player ticked it
    if not (ok_sm and type(smart) == "table" and type(smart.is_enabled) == "function" and smart.is_enabled("Flamestrike", false)) then
        return false
    end
    if now - AOE.flame_t < AOE.FLAME.GAP then return false end
    local id = spellbook.best_id("flamestrike")
    if not id then return false end
    local mypos = pos_of(player)
    if not mypos then return false end
    local F = AOE.FLAME
    local enemies = aoe_enemies(F.RANGE + F.RADIUS)
    if #enemies < need then return false end
    local pos, hits = find_best_aoe_position(F.RADIUS, enemies, mypos, F.RANGE)
    if not pos or hits < need then return false end
    local around = area_of(player, {})
    for i = 1, #around do
        local u = around[i]
        local sp = sheeped(u) and pos_of(u) or nil
        if sp and flat(sp, pos) <= F.RADIUS + AOE.BLIZ.SHEEP_PAD then return false end
    end
    local all = {}
    for i = 1, #around do all[#all + 1] = around[i] end
    for i = 1, #enemies do all[#all + 1] = enemies[i].unit end
    local ok_ck, ck = pcall(require, "combatcheck")
    if ok_ck and type(ck) == "table" and type(ck.breaks_cc_at) == "function" and ck.breaks_cc_at(pos, F.RADIUS, all) then return false end
    if ok_ck and type(ck) == "table" and type(ck.unpulled_near) == "function" and ck.unpulled_near(pos, F.RADIUS, all, target) then return false end
    AOE.flame_t = now
    local sent = spellcheck.core_cast_position(id, pos, { stand = true })
    if sent == true then
        trail("Flamestrike (%d): %d enemies under it (need %d)", id, hits, need)
        return true
    end
    return false
end
mage._cast_flamestrike = cast_flamestrike

function mage.aoe(player, target, pack)
    if not player or not target then return false end
    -- never over a cast or a channel (Blizzard's own 8 s channel included)
    local ok_busy, busy = pcall(function()
        return player:is_casting_spell() == true or player:is_channelling_spell() == true
    end)
    if ok_busy and busy == true then return false end
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_cast_position) ~= "function"
        or type(spellcheck.core_cast) ~= "function" then return false end
    local need = aoe_need()
    -- 0.2.45 (Polestar Party, user 2026-12-10): 2+ enemies carrying a Mage frost debuff are enough for Blizzard in a party
    if type(mage.party_frost_need) == "function" then
        local okf, pn = pcall(mage.party_frost_need, player, pack)
        if okf and type(pn) == "number" and pn < need then need = pn end
    end
    local now = izi.now()
    -- 0.1.98 / PP 0.2.81: Cone of Cold at 5 Winter's Chill stacks (single target, close range)
    if cone_chill(player, target, spellcheck, now) then return true end
    -- the pack is on the Mage and not frozen: Arcane Explosion / Frost Nova first, the walk-back steps out
    if mage.aoe_wait_for_nova(player, need, spellcheck) then return false end
    -- 0.1.99 / PP 0.2.82 (user 2026-12-13): the rooted pack takes Cone of Cold first (Ice Lance shatters it through the
    -- proc row), then Flamestrike into it, then Blizzard to kite
    if cast_cone(player, need, spellcheck, now) then return true end
    if cast_flamestrike(player, target, need, spellcheck, now) then return true end
    return cast_blizzard(player, target, need, spellcheck, now)
end

-- ----------------------------------------------------------------------------
-- POLYMORPH TO PROTECT THE PARTY (user 2026-12-05): "when Leader or Follower health is below 50% and more than 1 enemy target
-- is attacking a player, then cast Polymorph spellid 12824 if the spell is known on the enemy target with the highest health,
-- and do NOT attack that target until the other enemy targets are dead."
--   arm     Polymorph (12824) is learned; Polymorph Party mode is on; the local player or a party member (leader or follower)
--           with a game unit in range is below PARTY_POLY.HP percent; at least 2 living enemies attack a player (their target is
--           the local player or a member); none of them is a sheep already (one at a time)
--   pick    the polymorphable enemy (Beast / Humanoid / Critter) with the highest health (absolute, else percent)
--   after   the sheep is dropped as the current kill target; it stays out of every target choice while another enemy fights
--           (targeting.drop_sheep) and out of the party's focus target (party/assist), and it is fought once it is the last.
-- Returns true when the cast went out, false when it was armed but not cast, nil when it does not apply (the old rule follows).
-- ----------------------------------------------------------------------------
local PARTY_POLY = { ID = 12824, HP = 50 }
mage.PARTY_POLY = PARTY_POLY

local function health_of(u)
    local ok, v = pcall(function() return u:get_health() end)
    if ok and type(v) == "number" then return v end
    local okp, p = pcall(function() return u:get_health_percentage() end)
    if okp and type(p) == "number" then return p end
    return 0
end

local function party_poly(player, target, pack)
    local ok_s, settings = pcall(require, "settings")
    if not (ok_s and type(settings) == "table" and type(settings.party_mode) == "function" and settings.party_mode() == 1) then return nil end
    local ok_p, party = pcall(require, "party")
    if not (ok_p and type(party) == "table" and type(party.status) == "function") then return nil end
    local okst, st = pcall(party.status)
    if not okst or type(st) ~= "table" or type(st.members) ~= "table" or #st.members < 2 then return nil end
    -- the party's game units (me included) and whether one of them is low
    local ids, low = {}, false
    local function note(u)
        if u == nil or not alive(u) then return end
        local g = guid(u)
        if g then ids[g] = true end
        local okh, hp = pcall(function() return u:get_health_percentage() end)
        if okh and type(hp) == "number" and hp < PARTY_POLY.HP then low = true end
    end
    note(player)
    for _, mem in ipairs(st.members) do
        if type(mem) == "table" and mem.unit ~= nil then note(mem.unit) end
    end
    if not low then return nil end
    -- the enemies attacking a player
    local seen, attackers = {}, {}
    local function consider(u)
        local g = u ~= nil and guid(u) or nil
        if not g or seen[g] or not alive(u) then return end
        seen[g] = true
        local okt, t = pcall(function() return u:get_target() end)
        local tg = okt and t ~= nil and guid(t) or nil
        if tg and ids[tg] then attackers[#attackers + 1] = u end
    end
    for i = 1, #(pack or {}) do consider(pack[i]) end
    for _, u in ipairs(area_of(player, pack)) do consider(u) end
    if #attackers < 2 then return nil end
    for i = 1, #attackers do
        if targeting.is_polymorphed and targeting.is_polymorphed(attackers[i]) then return nil end   -- one sheep at a time
    end
    local now = izi.now()
    local pick, pick_hp = nil, -1
    for i = 1, #attackers do
        local u = attackers[i]
        local g = guid(u)
        if polymorphable(u) and (now - (poly_try[g] or -1e9)) >= POLY_RETRY then
            local hp = health_of(u)
            if hp > pick_hp then pick, pick_hp = u, hp end
        end
    end
    if not pick then return false end
    local ok_c, spellcheck = pcall(require, "spellcheck")
    if not (ok_c and type(spellcheck) == "table" and type(spellcheck.core_castable) == "function"
        and type(spellcheck.core_cast) == "function") then return nil end
    local okk, why = spellcheck.core_castable(PARTY_POLY.ID, nil, { skip_casting = true, skip_gcd = true })
    if not okk and why == "not learned" then return nil end            -- the spell is not known: the old rule follows
    poly_try[guid(pick)] = now
    if spellcheck.core_cast(PARTY_POLY.ID, pick) ~= true then return false end
    -- the sheep is no longer the kill target: the engine picks another enemy
    local st_ok, state = pcall(require, "state")
    if st_ok and type(state) == "table" and type(state.target) == "table" and state.target.kind == "kill"
        and state.target.guid == guid(pick) and type(targeting.set_current) == "function" then
        pcall(targeting.set_current, nil)
    end
    local ok_e, elog = pcall(require, "errorlog")
    if ok_e and type(elog) == "table" and type(elog.trail) == "function" then
        pcall(elog.trail, "act", "Polymorph (party) on %s - %d enemies attack the party, a member is under %d%%",
            tostring(select(2, pcall(function() return pick:get_name() end))), #attackers, PARTY_POLY.HP)
    end
    return true
end

--- 0.1.64 (user 2026-12-09: "Use Polymorph spell on enemy target with highest health if 2 enemy targets, kill the lowest
--- health enemy target before attacking the Polymorphed target"). Pure: of exactly two fighting enemies ({ unit, guid, hp }),
--- the one to sheep (highest current health) and the one to kill first (the other). nil when not exactly two.
function mage.two_enemy_plan(rows)
    if type(rows) ~= "table" or #rows ~= 2 then return nil, nil end
    local a, b = rows[1], rows[2]
    if (tonumber(b.hp) or 0) > (tonumber(a.hp) or 0) then a, b = b, a end
    return a, b                                             -- sheep, kill
end

-- ----------------------------------------------------------------------------
-- 0.2.45 PARTY TWO ENEMIES (Polestar Party, user 2026-12-10): "If enemy targets are =< 2 then always polymorph one target and
-- only attack that target after other enemy target is dead." The enemies are those attacking ANY party member (their target
-- is the local player, a member or a member's pet), from the fight's pack and the 360-degree area scan - the solo rule above
-- (0.1.64) counted only the enemies on THIS player, so two mobs split between two Mages were never "two".
--   exactly 2 living attackers, none a sheep: the one with the most current health (equal health: the lower GUID, so every
--   client picks the same one) is Polymorphed with the highest rank owned; the other is the kill target on EVERY client (a
--   kill target that is the sheep is moved off it at once, before the cast). The leader casts at once; a follower waits
--   PARTY_TWO.DEFER s from the moment it first saw this pair, so the two Mages do not both sheep it (a landed sheep is seen
--   by targeting.is_polymorphed and never cast on again).
--   a sheep is up: a kill target that is the sheep is moved to the other enemy while that one lives (targeting.drop_sheep keeps
--   the sheep out of the pull lists, party/assist out of the focus target; it is fought once it is the last).
--   1 enemy, 3+ enemies, no Polymorph learned or a sheep that Polymorph cannot take: nil (the other rules follow).
-- ----------------------------------------------------------------------------
local PARTY_TWO = { DEFER = 1.5 }
mage.PARTY_TWO = PARTY_TWO
local pair_seen = {}

--- The party status when Party mode is on and 2+ members are listed, else nil.
local function party_status()
    local ok_s, settings = pcall(require, "settings")
    if not (ok_s and type(settings) == "table" and type(settings.party_mode) == "function" and settings.party_mode() == 1) then return nil end
    local ok_p, party = pcall(require, "party")
    if not (ok_p and type(party) == "table" and type(party.status) == "function") then return nil end
    local okst, st = pcall(party.status)
    if not okst or type(st) ~= "table" or type(st.members) ~= "table" or #st.members < 2 then return nil end
    return st
end

--- The GUIDs of the party's units (me, the members, their pets) and whether I lead.
local function party_guids(player, st)
    local ids = {}
    local function add(u)
        local g = u ~= nil and guid(u) or nil
        if g then ids[g] = true end
        local okp, pet = pcall(function() return type(u.get_pet) == "function" and u:get_pet() or nil end)
        local pg = okp and pet ~= nil and guid(pet) or nil
        if pg then ids[pg] = true end
    end
    add(player)
    for _, mem in ipairs(st.members) do
        if type(mem) == "table" and mem.unit ~= nil and alive(mem.unit) then add(mem.unit) end
    end
    local lead = type(st.leader) == "table" and st.leader or nil
    local i_lead = lead ~= nil and (lead.is_self == true or (lead.unit ~= nil and guid(lead.unit) == guid(player)))
    return ids, i_lead
end

--- Every living enemy in combat whose target is a party unit (sheep included), once each.
local function party_attackers(player, pack, ids)
    local seen, out = {}, {}
    local function consider(u)
        local g = u ~= nil and guid(u) or nil
        if not g or seen[g] or not alive(u) then return end
        seen[g] = true
        local okt, t = pcall(function() return u:get_target() end)
        local tg = okt and t ~= nil and guid(t) or nil
        if tg and ids[tg] then out[#out + 1] = u end
    end
    for i = 1, #(pack or {}) do consider(pack[i]) end
    for _, u in ipairs(area_of(player, pack)) do consider(u) end
    return out
end

--- Pure: of two rows { unit, guid, hp } the sheep (most health; equal -> lower GUID) and the kill (the other).
function mage.party_two_plan(rows)
    if type(rows) ~= "table" or #rows ~= 2 then return nil, nil end
    local a, b = rows[1], rows[2]
    local ha, hb = tonumber(a.hp) or 0, tonumber(b.hp) or 0
    if hb > ha or (hb == ha and tostring(b.guid) < tostring(a.guid)) then a, b = b, a end
    return a, b
end

--- The current kill target is `from`: move it to `to`. true when moved.
local function move_kill(from_guid, to_unit)
    if type(state.target) ~= "table" or state.target.kind ~= "kill" or state.target.guid ~= from_guid then return false end
    if type(targeting.set_current) ~= "function" then return false end
    return pcall(targeting.set_current, to_unit, "kill") == true
end

--- The two-enemy party plan as it stands: sheep, kill, poly_id (nil when it does not apply). `enemies` = party_attackers.
local function party_two_applies(enemies)
    if #enemies ~= 2 then return nil end
    for i = 1, 2 do
        if sheeped(enemies[i]) then return nil end
    end
    local rows = {}
    for i = 1, 2 do
        local u = enemies[i]
        local okh, hp = pcall(function() return u:get_health() end)
        rows[i] = { unit = u, guid = guid(u), hp = okh and tonumber(hp) or 0 }
    end
    local sheep, kill = mage.party_two_plan(rows)
    if not sheep or not polymorphable(sheep.unit) then return nil end
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_cast) ~= "function" then return nil end
    local poly_id = poly_rank(spellcheck)
    if not poly_id then return nil end
    return sheep, kill, poly_id, spellcheck
end

function mage.party_two_enemy(player, target, pack)
    local st = party_status()
    if not st or not player then return nil end
    local ids, i_lead = party_guids(player, st)
    local enemies = party_attackers(player, pack, ids)
    -- a sheep is up: never the kill target while another enemy lives
    local sheep_u, other
    for i = 1, #enemies do
        if sheeped(enemies[i]) then sheep_u = sheep_u or enemies[i] else other = other or enemies[i] end
    end
    if sheep_u then
        if other and move_kill(guid(sheep_u), other) then return true end
        return nil
    end
    local sheep, kill, poly_id, spellcheck = party_two_applies(enemies)
    if not sheep then return nil end
    local switched = move_kill(sheep.guid, kill.unit)
    local now = izi.now()
    local key = sheep.guid < kill.guid and (sheep.guid .. "|" .. kill.guid) or (kill.guid .. "|" .. sheep.guid)
    if not pair_seen[key] or now - pair_seen[key] > 30 then pair_seen[key] = now end
    if not i_lead and now - pair_seen[key] < PARTY_TWO.DEFER then return switched end   -- the leader sheeps first
    if (now - (poly_try[sheep.guid] or -1e9)) < POLY_RETRY then return switched end
    if type(spellcheck.core_castable) == "function" and spellcheck.core_castable(poly_id, sheep.unit) ~= true then return switched end
    poly_try[sheep.guid] = now
    local sent = spellcheck.core_cast(poly_id, sheep.unit) == true
    local ok_e, elog = pcall(require, "errorlog")
    if ok_e and type(elog) == "table" and type(elog.trail) == "function" then
        pcall(elog.trail, "act", "party two enemies: Polymorph %s on %s (%.0f health)%s, kill %s (%.0f health) first",
            sent and "cast" or "refused", tostring(select(2, pcall(function() return sheep.unit:get_name() end))), sheep.hp,
            switched and " - kill target moved off it" or "",
            tostring(select(2, pcall(function() return kill.unit:get_name() end))), kill.hp)
    end
    return sent or switched
end

-- ----------------------------------------------------------------------------
-- 0.2.45 PARTY FROST BLIZZARD (Polestar Party, user 2026-12-10): "When enemy targets is >= 2 and if the enemy targets have a
-- Frost mage debuff then use blizzard hitting as many targets as possible." In Party mode, 2+ enemies in Blizzard reach (not
-- sheep) that carry a Mage frost debuff (by id, or by the aura's name) lower Blizzard's need to 2; Blizzard still goes on the
-- centre that covers the most enemies and never near a sheep (cast_blizzard). The two-enemy Polymorph comes first: while it
-- applies (exactly two party attackers, a sheep Polymorph can take) this answers nil.
-- ----------------------------------------------------------------------------
local FROST_DEBUFF_IDS = {
    25304, 10181, 10180, 10179, 8408, 8407, 8406, 7322, 837, 205, 116,      -- Frostbolt
    10161, 10160, 10159, 8492, 120,                                          -- Cone of Cold
    10230, 6131, 865, 122, 1220855, 1310354, 12494,                                          -- Frost Nova, Frostbite
    12484, 12485, 12486, 6136, 7321, 12579,                                  -- Chilled (Blizzard / Frost Armor), Winter's Chill
}
local FROST_DEBUFF_NAMES = { ["Frostbolt"] = true, ["Cone of Cold"] = true, ["Frost Nova"] = true, ["Frostbite"] = true,
    ["Chilled"] = true, ["Blizzard"] = true, ["Winter's Chill"] = true, ["Ice Lance"] = true }
mage.FROST_DEBUFF_IDS, mage.FROST_DEBUFF_NAMES = FROST_DEBUFF_IDS, FROST_DEBUFF_NAMES

function mage.frost_debuffed(u)
    if not alive(u) then return false end
    local ok, up = pcall(auras.debuff_up, u, FROST_DEBUFF_IDS)
    if ok and up == true then return true end
    if type(auras.debuff_rows) == "function" then
        local okr, rows = pcall(auras.debuff_rows, u)
        if okr and type(rows) == "table" then
            for i = 1, #rows do
                local r = rows[i]
                if type(r) == "table" and FROST_DEBUFF_NAMES[r.buff_name] then return true end
            end
        end
    end
    return false
end

function mage.party_frost_need(player, pack)
    local st = party_status()
    if not st or not player then return nil end
    local ids = party_guids(player, st)
    if party_two_applies(party_attackers(player, pack, ids)) then return nil end
    local B = AOE.BLIZ
    local frosty = 0
    for _, e in ipairs(aoe_enemies(B.RANGE + B.RADIUS)) do
        if mage.frost_debuffed(e.unit) then frosty = frosty + 1 end
    end
    if frosty >= 2 then return 2 end
    return nil
end

function mage.crowd_control(player, target, pack)
    local p2 = mage.party_two_enemy(player, target, pack)
    if p2 ~= nil then return p2 end
    local pp = party_poly(player, target, pack)
    if pp ~= nil then return pp end
    if not player or type(pack) ~= "table" or #pack < 2 then return false end
    local my = level(player)
    local strong, tg = 0, target and guid(target) or nil
    local around = area_of(player, pack)
    for i = 1, #around do                                   -- 1.2.169: the sheep is not in the pull
        local u = around[i]
        if alive(u) and targeting.is_polymorphed and targeting.is_polymorphed(u) then return false end   -- one sheep at a time
    end
    -- 0.1.64 TWO ENEMIES: the healthiest is sheeped (any level), the other is the kill. When the kill target in hand is the
    -- healthier one, the kill moves to the weaker first (targeting.set_current: the engine keeps one kill until it dies, so
    -- it would otherwise hit the sheep), then Polymorph goes out. The sheep is fought once it is the last enemy (targeting).
    do
        local rows, seen = {}, {}
        for i = 1, #pack do
            local u = pack[i]
            local g = guid(u)
            if alive(u) and g ~= nil and not seen[g] then
                seen[g] = true
                local okc, inc = pcall(function() return u:is_in_combat() end)
                if okc and inc == true then
                    local okh, hp = pcall(function() return u:get_health() end)
                    rows[#rows + 1] = { unit = u, guid = g, hp = okh and tonumber(hp) or 0 }
                end
            end
        end
        local sheep, kill = mage.two_enemy_plan(rows)
        if sheep then
            local now = izi.now()
            if not polymorphable(sheep.unit) or (now - (poly_try[sheep.guid] or -1e9)) < POLY_RETRY then return false end
            local ok_s, spellcheck = pcall(require, "spellcheck")
            if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_cast) ~= "function" then return false end
            local poly_id = poly_rank(spellcheck)
            if not poly_id then return false end
            local switched = false
            if tg ~= nil and tg == sheep.guid and type(targeting.set_current) == "function" then
                pcall(targeting.set_current, kill.unit, "kill")
                switched = true
            end
            -- 0.1.66 (log 2026-12-09: 33 of 48 two-enemy Polymorphs "refused" - 1 % mana, mid-Blizzard, stunned - each one
            -- spending the per-target retry): the cast is tried only when the core would take it now; the kill switch stands
            if type(spellcheck.core_castable) == "function" then
                local can = spellcheck.core_castable(poly_id, sheep.unit)
                if can ~= true then return switched end
            end
            poly_try[sheep.guid] = now
            local sent = spellcheck.core_cast(poly_id, sheep.unit) == true
            local ok_e, elog = pcall(require, "errorlog")
            if ok_e and type(elog) == "table" and type(elog.trail) == "function" then
                elog.trail("act", "two enemies: Polymorph %s on %s (%.0f health)%s, kill %s (%.0f health) first",
                    sent and "cast" or "refused", tostring(select(2, pcall(function() return sheep.unit:get_name() end))),
                    sheep.hp, switched and " - kill target moved off it" or "",
                    tostring(select(2, pcall(function() return kill.unit:get_name() end))), kill.hp)
            end
            -- a refused cast after the switch still ends this tick: the rest of it would hit the old (healthier) target
            return sent or switched
        end
    end
    for i = 1, #pack do
        local u = pack[i]
        if alive(u) then
            if level(u) >= my then strong = strong + 1 end
        end
    end
    if strong < 2 then return false end
    local now = izi.now()
    local pick, pick_rank = nil, -1
    for i = 1, #pack do
        local u = pack[i]
        local g = guid(u)
        if alive(u) and g ~= nil and g ~= tg and polymorphable(u) and (now - (poly_try[g] or -1e9)) >= POLY_RETRY then
            -- 2026-12-06 (Forever mage plan): among those at or above the player's level, the HEALTHIEST is sheeped -
            -- the wounded one is left to be killed
            local okh, hp = pcall(function() return u:get_health() end)
            local rank = (level(u) >= my and 1e9 or 0) + (okh and tonumber(hp) or 0)
            if rank > pick_rank then pick, pick_rank = u, rank end
        end
    end
    if not pick then return false end
    poly_try[guid(pick)] = now
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_cast) ~= "function" then return false end
    local poly_id = poly_rank(spellcheck)
    if not poly_id then return false end
    local ok = spellcheck.core_cast(poly_id, pick)
    if ok == true then
        local ok_e, elog = pcall(require, "errorlog")
        if ok_e and type(elog) == "table" and type(elog.trail) == "function" then
            elog.trail("act", "Polymorph on %s (level %d) - %d enemies at or above level %d",
                tostring(select(2, pcall(function() return pick:get_name() end))), level(pick), strong, my)
        end
        return true
    end
    return false
end

-- ----------------------------------------------------------------------------
-- 1.21.0 OUT OF MANA (user: "at 5% mana or less in combat, Polymorph 12825 the
-- target, then Evocation 12051 when castable and off GCD, then resume the
-- rotation on the polymorphed target"). rotation.tick runs this hook first:
--   arm   mana <= Evocation's Mana % (mage.evocation_pct, 2026-12-10), in combat, a live enemy target, and
--         Evocation learned with its own cooldown over (a sheep with no
--         Evocation after it buys nothing - and the cooldown is minutes long);
--   poly  Polymorph 12825 on the target (the highest rank owned when 12825 is
--         not learned), core API, movement held and the target faced for the
--         cast. A target Polymorph cannot take (not a Beast / Humanoid /
--         Critter), a cast the game refuses (at 5 % mana it may not be
--         affordable), or no sheep after OOM.POLY_WAIT s: on to Evocation;
--   evoc  Evocation 12051 once spellcheck.core_castable says it is castable
--         and off the GCD (no skip_gcd), movement held for the channel;
--   chan  while channelling the tick is ours - nothing else is cast (a cast
--         would end the channel);
--   done  the channel ended (or never started in OOM.EVOC_WAIT s): the hold
--         lifts, the sheep is the target again and the rotation resumes on
--         it (targeting fights a sheep once it is the last enemy).
-- One sequence per OOM.GAP s at most.
-- ----------------------------------------------------------------------------
-- 2026-12-10 (user: "if player in combat and mana is below set % and evocation is castable and target is Polymorphed or is
-- frozen then cast evocation. If player target is in melee distance and mana % is below set % and Polymorph spell is known
-- and is castable then cast Polymorph on enemy target, then cast Evocation"). The mana line is Evocation's own Mana % in the
-- Spells tab (castpct.lua, Defensive Spell Cast %, 10-30, default 15) - OOM.PCT is only the fallback without it. What to do
-- is mage.oom_plan (pure, below):
--   * more than one free attacker on the Mage (not Polymorphed, not frozen out of melee) - nothing (an 8 s channel
--     under two mobs is a death; the flee / kite logic has it);
--   * the target Polymorphed, or frozen at OOM.MELEE yd or more, and no free attacker - Evocation now;
--   * the target held but another enemy free on the Mage - nothing (one sheep at a time);
--   * the target free: Polymorph known and castable on it (in melee, or the one attacker) - Polymorph, then Evocation;
--     no Polymorph and the target in melee - nothing (Frost Nova / kite make the distance, then the frozen rule above);
--     no Polymorph and the target at range - Evocation;
--   * the target attacks someone else (a party member) and nothing is on the Mage - Evocation.
local OOM = { PCT = 15, MELEE = 8, TARGET_MIN = 0.25, POLY_ID = 12825, EVOC_ID = 12051, POLY_WAIT = 3.0, EVOC_WAIT = 4.0,
    CAST_HOLD = 1.8, CHANNEL_HOLD = 8.5, RESEND = 1.0, GAP = 30,
    STAND = { stand = true } }    -- 2026-12-05: spellcheck opts - Evocation (cast time 0) must stand still
mage.OOM = OOM
local oom = { phase = nil, t = 0, sheep = nil, sent = -1e9, done_t = -1e9 }
mage._oom = oom

local function oom_trail(fmt, ...)
    local ok_e, elog = pcall(require, "errorlog")
    if ok_e and type(elog) == "table" and type(elog.trail) == "function" then pcall(elog.trail, "act", fmt, ...) end
end

local function busy_casting(u)
    local ok, v = pcall(function() return u:is_casting_spell() == true end)
    return ok and v == true
end
local function channelling(u)
    local ok, v = pcall(function() return u:is_channelling_spell() == true end)
    return ok and v == true
end
local function name_of(u)
    local ok, n = pcall(function() return u:get_name() end)
    return ok and tostring(n) or "?"
end

--- Evocation's Mana % (castpct.lua), else OOM.PCT.
function mage.evocation_pct()
    local ok, cp = pcall(require, "castpct")
    if ok and type(cp) == "table" and type(cp.value) == "function" then
        local v = tonumber(cp.value("Evocation"))
        if v then return v end
    end
    return OOM.PCT
end

--- Pure: the out-of-mana decision. i = { mana, pct, held ("poly" / "frozen" / nil), dist (yd to the target), free (free
--- attackers on the Mage), target_free (the target is one of them), can_poly }. Returns "evoc", "poly" or nil, and why.
function mage.oom_plan(i)
    if type(i) ~= "table" or type(i.mana) ~= "number" or type(i.pct) ~= "number" then return nil, "no data" end
    if i.mana > i.pct then return nil, "mana above the Evocation %" end
    local free = tonumber(i.free) or 0
    if free > 1 then return nil, "more than one free attacker" end
    if i.held then
        if free == 0 then return "evoc", "the target is " .. (i.held == "poly" and "Polymorphed" or "frozen") end
        return nil, "the target is held but another enemy attacks"
    end
    if i.target_free or free == 0 and (tonumber(i.dist) or 99) < OOM.MELEE then
        if i.can_poly then return "poly", "Polymorph the target, then Evocation" end
        if (tonumber(i.dist) or 0) < OOM.MELEE then return nil, "the target is in melee and cannot be Polymorphed" end
        return "evoc", "no Polymorph - the target is at range"
    end
    if free == 0 then return "evoc", "nothing attacks the Mage" end
    return nil, "another enemy attacks"
end

local function my_guid(player)
    local ok, g = pcall(function() return player:get_guid() end)
    return ok and g or nil
end
local function dist_to(player, u)
    local ok, d = pcall(function() return player:distance_to(u) end)
    return ok and tonumber(d) or nil
end
--- Held: "poly" when Polymorphed, "frozen" when frozen at OOM.MELEE yd or more, else nil.
local function held_state(player, u)
    if targeting.is_polymorphed and targeting.is_polymorphed(u) then return "poly" end
    if target_frozen(u) and (dist_to(player, u) or 0) >= OOM.MELEE then return "frozen" end
    return nil
end
--- The enemies attacking the Mage that are not held, and whether `target` is one of them.
local function free_attackers(player, target)
    local me = my_guid(player)
    local tg = target and guid(target) or nil
    local n, has_target, seen = 0, false, {}
    if not me or type(targeting.scan_enemies) ~= "function" then return 0, false end
    local ok, attack, avoid = pcall(targeting.scan_enemies, player)
    if not ok then return 0, false end
    for _, list in ipairs({ attack or {}, avoid or {} }) do
        for k = 1, #list do
            local u = list[k]
            local g = guid(u)
            if g and not seen[g] and alive(u) then
                seen[g] = true
                local okt, t = pcall(function() return u:get_target() end)
                if okt and t ~= nil and guid(t) == me and held_state(player, u) == nil then
                    n = n + 1
                    if g == tg then has_target = true end
                end
            end
        end
    end
    return n, has_target
end

local function oom_finish(why)
    local ok_m, movement = pcall(require, "movement")
    if ok_m and type(movement) == "table" and type(movement.release) == "function" then pcall(movement.release) end
    local s = oom.sheep
    if s and alive(s) then
        pcall(core.input.set_target, s)                         -- back on the polymorphed target
    end
    oom_trail("out of mana: %s - rotation resumes on %s", tostring(why), s and name_of(s) or "the next enemy")
    oom.phase, oom.sheep, oom.done_t = nil, nil, izi.now()
end

--- True while the sequence owns the tick (rotation.tick casts nothing else).
function mage.oom(player, target, pack)
    if not player then return false end
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_castable) ~= "function" then return false end
    local now = izi.now()
    if oom.phase == nil then
        if now - oom.done_t < OOM.GAP then return false end
        local okc, fighting = pcall(function() return player:is_in_combat() == true end)
        if not (okc and fighting) then return false end
        local ok_p, power = pcall(require, "power")
        local pct = ok_p and type(power) == "table" and power.mana_pct(player) or 100
        local line = mage.evocation_pct()
        if type(pct) ~= "number" or pct > line then return false end
        if not target or not alive(target) then return false end
        -- 2026-12-06 (Forever mage plan): not for a target the wand / one more bolt finishes
        local frac = targeting.health_frac(target)
        if frac and frac < OOM.TARGET_MIN then return false end
        -- Evocation learned and off its own cooldown (the GCD is waited out later)
        local okv, why = spellcheck.core_castable(OOM.EVOC_ID, nil, { skip_gcd = true, skip_casting = true })
        if not okv then return false end
        local okr, cd = pcall(core.spell_book.get_spell_cooldown, OOM.EVOC_ID)
        if okr and tonumber(cd) and tonumber(cd) > 1.6 then return false end
        -- 2026-12-10: Polymorph known and castable on the target (the highest rank owned), then the plan
        local can_poly = false
        if polymorphable(target) then
            local pid = poly_rank(spellcheck)
            if pid then can_poly = spellcheck.core_castable(pid, target, { skip_gcd = true, skip_casting = true }) == true end
        end
        local free, target_free = free_attackers(player, target)
        local held = held_state(player, target)
        local dist = dist_to(player, target)
        local plan, reason = mage.oom_plan({ mana = pct, pct = line, held = held, dist = dist, free = free,
            target_free = target_free, can_poly = can_poly })
        if plan == nil then
            if now - (oom.skip_t or -1e9) > 10 then
                oom.skip_t = now
                oom_trail("out of mana (%.0f%%, Evocation at %d%%): no Evocation - %s", pct, line, tostring(reason))
            end
            return false
        end
        oom.phase, oom.t, oom.sheep, oom.sent = plan, now, target, -1e9
        oom_trail("out of mana (%.0f%%, Evocation at %d%%) in combat: %s (%s)", pct, line,
            plan == "poly" and ("Polymorph " .. name_of(target) .. ", then Evocation") or "Evocation", tostring(reason))
    end
    if oom.phase == "poly" then
        local s = oom.sheep
        if busy_casting(player) then return true end              -- the Polymorph cast runs
        local sheeped = s and alive(s) and targeting.is_polymorphed and targeting.is_polymorphed(s)
        if sheeped or not s or not alive(s) or not polymorphable(s) or now - oom.t > OOM.POLY_WAIT then
            if not sheeped then
                oom_trail("out of mana: no Polymorph on %s (%s) - Evocation", s and name_of(s) or "?",
                    (s and alive(s) and not polymorphable(s)) and "it cannot be polymorphed" or "not cast")
            end
            oom.phase, oom.t = "evoc", now
        else
            if now - oom.sent >= OOM.RESEND then
                oom.sent = now
                local id = OOM.POLY_ID
                local okl, whyl = spellcheck.core_castable(id, nil, { skip_gcd = true, skip_casting = true })
                if not okl and whyl == "not learned" then id = poly_rank(spellcheck) or id end
                local ok_m, movement = pcall(require, "movement")
                if ok_m and type(movement) == "table" and type(movement.prepare_cast) == "function" then
                    pcall(movement.prepare_cast, s, OOM.CAST_HOLD)
                end
                spellcheck.core_cast(id, s)
            end
            return true
        end
    end
    if oom.phase == "evoc" then
        if channelling(player) then oom.phase = "chan" return true end
        if busy_casting(player) then return true end
        if now - oom.t > OOM.EVOC_WAIT then oom_finish("Evocation did not start") return false end
        if spellcheck.core_castable(OOM.EVOC_ID, nil) then        -- castable and off the GCD
            local ok_m, movement = pcall(require, "movement")
            if ok_m and type(movement) == "table" and type(movement.prepare_channel) == "function" then
                pcall(movement.prepare_channel, nil, OOM.CHANNEL_HOLD)
            end
            -- 2026-12-05 (Polestar Party logs): Evocation was sent in the same tick as the hold, while the walk
            -- still moved the mage - "Can't do that while moving" (gate ct 0, moving true, id 12051). The channel
            -- waits for the walk to stop; spellcheck refuses it while the player itself still moves.
            if ok_m and type(movement) == "table" and type(movement.is_moving) == "function"
                and movement.is_moving() == true then
                return true
            end
            if spellcheck.core_cast(OOM.EVOC_ID, nil, OOM.STAND) then oom_trail("out of mana: Evocation") end
        end
        return true
    end
    if oom.phase == "chan" then
        if channelling(player) then return true end
        oom_finish("Evocation finished")
        return false
    end
    return false
end

-- ----------------------------------------------------------------------------
-- RESTING
-- ----------------------------------------------------------------------------
--- Sit down and eat or drink. The thresholds are this class's to choose; the
--- machinery lives in resting.lua so a fix lands once rather than nine times.
function mage.rest(player)
    return resting.tick(player, { eat_pct = 30, drink_pct = 30 })
end

return mage
