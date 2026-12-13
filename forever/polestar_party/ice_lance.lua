-- ============================================================================
-- Master Farmer - Polestar Questing
-- ice_lance.lua - when the Frost Mage casts Ice Lance (0.1.49)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Folder: Polestar_Questing
-- ============================================================================
-- 0.1.49 (user 2026-12-08, Frost Mage Ice Lance rules). data/class_spells.lua's "Ice Lance" (role proc) and
-- "Frost Nova" (role control) entries ask this module; smart.lua's rotation casts through its own helpers (the
-- spellbook's highest learned rank, spellcheck / izi castability, the queue). IL.should_cast(c) is true only when
-- the rotation should cast Ice Lance NOW:
--   1. Frost Mage, "Ice Lance" ticked in the Spells tab, a rank known (the spellbook always casts the highest one).
--      Forever's Ice Lance rank 1 (1312002) is a Frost talent and ranks 2-6 need it, so knowing Ice Lance is the
--      Frost check: unit:get_specialization_id's Mage index is not in the selected stubs (docs/API_REQUESTS.md).
--   2. A living hostile target within 30 yd; the learned rank's cooldown read from the client
--      (core.spell_book.get_spell_cooldown through smart's c.cd_left: a cooldown another spell started counts).
--   3. Shatter: the target carries a freeze (Frostbite 12494, Frost Nova 122 / 865 / 6131 / 10230), or the player
--      has Fingers of Frost (400669; also matched by name - Wowhead Forever lists 400669 and 400670 under that name).
--   4. Never while a cast or channel is in progress (Frostbolt is let finish): false now, and the next rotation tick
--      after the cast ends re-reads target, range, cooldown and auras - eligible then, it is cast at once.
--   5. Fingers of Frost alone (target not frozen) with 2+ stacks and 3+ s left: Ice Lance stays eligible but a
--      castable Frostbolt goes first (both spells use the charges); 1 stack or under 3 s left: Ice Lance first.
--   6. Group or dungeon: with Fingers of Frost up and Ice Lance castable now, Frost Nova waits (IL.nova_waits) -
--      unless the mage is kiting a melee enemy (walking back / Blink, or moving with an enemy within 8 yd).
-- All ids checked 2026-12-08 against nether.wowhead.com/forever tooltips (Forever 1.60.1).
-- ============================================================================

local IL = {}

-- 0.1.99 / PP 0.2.82: + Forever's Frost Nova 1220855 / 1310354 (user 2026-12-13)
IL.FREEZE_IDS = { 12494, 122, 865, 6131, 10230, 1220855, 1310354 }
IL.FOF_ID = 400669
IL.FOF_NAME = "Fingers of Frost"
IL.RANGE = 30
IL.EXPIRING_S = 3
IL.MELEE_YD = 8
-- 0.1.98 / PP 0.2.81 (user 2026-12-13, Frost single target): 2 Fingers of Frost stacks -> Frostbolt (rule 5); 1 stack or a
-- frozen target -> Frostbolt, and Ice Lance pressed at TAIL_PCT (80 %) or later of the Frostbolt cast bar with at most
-- TAIL_MS left (the client's own spell queue takes it), so both spells hit as if the target were frozen (IL.tail).
-- Frostbolt goes first only when it can start now and the freeze / charge outlasts its cast (FROSTBOLT_CAST + 0.5 s);
-- otherwise (moving, Frostbolt on cooldown, the window too short) Ice Lance is cast at once, as before.
IL.FROSTBOLT_CAST = 3.0
IL.TAIL_PCT = 0.8
IL.TAIL_MS = 450
IL._tail = nil            -- { cast_id, first_rem, sent }

local function safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function call(u, name, ...)
    if not u then return nil end
    local f = u[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, u, ...)
    if ok then return v end
    return nil
end

--- Fingers of Frost on the player: stacks (0 when absent) and seconds left (nil when the client gives no expiry).
--- game_object:get_buffs() -> buff { buff_name, buff_id, count, expire_time } with expire_time in core.game_time()
--- milliseconds (live stub core.lua: "the core.game_time() milliseconds that game_object:get_buffs() uses").
function IL.fof(player)
    -- 0.1.61 (R9): aura rows through auras.buff_rows / debuff_rows (the IZI buff_manager cache)
    local oka, AU = pcall(require, "auras")
    local list = (oka and type(AU) == "table" and type(AU.buff_rows) == "function") and AU.buff_rows(player) or nil
    if type(list) ~= "table" then return 0, nil end
    for i = 1, #list do
        local b = list[i]
        if type(b) == "table" and (b.buff_id == IL.FOF_ID or b.buff_name == IL.FOF_NAME) then
            local n = tonumber(b.count) or 0
            if n < 1 then n = 1 end
            local left = nil
            local now_ms = safe(function() return core.game_time() end)
            if type(b.expire_time) == "number" and b.expire_time > 0 and type(now_ms) == "number" then
                left = (b.expire_time - now_ms) / 1000
                if left < 0 then left = 0 end
            end
            return n, left
        end
    end
    return 0, nil
end

--- A cast or channel in progress on the player.
function IL.busy(player)
    return call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true
end

--- The target is alive, hostile to the player and within 30 yd.
function IL.target_ok(c, player, target)
    if not player or not target then return false end
    if call(target, "is_valid") ~= true then return false end
    if call(target, "is_dead") == true then return false end
    if call(player, "can_attack", target) ~= true and call(target, "is_enemy_with", player) ~= true then return false end
    return (tonumber(c.dist()) or 99) <= IL.RANGE
end

function IL.in_use(c)
    return c.known("Ice Lance") and c.ticked("Ice Lance", true)
end

local function frozen(c)
    return c.tdebuff_any(IL.FREEZE_IDS) == true
end

--- Frostbolt can be started now (ticked, known, off cooldown, standing still).
local function frostbolt_now(c)
    return c.known("Frostbolt") and c.ticked("Frostbolt", true) and c.cd_left("Frostbolt") == 0 and not c.moving()
end

--- Ice Lance may be cast (rules 1-4), and whether the shatter came from a freeze; nil when not eligible.
function IL.eligible(c)
    if not IL.in_use(c) then return nil end
    local player, target = c.player(), c.target()
    if IL.busy(player) then return nil end
    if not IL.target_ok(c, player, target) then return nil end
    if c.cd_left("Ice Lance") > 0 then return nil end
    if frozen(c) then return "frozen" end
    local stacks, left = IL.fof(player)
    if stacks > 0 then return "fof", stacks, left end
    return nil
end

--- Does the shatter window outlast a Frostbolt cast?
local function window_lasts(c, why, left)
    local need = IL.FROSTBOLT_CAST + 0.5
    if why == "fof" then return left == nil or left >= need end
    local oka, auras = pcall(require, "auras")
    if not oka or type(auras) ~= "table" or type(auras.debuff_expiring) ~= "function" then return false end
    local ok, exp = pcall(auras.debuff_expiring, c.target(), IL.FREEZE_IDS, need)
    return ok and exp == false
end

--- The decision: true only when the rotation should cast Ice Lance now.
function IL.should_cast(c)
    local why, stacks, left = IL.eligible(c)
    if not why then return false end
    if why == "fof" and stacks >= 2 and (left == nil or left >= IL.EXPIRING_S) and frostbolt_now(c) then
        return false          -- rule 5: plenty of charge left - Frostbolt first, Ice Lance after it lands
    end
    -- 0.2.81: 1 charge or a frozen target - Frostbolt now, Ice Lance at the end of its cast (IL.tail)
    if frostbolt_now(c) and window_lasts(c, why, left) then return false end
    return true
end

local function frostbolt_ids()
    local sb = package.loaded["spellbook"]
    local fam = type(sb) == "table" and type(sb.family) == "function" and safe(sb.family, "Frostbolt") or nil
    local out = {}
    if type(fam) == "table" then
        if type(fam.ranks) == "table" then for _, id in ipairs(fam.ranks) do out[id] = true end end
        if fam.id then out[fam.id] = true end
    end
    return out
end

--- Called every update while the player casts: during a Frostbolt at TAIL_PCT+ with TAIL_MS or less left, on a frozen /
--- Fingers of Frost target, send Ice Lance once (spellcheck.core_cast with skip_casting). True when it was sent.
local function family_ids(name)
    local sb = package.loaded["spellbook"]
    local fam = type(sb) == "table" and type(sb.family) == "function" and safe(sb.family, name) or nil
    local out = {}
    if type(fam) == "table" then
        if type(fam.ranks) == "table" then for _, id in ipairs(fam.ranks) do out[id] = true end end
        if fam.id then out[fam.id] = true end
    end
    return out
end

--- 0.1.99 / PP 0.2.82 (user 2026-12-13): "If Fingers of Frost procs mid-channel, cancel Arcane Missiles so you don't waste
--- freeze charges." An Arcane Missiles channel with a Fingers of Frost charge up: Ice Lance (ticked, known, target in reach)
--- is cast over the channel (skip_casting) - the instant spell ends the channel and spends the charge. Once per channel.
function IL.missiles_break(player, cast_id)
    local st = IL._am
    if st and st.cast_id == cast_id and st.done then return false end
    if not family_ids("Arcane Missiles")[cast_id] then return false end
    if IL.fof(player) < 1 then return false end
    local ok_sm, smart = pcall(require, "smart")
    if not (ok_sm and type(smart) == "table" and type(smart.is_enabled) == "function" and smart.is_enabled("Ice Lance", true)) then
        return false
    end
    local sb = package.loaded["spellbook"]
    local id = type(sb) == "table" and type(sb.best_id) == "function" and safe(sb.best_id, "ice_lance") or nil
    if not id then return false end
    local target = call(player, "get_target")
    if not target or call(target, "is_valid") ~= true or call(target, "is_dead") == true then return false end
    if (tonumber(call(player, "distance_to", target)) or 99) > IL.RANGE then return false end
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_cast) ~= "function" then return false end
    IL._am = { cast_id = cast_id, done = true }
    local sent = spellcheck.core_cast(id, target, { skip_casting = true }) == true
    local okE, el = pcall(require, "errorlog")
    if okE and type(el) == "table" and type(el.trail) == "function" then
        pcall(el.trail, "act", "shatter: Fingers of Frost during Arcane Missiles - Ice Lance %s", sent and "sent" or "refused")
    end
    return sent
end

function IL.tail(player)
    if not player or not IL.busy(player) then IL._tail = nil IL._am = nil return false end
    local cast_id = tonumber(call(player, "get_active_cast_or_channel_id")) or 0
    local rem = tonumber(call(player, "get_channeling_or_casting_remaining_ms")) or 0
    if cast_id <= 0 or rem <= 0 then return false end
    if IL.missiles_break(player, cast_id) then return true end
    local st = IL._tail
    if not st or st.cast_id ~= cast_id or rem > (st.last_rem or 0) + 50 then
        st = { cast_id = cast_id, first_rem = rem, sent = false }
        IL._tail = st
    end
    st.last_rem = rem
    if st.sent or not frostbolt_ids()[cast_id] then return false end
    local done = 1 - rem / math.max(st.first_rem, 1)
    if done < IL.TAIL_PCT or rem > IL.TAIL_MS then return false end
    local ok_sm, smart = pcall(require, "smart")
    if not (ok_sm and type(smart) == "table" and type(smart.is_enabled) == "function" and smart.is_enabled("Ice Lance", true)) then
        return false
    end
    local sb = package.loaded["spellbook"]
    local id = type(sb) == "table" and type(sb.best_id) == "function" and safe(sb.best_id, "ice_lance") or nil
    if not id then return false end
    local target = call(player, "get_target")
    if not target or call(target, "is_valid") ~= true or call(target, "is_dead") == true then return false end
    local d = tonumber(call(player, "distance_to", target)) or 99
    if d > IL.RANGE then return false end
    local oka, auras = pcall(require, "auras")
    local frozen_now = oka and type(auras) == "table" and type(auras.debuff_up) == "function"
        and auras.debuff_up(target, IL.FREEZE_IDS) == true
    if not frozen_now and IL.fof(player) < 1 then return false end
    local ok_s, spellcheck = pcall(require, "spellcheck")
    if not ok_s or type(spellcheck) ~= "table" or type(spellcheck.core_cast) ~= "function" then return false end
    st.sent = true                        -- one try per cast, sent or refused
    local sent = spellcheck.core_cast(id, target, { skip_casting = true }) == true
    local okE, el = pcall(require, "errorlog")
    if okE and type(el) == "table" and type(el.trail) == "function" then
        pcall(el.trail, "act", "shatter: Ice Lance %s at %.0f%% of Frostbolt (%d ms left, %s)", sent and "sent" or "refused",
            done * 100, rem, frozen_now and "frozen" or "Fingers of Frost")
    end
    return sent
end

--- The mage is walking away from a melee enemy (Frost Nova walk-back / Blink, or moving with one within 8 yd).
function IL.kiting_melee(c)
    local lk = package.loaded["movement/locks"]
    if type(lk) == "table" and type(lk.backpedaling) == "function" and safe(lk.backpedaling) == true then return true end
    return c.moving() and c.near(IL.MELEE_YD) >= 1
end

--- In a party (core.object_manager.get_party_members: the roster without the local player) or a dungeon
--- (combat.in_instance: core.get_instance_type() is not the open world).
function IL.grouped(c)
    local cb = package.loaded["combat"]
    if type(cb) == "table" and type(cb.in_instance) == "function" and safe(cb.in_instance) == true then return true end
    local mates = safe(function() return core.object_manager.get_party_members() end)
    return type(mates) == "table" and #mates > 0
end

--- Rule 6: Frost Nova waits while a Fingers of Frost charge can go into Ice Lance now (group / dungeon, not kiting).
function IL.nova_waits(c)
    if not IL.grouped(c) or IL.kiting_melee(c) then return false end
    local stacks = IL.fof(c.player())
    if stacks < 1 then return false end
    -- 0.2.81: the charge goes into Frostbolt + Ice Lance (IL.tail) or Ice Lance now - either way it is in use
    return IL.eligible(c) ~= nil
end

return IL
