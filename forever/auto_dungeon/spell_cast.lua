-- Auto Dungeon submits one rotation decision at priority 1. Only a successful
-- queue call counts as a submission. The host returns nil even on success.
local M = {}
local mage = require("mage_cast")
local loaded, queue = pcall(require, "common/modules/spell_queue")
if not loaded or type(queue) ~= "table" then queue = nil end
local reported = {}
local function checked(fn, ...)
    local ok, value, meta = pcall(fn, ...)
    if ok then return value, meta end
    local message = tostring(value)
    if not reported[message] then
        reported[message] = true
        if core and core.log_error then pcall(core.log_error, "[Auto Dungeon spell queue] " .. message) end
    end
    return nil
end

local GAP = 0.25
local normal_at, fast_at, fast_spell = -math.huge, -math.huge, nil
local wand_guid, wand_target, ground_id, ground_point
function M.reset_wand() wand_guid, wand_target = nil, nil end
function M.reset_combat()
    M.reset_wand()
    mage.reset()
end
local function ready(fast, now)
    if not fast then return now - normal_at >= GAP end
    if fast_spell then
        if checked(queue.is_in_fast_queue, queue, fast_spell) ~= false then return false end
    end
    -- Item entries have no fast-queue inspection API. Space item submissions,
    -- and repeat requests for a just-sent spell, by the normal retry interval.
    return now > fast_at
end

local function valid(unit)
    return unit and checked(unit.is_valid, unit) == true
end

local function local_player()
    local me = core.object_manager and checked(core.object_manager.get_local_player)
    if me then return me end
    local izi = package.loaded["common/izi_sdk"]
    return izi and izi.me and checked(izi.me)
end

-- 0.33.0: a Priest uses the wand as its damage action while this is on (set from the Settings tab box)
M.priest_wand = false
function M.wand_mana(me)
    if not valid(me) then return false end
    local class = checked(me.get_class, me)
    if class ~= 5 and class ~= 8 then return false end
    if class == 5 and M.priest_wand == true then return true end
    -- 0.67.0 (audit R11): close to pulling the target off the tank (main.lua encounter.threat_throttle) - the wand
    -- (little threat) instead of spells until the tank's lead is back
    if M.threat_wand == true then return true end
    local mana, max = checked(me.get_power, me, 0), checked(me.get_max_power, me, 0)
    return type(mana) == "number" and mana >= 0 and type(max) == "number" and max > 0 and mana * 100 <= max * 5
end

-- Wand auto-attack through common/utility/auto_attack_helper (live stub: ATTACK_TYPE.WAND = 5019,
-- start_attack / stop_attack / is_auto_attacking, colon calls). nil = the helper is unavailable.
local function attack_helper()
    local ok, helper = pcall(require, "common/utility/auto_attack_helper")
    if ok and type(helper) == "table" and type(helper.start_attack) == "function"
        and type(helper.ATTACK_TYPE) == "table" and helper.ATTACK_TYPE.WAND then return helper end
    return nil
end

--- true / false: the client says the player is auto attacking; nil: it cannot say.
function M.wand_attacking(me)
    local helper = attack_helper()
    if not helper or not valid(me) or type(helper.is_auto_attacking) ~= "function" then return nil end
    local on = checked(helper.is_auto_attacking, helper, me)
    if on == nil then return nil end
    return on == true
end

--- The wand is firing at this target. A remembered target is dropped as soon as the client
--- reports no auto attack any more (a cast or stun interrupted it), so the wand is started again.
function M.wand_active(target)
    if not (wand_guid and valid(target) and checked(target.get_guid, target) == wand_guid) then return false end
    if M.wand_attacking(local_player()) == false then wand_guid, wand_target = nil, nil return false end
    return true
end

--- Starts the wand on target (auto_attack:start_attack(target, WAND)). True when the client accepted it.
function M.wand_start(me, target)
    local helper = attack_helper()
    if not helper or not valid(me) or not valid(target) then return false end
    local guid = checked(target.get_guid, target)
    if not guid then return false end
    if checked(helper.start_attack, helper, target, helper.ATTACK_TYPE.WAND) ~= true then return false end
    wand_guid, wand_target = guid, target
    return true
end

--- Stops a wand this module started (auto_attack:stop_attack(target, WAND)). True when one was stopped.
function M.wand_stop()
    local target, helper = wand_target, attack_helper()
    wand_guid, wand_target = nil, nil
    if not target or not helper or not valid(target) then return false end
    return checked(helper.stop_attack, helper, target, helper.ATTACK_TYPE.WAND) == true
end

-- Forever ranged inventory slot, weapon class and Wand subclass.
function M.wand_equipped()
    if not core.inventory or not core.quests then return false end
    local link = checked(core.inventory.get_inventory_item_link, 18)
    if type(link) ~= "string" or link == "" then return false end
    local info = checked(core.quests.get_item_info, link)
    return type(info) == "table" and info.class_id == 2 and info.subclass_id == 19
end

local function same_point(a, b)
    return a and b and a.x == b.x and a.y == b.y and a.z == b.z
end

local function already_queued(id, target, point)
    local entries = checked(queue.get_queue_snapshot, queue)
    if type(entries) ~= "table" then return true end
    local guid = target and checked(target.get_guid, target)
    for _, entry in pairs(entries) do
        if entry.spell_id == id and entry.priority == 1 then
            if point and id == ground_id and same_point(entry.position, ground_point) then return true end
            if point and same_point(entry.position, point) then return true end
            if guid and valid(entry.target) and checked(entry.target.get_guid, entry.target) == guid then return true end
        end
    end
    return false
end

-- 0.62.0 (user: "Blizzard, Arcane Missiles sometimes the player faces the opposite direction of the enemy targets
-- when casting"; log 18:31:49 "Area attack" -> "Moving for line of sight" 0.08 s later -> "Casting"): facing is
-- checked when a spell is QUEUED, but the queue sends it a moment later - meanwhile a follow / sight walk started
-- and turned us. A stationary spell (not usable while moving) queued here is settling until the client shows the
-- cast or channel, at most SETTLE_S: the caller starts no walk meanwhile (M.settling).
M.SETTLE_S = 1.0
local settle = nil
function M.settling(me, now)
    if not settle then return false end
    now = now or checked(core.time)
    if type(now) ~= "number" or now >= settle.until_at or now < settle.at then settle = nil return false end
    if valid(me) and (checked(me.is_casting_spell, me) == true or checked(me.is_channelling_spell, me) == true) then
        settle = nil
        return false
    end
    return true
end

local function submit(id, fast, item, target, point, message, mobile)
    local now = checked(core.time)
    if type(now) ~= "number" or not ready(fast, now) then return false end
    if fast and (not fast_spell or fast_spell == id) and now - fast_at < GAP then return false end
    if not fast and not item and already_queued(id, target, point) then return false end
    -- Keep exceptions separate from the host's documented nil return.
    local sent = checked(function()
        if item then
            if fast then queue:queue_item_self_fast(id, 1, message)
            else queue:queue_item_self(id, 1, message) end
        elseif point then
            if fast then queue:queue_spell_position_fast(id, point, 1, message, mobile)
            else queue:queue_spell_position(id, point, 1, message, mobile) end
        else
            if fast then queue:queue_spell_target_fast(id, target, 1, message, mobile)
            else queue:queue_spell_target(id, target, 1, message, mobile) end
        end
        return true
    end)
    if not sent then return false end
    if fast then
        fast_at = now
        fast_spell = not item and id or nil
    else
        normal_at = now
        if point then ground_id, ground_point = id, point end
    end
    if not item then wand_guid = nil end
    if not item and mobile ~= true then settle = { at = now, until_at = now + M.SETTLE_S, id = id } end   -- 0.62.0
    return true
end

local helper
local function spell_helper()
    if not helper then helper = checked(require, "common/utility/spell_helper") end
    return helper
end

-- Check the shared helper before a stationary spell asks AXIOM to stop.
function M.target_ready(me, target, id, skip_facing)
    if not queue then return true end
    if not valid(me) or not valid(target) then return false end
    local h = spell_helper()
    local guid = checked(me.get_guid, me)
    local self = guid ~= nil and guid == checked(target.get_guid, target)
    return h and checked(h.is_spell_castable, h, id, me, target, self or skip_facing == true, self) == true, self
end

local face_point
function M.set_facing(check_point)
    face_point = check_point
end

function M.facing_ready(me, spell, id, target)
    if not face_point then return true end
    if not valid(me) or not valid(target) then return false end
    if checked(me.can_attack, me, target) ~= true then return true end
    if not M.target_ready(me, target, id, true)
        or checked(spell.is_castable_to_unit, spell, target, { skip_moving = true, skip_facing = true }) ~= true then return false end
    return face_point(me, checked(target.get_position, target), checked(target.get_guid, target)) == true
end

-- The movement probe in the caller may skip moving/facing/casting. Run the
-- actual cast gates after its handoff, with the resolved target and rank.
local function send_target(spell, id, target, message)
    if not spell or not target then return false end
    -- Shoot toggles wand auto-repeat. The dispatcher can drain the queue on
    -- every frame while the wand is still firing at the same unit.
    local wand
    if id == 5019 then
        local me = local_player()
        if not valid(me) then return false end
        local class = checked(me.get_class, me)
        if (class == 5 or class == 8) and (not M.wand_mana(me) or not M.wand_equipped()) then return false end
        wand = valid(target) and checked(target.get_guid, target)
        if not wand then return false end
    end
    if wand and wand == wand_guid and M.wand_attacking(local_player()) ~= false then return false end
    if not queue then
        if wand and checked(spell.is_castable_to_unit, spell, target, {}) == true
            and M.wand_start(local_player(), target) then return true end
        local sent, meta = checked(spell.cast_safe, spell, target, message)
        if sent then wand_guid = wand end
        return sent == true, type(meta) == "table" and meta.reason or nil
    end
    local me = checked(core.object_manager.get_local_player)
    local allowed, self = M.target_ready(me, target, id)
    if not allowed then return false end
    if checked(me.is_channelling_spell, me) == true or checked(me.is_casting_spell, me) == true then return false end
    local mobile = checked(spell.is_usable_while_moving, spell) == true
    local castable, reason = checked(spell.is_castable_to_unit, spell, target, { skip_moving = mobile, skip_facing = self })
    if castable ~= true then return false, reason end
    -- the wand starts through the auto attack helper, not through the spell queue
    if wand and M.wand_start(me, target) then return true end
    local sent = submit(id, checked(spell.skips_gcd, spell) == true, false, target, nil, message, mobile)
    if sent then wand_guid = wand end
    return sent
end

-- 0.65.0 (user: "Arcane Missiles player facing away from enemy target when casting"): during a channel
-- get_active_spell_target can answer nothing, so the casting branch had no enemy to keep facing and a mob
-- that moved round us was channelled at with our back to it. The enemy a stationary spell was SENT at is
-- remembered; while that spell (same id, or an unreadable id) is still being cast or channelled it is the
-- unit to keep facing.
M.CHANNEL_TARGET_S = 12
local last_sent = nil
local function call(obj, name)
    local fn = obj and obj[name]
    if type(fn) ~= "function" then return nil end
    return checked(fn, obj)
end
function M.note_sent(id, target, now)
    local guid = valid(target) and call(target, "get_guid")
    if not guid or type(now) ~= "number" then last_sent = nil return end
    last_sent = { id = id, unit = target, guid = guid, at = now }
end
function M.channel_target(me, now)
    if not last_sent or not valid(me) then return nil end
    if type(now) ~= "number" then return nil end
    if now < last_sent.at or now - last_sent.at > M.CHANNEL_TARGET_S then return nil end
    local active
    if call(me, "is_channelling_spell") == true then
        active = call(me, "get_active_channel_spell_id")
    elseif call(me, "is_casting_spell") == true then
        active = call(me, "get_active_spell_id")
    else
        return nil
    end
    if type(active) == "number" and active > 0 and active ~= last_sent.id then return nil end
    local u = last_sent.unit
    if not valid(u) or call(u, "get_guid") ~= last_sent.guid or call(u, "is_dead") == true then return nil end
    return u
end

local function normal_queue_empty()
    if not queue then return true end
    local entries = checked(queue.get_queue_snapshot, queue)
    return type(entries) == "table" and next(entries) == nil
end

local function send_presence(me, consumer, id, target)
    if M.wand_mana(me) or not M.target_ready(me, target, id)
        or consumer:is_castable_to_unit(target, {}) ~= true then return false end
    local presence = require("common/izi_sdk").spell(12043)
    if not presence or presence:is_learned() ~= true or presence:cooldown_up() ~= true or not normal_queue_empty()
        or presence:is_castable_to_unit(me, { skip_facing = true }) ~= true then return false end
    return send_target(presence, 12043, me, "Presence of Mind")
end

function M.target(spell, id, target, message)
    if not spell or not target then return false end
    local me
    if face_point or mage.applies(id) then
        me = local_player()
        if not M.facing_ready(me, spell, id, target) then return false end
    end
    if mage.applies(id) then
        local ok, reason = checked(mage.before, me, spell, id, target, send_presence)
        if ok ~= true then return false, reason end
    end
    -- The dispatcher cannot revalidate a self cone when it finally drains.
    -- Submit this instant directly after checking the current hostile footprint.
    if mage.is_cone(id) then
        local now = checked(core.time)
        if type(now) ~= "number" or not ready(false, now) or not normal_queue_empty()
            or checked(spell.is_learned, spell) ~= true or checked(spell.cooldown_up, spell) ~= true
            or checked(me.is_casting_spell, me) ~= false or checked(me.is_channelling_spell, me) ~= false
            or not M.target_ready(me, me, id) or checked(spell.is_castable_to_unit, spell, me, {}) ~= true
            or checked(mage.cone_hits, me, id, spell_helper()) ~= true then return false end
        if checked(core.input.cast_target_spell, id, me) ~= true then return false end
        normal_at, wand_guid = now, nil
        return true
    end
    local sent, reason = send_target(spell, id, target, message)
    if sent then
        mage.sent(id)
        local clock = core and core.time
        M.note_sent(id, target, type(clock) == "function" and checked(clock) or nil)   -- 0.65.0: the enemy to keep facing through the channel
    end
    return sent, reason
end

-- 0.79.0 (Polestar Party shatter rules, mage_rotation.tail): an instant sent OVER the Mage's own cast or channel - Ice
-- Lance at the end of a Frostbolt cast (the client queues it) or over an Arcane Missiles channel once Fingers of Frost is
-- up (the instant ends the channel). Not through the queue: the queue never sends while casting.
function M.over_cast(spell, id, target, message)
    if not spell or not valid(target) then return false end
    local me = local_player()
    if not valid(me) then return false end
    if checked(spell.is_learned, spell) ~= true or checked(spell.cooldown_up, spell) ~= true then return false end
    if checked(spell.is_castable_to_unit, spell, target,
        { skip_casting = true, skip_channeling = true, skip_moving = true }) ~= true then return false end
    if checked(core.input.cast_target_spell, id, target) ~= true then return false end
    normal_at, wand_guid = checked(core.time) or normal_at, nil
    return true
end

function M.position(spell, id, center, opts, message, target)
    if mage.reserved() then return false end
    -- Both rotation paths already selected a world point. Validate that exact
    -- point with IZI's current position and LOS checks before sending it.
    local fixed = {use_prediction = false, check_los = true, cache_time_override = 0}
    if opts then fixed.aoe_radius, fixed.min_hits = opts.aoe_radius, opts.min_hits end
    if not queue then
        local castable, reason = checked(spell.is_castable_to_position, spell, target, center, fixed)
        if castable ~= true then return false, {reason = reason} end
        if face_point and not face_point(local_player(), center) then return false end
        local sent, meta = checked(spell.cast_position, spell, center, message, fixed)
        if sent then wand_guid = nil end
        return sent, meta
    end
    local me = checked(core.object_manager.get_local_player)
    if not valid(me) or not center then return false end
    if checked(me.is_channelling_spell, me) == true or checked(me.is_casting_spell, me) == true then return false end
    target = target or me
    if not valid(target) then return false end
    local h = spell_helper()
    local castable, reason = checked(spell.is_castable_to_position, spell, target, center, fixed)
    if castable ~= true then return false, {reason = reason} end
    if not h or checked(h.is_spell_castable_position, h, id, me, target, center, true, false) ~= true then return false end
    if face_point and not face_point(me, center) then return false end
    return submit(id, checked(spell.skips_gcd, spell) == true, false, nil, center, message,
        checked(spell.is_usable_while_moving, spell) == true)
end

-- Emergency health items can bypass the GCD. Unknown equipment, flasks and
-- food use the normal queue. Equipped items need not have a stack in a bag.
function M.item(item, message, opts)
    if not item then return false end
    if not queue then return checked(item.use_self_safe, item, message, opts) == true end
    local me = checked(core.object_manager.get_local_player)
    if not valid(me) or checked(item.is_usable, item) ~= true or checked(item.cooldown_up, item) ~= true then return false end
    if (checked(item.count, item) or 0) <= 0 and checked(item.equipped, item) ~= true then return false end
    if checked(me.is_casting_spell, me) ~= false or checked(me.is_channelling_spell, me) ~= false
        or checked(me.is_mounted, me) ~= false then return false end
    opts = opts or {}
    if not opts.skip_moving and checked(me.is_moving, me) ~= false then return false end
    local id = checked(item.id, item)
    return type(id) == "number" and id > 0 and submit(id, opts.skip_gcd == true, true, nil, nil, message)
end

function M.bind_engine(checks, navigation, izi)
    local function cast(spell, target, point, opts)
        local id = checks.id_of(spell)
        local me = checked(izi.me)
        if not id or not valid(me) then return false end
        if type(spell) == "number" then spell = checked(izi.spell, id) end
        target = target or me
        if not spell or not valid(target) then return false end
        local allowed, why = checks.core_castable(id, target, opts)
        if not allowed then return false, { reason = why } end
        if checked(spell.is_usable_while_moving, spell) ~= true and navigation.movement_pending() then
            return false, { reason = "moving" }
        end
        local message = checked(spell.name, spell) or "Auto Dungeon rotation"
        if point then return M.position(spell, id, point, opts, message, checked(me.get_target, me) or me) end
        local sent, reason = M.target(spell, id, target, message)
        return sent, reason and { reason = reason } or nil
    end
    checks.core_cast = function(spell, target, opts) return cast(spell, target, nil, opts) end
    checks.core_cast_position = function(spell, point, opts) return cast(spell, nil, point, opts) end
    checks.use_item = function(id, opts)
        return M.item(checked(izi.item, id), "Auto Dungeon rest", opts)
    end
end

return M
