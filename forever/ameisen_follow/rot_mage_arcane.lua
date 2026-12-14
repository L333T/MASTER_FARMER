-- ============================================================================
-- Auto BG - rot_mage_arcane.lua
-- WoW Forever Mage PvP rotation, every spec (pvp_rot ROTATIONS[8]).
-- ============================================================================
-- 3.12.0 (user 2026-12-10: "Edit Spell Casting for Mage PvP for auto_bg"). The
-- 2.3.9 rotation was the TBC Arcane/Frost raid hybrid: Icy Veins, Molten Armor,
-- Mana Emerald, Super Mana Potion and Destruction Potion do not exist on WoW
-- Forever (levels 1-60), and it had no Frost Nova, Counterspell, Polymorph,
-- Ice Lance, Ice Barrier or Blink at all. The module keeps its name (pvp_rot
-- and the saved rotation label read it); the TBC copy is unchanged.
--
-- Forever facts used (docs/MAGE_AOE_FARMER_PLAN.md s3, Wowhead Forever):
-- Ice Lance (talent) does +300% to Frozen targets and shares its cooldown with
-- Fire Blast; Ice Barrier (talent) stops cast pushback; Blink frees from stuns
-- and roots; Frost Nova 10 yd root that damage may break; Cone of Cold 10 yd
-- frontal cone, 40% slow; Arcane Blast is a talent; Fingers of Frost makes the
-- next spells treat the target as Frozen. A spell that is not learned, or whose
-- Spells-tab box is off, is skipped by pvp_rot H.cast - one cast per tick.
--
-- Priority each tick (nothing while casting):
--   1. Upkeep: Arcane Intellect; Mage Armor > Ice Armor > Frost Armor; in a fight
--      Ice Barrier.
--   2. Escape: stunned or rooted with an enemy in melee beside us and not in
--      front -> Blink. An enemy within FROST_NOVA_YD -> Frost Nova (never next
--      to a Polymorph we would break); Nova on cooldown -> Cold Snap -> Nova.
--   3. Counterspell: an enemy within 30 yd casting an interruptible heal or
--      crowd control at us first, then the target's own cast.
--   4. Polymorph (one at a time, POLY_GAP s): an enemy healer casting a heal
--      that is not our target, or the second melee hitting us.
--   5. Shatter: target Frozen (Frost Nova / Frostbite) or Fingers of Frost up
--      -> Ice Lance.
--   6. Burst (H.burst_ok, target in reach): Arcane Power, Combustion,
--      Presence of Mind -> the instant big spell (Pyroblast, else the nuke).
--   7. Melee on us: Cone of Cold (facing it) and Blast Wave; Arcane Explosion
--      at 2+ enemies within 10 yd.
--   8. Moving: instants only - Fire Blast, Ice Lance, Arcane Explosion.
--   9. Nuke: an unslowed melee target gets Frostbolt (the slow); else the spec's
--      nuke - Arcane: Arcane Blast; Fire: Fireball; Frost: Frostbolt - with
--      the other nukes as fallbacks, then Fire Blast.
--  10. Mana (in combat): mana gems, a Major / Superior Mana Potion, Evocation
--      only with no enemy within EVO_SAFE_YD.
-- ============================================================================

local follow = require("follow")
local H = require("pvp_rot")

local E = {}
-- 2.10.0: the first spell at a target sets pvp.lua's range band - Frostbolt (30 yd) for all specs
E.OPENER = { "Frostbolt", "Fireball", "Arcane Blast" }
local m = follow.m

E.EVO_AT = 12           -- % mana: Evocation (with no enemy close)
E.EVO_SAFE_YD = 25
E.GEM_AT = 45           -- % mana: mana gem
E.POT_AT = 30           -- % mana: mana potion
E.ITEM_GAP = 2          -- s between two item attempts
E.FROST_NOVA_YD = 9     -- the 10 yd radius less a margin for the edge
E.MELEE_YD = 8          -- an enemy this close is "on us"
E.CONE_YD = 9
E.CONE_ANGLE = 0.5      -- cos of the half angle we accept as "in front" (60 degrees)
E.POLY_GAP = 15         -- s between two Polymorphs
E.CS_YD = 30            -- Counterspell range
E.AOE_SAFE_YD = 12      -- no AoE with a broken-on-damage crowd control this close

-- Forever (1-60) conjured mana gems, best first: Ruby, Citrine, Jade, Agate; potions: Major, Superior
E.MANA_GEMS = { 8008, 8007, 5513, 5514 }
E.MANA_POTIONS = { 13444, 13443 }

E.SPEC_NUKE = { [1] = "Arcane Blast", [2] = "Fireball", [3] = "Frostbolt" }
E.NUKES = { "Frostbolt", "Fireball", "Arcane Blast", "Scorch" }
E.MELEE_CLASS = { [1] = true, [2] = true, [4] = true, [11] = true }   -- Warrior, Paladin, Rogue, Druid
E.HEALER_CLASS = { [2] = true, [5] = true, [7] = true, [11] = true }
E.FROZEN = { ["Frost Nova"] = true, ["Frostbite"] = true, ["Freeze"] = true }
E.SLOWED = { ["Frostbolt"] = true, ["Cone of Cold"] = true, ["Chilled"] = true, ["Blizzard"] = true,
    ["Frost Nova"] = true, ["Frostbite"] = true, ["Hamstring"] = true, ["Crippling Poison"] = true,
    ["Wing Clip"] = true, ["Concussive Shot"] = true, ["Frost Shock"] = true }
E.CC_CASTS = { ["Polymorph"] = true, ["Fear"] = true, ["Cyclone"] = true, ["Hibernate"] = true,
    ["Seduction"] = true, ["Mind Control"] = true, ["Entangling Roots"] = true, ["Howl of Terror"] = true }
E.ROOTS = { ["Frost Nova"] = true, ["Entangling Roots"] = true, ["Improved Hamstring"] = true }

E.stats = { casts = 0, items = 0 }

local st = { item_t = -1e9, poly_t = -1e9 }

local function mana_pct(me)
    local p, mx = m(me, "get_power", 0), m(me, "get_max_power", 0)
    if type(p) == "number" and type(mx) == "number" and mx > 0 then return p * 100 / mx end
    return 100
end

local function cast(name, me, target, why)
    if H.cast(name, me, target, why) then
        E.stats.casts = E.stats.casts + 1
        return true
    end
    return false
end

--- Use a bag item (off the global cooldown): carried, off cooldown, gap kept.
local function use_item(me, id, why, t)
    if t - st.item_t < E.ITEM_GAP then return false end
    local cd = m(me, "get_item_cooldown", id)
    if type(cd) == "number" and cd > 0 then return false end
    if not H.bag_has(id) then return false end
    if not H.sent(core.input.use_item, id) then return false end
    st.item_t = t
    E.stats.items = E.stats.items + 1
    H.log("item_" .. id, 5, "item %d (%s)", id, why)
    return true
end

local function spec_of(me)
    local ok, sp = pcall(function() return select(2, require("spec").get(me)) end)
    return ok and type(sp) == "number" and sp or 0
end

local function same(a, b) return a ~= nil and b ~= nil and follow.same(a, b) end

local function enemies(ctx) return ctx.enemies or {} end

--- An enemy within `yd` held in a crowd control that damage breaks (our Polymorph)?
local function cc_near(ctx, yd)
    for _, e in ipairs(enemies(ctx)) do
        if e.dist <= yd and H.any_aura(e.unit, H.BREAKABLE_CC, true) then return true end
    end
    return false
end

local function count_within(ctx, yd)
    local n = 0
    for _, e in ipairs(enemies(ctx)) do if e.dist <= yd then n = n + 1 end end
    return n
end

--- cos of the angle between where `me` faces and `u` (nil when unknown).
--- game_object:get_direction() -> vec3 (live stub game_object.lua); get_rotation() radians as fallback.
local function facing_cos(me, u)
    local mp, up = m(me, "get_position"), m(u, "get_position")
    if not mp or not up then return nil end
    local dx, dy = up.x - mp.x, up.y - mp.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d < 0.1 then return 1 end
    local fx, fy
    local dir = m(me, "get_direction")
    if type(dir) == "table" and type(dir.x) == "number" and type(dir.y) == "number" then
        fx, fy = dir.x, dir.y
    else
        local r = m(me, "get_rotation")
        if type(r) ~= "number" then return nil end
        fx, fy = math.cos(r), math.sin(r)
    end
    local fl = math.sqrt(fx * fx + fy * fy)
    if fl < 1e-6 then return nil end
    return (dx * fx + dy * fy) / (d * fl)
end

--- Is the player stunned or rooted (H.controlled = loss of control / a CC debuff)?
local function held(me)
    if type(H.controlled) == "function" and H.controlled(me) then return true end
    return H.any_aura(me, E.ROOTS, true) ~= nil
end

local function frozen(tgt, me)
    return H.any_aura(tgt, E.FROZEN, true) ~= nil or H.aura(me, "Fingers of Frost") ~= nil
end

function E.trinket_gate(ctx)
    local me = ctx.me
    return H.aura(me, "Arcane Power") ~= nil or H.aura(me, "Combustion") ~= nil
        or H.aura(me, "Presence of Mind") ~= nil or mana_pct(me) >= 80
end

--- Self buffs (also while walking / following - pvp.lua upkeep).
function E.upkeep(me, fighting)
    if H.casting(me) then return false end
    if not H.aura(me, "Arcane Intellect") and not H.aura(me, "Arcane Brilliance")
        and cast("Arcane Intellect", me, nil, "keep up") then return true end
    if not H.aura(me, "Mage Armor") and not H.aura(me, "Ice Armor") and not H.aura(me, "Frost Armor") then
        for _, armor in ipairs({ "Mage Armor", "Ice Armor", "Frost Armor" }) do
            if cast(armor, me, nil, "keep up") then return true end
        end
    end
    if fighting and not H.aura(me, "Ice Barrier") and cast("Ice Barrier", me, nil, "fight: absorb, no pushback") then
        return true
    end
    return false
end

--- 2. Blink out of a stun / root, Frost Nova (Cold Snap) on a melee beside us.
local function escape(ctx, me)
    local close = nil
    for _, e in ipairs(enemies(ctx)) do
        if e.dist <= E.MELEE_YD then close = e break end
    end
    if not close then return false end
    if held(me) then
        local c = facing_cos(me, close.unit)
        if c ~= nil and c < E.CONE_ANGLE and cast("Blink", me, nil, "free from a stun / root, away from melee") then
            return true
        end
    end
    if close.dist <= E.FROST_NOVA_YD and not H.any_aura(close.unit, E.FROZEN, true) and not cc_near(ctx, E.AOE_SAFE_YD) then
        if cast("Frost Nova", me, nil, "melee on us: root") then return true end
        if not H.ready("Frost Nova", me) and H.known("Frost Nova") and H.hp(me) < 70
            and cast("Cold Snap", me, nil, "Frost Nova again") then
            if type(H.forget_cooldown) == "function" then
                for _, n in ipairs({ "Frost Nova", "Cone of Cold", "Ice Block", "Ice Barrier", "Ice Lance" }) do
                    H.forget_cooldown(n)
                end
            end
            return true
        end
    end
    return false
end

--- 3. Counterspell: a heal / crowd control at us anywhere in range, then the target's cast.
local function counterspell(ctx, me, tgt)
    local best, why = nil, nil
    for _, e in ipairs(enemies(ctx)) do
        if e.dist <= E.CS_YD then
            local ci = H.cast_info(e.unit, me)
            if ci and ci.interruptible then
                if H.HEAL_NAMES[ci.name] then best, why = e.unit, "heal: " .. ci.name break end
                if E.CC_CASTS[ci.name] and ci.at_me then best, why = e.unit, "crowd control at us: " .. ci.name break end
                if same(e.unit, tgt) and not best then best, why = e.unit, "cast: " .. ci.name end
            end
        end
    end
    return best ~= nil and cast("Counterspell", me, best, why)
end

--- 4. Polymorph an off-target healer that heals, or the second melee on us.
local function polymorph(ctx, me, tgt, t)
    if t - st.poly_t < E.POLY_GAP or ctx.moving then return false end
    local pick, why = nil, nil
    local melee_on_us = 0
    for _, e in ipairs(enemies(ctx)) do
        if e.dist <= E.MELEE_YD and E.MELEE_CLASS[e.class_id] and same(m(e.unit, "get_target"), me) then
            melee_on_us = melee_on_us + 1
        end
    end
    for _, e in ipairs(enemies(ctx)) do
        if e.dist <= 30 and not same(e.unit, tgt) and H.attackable(me, e.unit) and not H.any_aura(e.unit, H.BREAKABLE_CC, true) then
            local ci = H.cast_info(e.unit, me)
            if E.HEALER_CLASS[e.class_id] and ci and H.HEAL_NAMES[ci.name] then pick, why = e.unit, "healer: " .. ci.name break end
            if melee_on_us >= 2 and e.dist <= E.MELEE_YD and E.MELEE_CLASS[e.class_id] and same(m(e.unit, "get_target"), me) then
                pick, why = e.unit, "second melee on us"
                break
            end
        end
    end
    if pick and cast("Polymorph", me, pick, why) then
        st.poly_t = t
        return true
    end
    return false
end

--- 10. Mana: gems, potions, Evocation with nobody close.
local function mana(ctx, me, t)
    local mp = mana_pct(me)
    if mp <= E.GEM_AT then
        for _, gem in ipairs(E.MANA_GEMS) do
            if use_item(me, gem, string.format("mana gem at %.0f%%", mp), t) then break end
        end
    end
    if mp <= E.POT_AT then
        for _, pot in ipairs(E.MANA_POTIONS) do
            if use_item(me, pot, string.format("mana potion at %.0f%%", mp), t) then break end
        end
    end
    if mp <= E.EVO_AT and not ctx.moving and count_within(ctx, E.EVO_SAFE_YD) == 0
        and cast("Evocation", me, nil, string.format("out of mana (%.0f%%), no enemy within %d yd", mp, E.EVO_SAFE_YD)) then
        return true
    end
    return false
end

function E.tick(ctx)
    local me, tgt, t = ctx.me, ctx.target, ctx.now or 0
    if H.fake_cast(ctx) then return false end
    if H.casting(me) then return false end
    if E.upkeep(me, ctx.in_combat == true and tgt ~= nil) then return true end
    if ctx.in_combat and escape(ctx, me) then return true end
    if ctx.in_combat and counterspell(ctx, me, tgt) then return true end
    if ctx.in_combat and polymorph(ctx, me, tgt, t) then return true end
    if ctx.in_combat and mana(ctx, me, t) then return true end
    if not tgt then return false end

    -- 5. Shatter
    if frozen(tgt, me) and cast("Ice Lance", me, tgt, "Shatter: target frozen") then return true end

    -- 6. burst
    local in_reach = ctx.in_reach == true
    if in_reach and ctx.in_combat and H.burst_ok(ctx) then
        if cast("Arcane Power", me, nil, "burst") then return true end
        if cast("Combustion", me, nil, "burst") then return true end
        if not H.aura(me, "Presence of Mind") and not ctx.moving
            and cast("Presence of Mind", me, nil, "instant big spell next") then return true end
    end
    if H.aura(me, "Presence of Mind") then
        for _, n in ipairs({ "Pyroblast", E.SPEC_NUKE[spec_of(me)] or "Frostbolt", "Frostbolt", "Fireball" }) do
            if cast(n, me, tgt, "instant (Presence of Mind)") then return true end
        end
    end

    -- 7. melee on us: Cone of Cold (facing), Blast Wave, Arcane Explosion
    local d = follow.dist(me, tgt) or 99
    if not cc_near(ctx, E.AOE_SAFE_YD) then
        if d <= E.CONE_YD then
            local c = facing_cos(me, tgt)
            if c ~= nil and c >= E.CONE_ANGLE and cast("Cone of Cold", me, nil, "target in front within 10 yd") then return true end
            if cast("Blast Wave", me, nil, "target within 10 yd") then return true end
        end
        if count_within(ctx, E.FROST_NOVA_YD) >= 2 and cast("Arcane Explosion", me, nil, "2+ enemies within 10 yd") then
            return true
        end
    end

    -- 8. moving: instants only
    if ctx.moving then
        if cast("Fire Blast", me, tgt, "instant (moving)") then return true end
        if d <= E.FROST_NOVA_YD and not cc_near(ctx, E.AOE_SAFE_YD)
            and cast("Arcane Explosion", me, nil, "instant (moving)") then return true end
        return false
    end

    -- 9. nuke: slow an unslowed melee first, then the spec's nuke
    if E.MELEE_CLASS[m(tgt, "get_class")] and not H.any_aura(tgt, E.SLOWED, true)
        and cast("Frostbolt", me, tgt, "slow the melee") then return true end
    local first = E.SPEC_NUKE[spec_of(me)]
    if first and cast(first, me, tgt, "nuke") then return true end
    for _, n in ipairs(E.NUKES) do
        if n ~= first and cast(n, me, tgt, "nuke") then return true end
    end
    return cast("Fire Blast", me, tgt, "nothing else castable")
end

function E.reset()
    st = { item_t = -1e9, poly_t = -1e9 }
end

-- 3.17.0: shared with the Frost rotation (rot_mage_frost.lua)
E._counterspell = counterspell
E._mana = mana
E._facing_cos = facing_cos
E._held = held
E._cc_near = cc_near
E._count_within = count_within
E._mana_pct = mana_pct

-- Spells this rotation can request; the UI intersects this with learned spells.
E.spells = {
    ["Arcane Intellect"] = true, ["Mage Armor"] = true, ["Ice Armor"] = true, ["Frost Armor"] = true,
    ["Ice Barrier"] = true, ["Blink"] = true, ["Frost Nova"] = true, ["Cold Snap"] = true,
    ["Counterspell"] = true, ["Polymorph"] = true, ["Ice Lance"] = true, ["Arcane Power"] = true,
    ["Combustion"] = true, ["Presence of Mind"] = true, ["Pyroblast"] = true, ["Cone of Cold"] = true,
    ["Blast Wave"] = true, ["Arcane Explosion"] = true, ["Fire Blast"] = true, ["Frostbolt"] = true,
    ["Fireball"] = true, ["Arcane Blast"] = true, ["Scorch"] = true, ["Evocation"] = true,
}

return E
