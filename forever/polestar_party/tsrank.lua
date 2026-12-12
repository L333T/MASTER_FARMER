-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- tsrank.lua - the Sylvanas Target Selector ranks the enemies Polestar has already chosen to fight
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- Polestar Questing 0.1.84 / Party 0.2.65 (user 2026-12-11: "Use the following Sylvanas API to create more intelligent
-- targeting logic": Target Selector Override Helper).
--
-- ONE SESSION. ts_override_helper:create_session(name) (live stub common/utility/ts_override_helper.lua, "METHOD 1: SESSION
-- OVERRIDE (RECOMMENDED)"): a volatile layer over the player's own Target Selector settings - never written to them; it ends
-- 500 ms after the last call or at once with session:destroy(), and the player's settings apply again. Only one session is
-- active at a time, so this module owns Polestar's only one (deathzones.lua used to create its own; it now ticks this one).
-- The permanent setters of the helper (set_* with write modes, override slots, blacklist marks, set_weights_batch) change the
-- player's saved settings and are not used.
--
-- WHAT THE SESSION SAYS, re-sent every REFRESH s while the bot runs (T.tick from deathzones.tick; < 500 ms TTL):
--   set_mode(SILENT_AUTO)          the selector ranks automatically and never changes the HUD target (Polestar targets)
--   set_damage_enabled(true), set_max_range_damage(RANGE)          40 yd = targeting.THREAT_RANGE (stub limit 0-50)
--   set_pull_mode(DONT_PULL), set_pull_allowed(false)              Polestar decides every pull (death zones, other players'
--                                                                  mobs, level bands): the selector never pulls by itself
--   set_weight("damage", <weight>, true, value) for WEIGHTS:
--     TARGET 3                the HUD target (Polestar's current kill): stay on it - no ping-pong
--     TEAM_TARGET_FOLLOWUP 4  the unit most targeted by the party: everyone on one enemy
--     LOW_FORECAST 3          combat forecast <= 5 s: finish what is about to die
--     HEALTH_DECREASE 3       lower health % first
--     LOW_HP 2, INJURED 1     <= 40 % / <= 60 % health
--     CLOSE 2                 nearer first
-- READING THE RANKING: izi.get_ts_targets(LIMIT) (izi_sdk.lua 576, "Up to `limit` TS targets"; izi.ts(i) "Target selector i
-- (default 1)", izi.get_ts_target "First TS target") - position 1 is the selector's pick. Cached RANK_TTL s.
-- USE: T.pick(units) orders a list POLESTAR has already filtered (attackers / threats: other players' mobs, polymorphed and
-- death-zone mobs already out) by that ranking; it answers nil when our session is not the active one (another plugin took the
-- selector), when none of the units is ranked, or when the list is empty - the caller then keeps its own rule (lowest health /
-- nearest). The selector never adds a unit Polestar did not choose.
-- T.release(): destroy the session (Stop, unload - deathzones.release).
-- ============================================================================

local izi = require("common/izi_sdk")

local T = {}

T.NAME = "Master Farmer - Polestar"
T.REFRESH = 0.15
T.RANK_TTL = 0.2
T.LIMIT = 15
T.RANGE = 40
T.WEIGHTS = {
    { "TARGET", 3 },
    { "TEAM_TARGET_FOLLOWUP", 4 },
    { "LOW_FORECAST", 3 },
    { "HEALTH_DECREASE", 3 },
    { "LOW_HP", 2 },
    { "INJURED", 1 },
    { "CLOSE", 2 },
}

local st = { ts = nil, sess = nil, set_t = -1e9, rank = nil, rank_t = -1e9, said = {}, lost = false }
T._st = st

local function now_s()
    local ok, v = pcall(izi.now)
    return (ok and type(v) == "number") and v or 0
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

--- One report per place (AGENTS.md section 4).
local function report(where, err)
    if st.said[where] then return end
    st.said[where] = true
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.error) == "function" and pcall(el.error, "tsrank." .. where, tostring(err)) then return end
    if type(core) == "table" and type(core.log_error) == "function" then
        pcall(core.log_error, "[Polestar] tsrank " .. where .. ": " .. tostring(err))
    end
end

local function helper()
    if st.ts == nil then
        local ok, ts = pcall(require, "common/utility/ts_override_helper")
        if ok and type(ts) == "table" and type(ts.create_session) == "function" and type(ts.enums) == "table" then
            st.ts = ts
        else
            st.ts = false
            report("require", ok and "no create_session / enums" or ts)
        end
    end
    return st.ts or nil
end

local function scall(sess, method, ...)
    local f = sess[method]
    if type(f) ~= "function" then report("session." .. method, "missing") return false end
    local ok, err = pcall(f, sess, ...)
    if not ok then report("session." .. method, err) end
    return ok
end

--- Send the whole override (every REFRESH s; each call refreshes the 500 ms TTL).
local function apply(ts, sess)
    local E = ts.enums
    local mode, pull = E.mode or {}, E.pull_mode or {}
    local ctx = (E.context and E.context.DAMAGE) or "damage"
    if mode.SILENT_AUTO ~= nil then scall(sess, "set_mode", mode.SILENT_AUTO) end
    scall(sess, "set_damage_enabled", true)
    scall(sess, "set_max_range_damage", T.RANGE)
    if pull.DONT_PULL ~= nil then scall(sess, "set_pull_mode", pull.DONT_PULL) end
    scall(sess, "set_pull_allowed", false)
    local W = E.weight or {}
    for _, w in ipairs(T.WEIGHTS) do
        local name = W[w[1]]
        if type(name) == "string" then scall(sess, "set_weight", ctx, name, true, w[2]) end
    end
end

--- Per bot update while running: create the session once, re-send it every REFRESH s.
function T.tick()
    local ts = helper()
    if not ts then return false end
    local t = now_s()
    if not st.sess then
        local ok, sess = pcall(ts.create_session, ts, T.NAME)
        if not ok or type(sess) ~= "table" then report("create_session", sess) return false end
        st.sess, st.set_t, st.lost = sess, -1e9, false
        trail("Target Selector: session started - it ranks the enemies Polestar fights (no pulls of its own)")
    end
    if t - st.set_t >= T.REFRESH then
        st.set_t = t
        apply(ts, st.sess)
    end
    return true
end

--- Our session is the active one (another plugin's session replaces it: then its ranking is not ours).
function T.active()
    local sess = st.sess
    if not sess or type(sess.is_active) ~= "function" then return false end
    local ok, on = pcall(sess.is_active, sess)
    local active = ok and on == true
    if not active and not st.lost then
        st.lost = true
        trail("Target Selector: another session is active - Polestar's own target rules apply")
    elseif active then
        st.lost = false
    end
    return active
end

--- guid -> position in the selector's list (1 = its pick), cached RANK_TTL s.
function T.rank()
    local t = now_s()
    if st.rank and (t - st.rank_t) < T.RANK_TTL then return st.rank end
    local map = {}
    if type(izi.get_ts_targets) == "function" then
        local ok, list = pcall(izi.get_ts_targets, T.LIMIT)
        if not ok then report("get_ts_targets", list) end
        if ok and type(list) == "table" then
            for i = 1, #list do
                local u = list[i]
                local okg, g = pcall(function() return u:is_valid() and u:get_guid() or nil end)
                if okg and g ~= nil and map[g] == nil then map[g] = i end
            end
        end
    end
    st.rank, st.rank_t = map, t
    return map
end

--- The unit of `units` (already Polestar's choice) the selector ranks highest, and its position; nil when none is ranked or the
--- session is not ours.
function T.pick(units)
    if type(units) ~= "table" or #units == 0 or not T.active() then return nil end
    local map = T.rank()
    local best, best_r
    for i = 1, #units do
        local u = units[i]
        local okg, g = pcall(function()
            if not u:is_valid() or u:is_dead_or_ghost() then return nil end
            return u:get_guid()
        end)
        local r = okg and g ~= nil and map[g] or nil
        if r and (best_r == nil or r < best_r) then best, best_r = u, r end
    end
    return best, best_r
end

--- Stop / unload: the session ends, the player's own Target Selector settings apply.
function T.release()
    st.rank, st.rank_t = nil, -1e9
    if not st.sess then return end
    local sess = st.sess
    st.sess = nil
    if type(sess.destroy) == "function" then
        local ok, err = pcall(sess.destroy, sess)
        if not ok then report("session.destroy", err) end
    end
    trail("Target Selector session ended - your own settings apply")
end

return T
