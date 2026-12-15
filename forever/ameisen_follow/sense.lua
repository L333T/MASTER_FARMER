-- ============================================================================
-- Auto BG - sense.lua
-- Situational answers from the Core helper modules. Every module is optional:
-- a missing require, or a call that fails, leaves the rotation on its own
-- rules. Nothing here casts.
-- ============================================================================
-- Verified in sylvanas_api/.api (colon calls, matching the stub headers):
--   common/utility/spell_helper          is_spell_castable
--   common/utility/cooldown_tracker      is_spell_ready
--   common/utility/pvp_helper            is_damage_immune, is_purgeable,
--                                        is_slow, is_crowd_controlled
--   common/utility/unit_helper           get_health_percentage_inc
--   common/utility/evade_helper          is_point_safe
--   common/modules/health_prediction     get_incoming_damage
--   common/modules/combat_forecast       enum.SHORT, get_min_combat_length,
--                                        is_valid_forecast_logic
--   common/modules/spell_prediction      get_future_position
--   common/modules/spell_queue           queue_spell_target
-- spell_sequence_helper is not called. Its entries require an izi_spell
-- (common/utility/spell_sequence_helper.lua). Auto BG casts with Core.
-- ============================================================================
-- 2.13.8 (crashes 2026-10-22 18:09, 2026-10-23 15:35 and 16:44, each within
-- ~3 s of leave_battlefield, no WoW report; Auto BG itself makes no game call
-- then): the game closed on 4 of 7 battleground exits once these helpers were
-- in (2.12.3), 1 of 7 before them and 0 of 19 on 2.3.6. The modules in
-- TRACKING keep battleground units (and raw aura pointers) from one frame to
-- the next and read them from their own callbacks, outside Auto BG's quiet
-- window, while the battleground's objects are freed. They are never loaded
-- now; their answers fall back to the rotation's own rules, as when a module
-- is missing. unit_helper:get_health_percentage_inc is health prediction too.
-- ============================================================================

local sense = {}

local cache = {}
-- Loaded references only: cleanup must never require a new shared helper.
function sense.loaded(path) return cache[path] or nil end

-- 2.21.0 (user: "Use this API for combat logic, any player class" - the Cooldown Tracker):
-- cooldown_tracker is loaded again, for ENEMY questions only (a defensive or a kick still
-- available); its line-of-sight option is never asked for (no rays). If battleground exits
-- start crashing again, it is the first module to put back on this list.
-- 2.26.1 (crash 2026-10-25 ~05:52 on 2.26.0: the game closed right after leave_battlefield,
-- no WoW report - the 2.13.x signature, clean since 2.13.8 until the tracker came back):
-- cooldown_tracker is back on the list. sense.defensive_up / kick_up answer nil, so the
-- burst is not held for a defensive and the fake-cast treats a kick as ready (2.20 rules).
sense.TRACKING = {
    ["common/utility/cooldown_tracker"] = true,
    ["common/modules/health_prediction"] = true,
    ["common/modules/combat_forecast"] = true,
    ["common/modules/spell_prediction"] = true,
    ["common/modules/spell_queue"] = true,
    ["common/modules/buff_manager"] = true,
    ["common/modules/target_selector"] = true,
}

local function mod(path)
    if sense.TRACKING[path] then return nil end         -- 2.13.8: never loaded
    local hit = cache[path]
    if hit ~= nil then return hit or nil end
    local ok, m = pcall(require, path)
    if ok and type(m) == "table" then
        cache[path] = m
        return m
    end
    cache[path] = false
    return nil
end

function sense.spell_helper() return mod("common/utility/spell_helper") end
function sense.cooldown_tracker() return mod("common/utility/cooldown_tracker") end
function sense.pvp_helper() return mod("common/utility/pvp_helper") end
function sense.unit_helper() return mod("common/utility/unit_helper") end
function sense.evade_helper() return mod("common/utility/evade_helper") end
function sense.health_prediction() return mod("common/modules/health_prediction") end
function sense.combat_forecast() return mod("common/modules/combat_forecast") end
function sense.spell_prediction() return mod("common/modules/spell_prediction") end
function sense.spell_queue() return mod("common/modules/spell_queue") end
function sense.buff_manager() return mod("common/modules/buff_manager") end
function sense.target_selector() return mod("common/modules/target_selector") end

--- True when no helper refuses the cast. is_spell_in_line_of_sight is not
--- called (Auto BG already treats a refused cast as its line-of-sight signal).
function sense.allow(spell_id, me, target)
    if type(spell_id) ~= "number" then return true end
    local sh = sense.spell_helper()
    if sh and type(sh.is_spell_castable) == "function" and me then
        local ok, yes = pcall(sh.is_spell_castable, sh, spell_id, me, target or me, true, false)
        if ok and yes == false then return false end
    end
    -- 2.21.0: no cooldown_tracker:is_spell_ready for our own spells - it answers for its
    -- whitelist only (999 s for any other spell); our own cooldown logic judges ours
    return true
end

--- 2.21.0 Cooldown Tracker (enemy side). Each answers true / false, or nil when the
--- module cannot (absent, or the call failed) - callers keep their old rule then.
local function tracker_call(name, ...)
    local cd = sense.cooldown_tracker()
    if not cd or type(cd[name]) ~= "function" then return nil end
    local ok, v = pcall(cd[name], cd, ...)
    if not ok or type(v) ~= "boolean" then return nil end
    return v
end
--- A major defensive of `unit` still off cooldown (Divine Shield, Ice Block, Cloak ...).
function sense.defensive_up(unit)
    if not unit then return nil end
    return tracker_call("has_any_relevant_defensive_up", unit)
end
--- `caster` has an interrupt off cooldown that reaches `target` (no line-of-sight ray).
function sense.kick_up(caster, target)
    if not caster or not target then return nil end
    return tracker_call("has_any_kick_up", caster, target, false)
end
--- Seconds left on `spell_id` for `unit` (999: not that unit's spell), or nil.
function sense.remaining_cd(unit, spell_id)
    local cd = sense.cooldown_tracker()
    if not cd or not unit or type(cd.get_remaining_cooldown) ~= "function" then return nil end
    local ok, v = pcall(cd.get_remaining_cooldown, cd, unit, spell_id)
    return (ok and type(v) == "number") and v or nil
end

--- Queue the spell instead of casting it here. False when the module is absent
--- (the caller casts with core.input).
function sense.try_queue(spell_id, target, why)
    local sq = sense.spell_queue()
    if not sq or type(spell_id) ~= "number" or type(sq.queue_spell_target) ~= "function" then return false end
    local ok = pcall(sq.queue_spell_target, sq, spell_id, target, 5, why or "auto_bg", true)
    return ok == true
end

function sense.immune(unit)
    local p = sense.pvp_helper()
    if not p or not unit or type(p.is_damage_immune) ~= "function" then return false end
    local ok, yes = pcall(p.is_damage_immune, p, unit)
    return ok and yes == true
end

--- False only when pvp_helper reports the unit has nothing worth purging.
function sense.purge_ok(unit)
    local p = sense.pvp_helper()
    if not p or not unit or type(p.is_purgeable) ~= "function" then return true end
    local ok, info = pcall(p.is_purgeable, p, unit, 500)
    if ok and type(info) == "table" and info.is_purgeable == false then return false end
    return true
end

function sense.already_slow(unit)
    local p = sense.pvp_helper()
    if not p or not unit or type(p.is_slow) ~= "function" then return false end
    local ok, yes = pcall(p.is_slow, p, unit, 0.2)
    return ok and yes == true
end

--- 2.20.0: a crowd control that damage breaks (Polymorph, Sap, Blind, Repentance, ...) or
--- Cyclone, read from pvp_helper:is_crowd_controlled with its own cc_flags (the flag
--- numbers are never written here). nil when the module cannot answer.
local breakable_flags = nil
function sense.breakable_cc(unit)
    local p = sense.pvp_helper()
    if not p or not unit or type(p.is_crowd_controlled) ~= "function" then return nil end
    if breakable_flags == nil then
        breakable_flags = false
        local cf = p.cc_flags
        if type(cf) == "table" and type(cf.combine) == "function" then
            -- 3.11.1 (API audit): cc_flags.combine is fun(...: number): number, a dot call on
            -- the flag NUMBERS (enums.lua) - the colon call with names never answered
            local ok, f = pcall(cf.combine, cf.INCAPACITATE, cf.DISORIENT, cf.SAP, cf.CYCLONE)
            if ok and type(f) == "number" then breakable_flags = f end
        end
    end
    if not breakable_flags then return nil end
    local ok, yes = pcall(p.is_crowd_controlled, p, unit, breakable_flags)
    if not ok then return nil end
    return yes == true
end

-- 3.15.0 ENHANCEMENT TARGET SCORE (user 2026-12-13: "use the intelligent targeting Sylvanas
-- API" -> pvp_helper). Live stub common/utility/pvp_helper.lua (colon calls):
--   is_damage_immune(unit, type_flags?, min_remaining_ms?) -> boolean, number, number
--   get_damage_reduction_mult(unit, type_flags?, min_remaining_ms?) -> number (0.8 = 20 % less)
--   is_crowd_controlled(unit, type_flags?, min_remaining_ms?, source_filter?) -> boolean, ...
--   is_slow(unit, threshold?, min_remaining_ms?, source_filter?) -> boolean, number, number
--   is_melee(unit) -> boolean;  has_burst_active(unit, min_remaining_ms?) -> boolean
-- Flags come from the module's own tables (common/enums.lua cc_flags / damage_type_flags,
-- combine is a DOT call on the flag numbers). Each answer is nil when the module cannot.
local function ph_call(name, unit, ...)
    local p = sense.pvp_helper()
    if not p or not unit or type(p[name]) ~= "function" then return nil end
    local ok, a, b = pcall(p[name], p, unit, ...)
    if not ok then return nil end
    return a, b
end

local function phys_flag()
    local p = sense.pvp_helper()
    local df = p and p.damage_type_flags
    return type(df) == "table" and type(df.PHYSICAL) == "number" and df.PHYSICAL or nil
end

--- Immune to physical damage (Blessing of Protection, Ice Block, Divine Shield ...): true / false / nil.
function sense.phys_immune(unit)
    local f = phys_flag()
    if not f then return nil end
    local yes = ph_call("is_damage_immune", unit, f)
    if yes == nil then return nil end
    return yes == true
end

--- Physical damage taken multiplier (1 = none reduced), or nil.
function sense.phys_mult(unit)
    local f = phys_flag()
    if not f then return nil end
    local v = ph_call("get_damage_reduction_mult", unit, f)
    return type(v) == "number" and v or nil
end

local hard_flags = nil
--- Stunned or rooted (free melee hits; damage does not break it): true / false / nil.
function sense.hard_cc(unit)
    local p = sense.pvp_helper()
    if not p then return nil end
    if hard_flags == nil then
        hard_flags = false
        local cf = p.cc_flags
        if type(cf) == "table" and type(cf.combine) == "function"
            and type(cf.STUN) == "number" and type(cf.ROOT) == "number" then
            local ok, f = pcall(cf.combine, cf.STUN, cf.ROOT)
            if ok and type(f) == "number" then hard_flags = f end
        end
    end
    if not hard_flags then return nil end
    local yes = ph_call("is_crowd_controlled", unit, hard_flags)
    if yes == nil then return nil end
    return yes == true
end

--- Slowed by `threshold` (0.3 = 30 %) or more: true / false / nil.
function sense.slowed(unit, threshold)
    local yes = ph_call("is_slow", unit, threshold or 0.3)
    if yes == nil then return nil end
    return yes == true
end

--- A melee player (pvp_helper's own class / spec answer): true / false / nil.
function sense.melee(unit)
    local yes = ph_call("is_melee", unit)
    if yes == nil then return nil end
    return yes == true
end

--- An offensive burst buff is up on `unit`: true / false / nil.
function sense.burst(unit)
    local yes = ph_call("has_burst_active", unit)
    if yes == nil then return nil end
    return yes == true
end

--- pvp_helper's purgeable buff of `unit` (its name), or nil.
function sense.purgeable_name(unit)
    local info = ph_call("is_purgeable", unit, 500)
    if type(info) ~= "table" or info.is_purgeable ~= true or type(info.table) ~= "table" then return nil end
    local n = require("locale").aura_name(info.table)
    return type(n) == "string" and n ~= "" and n or nil
end

function sense.controlled(unit)
    local p = sense.pvp_helper()
    if not p or not unit or type(p.is_crowd_controlled) ~= "function" then return false end
    local ok, yes = pcall(p.is_crowd_controlled, p, unit)
    return ok and yes == true
end

function sense.ground_ok(pos)
    local ev = sense.evade_helper()
    if not ev or type(pos) ~= "table" or type(ev.is_point_safe) ~= "function" then return true end
    local ok, yes = pcall(ev.is_point_safe, ev, require("follow").vec3(pos))     -- 3.11.1: point: vec3
    if ok and yes == false then return false end
    return true
end

--- True only when a helper says this unit will be low. Never true from
--- current health alone (the rotation already heals on that).
function sense.needs_heal(unit)
    if not unit then return false end
    local uh = sense.unit_helper()
    if uh and type(uh.get_health_percentage_inc) == "function" and not sense.TRACKING["common/modules/health_prediction"] then
        local ok, pct = pcall(uh.get_health_percentage_inc, uh, unit, 3)
        if ok and type(pct) == "number" and pct < 0.40 then return true end
    end
    local hp = sense.health_prediction()
    if hp and type(hp.get_incoming_damage) == "function" then
        local ok, dmg = pcall(hp.get_incoming_damage, hp, unit, 3)
        local mx = tonumber(require("follow").m(unit, "get_max_health")) or 0
        if ok and type(dmg) == "number" and mx > 0 and dmg >= mx * 0.35 then return true end
    end
    return false
end

--- The unit to heal (self first, then a nearby ally), or nil.
function sense.hurt_unit(me, allies)
    if sense.needs_heal(me) then return me end
    if type(allies) ~= "table" then return nil end
    for i = 1, #allies do
        local row = allies[i]
        if row and row.unit and (row.dist or 0) <= 40 and sense.needs_heal(row.unit) then
            return row.unit
        end
    end
    return nil
end

--- False only when combat_forecast says the burst will not fit the fight.
function sense.burst_ok(unit, spell_name)
    local cf = sense.combat_forecast()
    if not cf or type(cf.get_min_combat_length) ~= "function" or type(cf.is_valid_forecast_logic) ~= "function" then
        return true
    end
    local mode = cf.enum and cf.enum.SHORT
    if mode == nil then return true end
    local ok, n = pcall(cf.get_min_combat_length, cf, mode, "auto_bg", spell_name or "Elemental Mastery")
    if not ok or type(n) ~= "number" then return true end
    local ok2, yes = pcall(cf.is_valid_forecast_logic, cf, n, unit, true)
    if ok2 and yes == false then return false end
    return true
end

--- False when the unit's predicted spot in 0.5 s is beyond max_range + 8.
function sense.predicted_in_range(me, target, max_range)
    if type(max_range) ~= "number" or not me or not target then return true end
    local sp = sense.spell_prediction()
    if not sp or type(sp.get_future_position) ~= "function" then return true end
    local ok, pos = pcall(sp.get_future_position, sp, target, 0.5)
    if not ok or type(pos) ~= "table" or type(pos.x) ~= "number" then return true end
    local mp = require("follow").m(me, "get_position")
    if type(mp) ~= "table" or type(mp.x) ~= "number" then return true end
    local dx, dy = pos.x - mp.x, pos.y - mp.y
    return math.sqrt(dx * dx + dy * dy) <= max_range + 8
end

return sense
