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
-- 3.26.0 (user 2026-12-15: "Edit Enhancement Shaman to use this combat logic"): set up Windfury
-- procs, weave Stormstrike and Maelstrom Weapon casts, spend the shared shock cooldown carefully.
--
-- PRE-FIGHT PREP (out of combat too, N.upkeep):
--   * Windfury Weapon on the weapon (Rockbiter before it is learned). Only the main hand: no
--     verified API puts a spell imbue on the off-hand (docs/API_REQUESTS.md).
--   * Lightning Shield kept up; swapped defensively when PRESSURED (2+ enemies on us, or one under
--     50 % health) to Earth Shield, AT RANGE (casters on us, no melee within 8 yd) or under 30 %
--     mana to Water Shield - at most one swap per SHIELD_SWAP_S.
--   * Anchor totems in melee: Windfury Totem (air) and Strength of Earth Totem (earth) when the slot
--     is empty; water: Poison Cleansing (poisoned / Rogue or Hunter near) or Disease Cleansing.
-- PRIORITY (each tick, the first that goes out wins):
--   U. Earth Shock RANK 1 kicks a heal / crowd-control cast now; Grounding Totem eats a key spell
--      (CC / big nuke) about to land on us; Purge strips a high-value buff early; Tremor Totem
--      against fear casters, Earthbind to peel a melee when low / stop a runner.
--   4. Burst window (checked first, spent by 1 - 2): Rage of the Farseer on a clean connect - in
--      melee and in sight, Maelstrom at 5 or Stormstrike ready, the target's defensives down.
--   1. 5-stack Maelstrom Weapon: the instant, free Lightning Bolt (an instant heal at 45 % or less).
--   2. Stormstrike on cooldown.
--   3. Shocks (shared cooldown - one pick): Earth Shock Rank 1 to interrupt any cast; Frost Shock
--      to keep a runner / a target out of melee in melee; Earth Shock (best rank) in the Stormstrike
--      window; Flame Shock when its DoT is missing; Earth Shock for damage - held while an enemy
--      healer near may need the kick.
--   Then: Purge the rest (HoTs ...), the anchor totems, Cure Poison / Cure Disease on us, melee.
--   Ghost Wolf (mobility): carrying a flag with no enemy within 20 yd, or an instant (talented)
--   Ghost Wolf to close on a target running past 25 yd with Frost Shock not available. pvp.lua
--   leaves the form within 20 yd of the target (3.16.0), so it is never a melee-range kite.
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
K.NOVA_YD = 10                  -- (3.15.0) Fire Nova radius - no longer cast (3.26.0 spec)
K.NOVA_MIN = 2
-- 3.26.0
K.PURGE_EARLY = {               -- high-value buffs stripped before anything but a kick
    ["Power Word: Shield"] = true, ["Ice Barrier"] = true, ["Blessing of Protection"] = true,
    ["Blessing of Freedom"] = true, ["Innervate"] = true, ["Power Infusion"] = true,
    ["Nature's Swiftness"] = true, ["Heroism"] = true, ["Bloodlust"] = true, ["Mana Shield"] = true,
    ["Earth Shield"] = true, ["Fear Ward"] = true,
}
K.KICK_NOW = 3                  -- interrupt score (heal 4, CC 3) kicked before the loop
K.SS_WINDOW_S = 4               -- s after our Stormstrike that Earth Shock counts as its window
K.SNARE_YD = 5                  -- out of melee past this: Frost Shock keeps it in reach
K.SHIELD_SWAP_S = 8
K.PRESSURE_HP = 50
K.RANGED_CLEAR_YD = 8
K.ANCHOR_YD = 8                 -- anchor totems only in melee
K.WOLF_CHASE_YD = 25            -- Ghost Wolf to close only past this (pvp.lua leaves it at 20)
K.WOLF_FLAG_CLEAR_YD = 20
K.POISON_CLASS = { [3] = true, [4] = true }   -- Hunter, Rogue
K.POISON_NAMES = { "Deadly Poison", "Wound Poison", "Crippling Poison", "Mind-numbing Poison", "Instant Poison",
    "Serpent Sting", "Viper Sting", "Scorpid Sting" }

local purged = {}
local purge_t = -1e9
local opener = { guid = nil, step = 0, ss_t = -1e9 }
local shield_t = -1e9
K.moving = false
-- 3.26.0: aura types (game_object buff.type against common/enums buff_type - the Auto Dungeon
-- dispel check reads it the same way); a client without the enum falls back to the names
local BUFF_TYPE = nil
do
    local ok, enums = pcall(require, "common/enums")
    if ok and type(enums) == "table" and type(enums.buff_type) == "table" then BUFF_TYPE = enums.buff_type end
end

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
        if type(a) == "table" and (a.buff_id == K.MW_ID or H.LOC.aura_name(a) == K.MW_NAME) then
            return tonumber(a.count) or 1
        end
    end
    return 0
end

-- --------------------------------------------------------------- purge ---
local function purge_once(me, tgt, t, set)
    if t - purge_t < K.PURGE_GAP then return false end
    if sense.purge_ok(tgt) == false then return false end
    local g = tostring(m(tgt, "get_guid"))
    local rec = purged[g]
    local name = nil
    for _, b in ipairs(m(tgt, "get_buffs") or {}) do
        local bn = type(b) == "table" and H.LOC.aura_name(b) or nil
        if bn and (set or K.PURGE)[bn] and not (rec and rec.buffs[bn]) then
            name = bn
            break
        end
    end
    if not name and not set then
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

-- --------------------------------------------------------------- self ---
--- Enemies (scan rows) whose target is us, and whether any of them is a melee within RANGED_CLEAR_YD.
local function attackers(me, enemies)
    local n, melee_close = 0, false
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and e.unit and m(e.unit, "is_dead") ~= true and (e.dist or 99) <= 40
            and follow.same(m(e.unit, "get_target"), me) then
            n = n + 1
            if (e.dist or 99) <= K.RANGED_CLEAR_YD then
                local mel = sense.melee(e.unit)
                if mel == true or (mel == nil and K.MELEE_CLASS[e.class_id]) then melee_close = true end
            end
        end
    end
    return n, melee_close
end
N._attackers = attackers

--- The elemental shield to keep. Without `ctx`: Lightning; Water under WATER_AT % mana (until
--- LIGHT_AT). 3.26.0 with `ctx` (the fight): Earth Shield when PRESSURED (2+ enemies on us, or one
--- with us under PRESSURE_HP %), Water Shield AT RANGE (only casters on us, mana under LIGHT_AT).
function N.shield_want(me, ctx)
    local light, water = H.known("Lightning Shield"), H.known("Water Shield")
    if ctx and ctx.in_combat then
        local n, melee_close = attackers(me, ctx.enemies)
        if (n >= 2 or (n >= 1 and H.hp(me) < K.PRESSURE_HP)) and H.known("Earth Shield") then return "Earth Shield" end
        if n >= 1 and not melee_close and water and mana(me) < K.LIGHT_AT then return "Water Shield" end
    end
    if not water then return light and "Lightning Shield" or nil end
    if not light then return "Water Shield" end
    local mp = mana(me)
    if H.aura(me, "Water Shield") then return mp >= K.LIGHT_AT and "Lightning Shield" or "Water Shield" end
    return mp < K.WATER_AT and "Water Shield" or "Lightning Shield"
end

local SHIELDS = { "Lightning Shield", "Water Shield", "Earth Shield" }
local function upkeep_self(me, ctx, t)
    local want = N.shield_want(me, ctx)
    if want and not H.aura(me, want) then
        local other = false
        for _, sn in ipairs(SHIELDS) do if sn ~= want and H.aura(me, sn) then other = true end end
        -- a swap (another shield still up) at most every SHIELD_SWAP_S; a missing shield at once
        if (not other or (t or 0) - shield_t >= K.SHIELD_SWAP_S) and H.cast(want, me, nil, other and "swap" or "keep up") then
            shield_t = t or 0
            return true
        end
    end
    if H.imbue_up(me) == false then
        local imbue = H.known("Windfury Weapon") and "Windfury Weapon" or "Rockbiter Weapon"
        if H.cast(imbue, me, nil, "imbue") then return true end
    end
    return false
end

--- 3.26.0: a poison / disease on us (aura type, else a known poison name), or nil.
function N.affliction(me)
    for _, a in ipairs(m(me, "get_debuffs") or {}) do
        if type(a) == "table" then
            if BUFF_TYPE and a.type ~= nil then
                if a.type == BUFF_TYPE.POISON then return "poison", a.buff_name end
                if a.type == BUFF_TYPE.DISEASE then return "disease", a.buff_name end
            end
            local n = H.LOC.aura_name(a)
            if type(n) == "string" then
                for _, pfx in ipairs(K.POISON_NAMES) do if n:sub(1, #pfx) == pfx then return "poison", n end end
            end
        end
    end
    return nil
end

local function cure(me)
    local kind, what = N.affliction(me)
    if not kind then return false end
    local list = kind == "poison" and { "Cure Poison", "Cure Toxins" } or { "Cure Disease", "Cure Toxins" }
    for _, sp in ipairs(list) do
        if H.cast(sp, me, nil, tostring(what)) then return true end
    end
    return false
end

--- 3.26.0: Windfury Totem / Strength of Earth in empty slots; the water slot cleanses.
local function anchors(me, enemies, t)
    if not slot_of("air", me, t) and drop("Windfury Totem", me, t) then return true end
    if not slot_of("earth", me, t) and drop("Strength of Earth Totem", me, t) then return true end
    if not slot_of("water", me, t) then
        local kind = N.affliction(me)
        local poison_near = false
        for i = 1, #(enemies or {}) do
            local e = enemies[i]
            if e and K.POISON_CLASS[e.class_id] and (e.dist or 99) <= 30 then poison_near = true break end
        end
        if (kind == "poison" or poison_near) and drop("Poison Cleansing Totem", me, t) then return true end
        if kind == "disease" and drop("Disease Cleansing Totem", me, t) then return true end
    end
    return false
end

local function in_wolf(me)
    local mt = package.loaded["mount"]
    return mt and type(mt.in_wolf) == "function" and mt.in_wolf(me) == true
end

--- 3.26.0: is Ghost Wolf instant (talented) on this character?
function N.wolf_instant()
    local id = H.id("Ghost Wolf")
    if not id then return false end
    local ok, ct = pcall(core.spell_book.get_spell_cast_time, id)
    return ok and type(ct) == "number" and ct <= 0
end

--- 3.26.0 Ghost Wolf: carrying a flag with nobody close, or closing on a runner far off.
local function wolf(ctx, me, tgt, near)
    if in_wolf(me) or not H.known("Ghost Wolf") then return false end
    if ctx.carrying then
        for i = 1, #(ctx.enemies or {}) do
            if (ctx.enemies[i].dist or 99) <= K.WOLF_FLAG_CLEAR_YD then return false end
        end
        if (N.wolf_instant() or not ctx.moving) and H.cast("Ghost Wolf", me, nil, "carrying the flag") then return true end
        return false
    end
    if tgt and ctx.in_combat and near > K.WOLF_CHASE_YD and (ctx.target_fleeing or ctx.moving)
        and N.wolf_instant() and H.ready("Frost Shock", me, tgt) == nil
        and H.cast("Ghost Wolf", me, nil, "close on a runner") then
        return true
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
--- 3. one shock for the shared cooldown (see PRIORITY). True when one went out.
local function shock(me, tgt, ctx, enemies, near, t)
    local ku, _, kn = interrupt_target(me, enemies, tgt)
    if ku then
        if H.cast("Earth Shock", me, ku, "Rank 1 kick: " .. tostring(kn), 1) then return true end
        if H.cast("Earth Shock", me, ku, "kick: " .. tostring(kn)) then return true end
    end
    if (ctx.target_fleeing or (near > K.SNARE_YD and sense.slowed(tgt, 0.3) ~= true))
        and not H.aura(tgt, "Frost Shock", true) and H.cast("Frost Shock", me, tgt, "snare - stay in melee") then
        return true
    end
    local kick_held = healer_near(me, enemies, tgt)
    local ss_window = H.aura(tgt, "Stormstrike", true) ~= nil or t - opener.ss_t <= K.SS_WINDOW_S
    if ss_window and not kick_held and H.cast("Earth Shock", me, tgt, "Stormstrike window") then return true end
    if not H.aura(tgt, "Flame Shock", true) and H.cast("Flame Shock", me, tgt, "DoT pressure") then return true end
    if not kick_held and H.cast("Earth Shock", me, tgt, "damage") then return true end
    return false
end
N._shock = shock

function N.tick(ctx)
    if not require("actions").ready("spell") then return false end
    local me, tgt, t = ctx.me, ctx.target, ctx.now or 0
    local enemies = ctx.enemies or {}
    K.moving = ctx.moving == true

    -- U. kick a heal / crowd control now: Earth Shock Rank 1 (the fast, cheap kick)
    local ku, ks, kn = interrupt_target(me, enemies, tgt)
    if ku and ks >= K.KICK_NOW then
        if H.casting(me) then
            if type(H.cancel_own_cast) == "function" and H.cancel_own_cast(me) then return true end
            return false
        end
        if H.cast("Earth Shock", me, ku, "Rank 1 kick: " .. tostring(kn), 1) then return true end
        if H.cast("Earth Shock", me, ku, "kick: " .. tostring(kn)) then return true end
    end
    if H.casting(me) then return false end

    -- U. Grounding Totem saved for a key spell at us
    if ctx.in_combat then
        local gname = grounding_cast(me, enemies)
        if gname and not alive_totem("Grounding Totem", me, t) and drop("Grounding Totem", me, t) then
            H.log("enh_ground", 2, "Grounding Totem for %s", gname)
            return true
        end
    end

    -- prep: shield / imbue
    if upkeep_self(me, ctx, t) then return true end

    local valid = tgt ~= nil and m(tgt, "is_valid") == true
    local near = valid and dist(me, tgt) or 99
    if wolf(ctx, me, valid and tgt or nil, near) then return true end
    if in_wolf(me) then return false end            -- no spell in the form (pvp.lua leaves it in reach)

    if not valid then
        if ctx.in_combat and fear_pressure(enemies) and not alive_totem("Tremor Totem", me, t)
            and drop("Tremor Totem", me, t) then
            return true
        end
        if cure(me) then return true end
        return false
    end
    local tg = tostring(m(tgt, "get_guid"))
    if opener.guid ~= tg then opener.guid, opener.step, opener.ss_t = tg, 0, -1e9 end

    -- U. Purge: high-value buffs early (target, then an enemy healer)
    if purge_once(me, tgt, t, K.PURGE_EARLY) then return true end
    for i = 1, #enemies do
        local e = enemies[i]
        if K.HEALERS[e.class_id] and (e.dist or 99) <= 30 and not follow.same(e.unit, tgt)
            and purge_once(me, e.unit, t, K.PURGE_EARLY) then
            return true
        end
    end

    -- U. reactive totems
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

    local stacks = N.mw_stacks(me)
    -- 4. burst window: a clean connect (melee, in sight) with Maelstrom / Stormstrike ready and the
    --    target's defensives down - spent by 1 and 2 right after
    if ctx.in_combat and near <= 6 and H.hp(tgt) > K.FARSEER_MIN_HP and H.defensive_up(tgt) ~= true
        and (sense.phys_mult(tgt) or 1) >= 0.8 and not H.aura(me, "Rage of the Farseer")
        and (stacks >= K.MW_FULL or H.ready("Stormstrike", me, tgt) ~= nil)
        and H.in_sight(me, tgt, nil) ~= false
        and H.cast("Rage of the Farseer", me, nil, "burst - clean connect, defensives down") then
        return true
    end

    -- 1. 5 Maelstrom stacks: the instant, free Lightning Bolt (an instant heal when low)
    if stacks >= K.MW_FULL then
        if H.hp(me) <= K.MW_HEAL_HP then
            for _, hn in ipairs({ "Healing Wave", "Lesser Healing Wave" }) do
                if H.cast(hn, me, nil, "5 Maelstrom - instant heal") then return true end
            end
        end
        if H.cast("Lightning Bolt", me, tgt, "5 Maelstrom - instant") then return true end
    end

    -- 2. Stormstrike on cooldown
    if H.cast("Stormstrike", me, tgt, opener.step == 0 and "opener" or "strike") then
        opener.step, opener.ss_t = 1, t
        return true
    end

    -- 3. one shock
    if shock(me, tgt, ctx, enemies, near, t) then
        opener.step = 2
        return true
    end

    -- the rest of the Purge list (HoTs ...)
    if purge_once(me, tgt, t) then return true end

    -- anchor totems in melee, then cures
    if ctx.in_combat and near <= K.ANCHOR_YD and anchors(me, enemies, t) then return true end
    if cure(me) then return true end

    -- swing
    H.melee_auto(ctx)
    return false
end

function N.upkeep(me)
    if H.casting(me) then return false end
    local okt, t = pcall(core.time)
    if upkeep_self(me, nil, okt and t or 0) then return true end
    return cure(me)
end

function N.reset()
    purged, purge_t = {}, -1e9
    opener = { guid = nil, step = 0, ss_t = -1e9 }
    shield_t = -1e9
    if type(Ele.reset) == "function" then Ele.reset() end
end

N.spells = {
    ["Windfury Totem"] = true,              -- 3.26.0
    ["Strength of Earth Totem"] = true,
    ["Poison Cleansing Totem"] = true,
    ["Disease Cleansing Totem"] = true,
    ["Earth Shield"] = true,
    ["Ghost Wolf"] = true,
    ["Cure Poison"] = true,
    ["Cure Disease"] = true,
    ["Cure Toxins"] = true,
    ["Purge"] = true,
    ["Earthbind Totem"] = true,
    ["Tremor Totem"] = true,
    ["Grounding Totem"] = true,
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
