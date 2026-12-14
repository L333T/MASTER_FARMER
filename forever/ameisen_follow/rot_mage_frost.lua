-- ============================================================================
-- Auto BG - rot_mage_frost.lua
-- WoW Forever Frost Mage PvP rotation (levels 30-60), pvp_rot ROTATIONS[8][3].
-- ============================================================================
-- 3.17.0 (user 2026-12-13: "Edit Frost Mage Rotation logic for auto_bg - Use Max range on
-- enemy targets, Use Polymorph, Frost Nova and blink away. Use the armor that is enabled
-- in spells tab"). Arcane and Fire keep rot_mage_arcane.lua; its Counterspell, mana and
-- facing helpers are shared (E._counterspell ...).
--
-- RANGE: E.MAX_RANGE - pvp.lua approaches to the spell's max range less MAX_RANGE_INSIDE
-- (not 5 yd inside), and E.kite says when to walk BACK to max range: an enemy melee within
-- KITE_YD that is rooted / frozen or slowed. While walking away the rotation casts instants
-- only, and Blink goes out facing away from the melee ("blink away").
--
-- PRIORITY each tick (one cast; a spell not learned or with its Spells-tab box off is skipped):
--   0. Casting Frostbolt with 1 Fingers of Frost stack: Ice Lance queued at 80-90 % of the cast
--   1. Upkeep: Arcane Intellect; the ARMOR whose Spells-tab box is on (Mage > Ice > Frost when
--      several are on); in a fight Ice Barrier
--   2. Survive: Ice Block under ICE_BLOCK_HP with an enemy close
--   3. Control & peel: stunned / rooted with melee beside us -> Blink; melee within Nova range
--      -> Frost Nova (Cold Snap -> Nova when it is down); walking away from a melee facing away
--      -> Blink away; Cone of Cold on a melee in front
--   4. Counterspell (heals, CC at us, the target's cast)
--   5. Polymorph: an off-target healer healing, the second melee on us, or the second enemy
--      attacking us (open / peel)
--   6. Shatter / Fingers of Frost (before Missile Barrage):
--        target frozen -> Ice Lance; FoF 2 stacks -> Frostbolt (then Ice Lance);
--        FoF 1 stack -> Frostbolt with the queued Ice Lance (moving: Ice Lance now)
--   7. Missile Barrage -> Arcane Missiles (no FoF up)
--   8. Moving: instants only (Ice Lance on frozen / FoF, Fire Blast finisher, Cone)
--   9. Filler: Frostbolt; Fire Blast only as a finisher (it shares Ice Lance's 8 s cooldown)
--  10. Mana: gems, potions, Evocation with nobody close
-- ============================================================================

local follow = require("follow")
local H = require("pvp_rot")
local A = require("rot_mage_arcane")

local E = {}
E.OPENER = { "Frostbolt" }
E.MAX_RANGE = true             -- pvp.lua: stand at max range, not 5 yd inside
E.MAX_RANGE_INSIDE = 1.5       -- yd inside the spell's max range the approach aims for
local m = follow.m

E.FROST_NOVA_YD = 9            -- the 10 yd radius less a margin
E.MELEE_YD = 8
E.KITE_YD = 12                 -- a held / slowed melee this close: walk back to max range
E.CONE_YD = 9
E.CONE_ANGLE = 0.5             -- cos of the half angle "in front"
E.AWAY_COS = -0.5              -- facing at least 120 degrees away from the melee: Blink away
E.POLY_GAP = 12
E.POLY_YD = 30
E.AOE_SAFE_YD = 12
E.ICE_BLOCK_HP = 20
E.LANCE_TAIL = 0.8             -- Frostbolt progress at which the queued Ice Lance goes out
E.FINISH_HP = 20               -- Fire Blast only under this target health
E.COLD_SNAP_HP = 70

E.ARMORS = { "Mage Armor", "Ice Armor", "Frost Armor" }
E.MELEE_CLASS = { [1] = true, [2] = true, [4] = true, [11] = true }
E.HEALER_CLASS = { [2] = true, [5] = true, [7] = true, [11] = true }
E.FROZEN = { ["Frost Nova"] = true, ["Frostbite"] = true, ["Freeze"] = true }
E.HELD = { ["Frost Nova"] = true, ["Frostbite"] = true, ["Freeze"] = true, ["Entangling Roots"] = true }
E.SLOWED = { ["Frostbolt"] = true, ["Cone of Cold"] = true, ["Chilled"] = true, ["Blizzard"] = true,
    ["Frost Shock"] = true, ["Hamstring"] = true, ["Crippling Poison"] = true, ["Wing Clip"] = true }

E.stats = { casts = 0, lance_tail = 0, blink_away = 0, kites = 0 }

local st = { poly_t = -1e9 }

local function cast(name, me, target, why)
    if H.cast(name, me, target, why) then
        E.stats.casts = E.stats.casts + 1
        return true
    end
    return false
end

local function same(a, b) return a ~= nil and b ~= nil and follow.same(a, b) end
local function enemies(ctx) return ctx.enemies or {} end

--- Stacks of a buff on `me` (buff.count; 1 when it reads without a count), 0 when absent.
local function stacks(me, name)
    local a = H.aura(me, name)
    if not a then return 0 end
    return type(a) == "table" and (tonumber(a.count) or 1) or 1
end
E._stacks = stacks

local function frozen(u) return H.any_aura(u, E.FROZEN, true) ~= nil end

local function melee(e) return e and E.MELEE_CLASS[e.class_id] end

--- The closest enemy melee within `yd` (row), or nil.
local function melee_within(ctx, yd)
    local best = nil
    for _, e in ipairs(enemies(ctx)) do
        if melee(e) and (e.dist or 99) <= yd and (not best or e.dist < best.dist) then best = e end
    end
    return best
end

--- How far our own Frostbolt cast is (0..1), or nil when we are not casting one.
local function frostbolt_progress(me)
    if not H.casting(me) then return nil end
    local id = m(me, "get_active_spell_id")
    local fb = H.id and H.id("Frostbolt")
    if not id or (fb and id ~= fb) then
        local okn, n = pcall(core.spell_book.get_spell_name, id)
        if not okn or n ~= "Frostbolt" then return nil end
    end
    local s0, s1 = m(me, "get_active_spell_cast_start_time"), m(me, "get_active_spell_cast_end_time")
    local okg, gnow = pcall(core.game_time)
    if type(s0) ~= "number" or type(s1) ~= "number" or s1 <= s0 or not okg or type(gnow) ~= "number" then
        return nil
    end
    return (gnow - s0) / (s1 - s0)
end
E._frostbolt_progress = frostbolt_progress

-- ------------------------------------------------------------- upkeep ---
--- The armor to keep: the first one learned whose Spells-tab box is on (H.known is nil for a
--- box that is off), or nil.
function E.armor_want()
    for _, a in ipairs(E.ARMORS) do
        if H.known(a) then return a end
    end
    return nil
end

function E.upkeep(me, fighting)
    if H.casting(me) then return false end
    if not H.aura(me, "Arcane Intellect") and not H.aura(me, "Arcane Brilliance")
        and cast("Arcane Intellect", me, nil, "keep up") then return true end
    local armor = E.armor_want()
    if armor and not H.aura(me, armor) and cast(armor, me, nil, "the armor enabled in the Spells tab") then
        return true
    end
    if fighting and not H.aura(me, "Ice Barrier") and cast("Ice Barrier", me, nil, "fight: absorb, no pushback") then
        return true
    end
    return false
end

-- ------------------------------------------------------------ kiting ---
--- pvp.lua: walk back to max range from this enemy now? A melee within KITE_YD that cannot
--- follow quickly (rooted / frozen, or slowed), and we are not held ourselves.
function E.kite(me, ctx_enemies)
    if A._held(me) then return nil end
    for _, e in ipairs(ctx_enemies or {}) do
        if melee(e) and (e.dist or 99) <= E.KITE_YD and m(e.unit, "is_dead") ~= true
            and (H.any_aura(e.unit, E.HELD, true) or H.any_aura(e.unit, E.SLOWED, true)) then
            return e
        end
    end
    return nil
end

-- ----------------------------------------------------- control / peel ---
local function control(ctx, me, tgt)
    local close = melee_within(ctx, E.MELEE_YD)
    -- held with melee beside us: Blink out (not facing it)
    if close and A._held(me) then
        local c = A._facing_cos(me, close.unit)
        if c ~= nil and c < E.CONE_ANGLE and cast("Blink", me, nil, "free from a stun / root") then return true end
    end
    -- Frost Nova the melee on us (Cold Snap brings it back)
    if close and close.dist <= E.FROST_NOVA_YD and not frozen(close.unit) and not A._cc_near(ctx, E.AOE_SAFE_YD) then
        if cast("Frost Nova", me, nil, "melee on us: root, then away to max range") then return true end
        if H.known("Frost Nova") and not H.ready("Frost Nova", me) and H.hp(me) < E.COLD_SNAP_HP
            and cast("Cold Snap", me, nil, "Frost Nova again") then
            if type(H.forget_cooldown) == "function" then
                for _, n in ipairs({ "Frost Nova", "Cone of Cold", "Ice Block", "Ice Barrier", "Ice Lance" }) do
                    H.forget_cooldown(n)
                end
            end
            return true
        end
    end
    -- Blink AWAY: walking back from a melee within KITE_YD and facing away from it
    local near = melee_within(ctx, E.KITE_YD)
    if near and ctx.moving then
        local c = A._facing_cos(me, near.unit)
        if c ~= nil and c <= E.AWAY_COS and cast("Blink", me, nil, "away from the melee") then
            E.stats.blink_away = E.stats.blink_away + 1
            return true
        end
    end
    -- Cone of Cold: a melee in front within 10 yd that is not slowed yet
    if close and close.dist <= E.CONE_YD and not H.any_aura(close.unit, E.SLOWED, true)
        and not H.any_aura(close.unit, E.HELD, true) and not A._cc_near(ctx, E.AOE_SAFE_YD) then
        local c = A._facing_cos(me, close.unit)
        if c ~= nil and c >= E.CONE_ANGLE and cast("Cone of Cold", me, nil, "slow the melee in front") then return true end
    end
    return false
end

--- Polymorph to open / peel: an off-target healer healing, the second melee on us, or the
--- second enemy attacking us. Never the target, never one already held in a breakable CC.
local function polymorph(ctx, me, tgt, t)
    if t - st.poly_t < E.POLY_GAP or ctx.moving then return false end
    local on_us, melee_on_us = 0, 0
    for _, e in ipairs(enemies(ctx)) do
        if (e.dist or 99) <= E.POLY_YD and same(m(e.unit, "get_target"), me) then
            on_us = on_us + 1
            if melee(e) and e.dist <= E.MELEE_YD then melee_on_us = melee_on_us + 1 end
        end
    end
    local pick, why, score = nil, nil, 0
    for _, e in ipairs(enemies(ctx)) do
        if (e.dist or 99) <= E.POLY_YD and not same(e.unit, tgt) and H.attackable(me, e.unit)
            and not H.any_aura(e.unit, H.BREAKABLE_CC, true) then
            local ci = H.cast_info(e.unit, me)
            local s, w = 0, nil
            if E.HEALER_CLASS[e.class_id] and ci and H.HEAL_NAMES[ci.name] then s, w = 3, "healer: " .. ci.name
            elseif melee_on_us >= 2 and melee(e) and e.dist <= E.MELEE_YD and same(m(e.unit, "get_target"), me) then
                s, w = 2, "second melee on us"
            elseif on_us >= 2 and same(m(e.unit, "get_target"), me) then s, w = 1, "second enemy on us" end
            if s > score then pick, why, score = e.unit, w, s end
        end
    end
    if pick and cast("Polymorph", me, pick, why) then
        st.poly_t = t
        return true
    end
    return false
end

-- ---------------------------------------------------------------- tick ---
function E.tick(ctx)
    local me, tgt, t = ctx.me, ctx.target, ctx.now or 0
    if H.fake_cast(ctx) then return false end

    -- 0. Ice Lance queued into the tail of a Frostbolt (1 FoF stack, or a frozen target)
    local fbp = frostbolt_progress(me)
    if fbp then
        if tgt and fbp >= E.LANCE_TAIL and (stacks(me, "Fingers of Frost") == 1 or frozen(tgt))
            and cast("Ice Lance", me, tgt, string.format("queued at %.0f%% of Frostbolt", fbp * 100)) then
            E.stats.lance_tail = E.stats.lance_tail + 1
            return true
        end
        return false
    end
    if H.casting(me) then return false end

    if E.upkeep(me, ctx.in_combat == true and tgt ~= nil) then return true end
    if ctx.in_combat and H.hp(me) < E.ICE_BLOCK_HP and melee_within(ctx, 30)
        and not H.aura(me, "Ice Block") and cast("Ice Block", me, nil, "low - immune and reset") then return true end
    if ctx.in_combat and control(ctx, me, tgt) then return true end
    if ctx.in_combat and A._counterspell(ctx, me, tgt) then return true end
    if ctx.in_combat and polymorph(ctx, me, tgt, t) then return true end
    if ctx.in_combat and A._mana(ctx, me, t) then return true end
    if not tgt then return false end

    -- 6. Shatter / Fingers of Frost (ahead of Missile Barrage)
    local fof = stacks(me, "Fingers of Frost")
    if frozen(tgt) and cast("Ice Lance", me, tgt, "Shatter: target frozen") then return true end
    if fof >= 2 then
        if not ctx.moving and cast("Frostbolt", me, tgt, "Fingers of Frost x2: Frostbolt first") then return true end
        if cast("Ice Lance", me, tgt, "Fingers of Frost") then return true end
    elseif fof == 1 then
        if ctx.moving and cast("Ice Lance", me, tgt, "Fingers of Frost (moving)") then return true end
        if not ctx.moving and cast("Frostbolt", me, tgt, "Fingers of Frost: Frostbolt, Ice Lance at its tail") then
            return true
        end
    end

    -- 7. Missile Barrage
    if fof == 0 and not ctx.moving and H.aura(me, "Missile Barrage")
        and cast("Arcane Missiles", me, tgt, "Missile Barrage") then return true end

    local hp = H.hp(tgt)
    -- 8. moving: instants only
    if ctx.moving then
        if hp < E.FINISH_HP and cast("Fire Blast", me, tgt, "finisher (moving)") then return true end
        return false
    end

    -- 9. filler / finisher
    if cast("Frostbolt", me, tgt, "filler") then return true end
    if hp < E.FINISH_HP and cast("Fire Blast", me, tgt, "finisher") then return true end
    return false
end

function E.trinket_gate(ctx)
    return H.aura(ctx.me, "Ice Barrier") ~= nil or A._mana_pct(ctx.me) >= 80
end

function E.reset()
    st = { poly_t = -1e9 }
    if type(A.reset) == "function" then A.reset() end
end

E.spells = {
    ["Arcane Intellect"] = true, ["Mage Armor"] = true, ["Ice Armor"] = true, ["Frost Armor"] = true,
    ["Ice Barrier"] = true, ["Ice Block"] = true, ["Blink"] = true, ["Frost Nova"] = true,
    ["Cold Snap"] = true, ["Cone of Cold"] = true, ["Counterspell"] = true, ["Polymorph"] = true,
    ["Ice Lance"] = true, ["Frostbolt"] = true, ["Arcane Missiles"] = true, ["Fire Blast"] = true,
    ["Evocation"] = true,
}

return E
