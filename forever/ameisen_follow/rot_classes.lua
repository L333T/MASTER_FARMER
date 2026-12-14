-- ============================================================================
-- Auto BG - rot_classes.lua
-- Dedicated PvP rotations for the classes that ran GENERIC: Warrior, Paladin,
-- Hunter, Rogue, Priest, Warlock, Druid (2.31.0).
-- ============================================================================
-- 2026-10-25 (user: "Use the battleground rotations ... Apply any and ALL logic
-- found that would improve any of the current project logic"): the class
-- priorities of Desktop\BG\rotation_*.lua, reworked onto Auto BG's own casting
-- (pvp_rot.lua H.cast: the Spells tab box, cooldown, range, sight, immunity) and
-- extended where the BG files missed what PvP needs (Hamstring, Wing Clip,
-- Concussive Shot, Kidney Shot, Psychic Scream, Death Coil, Steady Shot).
-- Every tick: the kick bait (H.fake_cast), nothing while casting; a healer spec
-- heals the raid first (H.heal_raid); then the class priority; anything not
-- covered falls through to GENERIC (its roles: interrupt, execute, cooldowns,
-- DoTs, finishers, strikes, fillers). Next-swing abilities (Heroic Strike,
-- Maul, Raptor Strike) at most once per SWING_GAP s - pressed again they would
-- un-queue. Stances / forms / defensives are listed ON in spells.lua PVP_ON.
-- ============================================================================

local H = require("pvp_rot")
local follow = require("follow")
local spec = require("spec")

local m = follow.m
local R = {}

local SWING_GAP = 3.0
local swing_t = {}

local function now_s()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function power(me, kind)
    local v = m(me, "get_power", kind)
    return type(v) == "number" and v or 0
end
local function rage(me) return power(me, 1) end
local function energy(me) return power(me, 3) end
-- 2.65.0: combo points are power type 14 on the TBC client (the stub's
-- enums: "4 on every Blizzard build, but 14 (COMBOPOINTS_TBC)"); 4 read 0
-- there, so no finisher ever fired. 4 stays as the fallback for other builds.
local function combo(me)
    local cp = power(me, 14)
    if cp > 0 then return cp end
    return power(me, 4)
end

local function near(ctx, yd)
    local n = 0
    for _, e in ipairs(ctx.enemies or {}) do if e.dist <= yd then n = n + 1 end end
    return n
end

local function dist(ctx)
    return ctx.target and follow.dist(ctx.me, ctx.target) or 99
end

local function is_player(u) return m(u, "is_player") == true end

--- No `name` aura of ours on `u` (debuffs on an enemy, buffs on us).
local function missing(u, name, debuff, me)
    return not H.aura(u, name, debuff, debuff and true or nil, me)
end

local function swing(name, me, t, why)
    local k = name
    if now_s() - (swing_t[k] or -1e9) < SWING_GAP then return false end
    if H.cast(name, me, t, why) then swing_t[k] = now_s() return true end
    return false
end

local NO_BLEED = { [4] = true, [6] = true, [9] = true, [11] = true }   -- elemental, undead, mechanical, totem
local function can_bleed(u)
    local ct = m(u, "get_creature_type")
    return not (type(ct) == "number" and NO_BLEED[ct])
end

local function healer_spec(cid, sp)
    return (cid == 5 and (sp == 1 or sp == 2)) or (cid == 2 and sp == 1) or (cid == 11 and sp == 3)
end

--- The shared head of every class tick: kick bait, casting, healer first. "stop"
--- when the tick is over, true when something was cast.
local function head(ctx, cid)
    if H.fake_cast(ctx) then return "stop" end
    if H.casting(ctx.me) then return "stop" end
    local _, sp = spec.get(ctx.me)
    if healer_spec(cid, sp) and H.heal_raid(ctx) then return true end
    return nil
end

local function tail(ctx)
    H.melee_auto(ctx)
    return H.GENERIC.tick(ctx)
end

-- --------------------------------------------------------------- warrior ---
R[1] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 1)
    if h then return h == true end
    local _, sp = spec.get(me)
    local battle, zerk, def = H.aura(me, "Battle Stance"), H.aura(me, "Berserker Stance"), H.aura(me, "Defensive Stance")
    if not battle and not zerk and not def then
        if sp == 2 and H.cast("Berserker Stance", me, nil, "stance") then return true end
        if H.cast("Battle Stance", me, nil, "stance") then return true end
    end
    if not t then return tail(ctx) end
    local d = dist(ctx)
    if not ctx.me_in_combat and d > 8 and d <= 25 then
        if battle and H.cast("Charge", me, t, "opener") then return true end
        if zerk and H.cast("Intercept", me, t, "opener") then return true end
    end
    if ctx.in_combat then
        if rage(me) < 30 and H.cast("Bloodrage", me, nil, "rage") then return true end
        if H.cast("Berserker Rage", me, nil, "fear immunity") then return true end
        if zerk and d > 8 and d <= 25 and H.cast("Intercept", me, t, "gap closer") then return true end
    end
    if missing(me, "Battle Shout") and H.cast("Battle Shout", me, nil, "buff") then return true end
    if is_player(t) and d <= 6 and missing(t, "Hamstring", true, me) and H.cast("Hamstring", me, t, "snare") then return true end
    if H.hp(t) <= 20 and not def and H.cast("Execute", me, t, "execute") then return true end
    local n8 = near(ctx, 8)
    if n8 >= 2 then
        if H.burst_ok(ctx) and H.cast("Death Wish", me, nil, "burst") then return true end
        if H.cast("Sweeping Strikes", me, nil, n8 .. " enemies") then return true end
        if missing(t, "Demoralizing Shout", true) and H.cast("Demoralizing Shout", me, nil, n8 .. " enemies") then return true end
        if n8 >= 3 and (zerk or battle) and H.cast("Whirlwind", me, nil, n8 .. " enemies") then return true end
    end
    if H.cast("Mortal Strike", me, t, "strike") then return true end
    if H.cast("Bloodthirst", me, t, "strike") then return true end
    if H.cast("Overpower", me, t, "after a dodge") then return true end
    if zerk and H.cast("Whirlwind", me, nil, "strike") then return true end
    if H.cast("Shield Slam", me, t, "strike") then return true end
    if def and H.cast("Revenge", me, t, "strike") then return true end
    if can_bleed(t) and missing(t, "Rend", true, me) and H.cast("Rend", me, t, "bleed") then return true end
    if rage(me) >= 50 then
        if n8 >= 2 and swing("Cleave", me, t, "rage dump") then return true end
        if swing("Heroic Strike", me, t, "rage dump") then return true end
    end
    return tail(ctx)
end }

-- --------------------------------------------------------------- paladin ---
R[2] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 2)
    if h then return h == true end
    if not (H.aura(me, "Seal of Command") or H.aura(me, "Seal of Blood") or H.aura(me, "Seal of Righteousness")
        or H.aura(me, "Seal of the Crusader") or H.aura(me, "Seal of Light") or H.aura(me, "Seal of Wisdom")) then
        for _, s in ipairs({ "Seal of Blood", "Seal of the Martyr", "Seal of Command", "Seal of Righteousness" }) do
            if H.cast(s, me, nil, "seal") then return true end
        end
    end
    if ctx.in_combat and H.hp(me) <= 40 and not ctx.moving then
        if H.cast("Flash of Light", me, nil, "self heal") or H.cast("Holy Light", me, nil, "self heal") then return true end
    end
    if not t then return tail(ctx) end
    local ci = H.cast_info(t, me)
    if ci and ci.interruptible and dist(ctx) <= 10 and H.cast("Hammer of Justice", me, t, "stun the cast") then return true end
    if H.hp(t) <= 20 and H.cast("Hammer of Wrath", me, t, "execute") then return true end
    local ct = m(t, "get_creature_type")
    if (ct == 3 or ct == 6) and H.cast("Exorcism", me, t, "undead / demon") then return true end
    if H.cast("Judgement", me, t, "judgement") then return true end
    if H.cast("Crusader Strike", me, t, "strike") then return true end
    if H.cast("Avenger's Shield", me, t, "strike") then return true end
    if near(ctx, 8) >= 2 and H.cast("Consecration", me, nil, "aoe") then return true end
    return tail(ctx)
end }

-- ---------------------------------------------------------------- hunter ---
local pet_t = 0
R[3] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 3)
    if h then return h == true end
    local pet = m(me, "get_pet")
    local pet_ok = pet and m(pet, "is_valid") == true and m(pet, "is_dead") ~= true
    if not pet_ok and not ctx.moving then
        if H.cast("Call Pet", me, nil, "no pet") then return true end
    elseif pet_ok then
        if H.hp(pet) <= 50 and H.cast("Mend Pet", me, pet, "pet at " .. math.floor(H.hp(pet)) .. "%") then return true end
        if t and now_s() - pet_t > 2 and not follow.same(m(pet, "get_target"), t) then
            pet_t = now_s()
            require("actions").send("pet", m(t, "get_guid"), core.input.pet_attack, t)
        end
    end
    local p, mx = power(me, 0), m(me, "get_max_power", 0)
    local mana = (type(mx) == "number" and mx > 0) and p * 100 / mx or 100
    if missing(me, "Aspect of the Hawk") and missing(me, "Aspect of the Viper") then
        if mana <= 15 and H.cast("Aspect of the Viper", me, nil, "low mana") then return true end
        if mana > 15 and H.cast("Aspect of the Hawk", me, nil, "aspect") then return true end
    elseif H.aura(me, "Aspect of the Viper") and mana >= 60 and H.cast("Aspect of the Hawk", me, nil, "mana back") then
        return true
    end
    if not t then return tail(ctx) end
    if missing(t, "Hunter's Mark", true) and H.cast("Hunter's Mark", me, t, "mark") then return true end
    if pet_ok and ctx.in_combat and H.burst_ok(ctx) then
        if H.cast("Bestial Wrath", me, nil, "burst") then return true end
        if H.cast("Intimidation", me, nil, "stun") then return true end
    end
    local d = dist(ctx)
    if d <= 6 then
        if is_player(t) and missing(t, "Wing Clip", true, me) and H.cast("Wing Clip", me, t, "snare") then return true end
        if H.cast("Counterattack", me, t, "melee") then return true end
        if swing("Raptor Strike", me, t, "melee") then return true end
        H.melee_auto(ctx)
        return H.GENERIC.tick(ctx)
    end
    if is_player(t) and missing(t, "Concussive Shot", true) and H.cast("Concussive Shot", me, t, "snare") then return true end
    if missing(t, "Serpent Sting", true, me) and H.cast("Serpent Sting", me, t, "sting") then return true end
    if near(ctx, 8) >= 2 and H.cast("Multi-Shot", me, t, "aoe") then return true end
    if H.cast("Arcane Shot", me, t, "instant") then return true end
    if not ctx.moving then
        if H.cast("Aimed Shot", me, t, "shot") then return true end
        if H.cast("Steady Shot", me, t, "shot") then return true end
    end
    return H.GENERIC.tick(ctx)
end }

-- ----------------------------------------------------------------- rogue ---
R[4] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 4)
    if h then return h == true end
    if not t then return H.GENERIC.tick(ctx) end
    local cp = combo(me)
    if H.aura(me, "Stealth") then
        if H.cast("Cheap Shot", me, t, "opener") then return true end
        if H.cast("Ambush", me, t, "opener") then return true end
        if H.cast("Garrote", me, t, "opener") then return true end
        return false                          -- stealthed: no auto attack, no other strike
    end
    if near(ctx, 8) >= 2 and H.cast("Blade Flurry", me, nil, "2+ enemies") then return true end
    if ctx.in_combat and H.burst_ok(ctx) then
        if H.cast("Adrenaline Rush", me, nil, "burst") then return true end
        if H.cast("Cold Blood", me, nil, "burst") then return true end
    end
    if cp >= 2 and missing(me, "Slice and Dice") and H.cast("Slice and Dice", me, t, "haste") then return true end
    if cp >= 4 then
        if is_player(t) and missing(t, "Kidney Shot", true) and missing(t, "Cheap Shot", true)
            and H.cast("Kidney Shot", me, t, "stun") then return true end
        if can_bleed(t) and missing(t, "Rupture", true, me) and H.aura(me, "Slice and Dice")
            and H.cast("Rupture", me, t, "bleed") then return true end
        if H.cast("Eviscerate", me, t, "finisher") then return true end
    end
    if H.cast("Riposte", me, t, "after a parry") then return true end
    if H.cast("Mutilate", me, t, "builder") then return true end
    if H.cast("Hemorrhage", me, t, "builder") then return true end
    if H.cast("Sinister Strike", me, t, "builder") then return true end
    return tail(ctx)
end }

-- ---------------------------------------------------------------- priest ---
R[5] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 5)
    if h then return h == true end
    local _, sp = spec.get(me)
    local shadow = H.aura(me, "Shadowform")
    if sp == 3 and not shadow and H.hp(me) > 40 and H.cast("Shadowform", me, nil, "form") then return true end
    if ctx.in_combat and H.hp(me) <= 40 then
        if missing(me, "Power Word: Shield") and missing(me, "Weakened Soul", true)
            and H.cast("Power Word: Shield", me, nil, "self shield") then return true end
        if not ctx.moving and H.cast("Flash Heal", me, nil, "self heal") then return true end
    end
    if near(ctx, 8) >= 2 and H.cast("Psychic Scream", me, nil, near(ctx, 8) .. " enemies on top of us") then return true end
    if not t then return H.GENERIC.tick(ctx) end
    if missing(t, "Shadow Word: Pain", true, me) and H.cast("Shadow Word: Pain", me, t, "dot") then return true end
    if shadow then
        if missing(t, "Vampiric Embrace", true, me) and H.cast("Vampiric Embrace", me, t, "heal debuff") then return true end
        if not ctx.moving and missing(t, "Vampiric Touch", true, me) and H.cast("Vampiric Touch", me, t, "dot") then return true end
    end
    if H.cast("Shadow Word: Death", me, t, "instant") then return true end
    local p, mx = power(me, 0), m(me, "get_max_power", 0)
    local mana = (type(mx) == "number" and mx > 0) and p * 100 / mx or 100
    if mana <= 20 and ctx.in_combat and H.cast("Shadowfiend", me, t, "mana") then return true end
    if H.cast("Mind Blast", me, t, "nuke") then return true end
    if not shadow and H.cast("Holy Fire", me, t, "nuke") then return true end
    if not ctx.moving then
        if shadow and H.cast("Mind Flay", me, t, "channel") then return true end
        if not shadow and H.cast("Smite", me, t, "filler") then return true end
    end
    return H.GENERIC.tick(ctx)
end }

-- --------------------------------------------------------------- warlock ---
local wpet_t = 0
R[9] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 9)
    if h then return h == true end
    local pet = m(me, "get_pet")
    if t and pet and m(pet, "is_valid") == true and now_s() - wpet_t > 2 and not follow.same(m(pet, "get_target"), t) then
        wpet_t = now_s()
        require("actions").send("pet", m(t, "get_guid"), core.input.pet_attack, t)
    end
    local p, mx = power(me, 0), m(me, "get_max_power", 0)
    local mana = (type(mx) == "number" and mx > 0) and p * 100 / mx or 100
    if ctx.in_combat and H.hp(me) <= 40 and t then
        if H.cast("Death Coil", me, t, "heal + horror") then return true end
        if not ctx.moving and H.cast("Drain Life", me, t, "self heal") then return true end
    end
    if H.hp(me) >= 60 and mana <= 20 and H.cast("Life Tap", me, nil, "mana") then return true end
    if not t then return H.GENERIC.tick(ctx) end
    if H.hp(t) <= 20 and H.cast("Shadowburn", me, t, "execute") then return true end
    if missing(t, "Corruption", true, me) and H.cast("Corruption", me, t, "dot") then return true end
    if missing(t, "Curse of Agony", true, me) and missing(t, "Curse of Exhaustion", true, me)
        and H.cast("Curse of Agony", me, t, "curse") then return true end
    if not ctx.moving then
        if missing(t, "Unstable Affliction", true, me) and H.cast("Unstable Affliction", me, t, "dot") then return true end
        if missing(t, "Immolate", true, me) and H.cast("Immolate", me, t, "dot") then return true end
    end
    if missing(t, "Siphon Life", true, me) and H.cast("Siphon Life", me, t, "dot") then return true end
    if H.aura(t, "Immolate", true, true, me) and H.cast("Conflagrate", me, t, "burst") then return true end
    if not ctx.moving then
        if H.cast("Shadow Bolt", me, t, "nuke") then return true end
        if H.cast("Incinerate", me, t, "nuke") then return true end
    end
    return H.GENERIC.tick(ctx)
end }

-- ----------------------------------------------------------------- druid ---
R[11] = { tick = function(ctx)
    local me, t = ctx.me, ctx.target
    local h = head(ctx, 11)
    if h then return h == true end
    local _, sp = spec.get(me)
    local cat, bear = H.aura(me, "Cat Form"), H.aura(me, "Bear Form") or H.aura(me, "Dire Bear Form")
    local moonkin = H.aura(me, "Moonkin Form")
    if not cat and not bear then
        if ctx.in_combat and H.hp(me) <= 40 and not ctx.moving then
            if H.cast("Regrowth", me, nil, "self heal") or H.cast("Healing Touch", me, nil, "self heal") then return true end
        end
        if sp == 2 then
            if near(ctx, 8) >= 2 and H.hp(me) < 50 and H.cast("Dire Bear Form", me, nil, "tank the pack") then return true end
            if H.cast("Cat Form", me, nil, "feral") then return true end
        elseif sp == 1 and not moonkin and H.cast("Moonkin Form", me, nil, "balance") then
            return true
        end
    end
    if not t then return H.GENERIC.tick(ctx) end
    if cat then
        local cp = combo(me)
        if missing(t, "Faerie Fire (Feral)", true) and H.cast("Faerie Fire (Feral)", me, t, "armor") then return true end
        if energy(me) < 30 and H.cast("Tiger's Fury", me, nil, "energy") then return true end
        if can_bleed(t) and missing(t, "Rake", true, me) and H.cast("Rake", me, t, "bleed") then return true end
        if cp >= 4 then
            if is_player(t) and missing(t, "Maim", true) and H.cast("Maim", me, t, "stun") then return true end
            if can_bleed(t) and missing(t, "Rip", true, me) and H.cast("Rip", me, t, "bleed") then return true end
            if H.cast("Ferocious Bite", me, t, "finisher") then return true end
        end
        if H.cast("Mangle (Cat)", me, t, "builder") then return true end
        if H.cast("Shred", me, t, "builder") then return true end
        if H.cast("Claw", me, t, "builder") then return true end
        return tail(ctx)
    end
    if bear then
        if H.cast("Enrage", me, nil, "rage") then return true end
        if H.hp(me) <= 30 and H.cast("Frenzied Regeneration", me, nil, "heal") then return true end
        if near(ctx, 8) >= 2 then
            if H.cast("Swipe", me, nil, "aoe") then return true end
            if missing(t, "Demoralizing Roar", true) and H.cast("Demoralizing Roar", me, nil, "aoe") then return true end
        end
        if H.cast("Mangle (Bear)", me, t, "strike") then return true end
        if swing("Maul", me, t, "rage") then return true end
        return tail(ctx)
    end
    if missing(t, "Moonfire", true, me) and H.cast("Moonfire", me, t, "dot") then return true end
    if missing(t, "Insect Swarm", true, me) and H.cast("Insect Swarm", me, t, "dot") then return true end
    if not ctx.moving then
        if H.cast("Starfire", me, t, "nuke") then return true end
        if H.cast("Wrath", me, t, "nuke") then return true end
    end
    return H.GENERIC.tick(ctx)
end }

R._can_bleed, R._near, R._swing, R._combo = can_bleed, near, swing, combo
-- Explicit class-priority spells, in addition to the generic fallback.
R[1].spells = {
    ["Battle Shout"] = true,
    ["Battle Stance"] = true,
    ["Berserker Rage"] = true,
    ["Berserker Stance"] = true,
    ["Bloodrage"] = true,
    ["Bloodthirst"] = true,
    ["Charge"] = true,
    ["Cleave"] = true,
    ["Death Wish"] = true,
    ["Demoralizing Shout"] = true,
    ["Execute"] = true,
    ["Hamstring"] = true,
    ["Heroic Strike"] = true,
    ["Intercept"] = true,
    ["Mortal Strike"] = true,
    ["Overpower"] = true,
    ["Rend"] = true,
    ["Revenge"] = true,
    ["Shield Slam"] = true,
    ["Sweeping Strikes"] = true,
    ["Whirlwind"] = true,
}
R[2].spells = {
    ["Avenger's Shield"] = true,
    ["Consecration"] = true,
    ["Crusader Strike"] = true,
    ["Exorcism"] = true,
    ["Flash of Light"] = true,
    ["Hammer of Justice"] = true,
    ["Hammer of Wrath"] = true,
    ["Holy Light"] = true,
    ["Judgement"] = true,
    ["Seal of Blood"] = true,
    ["Seal of Command"] = true,
    ["Seal of Righteousness"] = true,
    ["Seal of the Martyr"] = true,
}
R[3].spells = {
    ["Aimed Shot"] = true,
    ["Arcane Shot"] = true,
    ["Aspect of the Hawk"] = true,
    ["Aspect of the Viper"] = true,
    ["Bestial Wrath"] = true,
    ["Call Pet"] = true,
    ["Concussive Shot"] = true,
    ["Counterattack"] = true,
    ["Hunter's Mark"] = true,
    ["Intimidation"] = true,
    ["Mend Pet"] = true,
    ["Multi-Shot"] = true,
    ["Raptor Strike"] = true,
    ["Serpent Sting"] = true,
    ["Steady Shot"] = true,
    ["Wing Clip"] = true,
}
R[4].spells = {
    ["Adrenaline Rush"] = true,
    ["Ambush"] = true,
    ["Blade Flurry"] = true,
    ["Cheap Shot"] = true,
    ["Cold Blood"] = true,
    ["Eviscerate"] = true,
    ["Garrote"] = true,
    ["Hemorrhage"] = true,
    ["Kidney Shot"] = true,
    ["Mutilate"] = true,
    ["Riposte"] = true,
    ["Rupture"] = true,
    ["Sinister Strike"] = true,
    ["Slice and Dice"] = true,
}
R[5].spells = {
    ["Flash Heal"] = true,
    ["Holy Fire"] = true,
    ["Mind Blast"] = true,
    ["Mind Flay"] = true,
    ["Power Word: Shield"] = true,
    ["Psychic Scream"] = true,
    ["Shadow Word: Death"] = true,
    ["Shadow Word: Pain"] = true,
    ["Shadowfiend"] = true,
    ["Shadowform"] = true,
    ["Smite"] = true,
    ["Vampiric Embrace"] = true,
    ["Vampiric Touch"] = true,
}
R[9].spells = {
    ["Conflagrate"] = true,
    ["Corruption"] = true,
    ["Curse of Agony"] = true,
    ["Death Coil"] = true,
    ["Drain Life"] = true,
    ["Immolate"] = true,
    ["Incinerate"] = true,
    ["Life Tap"] = true,
    ["Shadow Bolt"] = true,
    ["Shadowburn"] = true,
    ["Siphon Life"] = true,
    ["Unstable Affliction"] = true,
}
R[11].spells = {
    ["Cat Form"] = true,
    ["Claw"] = true,
    ["Demoralizing Roar"] = true,
    ["Dire Bear Form"] = true,
    ["Enrage"] = true,
    ["Faerie Fire (Feral)"] = true,
    ["Ferocious Bite"] = true,
    ["Frenzied Regeneration"] = true,
    ["Healing Touch"] = true,
    ["Insect Swarm"] = true,
    ["Maim"] = true,
    ["Mangle (Bear)"] = true,
    ["Mangle (Cat)"] = true,
    ["Maul"] = true,
    ["Moonfire"] = true,
    ["Moonkin Form"] = true,
    ["Rake"] = true,
    ["Regrowth"] = true,
    ["Rip"] = true,
    ["Shred"] = true,
    ["Starfire"] = true,
    ["Swipe"] = true,
    ["Tiger's Fury"] = true,
    ["Wrath"] = true,
}

return R
