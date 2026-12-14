-- ============================================================================
-- Auto BG - rot_shaman_enhancement.lua
-- Enhancement Shaman, battleground PvP (WoW Forever, leveling).
-- ============================================================================
-- 3.15.0 (user 2026-12-13, "Enhancement Shaman PvP while leveling"): a reactive
-- priority, not a sequence - Windfury Weapon, Stormstrike and 5-stack Maelstrom
-- Weapon burst windows. Melee: pvp.lua stands within ENH_MELEE_YD (4 yd) of the
-- target, and picks targets with N.score (pvp_helper through sense.lua).
--
-- Casts go by NAME through H.id (the best learned rank whose Spells-tab box is on);
-- no rank id is hardcoded. The ids below are the user's WoW Forever list, for reference:
--   Lightning Bolt 915 / 15208 (408477 = the instant Maelstrom cast), Earth Shock 8042 R1 /
--   10413 R6, Flame Shock 8050 / 8053 / 29228, Frost Shock 8058 / 10472 / 10473, Purge 370 /
--   8012, Stormstrike 17364, Fire Nova 408341 / 408343, Searing Totem 3599 / 6364 / 10438,
--   Earthbind Totem 2484, Tremor Totem 8143, Grounding Totem 8177, Ghost Wolf 2645 / 415233
--   (travel: mount.lua), Lightning Shield 324 / 905, Water Shield 408510, Windfury Weapon
--   8232 / 8235 / 10486 / 16362, Maelstrom Weapon buff 408505, Rage of the Farseer 425336.
--
-- PRIORITY (each tick, the first that goes out wins):
--   0. Earth Shock interrupt of a heal / crowd-control / any cast (Rank 1 under 30 % mana)
--   1. Grounding Totem right before an enemy cast at us lands (CC or nuke)
--   2. Self: shield (Lightning; Water under 30 % mana, back to Lightning over 70 %),
--      imbue (Windfury Weapon; Rockbiter Weapon before it is learned)
--   3. Purge the target (PW:S, HoTs, BoP ... - or pvp_helper's purgeable pick), then a healer
--   4. Reactive totems: Tremor vs Priest / Warlock, Earthbind vs melee in 10 yd or a runner
--   5. Rage of the Farseer when the target's defensives are down
--   6. Stormstrike on cooldown
--   7. 5 Maelstrom stacks: instant heal when low, else instant Lightning Bolt
--   8. One shock (shared cooldown): Frost vs a runner, Earth after Stormstrike, Flame vs a
--      Rogue / no DoT; a plain Earth Shock held while an enemy healer may need a kick
--   9. Searing Totem in melee; Fire Nova with 2+ enemies around the fire totem
--  10. Melee auto attack
-- ============================================================================

local follow = require("follow")
local H = require("pvp_rot")
local Ele = require("rot_shaman_elemental")
local sense = require("sense")

local N = {}
-- The range probe pvp.lua stands by: Stormstrike (melee). Without it the 4 yd fallback reach.
N.OPENER = { "Stormstrike" }
N.MELEE = true
local m = follow.m

local K = {}
N.K = K
K.HEALERS = { [2] = true, [5] = true, [7] = true, [11] = true }
K.FEAR = { [5] = true, [9] = true }               -- Priest, Warlock: Tremor Totem
K.MELEE_CLASS = { [1] = true, [4] = true, [6] = true }
K.PURGE_GAP = 3
K.PURGE = {
    ["Power Word: Shield"] = true, ["Ice Barrier"] = true, ["Innervate"] = true, ["Renew"] = true,
    ["Rejuvenation"] = true, ["Regrowth"] = true, ["Lifebloom"] = true, ["Blessing of Protection"] = true,
    ["Blessing of Freedom"] = true, ["Earth Shield"] = true, ["Nature's Swiftness"] = true,
    ["Heroism"] = true, ["Bloodlust"] = true, ["Mana Shield"] = true,
    ["Fear Ward"] = true, ["Power Infusion"] = true,
}
K.CC_CASTS = { ["Polymorph"] = true, ["Fear"] = true, ["Cyclone"] = true, ["Hibernate"] = true,
    ["Mind Control"] = true, ["Howl of Terror"] = true, ["Entangling Roots"] = true, ["Banish"] = true,
    ["Seduction"] = true, ["Sleep"] = true, ["Psychic Scream"] = true }
-- Big single-target nukes worth Grounding Totem (it eats one harmful single-target spell)
K.NUKES = { ["Pyroblast"] = true, ["Fireball"] = true, ["Frostbolt"] = true, ["Chaos Bolt"] = true,
    ["Shadow Bolt"] = true, ["Mind Blast"] = true, ["Starfire"] = true, ["Lightning Bolt"] = true,
    ["Chain Lightning"] = true, ["Arcane Missiles"] = true, ["Holy Fire"] = true }
K.GROUND_LEFT_S = 0.6           -- s left on the enemy cast: drop Grounding now
K.ES_RANK1_MANA = 30            -- % mana under which the interrupt uses Earth Shock Rank 1
K.WATER_AT, K.LIGHT_AT = 30, 70 -- % mana: Water Shield under, back to Lightning Shield over
K.MW_NAME, K.MW_ID, K.MW_FULL = "Maelstrom Weapon", 408505, 5
K.MW_HEAL_HP = 45               -- % health at or under which 5 stacks heal instead of a bolt
K.FARSEER_MIN_HP = 25           -- % target health: no 3 min cooldown on an almost dead enemy
K.EARTHBIND_YD = 10
K.SAVE_KICK_YD = 22             -- an enemy healer this close: Earth Shock kept for its heal
K.NOVA_YD = 10                  -- Fire Nova radius around the fire totem
K.NOVA_MIN = 2

local purged = {}
local purge_t = -1e9
local opener = { guid = nil, step = 0 }
K.moving = false

local function drop(name, me, t, contact)
    if type(Ele.drop_totem) == "function" then return Ele.drop_totem(name, me, t, contact) end
    return H.cast(name, me, nil, "totem")
end

local function alive_totem(name, me, t)
    if type(Ele.totem_alive) == "function" then return Ele.totem_alive(name, me, t) end
    return false
end

local function slot_of(slot, me, t)
    if type(Ele.slot_holder) == "function" then return Ele.slot_holder(slot, me, t) end
    return nil
end

local function mana(me) return H.mana_pct(me) end

local function dist(me, u) return follow.dist(me, u) or 99 end

--- Maelstrom Weapon stacks on us (buff.count; 1 when the aura reads without a count).
function N.mw_stacks(me)
    for _, a in ipairs(m(me, "get_buffs") or {}) do
        if type(a) == "table" and (a.buff_id == K.MW_ID or a.buff_name == K.MW_NAME) then
            return tonumber(a.count) or 1
        end
    end
    return 0
end

-- --------------------------------------------------------------- purge ---
local function purge_once(me, tgt, t)
    if t - purge_t < K.PURGE_GAP then return false end
    if sense.purge_ok(tgt) == false then return false end
    local g = tostring(m(tgt, "get_guid"))
    local rec = purged[g]
    local name = nil
    for _, b in ipairs(m(tgt, "get_buffs") or {}) do
        if type(b) == "table" and K.PURGE[b.buff_name] and not (rec and rec.buffs[b.buff_name]) then
            name = b.buff_name
            break
        end
    end
    if not name then
        local pn = sense.purgeable_name(tgt)        -- pvp_helper's own purge list
        if pn and not (rec and rec.buffs[pn]) then name = pn end
    end
    if not name then return false end
    if not H.cast("Purge", me, tgt, "strip " .. tostring(name)) then return false end
    rec = rec or { buffs = {} }
    rec.buffs[name] = true
    purged[g] = rec
    purge_t = t
    return true
end

-- ----------------------------------------------------------- interrupt ---
local function es_ready(me, u)
    if type(Ele._es_ready) == "function" then return Ele._es_ready(me, u) end
    return H.ready("Earth Shock", me, u) ~= nil
end

local function interrupt_target(me, enemies, current)
    local best, bscore, bname = nil, 0, nil
    local function consider(u)
        if not u or m(u, "is_valid") ~= true or m(u, "is_player") ~= true then return end
        local ci = H.cast_info(u, me)
        if not ci or not ci.interruptible then return end
        local sc = H.HEAL_NAMES[ci.name] and 4 or K.CC_CASTS[ci.name] and 3 or 1
        if sc > bscore and es_ready(me, u) then best, bscore, bname = u, sc, ci.name end
    end
    consider(current)
    for i = 1, #(enemies or {}) do consider(enemies[i].unit) end
    return best, bscore, bname
end

--- An enemy healer close enough that Earth Shock should be kept for its next heal.
local function healer_near(me, enemies, tgt)
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and K.HEALERS[e.class_id] and (e.dist or 99) <= K.SAVE_KICK_YD and m(e.unit, "is_dead") ~= true
            and not follow.same(e.unit, tgt) then
            return true
        end
    end
    return false
end

-- ------------------------------------------------------------- totems ---
local function fear_pressure(enemies)
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and K.FEAR[e.class_id] and (e.dist or 99) <= 30 and m(e.unit, "is_dead") ~= true then return true end
    end
    return false
end

local function melee_near(enemies, yd)
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and (e.dist or 99) <= yd and m(e.unit, "is_dead") ~= true then
            local mel = sense.melee(e.unit)
            if mel == true or (mel == nil and K.MELEE_CLASS[e.class_id]) then return true end
        end
    end
    return false
end

--- An enemy cast at us about to land that Grounding Totem should eat.
--- Cast end and core.game_time are both ms (rot_shaman_elemental cast_frac reads them alike).
local function grounding_cast(me, enemies)
    local okg, gnow = pcall(core.game_time)
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and (e.dist or 99) <= 36 then
            local ci = H.cast_info(e.unit, me)
            if ci and ci.at_me and (K.CC_CASTS[ci.name] or K.NUKES[ci.name]) then
                local fin = tonumber(m(e.unit, "get_active_spell_cast_end_time")) or 0
                if fin <= 0 or not okg or type(gnow) ~= "number" then return ci.name end
                if (fin - gnow) / 1000 <= K.GROUND_LEFT_S then return ci.name end
            end
        end
    end
    return nil
end

local function enemies_around(spot, enemies, yd)
    local n = 0
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        local p = e and (e.pos or m(e.unit, "get_position"))
        if p and spot and m(e.unit, "is_dead") ~= true
            and math.sqrt((p.x - spot.x) ^ 2 + (p.y - spot.y) ^ 2) <= yd then
            n = n + 1
        end
    end
    return n
end

-- --------------------------------------------------------------- self ---
--- The elemental shield to keep: Lightning; Water under WATER_AT % mana (until LIGHT_AT).
function N.shield_want(me)
    local light, water = H.known("Lightning Shield"), H.known("Water Shield")
    if not water then return light and "Lightning Shield" or nil end
    if not light then return "Water Shield" end
    local mp = mana(me)
    if H.aura(me, "Water Shield") then return mp >= K.LIGHT_AT and "Lightning Shield" or "Water Shield" end
    return mp < K.WATER_AT and "Water Shield" or "Lightning Shield"
end

local function upkeep_self(me)
    local want = N.shield_want(me)
    if want and not H.aura(me, want) and H.cast(want, me, nil, "keep up") then return true end
    if H.imbue_up(me) == false then
        local imbue = H.known("Windfury Weapon") and "Windfury Weapon" or "Rockbiter Weapon"
        if H.cast(imbue, me, nil, "imbue") then return true end
    end
    return false
end

-- ------------------------------------------------------- target score ---
--- 3.15.0 (user: "use the intelligent targeting Sylvanas API to select the best targets"):
--- the score of an enemy row for an Enhancement Shaman, from pvp_helper (sense.lua) plus
--- health, distance and what it is casting. nil = never this one (immune to physical).
--- Higher is better.
function N.score(me, e, kill_bar)
    local u = e and e.unit
    if not u or m(u, "is_valid") ~= true then return nil end
    if sense.phys_immune(u) == true then return nil end
    local hp = H.hp(u)
    local d = tonumber(e.dist) or dist(me, u)
    local s = 100 - hp
    s = s - math.max(0, d - 4) * 1.5                        -- every yd past melee costs
    if hp < (kill_bar or 30) then s = s + 25 end
    local mult = sense.phys_mult(u)
    if mult and mult < 1 then s = s - (1 - mult) * 60 end    -- armour / Barkskin / Shield Wall ...
    if sense.hard_cc(u) == true then s = s + 20 end          -- stunned / rooted: free hits
    if sense.slowed(u, 0.3) == true then s = s + 8 end       -- it cannot run from melee
    local mel = sense.melee(u)
    if mel == false then s = s + 10 end                      -- a caster: shock-kickable, cloth
    if sense.burst(u) == true then s = s + 15 end            -- its burst is up: kill it first
    local ci = H.cast_info(u, me)
    if ci then s = s + (H.HEAL_NAMES[ci.name] and 30 or (ci.interruptible and 10 or 0)) end
    if K.HEALERS[e.class_id] then s = s + 5 end
    if follow.same(m(u, "get_target"), me) then s = s + 10 end
    return s
end

--- The best row of `rows` by N.score (rows already attackable), or nil.
function N.pick(me, rows, kill_bar)
    local best, bs = nil, nil
    for i = 1, #(rows or {}) do
        local s = N.score(me, rows[i], kill_bar)
        if s and (not bs or s > bs + 0.5) then best, bs = rows[i], s end
    end
    return best, bs
end

-- --------------------------------------------------------------- tick ---
function N.tick(ctx)
    if not require("actions").ready("spell") then return false end
    local me, tgt, t = ctx.me, ctx.target, ctx.now or 0
    local enemies = ctx.enemies or {}
    K.moving = ctx.moving == true

    -- 0. interrupt
    local ku, ks, kn = interrupt_target(me, enemies, tgt)
    if ku and ks >= 1 then
        if H.casting(me) then
            if ks >= 3 and type(H.cancel_own_cast) == "function" and H.cancel_own_cast(me) then return true end
            return false
        end
        local rank = mana(me) < K.ES_RANK1_MANA and 1 or nil
        if H.cast("Earth Shock", me, ku, "interrupt " .. tostring(kn), rank) then return true end
        if rank and H.cast("Earth Shock", me, ku, "interrupt " .. tostring(kn)) then return true end
    end
    if H.casting(me) then return false end

    -- 1. Grounding Totem before the cast lands
    if ctx.in_combat then
        local gname = grounding_cast(me, enemies)
        if gname and not alive_totem("Grounding Totem", me, t) and drop("Grounding Totem", me, t) then
            H.log("enh_ground", 2, "Grounding Totem for %s", gname)
            return true
        end
    end

    -- 2. self
    if upkeep_self(me) then return true end

    if not tgt or m(tgt, "is_valid") ~= true then
        if ctx.in_combat and fear_pressure(enemies) and not alive_totem("Tremor Totem", me, t)
            and drop("Tremor Totem", me, t) then
            return true
        end
        return false
    end
    local tg = tostring(m(tgt, "get_guid"))
    if opener.guid ~= tg then opener.guid, opener.step = tg, 0 end
    local near = dist(me, tgt)

    -- 3. strip buffs before committing cooldowns
    if purge_once(me, tgt, t) then return true end
    for i = 1, #enemies do
        local e = enemies[i]
        if K.HEALERS[e.class_id] and (e.dist or 99) <= 30 and not follow.same(e.unit, tgt)
            and purge_once(me, e.unit, t) then
            return true
        end
    end

    -- 4. reactive totems
    if ctx.in_combat then
        if fear_pressure(enemies) and not alive_totem("Tremor Totem", me, t)
            and slot_of("earth", me, t) ~= "Tremor Totem" and drop("Tremor Totem", me, t) then
            return true
        end
        local peel = melee_near(enemies, K.EARTHBIND_YD) and H.hp(me) < 50
        local runner = ctx.target_fleeing and near <= K.EARTHBIND_YD
        if (peel or runner) and not alive_totem("Earthbind Totem", me, t)
            and slot_of("earth", me, t) ~= "Tremor Totem" and drop("Earthbind Totem", me, t, true) then
            return true
        end
    end

    -- 5. burst window: defensives down - no active physical damage reduction (pvp_helper);
    --    H.defensive_up (cooldown_tracker) answers only when that module is ever loaded
    if ctx.in_combat and near <= 6 and H.hp(tgt) > K.FARSEER_MIN_HP and H.defensive_up(tgt) ~= true
        and (sense.phys_mult(tgt) or 1) >= 0.8 and not H.aura(me, "Rage of the Farseer")
        and H.cast("Rage of the Farseer", me, nil, "burst - defensives down") then
        return true
    end

    -- 6. Stormstrike on cooldown
    if H.cast("Stormstrike", me, tgt, opener.step == 0 and "opener" or "strike") then
        opener.step = 1
        return true
    end

    -- 7. 5 Maelstrom stacks: instant heal when low, else instant Lightning Bolt
    if N.mw_stacks(me) >= K.MW_FULL then
        if H.hp(me) <= K.MW_HEAL_HP then
            for _, hn in ipairs({ "Healing Wave", "Lesser Healing Wave" }) do
                if H.cast(hn, me, nil, "5 Maelstrom - instant heal") then return true end
            end
        end
        if H.cast("Lightning Bolt", me, tgt, "5 Maelstrom - instant") then return true end
    end

    -- 8. one shock
    local ss_up = H.aura(tgt, "Stormstrike", true) ~= nil
    if (ctx.target_fleeing or (near > 6 and sense.slowed(tgt, 0.3) ~= true))
        and not H.aura(tgt, "Frost Shock", true) and H.cast("Frost Shock", me, tgt, "snare") then
        return true
    end
    if ss_up and H.cast("Earth Shock", me, tgt, "Stormstrike window") then return true end
    if opener.step == 1 and H.cast("Earth Shock", me, tgt, "after Stormstrike") then
        opener.step = 2
        return true
    end
    if m(tgt, "get_class") == 4 and not H.aura(tgt, "Flame Shock", true)
        and H.cast("Flame Shock", me, tgt, "Rogue - no stealth") then
        return true
    end
    if not H.aura(tgt, "Flame Shock", true) and H.cast("Flame Shock", me, tgt, "pressure") then return true end
    if not healer_near(me, enemies, tgt) and H.cast("Earth Shock", me, tgt, "shock") then return true end

    -- 9. fire totem and Fire Nova
    if ctx.in_combat and near <= 8 then
        local fire = slot_of("fire", me, t)
        if not fire and drop("Searing Totem", me, t) then return true end
        if fire then
            local spot = (type(Ele.totem_spot) == "function" and Ele.totem_spot(fire, me, t)) or m(me, "get_position")
            if enemies_around(spot, enemies, K.NOVA_YD) >= K.NOVA_MIN
                and H.cast("Fire Nova", me, nil, "enemies around the fire totem") then
                return true
            end
        end
    end

    -- 10. swing
    H.melee_auto(ctx)
    return false
end

function N.upkeep(me)
    if H.casting(me) then return false end
    return upkeep_self(me)
end

function N.reset()
    purged, purge_t = {}, -1e9
    opener = { guid = nil, step = 0 }
    if type(Ele.reset) == "function" then Ele.reset() end
end

N.spells = {
    ["Purge"] = true,
    ["Earthbind Totem"] = true,
    ["Tremor Totem"] = true,
    ["Grounding Totem"] = true,
    ["Searing Totem"] = true,
    ["Fire Nova"] = true,
    ["Lightning Shield"] = true,
    ["Water Shield"] = true,
    ["Windfury Weapon"] = true,
    ["Rockbiter Weapon"] = true,
    ["Rage of the Farseer"] = true,
    ["Stormstrike"] = true,
    ["Lightning Bolt"] = true,
    ["Earth Shock"] = true,
    ["Frost Shock"] = true,
    ["Flame Shock"] = true,
    ["Lesser Healing Wave"] = true,
    ["Healing Wave"] = true,
}

return N
