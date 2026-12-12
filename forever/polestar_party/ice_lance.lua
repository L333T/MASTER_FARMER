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

IL.FREEZE_IDS = { 12494, 122, 865, 6131, 10230 }
IL.FOF_ID = 400669
IL.FOF_NAME = "Fingers of Frost"
IL.RANGE = 30
IL.EXPIRING_S = 3
IL.MELEE_YD = 8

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

--- The decision: true only when the rotation should cast Ice Lance now.
function IL.should_cast(c)
    local why, stacks, left = IL.eligible(c)
    if not why then return false end
    if why == "fof" and stacks >= 2 and (left == nil or left >= IL.EXPIRING_S) and frostbolt_now(c) then
        return false          -- rule 5: plenty of charge left - Frostbolt first, Ice Lance after it lands
    end
    return true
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
    return IL.should_cast(c)
end

return IL
