-- ============================================================================
-- Master Farmer - Polestar Questing
-- longstuck.lua - stuck for 5 minutes: Hearthstone, or log out when dead
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 1.7.33 (user: "if stuck for more than 5 mins use hearth stone, if player is
-- dead then logout"). The stuck ladder in movement.lua (strafes, fresh paths,
-- the detour fan, steep-free reroutes) keeps trying; this is the last resort
-- above it.
--
-- STUCK = a walk is running (the nav client has a destination) and the
-- player has come no closer than PROGRESS_YD to it for STUCK_S seconds.
-- Fighting, eating / drinking, a cast and a flight do not count (the clock
-- is held, not reset). The clock resets on real progress, on a new
-- destination more than NEW_DEST_YD from the last one, on a jump of JUMP_YD
-- in one tick (a flight, portal, hearth or resurrect), and after IDLE_S
-- seconds with no walk at all.
--
-- THEN
--   alive  Hearthstone (6948): the walk is stopped, the player stands still,
--          out of combat, and core.input.use_item(6948) is sent every
--          HEARTH_GAP s until the cast is under way; the bot holds while it
--          casts. No Hearthstone in the bags, or on cooldown: the destination is
--          given up (1.2.47: never a logout while alive).
--   dead   log out (a ghost cannot hearth): core.login.logout() (in the world
--          only; 20 s countdown outside a rest area), else core.input.logout().
--          The bot is stopped first so nothing walks or fights the countdown.
-- core.login.logout / core.input.logout / core.input.use_item: Core_Api
-- sylvanas_api docs (documented_only).
--
-- 0.1.55 (debug log 2026-12-08 23:19-00:11: a mage stood 50 minutes on one
-- spot of a Redridge slope while vendor after vendor was tried, 166 walks
-- ended max_stuck_exceeded; every new vendor was a new destination, so the
-- 5-minute clock above never got past 90 s):
--   STANDING STILL is a second clock, independent of the destination: walks
--   kept being asked for while the player stayed within STILL_YD of one spot
--   for STUCK_S seconds is stuck too. Same holds as above (combat, rest,
--   casting, flights); it restarts when the player leaves the spot.
--   THE HEARTHSTONE is sent only once the player stands (unit:is_moving()
--   false, no walk running): the walk stop of the same tick used to interrupt
--   the cast ("Interrupted"). After a cast was seen the result is judged only
--   LAND_S s after the cast ended: a hearth that worked landed in a loading
--   screen 2.6 s after it was judged "did not take the player away", and the
--   bot gave the destination up for nothing.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

local M = {}

M.STUCK_S = 300
M.PROGRESS_YD = 20
M.NEW_DEST_YD = 60
M.JUMP_YD = 100
M.IDLE_S = 20
M.HEARTH_ID = 6948
M.HEARTH_GAP = 3.0
M.HEARTH_CAST_S = 12        -- 10 s cast + a little; after this a failed hearth logs out
M.STILL_YD = 8              -- 0.1.55: within this of one spot ...
M.LAND_S = 20               -- 0.1.55: s after the cast ended before a hearth counts as failed
M.STAND_WAIT_S = 6          -- 0.1.55: s the hearth waits for the player to stand before using it anyway
-- 0.2.87 (log 2026-12-14 19:21:01-19:31:57, leader): the bot was stopped for 11 minutes - main.lua does not tick this file
-- while stopped, so the Stop reset below never ran - and 2 s after Start "stuck for 11 min ... using the Hearthstone".
-- A gap of more than GAP_S s between two ticks (a stop, a loading screen, a paused client) starts both clocks again.
M.GAP_S = 10

local st = { t0 = nil, best = nil, dest = nil, last = nil, last_t = nil, idle_t = nil,
    acting = nil, act_t = 0, sent_t = -1e9, cast_seen = false,
    still = nil, still_t = nil, cast_end_t = nil }

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "move", fmt, ...) end
end

local function note(text)
    local ok, state = pcall(require, "state")
    if ok and type(state) == "table" and type(state.set_note) == "function" then pcall(state.set_note, "Stuck", text) end
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
end

local function reset(now)
    st.t0, st.best, st.dest, st.idle_t = now, nil, nil, nil
end

--- Seconds the player has been stuck (0 when not): the longer of the two clocks.
function M.stuck_for()
    local now = izi.now()
    local a = (st.t0 and st.best) and math.max(0, now - st.t0) or 0
    local b = st.still_t and math.max(0, now - st.still_t) or 0
    return math.max(a, b)
end

--- 0.1.55 THE STANDING-STILL CLOCK (pure on its inputs): `here` {x, y}; returns the seconds spent within STILL_YD of
--- the remembered spot. A move out of it starts a new spot.
function M.still_clock(here, now)
    if not st.still or flat(st.still, here) > M.STILL_YD then
        st.still, st.still_t = { x = here.x, y = here.y }, now
    end
    return now - st.still_t
end

local function standing(player)
    if safe(function() return player:is_moving() end) == true then return false end
    local okm, mv = pcall(require, "movement")
    if okm and type(mv) == "table" and type(mv.nav_active) == "function" and safe(mv.nav_active) == true then return false end
    return true
end

local function busy_elsewhere(player)
    if safe(function() return player:is_in_combat() end) == true then return true end
    -- 0.1.77: a confirmed root / stun is not being stuck
    local ck = package.loaded["combatcheck"]
    if type(ck) == "table" and type(ck.immobilized) == "function" and safe(function() return ck.immobilized(player) end) == true then
        return true
    end
    if safe(function() return player:is_casting_spell() == true or player:is_channelling_spell() == true end) == true then
        return true
    end
    if require("airborne").any(player) then return true end
    local R = package.loaded["movement/core"]
    if type(R) == "table" and R.resting then return true end
    local hl = package.loaded["healing"]
    if type(hl) == "table" and type(hl.is_resting) == "function" and safe(hl.is_resting) == true then return true end
    local qe = package.loaded["quest/engine"]
    if type(qe) == "table" and type(qe.in_flight) == "function" and safe(function() return qe.in_flight(player) end) == true then
        return true
    end
    return false
end

-- 1.2.48 THE BIND'S CONTINENT. No API reads the Hearthstone's bind, but the first hearth shows it: where the player lands is the
-- bind. After a hearth that crossed continents (09:43 log: Loch Modan -> Darkshore, 12,785 yd, then 90 minutes stranded), a later
-- stuck hearth from another continent is refused - the destination is given up instead.
local function continent(player)
    local ok, gv = pcall(require, "gamever")
    if not ok or type(gv) ~= "table" or type(gv.continent_of) ~= "function" then return nil end
    local okp, pos = pcall(function() return player:get_position() end)
    local ok2, c = pcall(gv.continent_of, okp and pos or nil)
    return ok2 and tonumber(c) or nil
end
M.continent = continent

local function dead(player)
    return safe(function() return player:is_dead_or_ghost() end) == true
        or safe(function() return player:is_ghost() end) == true
end

--- 1.2.47 A LIVING PLAYER IS NEVER LOGGED OUT. No Hearthstone / on cooldown / the cast did not take: the stuck destination is
--- released, the walk is stopped and the clock restarts. Only a ghost logs out.
local function give_up(now, why)
    trail("stuck for %.0f min (%s) - giving this destination up, staying logged in", M.STUCK_S / 60, why or "")
    pcall(function() require("movement").nav_stop() end)
    st.acting = nil
    reset(now)
    st.still, st.still_t = nil, nil
    st.last, st.last_t = nil, nil
    note("Stuck 5 min - destination given up")
    return false
end

local function log_out(why)
    trail("stuck for %.0f min%s - logging out", M.STUCK_S / 60, why and (" (" .. why .. ")") or "")
    pcall(function()
        local mv = require("movement")
        mv.nav_stop()
    end)
    local okg, gui = pcall(require, "gui")
    if okg and type(gui) == "table" and type(gui.stop) == "function" then
        pcall(gui.stop, "stuck for 5 minutes - logged out")
    end
    local ok_l, done = false, nil
    if type(core.login) == "table" and type(core.login.logout) == "function" then
        ok_l, done = pcall(core.login.logout)
    end
    if not (ok_l and done ~= false) and type(core.input.logout) == "function" then
        pcall(core.input.logout)
    end
    st.acting = "logout"
end

--- One tick. True while it owns the tick (a hearth being cast, a logout).
function M.tick(player)
    if not player then return false end
    local now = izi.now()
    local okg, gui = pcall(require, "gui")
    if okg and type(gui) == "table" and type(gui.is_started) == "function" and not gui.is_started() then
        st.acting = nil
        reset(now)
        st.still, st.still_t = nil, nil
        return false
    end
    if st.acting == nil and st.tick_t and (now - st.tick_t > M.GAP_S or now < st.tick_t) then
        reset(now)
        st.still, st.still_t, st.held_t = nil, nil, nil
    end
    st.tick_t = now
    local here = safe(function() return player:get_position() end)
    if not here or type(here.x) ~= "number" then return false end

    -- acting: the hearth cast under way
    if st.acting == "hearth" then
        if safe(function() return player:is_casting_spell() end) == true then
            st.cast_seen, st.cast_end_t = true, nil
            note("Stuck 5 min - casting Hearthstone")
            return true
        end
        if st.last and flat(st.last, here) >= M.JUMP_YD then  -- landed at the inn
            trail("stuck: Hearthstone done - %.0f yd from the stuck spot", flat(st.last, here))
            st.bind_cont = continent(player) or st.bind_cont
            st.acting = nil
            reset(now)
            st.still, st.still_t = nil, nil
            st.last, st.last_t = here, now
            return false
        end
        if st.cast_seen then
            -- the cast ended: the loading screen and the landing come after it
            st.cast_end_t = st.cast_end_t or now
            if now - st.cast_end_t > M.LAND_S then
                return give_up(now, "the Hearthstone did not take the player away")
            end
            note("Stuck 5 min - Hearthstone cast, waiting to land")
            return true
        end
        -- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, H2): a party leader gathers its party first (travelgate.lua, at most
        -- its own cap); the start clock waits with it
        if not st.cast_seen then
            local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
            local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("hearth", "Hearthstone") or nil
            if held then
                st.act_t = now
                pcall(function() require("movement").nav_stop() end)
                note("Stuck 5 min - waiting to use the Hearthstone - " .. held)
                return true
            end
        end
        if now - st.act_t > M.HEARTH_CAST_S + M.STAND_WAIT_S then
            return give_up(now, "the Hearthstone did not start")
        end
        if now - st.sent_t >= M.HEARTH_GAP then
            pcall(function() require("movement").nav_stop() end)
            -- a walk still winding down interrupts the cast: wait for the player to stand (at most STAND_WAIT_S)
            if standing(player) or now - st.act_t >= M.STAND_WAIT_S then
                st.sent_t = now
                local okb, bags = pcall(require, "bags")
                if okb and type(bags) == "table" and type(bags.use_id) == "function" then pcall(bags.use_id, M.HEARTH_ID) end
            end
        end
        note("Stuck 5 min - using the Hearthstone")
        return true
    end
    if st.acting == "logout" then
        note("Stuck 5 min - logging out")
        return true
    end

    -- a jump (flight, portal, resurrect): a new start
    if st.last and flat(st.last, here) >= M.JUMP_YD then
        reset(now)
        st.still, st.still_t = nil, nil
    end
    st.last, st.last_t = here, now

    local okn, N = pcall(require, "movement/nav")
    local dx, dy = nil, nil
    if okn and type(N) == "table" and type(N.destination) == "function" then dx, dy = N.destination() end
    -- PP 0.3.5 / PQ 0.1.110 (N7): an AXIOM trip walking on its destination's map counts as the goal too
    if not dx and okn and type(N) == "table" and type(N.trip_walk_dest) == "function" then dx, dy = N.trip_walk_dest() end
    if not dx then
        st.idle_t = st.idle_t or now
        if now - st.idle_t >= M.IDLE_S then
            reset(now)
            st.still, st.still_t = nil, nil
        end
        return false
    end
    st.idle_t = nil
    if busy_elsewhere(player) then
        local held = now - (st.held_t or now)
        if st.t0 then st.t0 = st.t0 + held end
        if st.still_t then st.still_t = st.still_t + held end
        st.held_t = now
        return false
    end
    st.held_t = now
    local still_s = M.still_clock(here, now)
    local dest = { x = dx, y = dy }
    if not st.dest or flat(st.dest, dest) > M.NEW_DEST_YD then
        st.t0, st.best, st.dest = now, nil, dest
    end
    local d = flat(here, dest)
    local progressed = false
    if not st.best or d < st.best - M.PROGRESS_YD then
        st.best, st.t0 = d, now
        progressed = true
    end
    local still = still_s >= M.STUCK_S
    if not still and (progressed or now - st.t0 < M.STUCK_S) then return false end

    -- STUCK FOR 5 MINUTES
    if dead(player) then
        log_out("dead - a ghost cannot use the Hearthstone")
        return true
    end
    local okb, bags = pcall(require, "bags")
    local have = okb and type(bags) == "table" and type(bags.count) == "function" and bags.count(M.HEARTH_ID) > 0
    local cd = safe(function() return player:get_item_cooldown(M.HEARTH_ID) end)
    if not have then
        return give_up(now, "no Hearthstone in the bags")
    end
    if type(cd) == "number" and cd > 0 then
        return give_up(now, string.format("the Hearthstone is on cooldown for %.0f min", cd / 60))
    end
    local here_c = continent(player)
    if st.bind_cont ~= nil and here_c ~= nil and st.bind_cont ~= here_c then
        return give_up(now, "the Hearthstone is bound on another continent")
    end
    if still then
        trail("stuck for %.0f min (standing within %d yd of one spot while walks were asked for) - using the Hearthstone",
            still_s / 60, M.STILL_YD)
    else
        trail("stuck for %.0f min (%.0f yd from the goal, no closer) - using the Hearthstone", (now - st.t0) / 60, d)
    end
    st.acting, st.act_t, st.sent_t, st.cast_seen, st.cast_end_t = "hearth", now, -1e9, false, nil
    pcall(function() require("movement").nav_stop() end)
    return true
end

M._st = st
return M
