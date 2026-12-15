-- ============================================================================
-- Auto BG - rot_shaman_elemental.lua
-- Elemental Shaman, battleground PvP (TBC Anniversary).
-- ============================================================================
-- Earth Shock interrupts first. Max DPS: Lightning Shield, Totem of Wrath,
-- Wrath of Air, Elemental Mastery, Chain Lightning, Flame Shock, Lightning Bolt.
-- Support totems, Purge and Grounding run only when a nuke cannot. No kiting.
-- All casts preserve spell permissions, range/LOS checks and the action limiter.

local follow = require("follow")
local H = require("pvp_rot")

--- 2.65.0: cancel our own cast and drop its cooldown record (pvp_rot), so a
--- cast we cut ourselves does not lock the spell for its base cooldown.
local function cancel_own(me)
    if type(H.cancel_own_cast) == "function" then return H.cancel_own_cast(me) end
    return false
end
local sense = require("sense")     -- 2.11.0: helper modules, each optional

local E = {}
-- 2.64.1: Heroism / Bloodlust is timed here (2.50.0, an enemy controlled) - pvp_rot
-- H.common's generic "3 enemies" lust stands aside (ctx.owns_lust)
E.owns_lust = true
-- 2.10.0: the first spells this rotation casts at a target (opener step 1) -
-- pvp.lua reads the range band from the first one known
E.OPENER = { "Chain Lightning", "Lightning Bolt" }
local m = follow.m

-- 2.66.0: Prometheus's WrapInFunction makes every top-level local of this
-- chunk an upvalue of one function, and Lua 5.1 allows 60 - this file had 75,
-- so no build of it since 2.64.0 could load. The constants live in one table
-- now (one upvalue instead of 52); the values are unchanged.
local K = {}
K.CLASS = { WARRIOR = 1, PALADIN = 2, HUNTER = 3, ROGUE = 4, PRIEST = 5, SHAMAN = 7, MAGE = 8, WARLOCK = 9, DRUID = 11 }
K.MELEE = { [1] = true, [2] = true, [4] = true }
K.MELEE_YD = 8.0            -- 2.3.3: melee range, centre to centre (5 yd + both combat reaches)
K.ELEM_YD = 5.0             -- 2.4.0 (user): an enemy within 5 yd -> Earth / Fire Elemental, then Frost Shock
K.EARTHBIND_YD = 10.0       -- 2.13.2 (user): within 5 yd; 2.18.0 (user): "Always use earthbind totem when
                                -- enemy players are within 10 yards of the player position"
-- 2.18.0 (user): Earth Shock 25454 / Frost Shock 25464 - the max ranks, which H.id("Earth Shock") /
-- H.id("Frost Shock") answer (spells by name = the best rank known)
K.ES_ID, K.FS_ID = 25454, 25464
K.CASTERS = { [5] = true, [7] = true, [8] = true, [9] = true, [11] = true }

-- 2.11.3: fears with a cast / channel bar - the only "incoming" ones Tremor answers
K.FEAR_CASTS = { ["Fear"] = true, ["Howl of Terror"] = true, ["Seduction"] = true }
K.TREMOR_YD = 30            -- Tremor Totem's pulse radius
K.LOW_HP = 40               -- 2.12.3: % health - the self heal comes before totems and nukes
-- 2.13.0 (user: the TBC Elemental PvP guide - burst, control, Grounding, Tremor, Purge, fake-casting)
K.NS_BURST_HP = 60          -- % health: Nature's Swiftness spent on burst only above this (else kept for the heal)
K.FEARED_BY = { ["Fear"] = true, ["Psychic Scream"] = true, ["Howl of Terror"] = true,
    ["Intimidating Shout"] = true, ["Seduction"] = true }
K.GROUND_CLASSES = { [5] = true, [8] = true, [9] = true }    -- Priest, Mage, Warlock: CC / big nukes
K.HEALERS = { [2] = true, [5] = true, [7] = true, [11] = true }
K.PURGE_GAP = 3             -- s between two Purges (never spammed)

-- 2.2.0 PURGE (user: "Use Purge against enemy targets"): the important buffs
-- first (shields, HoTs, Innervate, Blessings of Freedom / Protection, big
-- cooldowns) at once; any other magic buff later, before the filler, while
-- mana is above PURGE_MANA %.
K.PURGE = {
    ["Power Word: Shield"] = true, ["Ice Barrier"] = true, ["Innervate"] = true, ["Renew"] = true,
    ["Rejuvenation"] = true, ["Regrowth"] = true, ["Lifebloom"] = true, ["Blessing of Protection"] = true,
    ["Blessing of Freedom"] = true, ["Blessing of Sacrifice"] = true, ["Fear Ward"] = true,
    ["Power Infusion"] = true, ["Arcane Power"] = true, ["Presence of Mind"] = true, ["Mana Shield"] = true,
    ["Earth Shield"] = true, ["Nature's Swiftness"] = true, ["Holy Shield"] = true, ["Heroism"] = true,
    ["Bloodlust"] = true, ["Icy Veins"] = true, ["Combustion"] = true, ["Divine Favor"] = true,
    ["Avenging Wrath"] = true, ["Fire Ward"] = true, ["Frost Ward"] = true, ["Shadow Ward"] = true,
}
K.PURGE_LOW = {
    ["Arcane Intellect"] = true, ["Arcane Brilliance"] = true, ["Power Word: Fortitude"] = true,
    ["Prayer of Fortitude"] = true, ["Mark of the Wild"] = true, ["Gift of the Wild"] = true,
    ["Blessing of Might"] = true, ["Blessing of Kings"] = true, ["Blessing of Wisdom"] = true,
    ["Blessing of Salvation"] = true, ["Blessing of Light"] = true, ["Greater Blessing of Might"] = true,
    ["Greater Blessing of Kings"] = true, ["Greater Blessing of Wisdom"] = true, ["Greater Blessing of Salvation"] = true,
    ["Divine Spirit"] = true, ["Prayer of Spirit"] = true, ["Thorns"] = true, ["Inner Fire"] = true,
    ["Shadow Protection"] = true, ["Prayer of Shadow Protection"] = true, ["Amplify Magic"] = true,
    ["Dampen Magic"] = true, ["Water Shield"] = true, ["Lightning Shield"] = true, ["Molten Armor"] = true,
    ["Mage Armor"] = true, ["Ice Armor"] = true, ["Frost Armor"] = true, ["Fel Armor"] = true,
    ["Demon Armor"] = true, ["Unending Breath"] = true, ["Detect Invisibility"] = true,
}
K.PURGE_MANA = 40
-- 2.3.4 (user: "Only cast purge once per engagement with enemy player, do not
-- spam cast purge"): one Purge per enemy per engagement. The engagement ends
-- once that enemy has not been our target for PURGE_FORGET_S s.
K.PURGE_FORGET_S = 30
-- 2.13.0 (guide: "Purge: constantly strip enemy healer or DPS buffs"; 2.3.4 still holds:
-- no spam): one Purge per BUFF per enemy per engagement - a new buff is purged again,
-- the same one is not - and at most one Purge every PURGE_GAP s
local purged = {}               -- guid -> { seen = t, buffs = { name -> true } }
local purge_t = -1e9

local function purge_once(me, tgt, t, set)
    if t - purge_t < K.PURGE_GAP then return false end
    if not sense.purge_ok(tgt) then return false end
    local g = tostring(m(tgt, "get_guid"))
    local rec = purged[g]
    if rec and t - rec.seen > K.PURGE_FORGET_S then rec = nil end
    -- the first buff of `set` on it that this engagement has not purged yet
    local a = nil
    for _, b in ipairs(m(tgt, "get_buffs") or {}) do
        if type(b) == "table" and (set or K.PURGE)[H.LOC.aura_name(b)] and not (rec and rec.buffs[H.LOC.aura_name(b)]) then a = b break end
    end
    if not a then return false end
    if not H.cast("Purge", me, tgt, "strip " .. tostring(H.LOC.aura_name(a))) then return false end
    rec = rec or { buffs = {} }
    rec.seen, rec.buffs[H.LOC.aura_name(a)] = t, true
    purged[g] = rec
    purge_t = t
    return true
end

-- totems we dropped: name -> { t, x, y, life }
K.TOTEM_LIFE = { ["Tremor Totem"] = 120, ["Earthbind Totem"] = 45, ["Grounding Totem"] = 45,
    ["Earth Elemental Totem"] = 120, ["Fire Elemental Totem"] = 120, ["Wrath of Air Totem"] = 120,
    ["Totem of Wrath"] = 120, ["Poison Cleansing Totem"] = 120, ["Mana Spring Totem"] = 120,
    ["Searing Totem"] = 55, ["Windfury Totem"] = 120, ["Strength of Earth Totem"] = 120,
    ["Stoneskin Totem"] = 120, ["Windwall Totem"] = 120, ["Frost Resistance Totem"] = 120 }   -- 2.27.0
-- 2.27.0 CLASS TOTEMS (user: "Check enemy target class, and use totems accordingly"): the
-- target's class picks the earth / air / water totem while it is within CLASS_TOTEM_YD.
-- Never over an elemental, over an Earthbind still holding an enemy within EARTHBIND_YD,
-- over a Tremor kept against a fear caster, over a Poison Cleansing while we are poisoned,
-- or over a Grounding while a spell is being cast at us. Frost resistance uses fire under pressure.
-- (fields of E, not locals: E.tick is at Lua's 60-upvalue limit once obfuscated)
E.CLASS_TOTEM_YD = 30
E.SHOUT_YD = 15                 -- 2.36.0: a Warrior this close counts as a fear threat (Tremor)
E.POISON_CLASS_YD = 30          -- 2.36.0: a Rogue / Hunter this close - Poison Cleansing up front
E.CLASS_TOTEMS = {
    [1]  = { earth = "Stoneskin Totem" },                                       -- Warrior: physical melee
    [2]  = { earth = "Stoneskin Totem" },                                       -- Paladin
    [3]  = { air = "Windwall Totem", water = "Poison Cleansing Totem" },        -- Hunter: ranged hits, stings
    [4]  = { earth = "Stoneskin Totem", water = "Poison Cleansing Totem" },     -- Rogue: melee, poisons
    [5]  = { earth = "Tremor Totem", air = "Grounding Totem" },                 -- Priest: Psychic Scream, Mind Blast
    [7]  = { air = "Grounding Totem" },                                         -- Shaman: Lightning / shocks
    [8]  = { air = "Grounding Totem", fire = "Frost Resistance Totem" },       -- Mage: Polymorph, Frostbolt
    [9]  = { earth = "Tremor Totem", air = "Grounding Totem" },                 -- Warlock: Fear, Shadow Bolt
    [11] = { air = "Grounding Totem" },                                         -- Druid: Cyclone, Roots
}
E.CLASS_NAMES = { [1] = "Warrior", [2] = "Paladin", [3] = "Hunter", [4] = "Rogue", [5] = "Priest",
    [7] = "Shaman", [8] = "Mage", [9] = "Warlock", [11] = "Druid" }
-- 2.13.3 TOTEM SLOTS (user: "each new totem of the same element replaces your existing one -
-- avoid repeatedly replacing a useful totem without a tactical reason"): a drop clears the
-- slot's old totem from our record (Earthbind over Tremor left Tremor "up" - the next fear
-- got none), and an elemental is never replaced.
K.TOTEM_SLOT = {
    ["Tremor Totem"] = "earth", ["Earthbind Totem"] = "earth", ["Earth Elemental Totem"] = "earth",
    ["Stoneclaw Totem"] = "earth", ["Strength of Earth Totem"] = "earth", ["Stoneskin Totem"] = "earth",
    ["Grounding Totem"] = "air", ["Wrath of Air Totem"] = "air", ["Windfury Totem"] = "air",
    ["Grace of Air Totem"] = "air", ["Tranquil Air Totem"] = "air", ["Windwall Totem"] = "air",
    ["Poison Cleansing Totem"] = "water", ["Mana Spring Totem"] = "water", ["Healing Stream Totem"] = "water",
    ["Disease Cleansing Totem"] = "water",
    ["Totem of Wrath"] = "fire", ["Fire Elemental Totem"] = "fire", ["Fire Nova Totem"] = "fire",
    ["Searing Totem"] = "fire", ["Magma Totem"] = "fire", ["Flametongue Totem"] = "fire",
    -- TBC: fire resistance uses water; frost resistance uses fire.
    ["Fire Resistance Totem"] = "water", ["Frost Resistance Totem"] = "fire",
    ["Nature Resistance Totem"] = "air",
}
K.PROTECTED = { ["Earth Elemental Totem"] = true, ["Fire Elemental Totem"] = true }
-- Rogue poisons (the aura names carry a rank: matched by prefix)
K.POISONS = { "Deadly Poison", "Wound Poison", "Crippling Poison", "Mind-numbing Poison", "Instant Poison" }
K.MANA_SPRING_AT = 60       -- % mana: Mana Spring in combat when the water slot is empty
K.TOTEM_REACH = 20
-- 2.54.0: a totem does not move with us, so chasing an enemy walks us out of
-- TOTEM_REACH every few seconds and the 10-27 20:40 log re-dropped Mana Spring
-- 22 times in one match (~1 every 3 s once the chase started). A standing totem
-- that is still alive is not re-dropped inside REDROP_GAP whatever the distance.
-- Only the standing ones: the short-life reactive drops (Earthbind, Grounding)
-- answer something happening now and keep going at once.
K.REDROP_GAP = 20
K.REDROP_MIN_LIFE = 55       -- TOTEM_LIFE at or over this = a standing totem
local totems = {}
K.LIVE_SLOT = { fire = 1, earth = 2, water = 3, air = 4 }
K.live = { t = -1e9, slots = {} }
K.switch = {}
K.REACTIVE = { ["Earthbind Totem"] = true, ["Tremor Totem"] = true,
    ["Grounding Totem"] = true, ["Poison Cleansing Totem"] = true }
-- Live state catches destroyed/consumed totems. Never mix the native start_time
-- clock with core.time; only the documented remaining value is used.
function E.sync_totems(me, t)
    if t - K.live.t < 0.5 then return end
    K.live.t = t
    local book = core.spell_book
    if type(book) ~= "table" or type(book.get_totem_info) ~= "function" then return end
    for slot, index in pairs(K.LIVE_SLOT) do
        local ok, info = pcall(book.get_totem_info, index)
        if ok and type(info) == "table" and type(info.have_totem) == "boolean" then
            local name
            if info.have_totem and (type(info.remaining) ~= "number" or info.remaining > 0) then
                for known, element in pairs(K.TOTEM_SLOT) do
                    if element == slot and type(info.totem_name) == "string"
                        and info.totem_name:sub(1, #known) == known then name = known break end
                end
            end
            K.live.slots[slot] = name
            for known, record in pairs(totems) do
                if K.TOTEM_SLOT[known] == slot and t - record.t >= 1
                    and (not info.have_totem or info.remaining == 0 or (name and name ~= known)) then
                    totems[known] = nil
                end
            end
        end
    end
end
-- Defensive slots consider the whole nearby fight, not only the selected target.
function E.totem_plan(me, enemies, fc)
    local plan, score = {}, {}
    local weights = { ["Tremor Totem"] = 80, ["Grounding Totem"] = 80,
        ["Poison Cleansing Totem"] = 70, ["Frost Resistance Totem"] = 40,
        ["Stoneskin Totem"] = 30, ["Windwall Totem"] = 20 }
    for _, e in ipairs(enemies or {}) do
        if (e.dist or 99) <= E.CLASS_TOTEM_YD and m(e.unit, "is_dead") ~= true then
            local choices = E.CLASS_TOTEMS[e.class_id]
            local target = m(e.unit, "get_target")
            local pressing = follow.same(target, me) or (fc and fc.dist <= 20 and follow.same(target, fc.unit))
            for slot, name in pairs(choices or {}) do
                local value = (weights[name] or 10) + (pressing and 30 or 0)
                -- Resistance sacrifices a damage slot only under pressure.
                if name == "Frost Resistance Totem" and H.hp(me) > 70 then value = 0 end
                if value > (score[slot] or 0) then plan[slot], score[slot] = name, value end
            end
        end
    end
    return plan
end
local opener = { guid = nil, step = 0, t = 0, fs_t = nil }
local ns_for = nil              -- "heal" | "finish" | "burst" while Nature's Swiftness is up

-- 2.13.3 INTERRUPTS BY CONSEQUENCE (user: the interrupt guide), the highest score first.
-- 2.18.0 (user: "look to see if enemy player is casting a spell and instantly cast Earth
-- Shock, cancel any spells currently being cast, make interrupting the priority"): EVERY
-- interruptible enemy cast within Earth Shock range is interrupted at once, ahead of the
-- whole rotation, our own cast cancelled for it. The score only picks between two casters:
--   4  a heal (any point of its bar)
--   3  crowd control (Polymorph, Fear, Cyclone ...)
--   2  a big nuke
--   1  any other cast
K.CC_CASTS = { ["Polymorph"] = true, ["Fear"] = true, ["Cyclone"] = true, ["Hibernate"] = true,
    ["Mind Control"] = true, ["Howl of Terror"] = true, ["Entangling Roots"] = true, ["Banish"] = true,
    ["Seduction"] = true, ["Sleep"] = true }
K.NUKE_CASTS = { ["Pyroblast"] = true, ["Soul Fire"] = true, ["Starfire"] = true, ["Aimed Shot"] = true }
K.HEAL_LATE = 0.5
K.ES_RANGE = 20             -- Earth Shock (H.cast checks the real range and sight too)

--- How far `u` is into its cast (0..1), or nil.
local function cast_frac(u)
    local s0, s1 = m(u, "get_active_spell_cast_start_time"), m(u, "get_active_spell_cast_end_time")
    local okg, gnow = pcall(core.game_time)
    if type(s0) ~= "number" or type(s1) ~= "number" or s1 <= s0 or not okg or type(gnow) ~= "number" then return nil end
    return (gnow - s0) / (s1 - s0)
end

--- The enemy cast most worth an Earth Shock: unit, score, spell name (nil = none worth it).
local function interrupt_pick(me, enemies, eligible, current)
    local best, bscore, bname = nil, 0, nil
    local function consider(u)
        if m(u, "is_valid") ~= true or m(u, "is_player") ~= true then return end
        local ci = H.cast_info(u, me)
        if not ci or not ci.interruptible then return end
        local sc = H.HEAL_NAMES[ci.name] and 4 or K.CC_CASTS[ci.name] and 3 or K.NUKE_CASTS[ci.name] and 2 or 1
        if sc > bscore and eligible(me, u) then best, bscore, bname = u, sc, ci.name end
    end
    consider(current)
    for _, e in ipairs(enemies) do consider(e.unit) end
    return best, bscore, bname
end
-- 2.13.6 BURST WINDOW (guide: "wait for enemy defensive cooldowns to be unavailable, a healer
-- to be controlled, or the target to be exposed")
K.DEFENSIVE = { ["Ice Block"] = true, ["Divine Shield"] = true, ["Blessing of Protection"] = true,
    ["Pain Suppression"] = true, ["Power Word: Shield"] = true, ["Ice Barrier"] = true, ["Cloak of Shadows"] = true,
    ["Divine Protection"] = true, ["Barkskin"] = true, ["Spell Reflection"] = true, ["Grounding Totem Effect"] = true }
K.CONTROLLED = { ["Polymorph"] = true, ["Fear"] = true, ["Psychic Scream"] = true, ["Seduction"] = true,
    ["Cyclone"] = true, ["Hibernate"] = true, ["Sap"] = true, ["Gouge"] = true, ["Blind"] = true,
    ["Kidney Shot"] = true, ["Cheap Shot"] = true, ["Hammer of Justice"] = true, ["Intimidating Shout"] = true,
    ["Howl of Terror"] = true, ["Death Coil"] = true, ["Silence"] = true, ["Counterspell - Silenced"] = true,
    ["Spell Lock"] = true, ["Silencing Shot"] = true, ["Garrote - Silence"] = true, ["Scatter Shot"] = true,
    ["Freezing Trap Effect"] = true, ["Wyvern Sting"] = true, ["Repentance"] = true, ["Mind Control"] = true,
    ["Banish"] = true, ["Sleep"] = true, ["Bash"] = true, ["Pounce"] = true, ["Maim"] = true,
    ["Intercept Stun"] = true, ["Concussion Blow"] = true }
K.EXPOSED_HP = 50           -- % health: the target is exposed - no waiting for the healer
K.BURST_WAIT_S = 8          -- s of an engagement the burst waits for a free healer at most
K.HEALER_NEAR = 40          -- yd from the target: a healer that can save it
K.FROST_ESCAPE_HP = 25      -- % health: a runner above this is slowed (below, Earth Shock finishes)
-- Water Shield only under WATER_AT % mana; Lightning Shield otherwise (max DPS).
K.WATER_AT, K.LIGHT_AT = 30, 30

--- 2.50.0 (user: "Bloodlust is key ... Use it when enemies are crowd controlled in order
--- to stop them from using defensives, kiting or purging the buff away from your team"):
--- an enemy really under one of the CONTROLLED auras, near the target (or anywhere when
--- either has no position). Returns that enemy, or nil - and nil means Bloodlust waits.
-- 2.51.0 (user's totem matrix: "Fire Resistance Totem ... Use Fire Resistance against
-- Mage/Destro Lock bursts"): consider Fire Resistance in the water slot when hurt.
-- Active poison cleansing and low-mana recovery take priority at the call site.
-- On E, not a file-level local: the chunk is at the 60-upvalue limit.
E.FIRE_RES_YD = 30            -- yd: a Mage / Warlock this close is a burst threat
E.FIRE_RES_HP = 70            -- % health at or under which the resistance is worth the slot

--- True when a Mage or Warlock is within FIRE_RES_YD and we are at or under FIRE_RES_HP %.
function E._fire_threat(me, enemies)
    if H.hp(me) > E.FIRE_RES_HP then return false end
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and (e.class_id == 8 or e.class_id == 9) and (e.dist or 99) <= E.FIRE_RES_YD
            and m(e.unit, "is_dead") ~= true then
            return true
        end
    end
    return false
end

function E._controlled_enemy(tgt, enemies)
    local tp = tgt ~= nil and m(tgt, "get_position") or nil
    for i = 1, #(enemies or {}) do
        local e = enemies[i]
        if e and e.unit and m(e.unit, "is_dead") ~= true and H.any_aura(e.unit, K.CONTROLLED, true) then
            if not tp or not e.pos then return e end
            if math.sqrt((e.pos.x - tp.x) ^ 2 + (e.pos.y - tp.y) ^ 2) <= K.HEALER_NEAR then return e end
        end
    end
    return nil
end
--- 2.13.6: an enemy in shock reach casting a heal or crowd control - keep the shared shock.
local function shock_saved(me, enemies)
    for i = 1, #enemies do
        local e = enemies[i]
        if e.dist <= K.ES_RANGE + 5 then
            local ci = H.cast_info(e.unit, me)
            if ci and ci.interruptible and (H.HEAL_NAMES[ci.name] or K.CC_CASTS[ci.name]) then return true end
        end
    end
    return false
end

local function mana_pct(me)
    local okp, mp, mx = pcall(function() return m(me, "get_power", 0), m(me, "get_max_power", 0) end)
    return (okp and type(mp) == "number" and type(mx) == "number" and mx > 0) and (mp * 100 / mx) or 100
end

--- Lightning Shield in combat; Water Shield only while mana is under WATER_AT %.
local function shield_pick(me)
    local light, water = H.known("Lightning Shield"), H.known("Water Shield")
    if not light then return "Water Shield" end
    if not water then return "Lightning Shield" end
    if mana_pct(me) < K.WATER_AT then return "Water Shield" end
    return "Lightning Shield"
end

local em_t = -1e9               -- 2.13.0: last Elemental Mastery (NS does not stand in for it then)
K.EM_BURST_S = 15

E.stats = { casts = 0 }

local function totem_up(name, me, t)
    E.sync_totems(me, t)
    local d = totems[name]
    if not d then return K.live.slots[K.TOTEM_SLOT[name]] == name end
    if t - d.t > d.life then return false end
    local p = m(me, "get_position")
    if not p then return true end
    return math.sqrt((p.x - d.x) ^ 2 + (p.y - d.y) ^ 2) <= K.TOTEM_REACH
end

--- 2.13.3: the totem of ours holding `slot` now (name), or nil.
local function slot_holder(slot, me, t)
    E.sync_totems(me, t)
    for n in pairs(totems) do
        if K.TOTEM_SLOT[n] == slot and totem_up(n, me, t) then return n end
    end
    local live = K.live.slots[slot]
    if live and not totems[live] then return live end
    return nil
end
E.slot_holder = function(slot, me, t) return slot_holder(slot, me, t) end   -- the tests

local function drop(name, me, t, contact)
    local slot = K.TOTEM_SLOT[name]
    local holder = slot and slot_holder(slot, me, t)
    if holder and holder ~= name and K.PROTECTED[holder] and not (contact and name == "Earthbind Totem") then return false end   -- melee contact explicitly owns the earth slot
    local switched = slot and K.switch[slot]
    if holder and holder ~= name and switched and t - switched.t < 6 and not K.REACTIVE[name] then return false end
    local standing = totems[name]                                             -- 2.54.0
    if standing and (K.TOTEM_LIFE[name] or 60) >= K.REDROP_MIN_LIFE
        and t - standing.t < K.REDROP_GAP and t - standing.t <= standing.life then
        return false
    end
    local p = m(me, "get_position")
    if p and not sense.ground_ok(p) then return false end
    if not H.cast(name, me, nil, "totem") then return false end
    p = p or { x = 0, y = 0 }
    if slot then
        for n in pairs(totems) do if n ~= name and K.TOTEM_SLOT[n] == slot then totems[n] = nil end end
    end
    if slot then K.switch[slot] = { t = t, name = name } K.live.slots[slot] = name end
    totems[name] = { t = t, x = p.x, y = p.y, life = K.TOTEM_LIFE[name] or 60 }
    return true
end

--- 2.13.3: a Rogue poison on `u` (aura name with its rank, matched by prefix).
local function poisoned(u)
    for _, a in ipairs(m(u, "get_debuffs") or {}) do
        local n = type(a) == "table" and H.LOC.aura_name(a)
        if type(n) == "string" then
            for _, pfx in ipairs(K.POISONS) do if n:sub(1, #pfx) == pfx then return n end end
        end
    end
    return nil
end

local function guid(u) return m(u, "get_guid") end

K.SELF_HEAL = { ["Healing Wave"] = true, ["Lesser Healing Wave"] = true, ["Chain Heal"] = true }

K.CAST_TIME = { ["Lightning Bolt"] = true, ["Chain Lightning"] = true,
    ["Healing Wave"] = true, ["Lesser Healing Wave"] = true, ["Chain Heal"] = true }

local now_t = 0                 -- the tick's time (E.tick sets it; cast() reads it)
local function cast(name, me, target, why)
    -- A navigation hold can precede the player's actual stop. Do not spend an
    -- action on a hard cast that movement will reject; NS makes Nature spells instant.
    if K.CAST_TIME[name] and (K.moving or m(me, "is_moving") == true)
        and not H.aura(me, "Nature's Swiftness") then return false end
    local id = H.id(name)
    if id and not sense.allow(id, me, target) then return false end
    if target and not K.SELF_HEAL[name] and sense.immune(target) then return false end
    if target and id and not K.SELF_HEAL[name]
        and name ~= "Earth Shock" and name ~= "Frost Shock" and name ~= "Flame Shock" then
        local r = H.max_range(id)
        if r and not sense.predicted_in_range(me, target, r) then return false end
    end
    -- spell_queue is not stacked on H.cast: queue_spell_target and
    -- cast_target_spell together would send the spell twice. sense.try_queue
    -- is the wrapper when a caller wants the queue instead.
    if H.cast(name, me, target, why) then
        E.stats.casts = E.stats.casts + 1
        if name == "Elemental Mastery" then em_t = now_t end
        return true
    end
    return false
end

--- 2.64.1 (audit): would cast("Earth Shock", me, u) go out right now? The same gates as
--- cast() and H.ready, without sending anything. H.id answers nil when the Spells-tab box
--- is off or no rank is learned (the old `or ES_ID` hid that), so the interrupt below no
--- longer cancels our own cast for a shock that is then refused - which, with an enemy
--- healer casting behind a pillar, cancelled every Lightning Bolt for as long as it cast.
local function es_ready(me, u)
    local id = H.id("Earth Shock")
    if not id or not H.cooldown_ready(id) then return false end
    if not sense.allow(id, me, u) or sense.immune(u) then return false end
    return H.ready("Earth Shock", me, u) ~= nil
end
E._es_ready = es_ready

-- Identify melee players, including known hybrid melee specializations.
E.stationary_combat = true
function E.melee_threat(u)
    if m(u, "is_valid") ~= true or m(u, "is_player") ~= true then return false end
    local cid = m(u, "get_class")
    if cid == 1 or cid == 4 or cid == 6 then return true end
    local helper = sense.pvp_helper()
    if helper and type(helper.is_melee) == "function" then
        local ok, yes = pcall(helper.is_melee, helper, u)
        if ok and yes == true then return true end
    end
    local ok, enums = pcall(require, "common/enums")
    local specs = ok and enums.class_spec_id
    -- 3.11.1 (API audit): get_specialization_id answers (index 1..4, state); state 0 is
    -- "the class's most common spec, a coin flip" (Shaman Enh, Druid Feral, Paladin Ret)
    -- - not taken. The index is turned into a spec_enum with get_specialization_enum.
    local okp, sid, state = pcall(function() return u:get_specialization_id() end)
    if not okp or type(state) ~= "number" or state < 1 then sid = nil end
    if specs and type(sid) == "number" and sid > 0 then
        local se = specs.spec_enum or {}
        local oke, senum = false, nil
        if type(specs.get_specialization_enum) == "function" then oke, senum = pcall(specs.get_specialization_enum, cid, sid) end
        for _, name in ipairs({ "ENHANCEMENT_SHAMAN", "FERAL_DRUID", "GUARDIAN_DRUID",
            "RETRIBUTION_PALADIN", "PROTECTION_PALADIN" }) do
            if oke and se[name] ~= nil and senum == se[name] then return true end
        end
        local named, name = pcall(specs.get_specialization_name, cid, sid)
        if named and type(name) == "string" then
            name = name:lower()
            if name:find("enhancement", 1, true) or name:find("feral", 1, true)
                or name:find("retribution", 1, true) or name:find("protection", 1, true) then return true end
            if name:find("holy", 1, true) or name:find("restoration", 1, true)
                or name:find("elemental", 1, true) or name:find("balance", 1, true) then return false end
        end
    end
    -- Unknown hybrid specs are not assumed to be Enhancement/Feral.
    return cid == 2
end

function E.tick(ctx)
    if not require("actions").ready("spell") then return false end
    local me, tgt, t = ctx.me, ctx.target, ctx.now or 0
    now_t = t
    K.moving = ctx.moving == true or m(me, "is_moving") == true
    if tgt then                                        -- 2.3.4: the engagement goes on
        local rec = purged[tostring(m(tgt, "get_guid"))]
        if rec and t - rec.seen <= K.PURGE_FORGET_S then rec.seen = t end
    end
    -- 2.4.0 (user #8) / 2.13.3 / 2.18.0 INTERRUPT FIRST: any enemy player casting within
    -- Earth Shock range - stop our own cast (core.input.cancel_spells) and Earth Shock it,
    -- before anything else. Only when Earth Shock would really go out (2.64.1: es_ready -
    -- box on, learned, off cooldown, range, sight, mana, not immune), so our cast is never
    -- thrown away for nothing.
    do
        local ku, ks, kn = interrupt_pick(me, ctx.enemies or {}, es_ready, tgt)
        if ku and ks >= 1 and es_ready(me, ku) then
            if H.casting(me) then
                if cancel_own(me) then
                    H.log("es_cancel", 2, "%s - own cast cancelled; Earth Shock waits for the next action frame", tostring(kn))
                    return true
                end
                return false
            end
            if cast("Earth Shock", me, ku, "interrupt " .. tostring(kn)) then return true end
        end
    end
    if H.casting(me) then return false end
    local hp = H.hp(me)

    -- 1. Lightning Shield (2.3.5); 2.13.6: Water Shield while mana runs low
    local shield = shield_pick(me)
    if not H.aura(me, shield) and cast(shield, me, nil, "keep up") then return true end

    -- 2.11.0: a helper says this health will not hold (incoming damage). Current
    -- health still uses the Nature's Swiftness rule below.
    local hurt = sense.hurt_unit(me, ctx.allies)
    if hurt then
        local who = (hurt == me) and nil or hurt
        if cast("Lesser Healing Wave", me, who, "incoming damage") then return true end
        if cast("Healing Wave", me, who, "incoming damage") then return true end
    end

    -- 2. Nature's Swiftness
    local ns_up = H.aura(me, "Nature's Swiftness") ~= nil
    if ns_up then
        if ns_for == "heal" or hp < 50 then
            if cast("Healing Wave", me, nil, "instant (Nature's Swiftness)") then ns_for = nil return true end
        elseif tgt and cast("Chain Lightning", me, tgt, ns_for == "burst" and "instant burst (Nature's Swiftness)"
            or "instant finish (Nature's Swiftness)") then
            if ns_for == "burst" then opener.step = math.max(opener.step, 2) end
            ns_for = nil
            return true
        end
    elseif ctx.in_combat then
        if hp < 35 and H.ready("Healing Wave", me) and cast("Nature's Swiftness", me, nil, "emergency heal") then
            ns_for = "heal"
            return true
        end
        if tgt and H.hp(tgt) < 20 and (follow.dist(me, tgt) or 0) > 20 and H.ready("Chain Lightning", me, tgt)
            and cast("Nature's Swiftness", me, nil, "finish a fleeing target") then
            ns_for = "finish"
            return true
        end
    end

    -- 2c. 2.12.3 (logs 2026-10-21, 16 deaths over 15 battlegrounds: the only heal in the
    -- seconds before any of them was Gift of the Naaru - at 52 %, 36 %, even 0 % - while
    -- totems and nukes took the global cooldowns): in combat, under LOW_HP % and standing,
    -- heal yourself - Lesser Healing Wave, else Healing Wave - before any totem or nuke.
    -- (2.13.3: carrying the flag, survival first - the self heal from 70 %)
    if ctx.in_combat and hp < (ctx.carrying and 70 or K.LOW_HP) and not K.moving and not ns_up then
        if cast("Lesser Healing Wave", me, nil, string.format("self heal at %.0f%%", hp)) then return true end
        if cast("Healing Wave", me, nil, string.format("self heal at %.0f%%", hp)) then return true end
    end

    -- Melee on us: Earthbind then Frost Shock. Flame Shock waits for the nuke
    -- window so Chain Lightning is not delayed by a DoT GCD.
    if tgt and m(tgt, "is_valid") == true and m(tgt, "is_player") == true then
        local melee = E.melee_threat(tgt)
        local distance = follow.dist(me, tgt) or 99
        if melee and distance <= 5 and not totem_up("Earthbind Totem", me, t)
            and drop("Earthbind Totem", me, t, true) then return true end
        if melee and not H.aura(tgt, "Frost Shock", true, true, me)
            and cast("Frost Shock", me, tgt, "melee target snare") then
            opener.fs_t = t
            return true
        end
    end

    -- 3..5 totems
    local enemies, allies = ctx.enemies or {}, ctx.allies or {}
    -- 2b. an enemy in melee range: Earth Elemental Totem, else Fire Elemental
    -- Totem (2.3.3 user: "If a enemy is in melee range cast earth or fire
    -- elemental totem" - one elemental is enough)
    -- 2.13.2 (user: "Use Earthbind Totem when an enemy target is within 5 yards of the
    -- player"): first, whenever no Earthbind of ours is up (was: a melee within 10 yd or
    -- two enemies within 12 yd)
    -- (never over our own Earth Elemental: the same slot, and the elemental is worth more)
    -- 2.13.3 (guide: "Against melee pressure, replace Tremor with Earthbind when movement
    -- control becomes the priority"): Tremor is kept while a Warlock / Priest is within 30 yd
    -- 2.36.0 (user's totems.lua: "Tremor if Warlock/Priest/Warrior present"): a Warrior within
    -- E.SHOUT_YD (Intimidating Shout is a melee-range fear) counts too
    local fear_threat = false
    for i = 1, #enemies do
        local e = enemies[i]
        if ((e.class_id == 9 or e.class_id == 5) and e.dist <= 30) or (e.class_id == 1 and e.dist <= E.SHOUT_YD) then
            fear_threat = true break
        end
    end
    local fear_incoming, caster_near = nil, false
    local ground_threat = nil
    for i = 1, #enemies do
        local e = enemies[i]
        if not fear_incoming and e.dist <= K.TREMOR_YD then
            local ci = H.cast_info(e.unit, me)
            if ci and K.FEAR_CASTS[ci.name] then fear_incoming = ci.name end
        end
        if K.CASTERS[e.class_id] and e.dist <= 30 then caster_near = true end
        -- 2.13.0: a Mage / Warlock / Priest within 30 yd with us targeted (CC or a big nuke next)
        if not ground_threat and K.GROUND_CLASSES[e.class_id] and e.dist <= 30 and follow.same(m(e.unit, "get_target"), me) then
            ground_threat = e
        end
        -- 2.13.3: ...or our flag carrier, standing within the totem's reach
        local gfc = ctx.fc
        if not ground_threat and gfc and gfc.dist <= 20 and K.GROUND_CLASSES[e.class_id] and e.dist <= 30
            and follow.same(m(e.unit, "get_target"), gfc.unit) then
            ground_threat = e
        end
    end
    -- 2.11.3: Tremor Totem for an incoming fear (not for a class nearby, not on every walk);
    -- 2.13.0 (guide: "Tremor Totem: essential against Warlocks and Priests to clear fears"):
    -- also to clear a fear already on an ally within its pulse radius
    if not fear_incoming then
        for i = 1, #allies do
            if allies[i].dist <= K.TREMOR_YD then
                local a = H.any_aura(allies[i].unit, K.FEARED_BY, true)
                if a then fear_incoming = a.buff_name .. " on " .. tostring(m(allies[i].unit, "get_name") or "an ally") break end
            end
        end
    end
    if fear_incoming and not totem_up("Tremor Totem", me, t) and drop("Tremor Totem", me, t) then
        H.log("tremor", 2, "Tremor Totem: %s", fear_incoming)
        return true
    end
    local keep_tremor = fear_threat and totem_up("Tremor Totem", me, t)
    -- 2.13.3 (guide: "use Earthbind to slow enemy pursuers"): an enemy within 8 yd of our
    -- flag carrier, the carrier within 15 yd of us
    local fc = ctx.fc
    if fc and fc.dist <= 15 and fc.pos and not totem_up("Earthbind Totem", me, t)
        and not totem_up("Earth Elemental Totem", me, t) and not keep_tremor then
        for i = 1, #enemies do
            local ep = enemies[i].pos
            if ep and math.sqrt((ep.x - fc.pos.x) ^ 2 + (ep.y - fc.pos.y) ^ 2) <= 8 then
                if drop("Earthbind Totem", me, t) then
                    H.log("eb_fc", 3, "Earthbind Totem: a pursuer on the flag carrier")
                    return true
                end
                break
            end
        end
    end
    -- 2.18.0 (user: "Always use earthbind totem when enemy players are within 10 yards of
    -- the player position"): after the interrupt and the emergency self heals,
    -- ahead of every other totem and spell. Not over our own
    -- Earth Elemental (the same slot - drop() refuses it); it replaces a Tremor Totem.
    do
        local en = ctx.enemies or {}
        if not fear_incoming and en[1] and en[1].dist <= K.EARTHBIND_YD and not totem_up("Earthbind Totem", me, t)
            and not totem_up("Earth Elemental Totem", me, t) and drop("Earthbind Totem", me, t) then
            H.log("earthbind", 3, "Earthbind Totem: %s at %.0f yd", tostring(m(en[1].unit, "get_name") or "?"), en[1].dist)
            return true
        end
    end

    -- 2.4.0: within ELEM_YD (5 yd), and the Frost Shock on that enemy next.
    -- 2.13.2: Earthbind holds the earth slot - an Earth Elemental would replace it, so then
    -- the Fire Elemental (fire slot) only
    if enemies[1] and enemies[1].dist <= K.ELEM_YD
        and not totem_up("Earth Elemental Totem", me, t) and not totem_up("Fire Elemental Totem", me, t) then
        -- (2.13.3: and not over a Tremor kept against a fear caster)
        local earth_free = not totem_up("Earthbind Totem", me, t) and not keep_tremor
        if (earth_free and drop("Earth Elemental Totem", me, t)) or drop("Fire Elemental Totem", me, t) then
            return true
        end
    end
    -- 2.36.0 (user's totems.lua): a fear class near and in combat - Tremor up BEFORE the fear,
    -- into an empty earth slot or over an Earthbind with no enemy left within EARTHBIND_YD
    -- (the 2.18.0 Earthbind still wins while one is close; Tremor comes back after)
    if fear_threat and ctx.in_combat and not totem_up("Tremor Totem", me, t) then
        local eh = slot_holder("earth", me, t)
        if (eh == nil or (eh == "Earthbind Totem" and not (enemies[1] and enemies[1].dist <= K.EARTHBIND_YD)))
            and drop("Tremor Totem", me, t) then
            H.log("tremor_pre", 5, "Tremor Totem: a fear class near")
            return true
        end
    end
    -- 2.2.0: Grounding only for a cast aimed at us (it shares the air slot with
    -- Wrath of Air, which is kept up while attacking)
    local cast_at_me = false
    for i = 1, #enemies do
        local e = enemies[i]
        if e.dist <= 30 and K.CASTERS[e.class_id] then
            local ci = H.cast_info(e.unit, me)
            if ci and ci.at_me then cast_at_me = true break end
        end
    end
    -- Grounding only for a spell already in the air. Pre-emptive "has us targeted"
    -- drops replaced Wrath of Air every GCD and starved Chain Lightning.
    local incoming = cast_at_me
    if not incoming and ground_threat then
        incoming = H.cast_info(ground_threat.unit, me) ~= nil
    end
    if incoming and not totem_up("Grounding Totem", me, t)
        and drop("Grounding Totem", me, t) then
        return true
    end


    -- 5b. 2.13.3 WATER (guide: Poison Cleansing "when poison effects are actively threatening
    -- you or your nearby party"; else Mana Spring): poisons first, then mana in combat
    do
        local pz = poisoned(me)
        if not pz then
            for i = 1, #allies do
                if allies[i].dist <= 20 then pz = poisoned(allies[i].unit) if pz then break end end
            end
        end
        -- 2.36.0 (user's totems.lua: "Poison Cleansing if ... a Hunter/Rogue is present"): in
        -- combat, a Rogue / Hunter within E.POISON_CLASS_YD - before the poison lands
        if not pz and ctx.in_combat then
            for i = 1, #enemies do
                local e = enemies[i]
                if (e.class_id == 4 or e.class_id == 3) and e.dist <= E.POISON_CLASS_YD then
                    pz = "a " .. (E.CLASS_NAMES[e.class_id] or "poisoner") .. " near"
                    break
                end
            end
        end
        if pz and not totem_up("Poison Cleansing Totem", me, t) and drop("Poison Cleansing Totem", me, t) then
            H.log("poison_totem", 5, "Poison Cleansing Totem: %s", pz)
            return true
        end
        -- Mana Spring after nukes when mana is actually low (MANA_SPRING_AT).
    end

    -- 6. interrupt (2.13.3): the dangerous cast with the highest consequence - a heal
    -- finishing, CC on us / an ally, a big nuke; nothing else is worth the shared shock
    do
        local ku, ks, kn = interrupt_pick(me, enemies, es_ready, tgt)
        if ku and ks >= 1 and cast("Earth Shock", me, ku, "interrupt " .. tostring(kn)) then return true end
    end

    -- 7. Frost Shock: melee closing in; 2.13.0 (guide: "Earthbind Totem combined with Frost
    -- Shock to keep melee classes at a distance"): also any unslowed melee already on us
    for i = 1, #enemies do
        local e = enemies[i]
        if K.MELEE[e.class_id] and ((e.dist <= 15 and e.closing) or e.dist <= K.MELEE_YD)
            and not H.aura(e.unit, "Frost Shock", true) and not sense.already_slow(e.unit) then
            if cast("Frost Shock", me, e.unit, "snare melee") then return true end
            break
        end
    end

    if not tgt then
        if ctx.in_combat and mana_pct(me) < K.MANA_SPRING_AT and not slot_holder("water", me, t)
            and drop("Mana Spring Totem", me, t) then
            return true
        end
        return false
    end
    local tg = guid(tgt)
    local thp = H.hp(tgt)
    local td = follow.dist(me, tgt) or 99

    -- 7b. 2.13.6 (guide: "Frost Shock if the enemy is escaping"): a runner above 25 %
    if ctx.target_fleeing and thp >= K.FROST_ESCAPE_HP and not H.aura(tgt, "Frost Shock", true)
        and not sense.already_slow(tgt) and cast("Frost Shock", me, tgt, "target escaping") then
        return true
    end

    if opener.guid ~= tg then opener.guid, opener.step, opener.t = tg, 0, t end
    local melee_tgt = E.melee_threat(tgt)
    local burst_now = melee_tgt and opener.fs_t ~= nil and t - opener.fs_t <= K.BURST_WAIT_S + 10

    -- Burst: only a defensive aura on the target holds Elemental Mastery.
    -- A free healer used to delay EM/CL every GCD (session 18-26).
    local window = true
    local held = H.any_aura(tgt, K.DEFENSIVE, false)
    if held then
        window = false
        H.log("burst_wait", 5, "burst held: %s on %s", tostring(held.buff_name),
            tostring(m(tgt, "get_name") or "?"))
    elseif burst_now then
        window = true
    end

    -- 2.2.4: within casting range - BURST first (Fire Elemental Totem, Elemental
    -- Mastery), then Totem of Wrath (fire slot, not while the elemental is up)
    -- and Wrath of Air Totem (air slot, not while Grounding is up)
    -- 2.4.0 (user #10): Elemental Mastery whenever attacking and off cooldown
    if window and ctx.in_reach and sense.burst_ok(tgt, "Elemental Mastery")
        and (H.ready("Chain Lightning", me, tgt) or H.ready("Lightning Bolt", me, tgt))
        and cast("Elemental Mastery", me, nil, "attacking (off cooldown)") then
        return true
    end
    -- 2.50.0 BLOODLUST / HEROISM (user): a long cooldown and a raid-wide buff, so it waits
    -- for the burst window AND for an enemy to be REALLY controlled - lusting into a free
    -- team only lets them pop defensives, kite it out or purge it off. Sated / Exhaustion
    -- means it cannot land again, so it is not even tried.
    if window and ctx.in_reach and not H.aura(me, "Bloodlust") and not H.aura(me, "Heroism")
        and not H.aura(me, "Sated") and not H.aura(me, "Exhaustion") then
        local lust = (H.known("Bloodlust") and "Bloodlust") or (H.known("Heroism") and "Heroism") or nil
        local cc = lust and E._controlled_enemy(tgt, enemies) or nil
        if cc and cast(lust, me, nil, string.format("%s - %s is controlled", lust,
            tostring(m(cc.unit, "get_name") or "an enemy"))) then
            return true
        end
    end
    if ctx.in_reach then
        if window and (#enemies >= 2 or thp <= 50) and td <= 20
            and not slot_holder("fire", me, t) and drop("Fire Elemental Totem", me, t) then
            return true
        end
        -- A nearby Mage / Warlock can justify water-slot resistance while hurt.
        if E._fire_threat(me, enemies) and not totem_up("Fire Resistance Totem", me, t)
            and slot_holder("water", me, t) ~= "Poison Cleansing Totem" and mana_pct(me) >= 30
            and H.known("Fire Resistance Totem")
            and drop("Fire Resistance Totem", me, t) then
            return true
        end
        if not totem_up("Totem of Wrath", me, t) and not totem_up("Fire Elemental Totem", me, t)
            and not slot_holder("fire", me, t) and not H.aura(me, "Totem of Wrath") and drop("Totem of Wrath", me, t) then
            return true
        end
        -- 2.36.0 (user's totems.lua: "Searing Totem if the fire slot is empty"): no Totem of
        -- Wrath known / up - Searing Totem keeps the fire slot working
        if not slot_holder("fire", me, t) and not H.aura(me, "Totem of Wrath") and H.known("Searing Totem")
            and drop("Searing Totem", me, t) then
            return true
        end
        -- 2.27.0: only into an EMPTY air slot (a class totem - Grounding, Windwall - is kept)
        if not totem_up("Wrath of Air Totem", me, t) and not slot_holder("air", me, t)
            and not H.aura(me, "Wrath of Air Totem") and drop("Wrath of Air Totem", me, t) then
            return true
        end
    end

    -- 8. Purge the important buffs - the target, then (2.13.0) any enemy healer in range
    if purge_once(me, tgt, t, K.PURGE) then return true end
    for i = 1, #enemies do
        local e = enemies[i]
        if K.HEALERS[e.class_id] and e.dist <= 30 and e.unit ~= tgt and purge_once(me, e.unit, t, K.PURGE) then return true end
    end

    -- 10. burst opener on a new target (2.13.6: started inside the burst window - up to
    -- BURST_WAIT_S late, so the opener runs BURST_WAIT_S + 10 s from the engagement)
    local saved = shock_saved(me, enemies)
    if opener.step < 3 and t - opener.t < K.BURST_WAIT_S + 10 and not K.moving and (window or opener.step > 0) then
        if opener.step == 0 then
            -- 2.13.0 (guide: "Elemental Mastery + Chain Lightning + Earth Shock, or Nature's
            -- Swiftness + Chain Lightning"): EM when ready, else NS for an instant Chain Lightning
            -- (only above NS_BURST_HP %, so the emergency heal is not spent)
            if H.ready("Elemental Mastery", me) and H.ready("Chain Lightning", me, tgt) then
                if cast("Elemental Mastery", me, nil, "burst opener") then opener.step = 1 return true end
            elseif hp >= K.NS_BURST_HP and ctx.in_reach and H.ready("Chain Lightning", me, tgt)
                and t - em_t >= K.EM_BURST_S and not H.aura(me, "Elemental Mastery")
                and cast("Nature's Swiftness", me, nil, "burst opener (instant Chain Lightning)") then
                ns_for, opener.step = "burst", 1
                return true
            else
                opener.step = 1
            end
        end
        if opener.step == 1 then
            if cast("Chain Lightning", me, tgt, "opener") or cast("Lightning Bolt", me, tgt, "opener") then
                opener.step = 2
                return true
            end
        end
        if opener.step == 2 then
            opener.step = 3
            if not saved then
                if not H.aura(tgt, "Flame Shock", true, true, me) and cast("Flame Shock", me, tgt, "opener") then return true end
            end
        end
    end

    -- 11. on the move: instants (Flame Shock, then Earth Shock). A COMBAT_HOLD
    -- tick must not land here: pvp.lua passes navsm.combat's moving flag, which
    -- is false while holding, so Lightning Bolt / Chain Lightning still go out.
    if K.moving then
        if not saved and not H.aura(tgt, "Flame Shock", true, true, me) and cast("Flame Shock", me, tgt, "on the move") then
            return true
        end
        if not saved and cast("Earth Shock", me, tgt, "on the move") then return true end
        return false
    end

    -- 12. Elemental Mastery right before a nuke
    if window and H.ready("Elemental Mastery", me) and (H.ready("Chain Lightning", me, tgt) or H.ready("Lightning Bolt", me, tgt))
        and cast("Elemental Mastery", me, nil, "before a nuke") then
        return true
    end
    -- 13. Chain Lightning: on cooldown, Elemental Focus (Clearcasting)
    if cast("Chain Lightning", me, tgt, H.aura(me, "Clearcasting") and "Elemental Focus" or "on cooldown") then return true end
    if not saved and not H.aura(tgt, "Flame Shock", true, true, me)
        and cast("Flame Shock", me, tgt, "maintain target DoT") then return true end
    -- Ordinary magic buffs remain purgeable after higher-priority actions.
    if mana_pct(me) > K.PURGE_MANA and purge_once(me, tgt, t, K.PURGE_LOW) then return true end
    if cast("Lightning Bolt", me, tgt, "filler") then return true end
    -- Support totems only when a nuke could not go out.
    if ctx.in_combat then
        local plan = E.totem_plan(me, enemies, ctx.fc)
        if plan then
            for _, slot in ipairs({ "earth", "air", "water", "fire" }) do
                local name = plan[slot]
                if name then
                    local holder = slot_holder(slot, me, t)
                    local keep = holder == name or holder == "Earth Elemental Totem" or holder == "Fire Elemental Totem"
                        or (holder == "Earthbind Totem" and enemies[1] and enemies[1].dist <= K.EARTHBIND_YD)
                        or (holder == "Tremor Totem" and keep_tremor)
                        or (holder == "Poison Cleansing Totem" and poisoned(me) ~= nil)
                        or (holder == "Grounding Totem" and cast_at_me)
                    if not keep and H.known(name) and drop(name, me, t) then
                        H.log("class_totem_" .. name, 5, "%s: nearby enemy pressure", name)
                        return true
                    end
                end
            end
        end
        if mana_pct(me) < K.MANA_SPRING_AT and not slot_holder("water", me, t)
            and drop("Mana Spring Totem", me, t) then
            return true
        end
    end
    return false
end

--- Before a long walk: Totemic Recall when a totem of ours is still up.
function E.before_travel(me, t)
    for name, d in pairs(totems) do
        if t - d.t <= d.life then
            if H.cast("Totemic Recall", me, nil, "refund totems before moving on") then
                totems = {}
                return true
            end
            return false
        end
    end
    return false
end

--- 2.3.6: the shield, also while walking / following (the full rotation only
--- runs while standing or fighting). Lightning Shield is instant.
function E.upkeep(me)
    if H.casting(me) then return false end
    local shield = shield_pick(me)
    return not H.aura(me, shield) and cast(shield, me, nil, "keep up") or false
end

function E.reset()
    K.moving = false
    K.live, K.switch = { t = -1e9, slots = {} }, {}
    totems, opener, ns_for = {}, { guid = nil, step = 0, t = 0 }, nil
    purged, purge_t, em_t = {}, -1e9, -1e9
end

E.drop_totem = drop
--- 3.15.0: where our totem `name` was dropped ({ x, y }), while it still stands, else nil
--- (Enhancement's Fire Nova counts the enemies around its fire totem).
function E.totem_spot(name, me, t)
    if not totem_up(name, me, t) then return nil end
    local d = totems[name]
    return d and { x = d.x, y = d.y } or nil
end
E.totem_alive = totem_up
E.CLASS = K.CLASS
-- Spells this rotation can request; the UI intersects this with learned spells.
E.spells = {
    ["Purge"] = true,
    ["Earthbind Totem"] = true,
    ["Tremor Totem"] = true,
    ["Grounding Totem"] = true,
    ["Poison Cleansing Totem"] = true,
    ["Mana Spring Totem"] = true,
    ["Stoneskin Totem"] = true,
    ["Windwall Totem"] = true,
    ["Frost Resistance Totem"] = true,
    ["Fire Resistance Totem"] = true,
    ["Earth Elemental Totem"] = true,
    ["Fire Elemental Totem"] = true,
    ["Totem of Wrath"] = true,
    ["Searing Totem"] = true,
    ["Wrath of Air Totem"] = true,
    ["Totemic Recall"] = true,
    ["Lightning Shield"] = true,
    ["Water Shield"] = true,
    ["Lesser Healing Wave"] = true,
    ["Healing Wave"] = true,
    ["Chain Heal"] = true,
    ["Nature's Swiftness"] = true,
    ["Elemental Mastery"] = true,
    ["Heroism"] = true,
    ["Bloodlust"] = true,
    ["Earth Shock"] = true,
    ["Frost Shock"] = true,
    ["Flame Shock"] = true,
    ["Chain Lightning"] = true,
    ["Lightning Bolt"] = true,
}

return E
