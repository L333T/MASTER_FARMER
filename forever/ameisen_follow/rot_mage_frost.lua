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
--
-- 3.21.0 (user 2026-12-13): "Counterspell to interrupt enemy player spells" - any interruptible
-- enemy cast within 30 yd (heal > crowd control at us > a cast at us > the target's > any other);
-- "Frost Ward, and Fire Ward when player has incoming Frost or Fire damage, Cast instantly" - an
-- enemy within WARD_YD casting a Frost / Fire spell (core.spell_book.get_spell_school +
-- enums.spell_schools_flags.contains) at us -> that ward, ahead of everything but the Ice Lance tail;
-- "Prevent enemy targets from getting within melee distance ... frost nova and cast blink, ... face
-- player away from enemy targets then cast blink" - Nova a melee in range, then navsm.face_away and
-- Blink once facing away; a melee at the door with Nova down -> Blink away too; "Always use Racials
-- during combat ... Eureka! spellID: 1259817 ... Escape Artist spellid: 20589 to break aura and blink
-- away" - Eureka! in combat (its name read from the id), Escape Artist when rooted / snared, then Blink
-- away from the nearest enemy.
-- ============================================================================

-- 3.23.0 (user 2026-12-13): "use Cold Snap, to instantly take spells off GCD when Burst DPS is needed or
-- needed to escape a melee attack" - Cold Snap (off the global cooldown) resets the Frost cooldowns:
-- ESCAPE = Frost Nova down with a melee in Nova range and (low health, Blink down, or the melee is on us);
-- BURST = Icy Veins down (not up) while the target is under BURST_HP %, then Icy Veins at once; Icy Veins
-- itself goes out when ready on a target under ICY_VEINS_HP %. "uses Evocation when mana =< 10% and player
-- not in combat and no enemy targets in spell range" - E.upkeep: out of combat, standing, mana <= EVO_OOC_PCT,
-- no enemy player within EVO_RANGE_YD.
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
E.BURST_HP = 40
E.ICY_VEINS_HP = 60
E.EVO_OOC_PCT = 10
E.EVO_RANGE_YD = 36
E.WARD_YD = 40                 -- an enemy casting Fire / Frost at us within this range
E.CS_YD = 30
E.BLINK_TURN_S = 1.5           -- s the turn away may take before the Blink is given up
E.EUREKA_ID = 1259817          -- Gnome racial (user); its name is read from the spell book
E.ESCAPE_ARTIST_ID = 20589
E.SNARES = { ["Hamstring"] = true, ["Crippling Poison"] = true, ["Wing Clip"] = true, ["Frost Shock"] = true,
    ["Frostbolt"] = true, ["Cone of Cold"] = true, ["Chilled"] = true, ["Concussive Shot"] = true,
    ["Entangling Roots"] = true, ["Frost Nova"] = true, ["Frostbite"] = true, ["Improved Hamstring"] = true,
    ["Freezing Trap"] = true, ["Frost Trap Aura"] = true, ["Earthbind"] = true, ["Mind Flay"] = true,
    ["Piercing Howl"] = true, ["Dazed"] = true }

E.ARMORS = { "Mage Armor", "Ice Armor", "Frost Armor" }
E.MELEE_CLASS = { [1] = true, [2] = true, [4] = true, [11] = true }
E.HEALER_CLASS = { [2] = true, [5] = true, [7] = true, [11] = true }
E.FROZEN = { ["Frost Nova"] = true, ["Frostbite"] = true, ["Freeze"] = true }
E.HELD = { ["Frost Nova"] = true, ["Frostbite"] = true, ["Freeze"] = true, ["Entangling Roots"] = true }
E.SLOWED = { ["Frostbolt"] = true, ["Cone of Cold"] = true, ["Chilled"] = true, ["Blizzard"] = true,
    ["Frost Shock"] = true, ["Hamstring"] = true, ["Crippling Poison"] = true, ["Wing Clip"] = true }

E.stats = { casts = 0, lance_tail = 0, blink_away = 0, kites = 0, wards = 0, kicks = 0, racials = 0, cold_snaps = 0 }

local st = { poly_t = -1e9, away = nil }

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

--- Cold Snap: the Frost cooldowns are ready again (our own records forgotten too).
local function cold_snap(me, why)
    if not cast("Cold Snap", me, nil, why) then return false end
    E.stats.cold_snaps = E.stats.cold_snaps + 1
    if type(H.forget_cooldown) == "function" then
        for _, n in ipairs({ "Frost Nova", "Cone of Cold", "Ice Block", "Ice Barrier", "Icy Veins", "Ice Lance" }) do
            pcall(H.forget_cooldown, n)
        end
    end
    return true
end

--- Burst: Icy Veins on a target going down; Cold Snap brings it back when it is spent.
local function burst(ctx, me, tgt)
    if not tgt or not H.known("Icy Veins") or H.aura(me, "Icy Veins") then return false end
    local hp = H.hp(tgt)
    if hp <= E.ICY_VEINS_HP and cast("Icy Veins", me, nil, string.format("burst: target at %.0f%%", hp)) then return true end
    if hp <= E.BURST_HP and not H.ready("Icy Veins", me)
        and cold_snap(me, string.format("burst: Icy Veins again, target at %.0f%%", hp)) then return true end
    return false
end

--- Enemy players within `yd` (pvp's scan), 0 when there is no scan.
local function enemies_within(yd)
    local pv = package.loaded["pvp"]
    local list = pv and type(pv.enemies) == "function" and pv.enemies() or nil
    local n = 0
    for _, e in ipairs(type(list) == "table" and list or {}) do
        if (tonumber(e.dist) or 999) <= yd and m(e.unit, "is_dead") ~= true then n = n + 1 end
    end
    return n
end
E._enemies_within = enemies_within

local function nearest_enemy(ctx)
    local best = nil
    for _, e in ipairs(enemies(ctx)) do
        if not best or (e.dist or 99) < (best.dist or 99) then best = e end
    end
    return best
end

--- "fire" / "frost" / nil: the school of spell `id` (core.spell_book.get_spell_school, common/enums).
function E.school_of(id)
    if type(id) ~= "number" then return nil end
    local oke, en = pcall(require, "common/enums")
    local F = oke and type(en) == "table" and en.spell_schools_flags or nil
    if type(F) ~= "table" or type(F.contains) ~= "function" then return nil end
    local oks, sch = pcall(core.spell_book.get_spell_school, id)
    sch = oks and tonumber(sch) or nil
    if not sch or sch <= 0 then return nil end
    for key, nm in pairs({ fire = "Fire", frost = "Frost" }) do
        if type(F[nm]) == "number" then
            local okc, yes = pcall(F.contains, sch, F[nm])
            if okc and yes == true then return key end
        end
    end
    return nil
end

--- Is enemy row `e` casting at me (the cast's target, else its own target is me)?
local function cast_at_me(e, me, ci)
    if ci.at_me then return true end
    return same(m(e.unit, "get_target"), me)
end

--- 3.24.1 (log 2026-12-13 21:19: no ward in two matches, no line saying why): why a ward did not go out
--- for an enemy cast at us, or nil when the school is not Fire / Frost (nothing to say).
function E.ward_skip(me, ci, school, ward)
    if not school then
        if type(ci.id) ~= "number" then return "no spell id for the cast" end
        local oks, sch = pcall(core.spell_book.get_spell_school, ci.id)
        return string.format("school %s of %s is neither Fire nor Frost", tostring(oks and sch or "?"), tostring(ci.name))
    end
    if H.aura(me, ward) then return ward .. " already up" end
    if not H.known(ward) then return ward .. " not learned or its Spells-tab box is off" end
    if not H.ready(ward, me) then return ward .. " on cooldown (it shares the cooldown with the other ward) or no mana" end
    return ward .. " refused by the game"
end

--- Frost / Fire Ward against an enemy Frost / Fire cast at us.
local function wards(ctx, me)
    for _, e in ipairs(enemies(ctx)) do
        if (e.dist or 99) <= E.WARD_YD then
            local ci = H.cast_info(e.unit, me)
            if ci and cast_at_me(e, me, ci) then
                local school = E.school_of(ci.id)
                local ward = school == "fire" and "Fire Ward" or school == "frost" and "Frost Ward" or nil
                if ward and not H.aura(me, ward) and cast(ward, me, nil, "incoming " .. school .. ": " .. tostring(ci.name)) then
                    E.stats.wards = E.stats.wards + 1
                    return true
                end
                local why = E.ward_skip(me, ci, school, ward)
                if why and type(H.log) == "function" then
                    E.stats.ward_skips = (E.stats.ward_skips or 0) + 1
                    pcall(H.log, "ward_skip_" .. tostring(ci.name), 5, "no ward for %s's %s at us: %s",
                        tostring(m(e.unit, "get_name") or "?"), tostring(ci.name), why)
                end
            end
        end
    end
    return false
end

--- Counterspell: any interruptible enemy cast in range - heal, CC at us, a cast at us, the target's, any.
local function counterspell(ctx, me, tgt)
    local best, rank, why = nil, 99, nil
    for _, e in ipairs(enemies(ctx)) do
        if (e.dist or 99) <= E.CS_YD then
            local ci = H.cast_info(e.unit, me)
            if ci and ci.interruptible and ci.name ~= "" then
                local r = (H.HEAL_NAMES[ci.name] and 1) or (A.CC_CASTS and A.CC_CASTS[ci.name] and cast_at_me(e, me, ci) and 2)
                    or (cast_at_me(e, me, ci) and 3) or (same(e.unit, tgt) and 4) or 5
                if r < rank then best, rank, why = e.unit, r, ci.name end
            end
        end
    end
    if best and cast("Counterspell", me, best, "interrupt: " .. tostring(why)) then
        E.stats.kicks = E.stats.kicks + 1
        return true
    end
    return false
end

--- Turn away from `from` (navsm.face_away) and Blink once facing away. True while turning (the tick
--- is held for it, at most BLINK_TURN_S), or when Blink went out.
local function blink_away(me, from, why, t)
    if not from or not from.unit or not H.ready("Blink", me) then st.away = nil return false end
    local c = A._facing_cos(me, from.unit)
    if c ~= nil and c <= E.AWAY_COS then
        if cast("Blink", me, nil, why) then
            E.stats.blink_away = E.stats.blink_away + 1
            st.away = nil
            return true
        end
        return false
    end
    if not st.away or st.away.guid ~= tostring(from.guid) then st.away = { guid = tostring(from.guid), t = t } end
    if t - st.away.t > E.BLINK_TURN_S then return false end
    local nv = package.loaded["navsm"]
    local p = m(from.unit, "get_position") or from.pos
    if nv and type(nv.face_away) == "function" and p then pcall(nv.face_away, p, E.BLINK_TURN_S) end
    return true
end
E._blink_away = blink_away

--- Am I rooted, snared or trapped?
local function snared(me)
    return A._held(me) or H.any_aura(me, E.SNARES, true) ~= nil
end

--- Racials in combat: Eureka! (id 1259817, name from the spell book); Escape Artist out of a root / snare.
local function racials(ctx, me, t)
    if snared(me) and cast("Escape Artist", me, nil, "rooted / snared: break it, then Blink away") then
        st.after_escape = t
        E.stats.racials = E.stats.racials + 1
        return true
    end
    local okn, eureka = pcall(core.spell_book.get_spell_name, E.EUREKA_ID)
    if okn and type(eureka) == "string" and eureka ~= "" and cast(eureka, me, nil, "racial in combat") then
        E.stats.racials = E.stats.racials + 1
        return true
    end
    return false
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
    -- 3.23.0: Evocation out of combat with nobody in spell range
    if not fighting and m(me, "is_in_combat") ~= true and m(me, "is_moving") ~= true then
        local mp = A._mana_pct(me)
        if mp and mp <= E.EVO_OOC_PCT and enemies_within(E.EVO_RANGE_YD) == 0
            and cast("Evocation", me, nil, string.format("mana %.0f%%, out of combat, no enemy within %d yd", mp, E.EVO_RANGE_YD)) then
            return true
        end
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
local function control(ctx, me, tgt, t)
    local close = melee_within(ctx, E.MELEE_YD)
    -- after Escape Artist: Blink away from the nearest enemy
    if st.after_escape and t - st.after_escape < 3 then
        if blink_away(me, nearest_enemy(ctx), "away after Escape Artist", t) then return true end
    else
        st.after_escape = nil
    end
    -- a melee frozen beside us (our Frost Nova): turn away and Blink out of its reach
    local nova_held = melee_within(ctx, E.FROST_NOVA_YD + 1)
    if nova_held and frozen(nova_held.unit) and not A._held(me)
        and blink_away(me, nova_held, "Frost Nova held it - away from the melee", t) then return true end
    -- held with melee beside us: Blink out (not facing it)
    if close and A._held(me) then
        local c = A._facing_cos(me, close.unit)
        if c ~= nil and c < E.CONE_ANGLE and cast("Blink", me, nil, "free from a stun / root") then return true end
    end
    -- Frost Nova the melee on us (Cold Snap brings it back)
    if close and close.dist <= E.FROST_NOVA_YD and not frozen(close.unit) and not A._cc_near(ctx, E.AOE_SAFE_YD) then
        if cast("Frost Nova", me, nil, "melee on us: root, then Blink away") then return true end
        if H.known("Frost Nova") and not H.ready("Frost Nova", me)
            and (H.hp(me) < E.COLD_SNAP_HP or not H.ready("Blink", me) or same(m(close.unit, "get_target"), me))
            and cold_snap(me, "escape the melee: Frost Nova again") then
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
    -- a melee at the door, Nova down and Cone spent or behind us: Blink away before it is in melee reach
    if close and not frozen(close.unit) and not H.ready("Frost Nova", me) and not A._held(me)
        and blink_away(me, close, "melee closing, Frost Nova down - away", t) then return true end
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
    if ctx.in_combat and wards(ctx, me) then return true end                      -- 3.21.0: instant, first
    if ctx.in_combat and H.hp(me) < E.ICE_BLOCK_HP and melee_within(ctx, 30)
        and not H.aura(me, "Ice Block") and cast("Ice Block", me, nil, "low - immune and reset") then return true end
    if ctx.in_combat and control(ctx, me, tgt, t) then return true end
    if ctx.in_combat and counterspell(ctx, me, tgt) then return true end
    if ctx.in_combat and racials(ctx, me, t) then return true end
    if ctx.in_combat and polymorph(ctx, me, tgt, t) then return true end
    if ctx.in_combat and A._mana(ctx, me, t) then return true end
    if not tgt then return false end
    if ctx.in_combat and burst(ctx, me, tgt) then return true end              -- 3.23.0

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
    st = { poly_t = -1e9, away = nil }
    if type(A.reset) == "function" then A.reset() end
end

E.spells = {
    ["Arcane Intellect"] = true, ["Mage Armor"] = true, ["Ice Armor"] = true, ["Frost Armor"] = true,
    ["Ice Barrier"] = true, ["Ice Block"] = true, ["Blink"] = true, ["Frost Nova"] = true,
    ["Cold Snap"] = true, ["Cone of Cold"] = true, ["Counterspell"] = true, ["Polymorph"] = true,
    ["Ice Lance"] = true, ["Frostbolt"] = true, ["Arcane Missiles"] = true, ["Fire Blast"] = true,
    ["Evocation"] = true, ["Frost Ward"] = true, ["Fire Ward"] = true, ["Escape Artist"] = true,
    ["Icy Veins"] = true,
}

return E
