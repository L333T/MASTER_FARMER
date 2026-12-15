-- ============================================================================
-- Master Farmer - Polestar Questing
-- counterspell.lua - the Mage's Counterspell (0.1.50)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Folder: Polestar_Questing
-- ============================================================================
-- 0.1.50 (user 2026-12-08, Counterspell refactor). Every Mage spec, any visible hostile caster - not only the
-- selected target - casting or channeling an interruptible spell. smart.combat_reaction calls CS.tick first on
-- each combat update (before the casting guard, so ahead of starting the next damage spell); the generic interrupt
-- paths (smart.IRQ.bucket, COND.interrupt, pack_interrupt) leave Counterspell to this module.
--
--   1. READY: a valid local Mage, "Counterspell" ticked in the Spells tab, the rotation's own spell object
--      (rotations/mage.counterspell) :is_learned() and :cooldown_up().
--   2. CASTERS: targeting._all_enemy_units (the product's nearby-enemy query) plus the target. Each unit: is_valid
--      first, then alive, hostile (is_enemy_with) and attackable (can_attack), is_visible, the game's line of sight
--      (core.graphics.is_line_of_sight(player, unit)) and spell:is_castable_to_unit(unit) for range / castability.
--   3. THE SPELL: is_channeling_or_casting, get_active_cast_or_channel_id (0 = none: skipped),
--      get_channeling_or_casting_remaining_ms (<= 0: skipped), is_active_spell_interruptable() == true.
--   4. ANY SPELL (0.1.52, user 2026-12-08: "In World of Warcraft: Forever, Counterspell does not restrict you to a
--      hardcoded list - it interrupts any spell with a cast bar or active channel (that isn't flagged immune to
--      interrupts) and locks out that entire magic school for 10 seconds"). The 0.1.50 heal / damage table
--      (data/interrupt_spells.lua) and the tooltip classifier are removed: every interruptible cast or channel counts.
--   5. PROMPT: the least positive time left wins. Just before the cast the unit and the same interruptible spell are
--      checked again. counterspell:cast_safe(unit, "Counterspell") - cast at that enemy, the selected target is not
--      changed. true = queued: that cast instance is not asked for again. "fast_queue_busy" or a refusal: the next
--      update decides again. Kept from 0.1.30 (user: interrupt "anytime they are casting"): when the mage's own cast
--      is in progress it is stopped once for that enemy cast, and the next update sends Counterspell.
--   6. CAST IDENTITY (0.1.77, plan 2026-12-11 section 3): one observation (combatcheck.cast_of): GUID, spell id,
--      cast / channel kind and start time. Right before stopping the mage's cast or queueing, the same cast instance
--      is read again (combatcheck.same_cast) - a second cast of the same spell, or one a party member already
--      interrupted, discards the stale decision. A cast whose identity cannot be read never stops the mage's cast.
--      A queued Counterspell is "queued"; it is logged as landed only on the player's own SPELL_INTERRUPT record
--      (combatcheck.interrupted_by_me).
-- ============================================================================

local CS = {}

CS.ID = 2139
CS.SCAN_YD = 40
CS.HOLD_S = 0.6          -- after a queued Counterspell the update is held this long (the queue sends it)
CS.CANCEL_S = 0.6

local sent = {}          -- cast instance key -> time queued
local cancel_key, cancel_at = nil, -1e9

local function safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function call(u, name, ...)
    if u == nil then return nil end
    local ok, f = pcall(function() return u[name] end)
    if not ok or type(f) ~= "function" then return nil end
    local ok2, v, w = pcall(f, u, ...)
    if ok2 then return v, w end
    return nil
end

local function now()
    local t = safe(function() return core.time() end)
    return type(t) == "number" and t or 0
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "interrupt", fmt, ...) end
end

--- The spell's name for the log (core.spell_book.get_spell_name), cached.
local names = {}
local function spell_name(id)
    local n = names[id]
    if n == nil then
        n = tostring(safe(function() return core.spell_book.get_spell_name(id) end) or ("spell " .. id))
        names[id] = n
    end
    return n
end

-- ----------------------------------------------------------------------------
-- 1. readiness
-- ----------------------------------------------------------------------------
local function mage_spell()
    local m = package.loaded["rotations/mage"]
    if type(m) ~= "table" then
        local ok, r = pcall(require, "rotations/mage")
        m = ok and type(r) == "table" and r or nil
    end
    return m and type(m.counterspell) == "function" and safe(m.counterspell) or nil
end

function CS.enabled()
    local sm = package.loaded["smart"]
    return type(sm) == "table" and type(sm.is_enabled) == "function" and safe(sm.is_enabled, "Counterspell", true) == true
end

local function is_mage(player)
    local enums = (package.loaded["common/enums"] or select(2, pcall(require, "common/enums")))
    local mage_id = type(enums) == "table" and type(enums.class_id) == "table" and enums.class_id.MAGE or 8
    return call(player, "get_class") == mage_id
end

--- The spell object when Counterspell may be cast now (rule 1), else nil.
function CS.ready(player)
    if not player or call(player, "is_valid") ~= true then return nil end
    if not is_mage(player) then return nil end
    if not CS.enabled() then return nil end
    local sp = mage_spell()
    if not sp then return nil end
    if call(sp, "is_learned") ~= true then return nil end
    if call(sp, "cooldown_up") ~= true then return nil end
    return sp
end

-- ----------------------------------------------------------------------------
-- 2-3. one caster
-- ----------------------------------------------------------------------------
local CAST_OPTS = { skip_casting = true, skip_channeling = true, skip_moving = true }

--- The enemy's interruptible spell: { unit, id, rem_ms, key, name } or nil (and why).
function CS.read(player, sp, u)
    if u == nil or call(u, "is_valid") ~= true then return nil, "invalid" end
    if call(u, "is_dead") == true or call(u, "is_alive") == false then return nil, "dead" end
    if call(u, "is_enemy_with", player) ~= true and call(player, "is_enemy_with", u) ~= true then return nil, "not hostile" end
    if call(player, "can_attack", u) ~= true then return nil, "not attackable" end
    if call(u, "is_visible") ~= true then return nil, "not visible" end
    local ck = select(2, pcall(require, "combatcheck"))
    local obs = type(ck) == "table" and type(ck.cast_of) == "function" and ck.cast_of(u) or nil
    if obs == nil then
        if call(u, "is_channeling_or_casting") ~= true then return nil, "not casting" end
        return nil, "no spell id"
    end
    local id, rem = obs.id, obs.rem
    if rem <= 0 then return nil, "no time left" end
    if obs.interruptible ~= true then return nil, "not interruptible" end
    local los = safe(function() return core.graphics.is_line_of_sight(player, u) end)
    if los ~= true then return nil, "no line of sight" end
    local castable = call(sp, "is_castable_to_unit", u, CAST_OPTS)
    if castable ~= true then return nil, "not castable" end
    return { unit = u, id = id, rem = rem, key = obs.key, obs = obs, name = spell_name(id), guid = obs.guid, kind = obs.kind }
end

--- 5. the eligible caster with the least positive time left, or nil.
function CS.select(player, sp, target)
    local units, seen = {}, {}
    local function add(u)
        if u == nil then return end
        local g = call(u, "is_valid") == true and call(u, "get_guid") or nil
        if g ~= nil then
            if seen[g] then return end
            seen[g] = true
        end
        units[#units + 1] = u
    end
    add(target)
    local tg = package.loaded["targeting"]
    local pos = call(player, "get_position")
    if type(tg) == "table" and type(tg._all_enemy_units) == "function" and pos then
        local list = safe(tg._all_enemy_units, player, pos, CS.SCAN_YD)
        if type(list) == "table" then for i = 1, #list do add(list[i]) end end
    end
    local best = nil
    for i = 1, #units do
        local c = CS.read(player, sp, units[i])
        if c and (best == nil or c.rem < best.rem) then best = c end
    end
    return best
end

--- The same interruptible spell is still being cast by that unit.
function CS.still_active(c)
    local u = c.unit
    if call(u, "is_valid") ~= true then return false end
    local ck = select(2, pcall(require, "combatcheck"))
    if c.obs and type(ck) == "table" and type(ck.same_cast) == "function" then return ck.same_cast(c.obs) end
    if call(u, "is_channeling_or_casting") ~= true then return false end
    if (tonumber((call(u, "get_active_cast_or_channel_id"))) or 0) ~= c.id then return false end
    if (tonumber((call(u, "get_channeling_or_casting_remaining_ms"))) or 0) <= 0 then return false end
    return call(u, "is_active_spell_interruptable") == true
end

--- 0.1.77: a queued Counterspell is logged as landed only on the player's own SPELL_INTERRUPT (combat log).
function CS.confirm(t)
    local ck = select(2, pcall(require, "combatcheck"))
    if type(ck) ~= "table" or type(ck.interrupted_by_me) ~= "function" then return end
    for _, r in pairs(sent) do
        if not r.landed and r.guid ~= nil and r.ck_at and ck.interrupted_by_me(r.guid, r.ck_at) then
            r.landed = true
            trail("Counterspell landed on %s (spell %d %s, combat log)", tostring(r.guid), r.id, tostring(r.name))
        end
    end
end

local function note(text)
    local st = package.loaded["state"]
    if type(st) == "table" and type(st.set_note) == "function" then pcall(st.set_note, "Interrupt", text) end
end

--- One combat update. true = this update is spent on Counterspell (queued, or the mage's own cast stopped for it).
function CS.tick(player, target)
    local sp = CS.ready(player)
    if not sp then return false end
    local c = CS.select(player, sp, target)
    local t = now()
    for k, r in pairs(sent) do if t - r.at > 10 then sent[k] = nil end end
    CS.confirm(t)
    if not c then cancel_key = nil return false end
    if c.key and sent[c.key] then return (t - sent[c.key].at) < CS.HOLD_S end
    if call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true then
        -- 0.1.77: only for a cast instance read twice the same (identity known, unchanged)
        if c.key == nil or not CS.still_active(c) then return false end
        if cancel_key == c.key then return (t - cancel_at) < CS.CANCEL_S end
        if not pcall(function() core.input.cancel_spells() end) then return false end
        cancel_key, cancel_at = c.key, t
        note("Stopping cast for Counterspell")
        trail("stopping own cast: Counterspell for spell %d (%s, %d ms left)", c.id, c.name, c.rem)
        return true
    end
    if not CS.still_active(c) then return false end
    local ok, meta = call(sp, "cast_safe", c.unit, "Counterspell")
    if ok == true then
        if c.key then
            local ck = select(2, pcall(require, "combatcheck"))
            local ckt = type(ck) == "table" and type(ck.now) == "function" and ck.now() or nil
            sent[c.key] = { at = t, ck_at = ckt, guid = c.guid, id = c.id, name = c.name }
        end
        note("Counterspell")
        trail("Counterspell queued on %s spell %d (%s %s, %d ms left)", tostring(c.guid), c.id, c.name, tostring(c.kind), c.rem)
        return true
    end
    local reason = type(meta) == "table" and meta.reason or nil
    if reason ~= "fast_queue_busy" then trail("Counterspell refused: %s", tostring(reason)) end
    return false
end

function CS._reset() names, sent, cancel_key, cancel_at = {}, {}, nil, -1e9 end

return CS
