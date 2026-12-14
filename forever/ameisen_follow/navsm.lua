-- ============================================================================
-- Auto BG - navsm.lua
-- Movement state machine: FOLLOW, COMBAT_HOLD, COMBAT_MOVE, RETURN.
-- ============================================================================
-- 2.22.0 SENTINEL PORT (docs/SENTINEL_PORT_GUIDE.md; the reference port is
-- restedXP_questing 4.2.0 - 4.7.0, movement/nav.lua). Every walk and every path
-- query goes through sentinel.lua (S.*), the one module that touches
-- no pause / resume (Sentinel has none), no move_direct / kite / flee /
-- random_point (not verified on v0.24).
--   * FOLLOW (out of combat): Sentinel move_to the ally's position, retargeted
--     at most once a second (FOLLOW_RETARGET_S) once the ally moved
--     FOLLOW_RETARGET_YD - a second move_to re-plans without stopping (0.12 s,
--     recorded). Inside the follow distance the walk stops and the bot stands
--     until the ally is FOLLOW_HYST yd past it again.
--   * COMBAT_HOLD: no walk; movement_handler faces the enemy (look_at_position
--     with a finite lock, refreshed from the update tick) and pause_movement
--     holds still for a cast (resume_movement when it ends) - only while Sentinel
--     is idle (never steering a Sentinel walk).
--   * COMBAT_MOVE / APPROACH: Sentinel move_to the approach point (dest Z
--     snapped). find_path bearings run only after a walk to this enemy ended
--     with no path. Facing / cast-pause stay on movement_handler.
--   * RETURN: look unlocked, cast pause resumed, keys up -> follow again.
-- WALKS ARE OURS TO TRACK: a walk replaced by a newer move_to, or stopped, gets
-- NO callback (recorded on v0.24) - each walk has a token (walk.token), a newer
-- walk or a stop retires it; a walk Sentinel ended without a callback is closed
-- by the pulse from get_state() after LOST_WALK s.
-- STOPS: never on a walk still waiting for its path or younger than FRESH_LEG s
-- (the 2.181.0 / 3.7.1 crash pattern) - deferred to the pulse (at most
-- its path is ready); a new walk meanwhile replaces the pending stop. A walk
-- handed over (follow -> battlemaster walk, follow -> combat) is not stopped at
-- all: the next move_to replaces it.
-- THE GATE (before every move_to but the follow walk): server up (else a
-- back-off) -> a navigation map here (MAP WATCH below) -> goal unit valid /
-- alive -> S.floors / S.height (drop <= the profile ledge: 2.0 outdoors,
-- 1.2 indoors; skipped while swimming) to snap dest Z onto walkable terrain,
-- including combat / unit walks. The height callback holds only plain {x,y,z}
-- copies (never a game_object). A missing floor still issues move_to and
-- Sentinel snaps. The gate does not pre-query find_path then walk that
-- polyline (that doubled HTTP). Approach
-- pick, WSG mesh and track validation still use find_path as a reachability
-- probe.
-- MAP WATCH (battleground maps): Sentinel's server serves the TBC map set; a
-- battleground without a navmesh there answers no path / no height / unreachable
-- everywhere. NOMAP_FAILS such answers on one map with not one path found there
-- (or a server text naming the map) -> "no navigation map here": said once per
-- map (log and window), nothing walks there (no blind walk), asked again every
-- NOMAP_HOLD s.
-- Sentinel steers and recovers on its own: no sharp-turn pivot holds (2.15.0's
-- c:pause("mf_turn") is gone), no keys while it walks. The FROZEN ladder below is
-- a watchdog (fresh path, another ally, another point), never a key ladder.
-- 2.9.0 (user spec):
--   * START HOLD: no new move_to while the player casts at an enemy player,
--     heals an ally (incoming heals from us > 0, or a spell of pvp_rot's heal
--     list), casts a mount spell (core.spell_book mount list) or a mount attempt
--     is pending (mount.pending). Held until core.game_time() passes the cast end
--     time, plus the end tick and the next one. States stay put.
--   * FROZEN POSITION: while a move is requested (Sentinel moving / follower
--     on), under 0.5 yd of horizontal travel in the profile's stuck window
--     -> ONE action per window: 1. a fresh move_to to the same goal (or a gated
--     walk to the followed player); 2. FOLLOW: the next party member in slot
--     order; 3. COMBAT: a new point beside the player through the gate, and a
--     retarget inside pvp's own enemy list. Not counted through a hold, a cast,
--     loss of control or Sentinel's own recovery. 3 yd of travel clears it.
-- ============================================================================

local ilog = require("ialog")
local bgpaths = require("bgpaths")    -- 2.11.0: a saved battleground step, or nil
local S = require("axiom")         -- 2.22.0: the one Sentinel adapter
local AS = require("astar")           -- 2.40.0: local A* approach for an off-mesh enemy (alongside Sentinel)

local M = {}

M.state = "IDLE"            -- IDLE | FOLLOW | COMBAT_HOLD | APPROACH | COMBAT_MOVE | RETURN
M.stats = { gates = 0, passed = 0, rejected = 0, moves = 0, follows = 0, turns = 0, swaps = 0,
    stops = 0, deferred_stops = 0, retargets = 0, lost = 0 }
M.last_reject = nil

local LEDGE_OUT, LEDGE_IN = 2.0, 1.2
M.LEDGE = { outdoor = LEDGE_OUT, indoor = LEDGE_IN }   -- 2.12.0: bgpaths reads the profile ledges
local CLIFF_DROP, MAX_CLIMB = 3.0, 0.8
local MAX_DOWN_SLOPE = 1.0               -- 2.10.2: yd down per yd across (45 degrees) - steeper is a drop
local STEP_TIMEOUT = 8.0                 -- s for one async gate answer
-- 2.25.0 QUERY BUDGET (user log 2026-10-25 149:54: ~130 Sentinel path requests failed with
-- HTTP 422 in the same second, retried by the library for ~6 s each): stop_all() clears
-- gate.busy, so a fight branch flipping between hold and approach every update started a
-- fresh gate (height) on every flip. Now at most MAX_INFLIGHT of our queries are
-- out at once (a query unanswered after INFLIGHT_TTL s no longer counts - v0.24 retries a 422
-- for ~6 s before it answers), and no new gate starts while a query of the last gate is still
-- unanswered - whether or not stop_all() let go of that gate.
local MAX_INFLIGHT, INFLIGHT_TTL = 8, 8.0
local REJECT_S = 10                      -- a rejected goal cell is not asked again for this long
local LOOK_LOCK, LOOK_REFRESH = 0.35, 0.1
local LOOK_RATE = math.pi * 2 -- at most 360 degrees/second, shortest arc
local RETARGET_YD, RETARGET_S = 2.0, 1.0 -- travel retarget, at most one a second
-- 2.7.1 PACING: the next combat move_to waits MOVE_GAP s after the last one
-- ended; out of reach must last OUT_S before COMBAT_HOLD becomes COMBAT_MOVE.
local MOVE_GAP = 0.2
local OUT_S = 0.15
local APPROACH_GAP = 0.35                 -- combat approach keep-count / retarget
local function walk_gap(why)
    return why == "approach into range" and APPROACH_GAP or RETARGET_S
end
-- 2.22.0 (Sentinel, recorded on v0.24 / the 3.7.1 crash rule)
-- 2.66.0: the slack on pvp's attacking band (o.cap) before a claimed "in reach"
-- is refused here. The same REACH_SLACK_YD pvp uses - spell range is measured
-- edge to edge and o.dist centre to centre, so the two combat reaches fit in it.
local REACH_PAD_YD = 5.0
local FRESH_LEG = 1.0                    -- s: a leg younger than this is never stopped
local LOST_WALK = 2.0                    -- s: Sentinel idle this long after our walk began = it ended
local SERVER_BACKOFF = 3.5
local NOMAP_FAILS, NOMAP_HOLD = 5, 20    -- the map watch

-- ------------------------------------------------------------------ access --
local warned = nil                       -- the last "cannot walk" reason said

--- The Sentinel client Auto BG may walk with, resolved at the moment of use
--- (never cached). Nil when the library is missing or this game has no maps
--- (MASTER_FARMER.nav) - said once per reason; nothing moves then.
local inflight = {}                       -- 2.25.0: query token -> sent time
local inflight_token = 0
--- 2.25.0: one of our Sentinel queries goes out: its token (pass it to q_done).
local function q_sent(t)
    inflight_token = inflight_token + 1
    inflight[inflight_token] = t
    return inflight_token
end
local function q_done(tok) if tok then inflight[tok] = nil end end
--- 2.25.0: queries out now (stale ones dropped).
local function q_count(t)
    local n = 0
    for k, sent in pairs(inflight) do
        if t - sent > INFLIGHT_TTL then inflight[k] = nil else n = n + 1 end
    end
    return n
end
M.queries_out = function()
    local ok, t = pcall(core.time)
    return q_count((ok and type(t) == "number") and t or 0)
end
local gate_toks = {}                      -- 2.25.0: the gate's own queries still out
local function gate_q(t) local k = q_sent(t) gate_toks[k] = true return k end
local function gate_out(t)
    q_count(t)
    for k in pairs(gate_toks) do
        if inflight[k] == nil then gate_toks[k] = nil else return true end
    end
    return false
end

local function client()
    local c, why = S.usable()
    if not c then
        if warned ~= why then
            warned = why
            ilog.info("navigation unavailable: %s - Auto BG does not walk", tostring(why))
            pcall(core.log, "[Auto BG] " .. tostring(why) .. " - Auto BG does not walk")
        end
        return nil
    end
    warned = nil
    return c
end
M.client = client
M.nav_bundle = client

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local m = require("follow").m

local function me()
    local ok, p = pcall(core.object_manager.get_local_player)
    if ok and p and m(p, "is_valid") == true then return p end
    return nil
end

local function xyz(p) return { x = p.x, y = p.y, z = p.z or 0 } end
local function cell(p) return string.format("%d:%d:%d", math.floor(p.x / 4), math.floor(p.y / 4), math.floor((p.z or 0) / 4)) end
local function d3(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local vec3 = nil                         -- common/geometry/vector_3 (look_at_position takes a vec3)
do
    local ok, lib = pcall(require, "common/geometry/vector_3")
    if ok and type(lib) == "table" then vec3 = lib end
end

local mh = nil                           -- movement_handler (colon methods)
do
    local ok, lib = pcall(require, "common/utility/movement_handler")
    if ok and type(lib) == "table" then mh = lib end
end
local release_pending = false
local function mh_call(name, ...)
    if not mh or type(mh[name]) ~= "function" then return false end
    local ok = pcall(mh[name], mh, ...)
    if ok and (name == "unlock_look_at" or name == "resume_movement") then release_pending = true end
    return ok
end

local function swimming()
    local okc, ch = pcall(function() return core.character end)
    if not okc or type(ch) ~= "table" or type(ch.is_swimming) ~= "function" then return false end
    local ok, v = pcall(ch.is_swimming)
    return ok and v == true
end

-- indoors needs two identical reads 1 s apart (doorways flicker)
local indoor = { value = false, last = nil, t = -1e9 }
local function ledge(p, t)
    if t - indoor.t >= 1.0 then
        indoor.t = t
        local v = m(p, "is_indoors") == true
        if indoor.last == v then indoor.value = v end
        indoor.last = v
    end
    return indoor.value and LEDGE_IN or LEDGE_OUT
end

-- ---------------------------------------------------------------- settings --
-- 2.22.0: Sentinel's UI owns its tuning and the launcher its server / map set -
-- Auto BG writes no navigation setting. set_active / set_avoid / set_driver stay
-- for their callers (bg.lua, bgnav.lua) and only remember the choice.
local applied = { active = false }
local avoid_box = false                  -- 2.15.0: the Object avoidance box (no effect on Sentinel)
function M.set_avoid(v) avoid_box = v ~= false end
function M.avoid_box() return avoid_box end
-- 2.40.0: the Settings box "Approach A*" (on by default); AS.ON is the code kill switch
local astar_box = true
function M.set_astar(v) astar_box = v ~= false end
AS.enabled_fn = function() return astar_box ~= false end
function M.set_active(on) applied.active = on == true end
function M.set_driver(_) end

-- -------------------------------------------------------------------- keys --
local function keys_up()
    -- 2.65.0: never while a Sentinel walk runs (AGENTS.md: no strafe / turn keys
    -- under a walk). Called right after a hand-over or a deferred stop, when the
    -- walk is often still going; navsm itself never presses these keys, so
    -- skipping the release costs nothing.
    local c = client()
    if c and S.moving(c) then return end
    for _, k in ipairs({ "turn_left_stop", "turn_right_stop", "strafe_left_stop", "strafe_right_stop" }) do
        local f = core.input and core.input[k]
        if type(f) == "function" then pcall(f) end
    end
end

-- 2.22.0: no sharp-turn pause any more (Sentinel steers by itself; rule 4) - the
-- table stays for the tests, turn_release for its callers
local turn = { on = false, t = 0, trust = 0, key = nil }
M._turn = turn
M.turn_release = function() end

-- --------------------------------------------------------------- map watch --
local mapw = { ok = 0, fails = 0, until_t = -1e9, told = {}, key = nil }
M._mapw = mapw                           -- read by the tests

local function map_key()
    local okm, map = pcall(core.get_map_id)
    local oki, inst = pcall(core.get_instance_id)
    return tostring(okm and map or "?") .. "/" .. tostring(oki and inst or "?"), okm and map or nil
end

--- A server text that names the map (not "Position not on navmesh", which is one point).
local function names_map(err)
    if type(err) ~= "string" then return false end
    local e = err:lower()
    if e:find("map_not_loaded", 1, true) then return true end
    return e:find("map", 1, true) ~= nil and (e:find("not", 1, true) ~= nil or e:find("unknown", 1, true) ~= nil
        or e:find("no ", 1, true) ~= nil or e:find("missing", 1, true) ~= nil)
end

local function map_ok()
    mapw.ok, mapw.fails, mapw.until_t = mapw.ok + 1, 0, -1e9
end

--- A path / height / walk refused. Only counts while this map has given no path yet.
local function map_fail(code, err)
    local direct = names_map(err) or code == "map_not_loaded"
    if not direct then return end -- HTTP 422 describes geometry, not missing map coverage.
    mapw.fails = mapw.fails + 1
    if direct then mapw.ok = 0 end
    mapw.fails = NOMAP_FAILS - 1         -- after the hold one more refusal blocks again
    mapw.until_t = now() + NOMAP_HOLD
    local key, map = map_key()
    if not mapw.told[key] then
        mapw.told[key] = true
        local msg = string.format("AXIOM Navigation finds no path on this map (map %s%s) - its server may have no "
            .. "navmesh for this battleground. Auto BG does not walk here (asks again every %d s)",
            tostring(map or "?"), err and (", server: " .. tostring(err)) or "", NOMAP_HOLD)
        ilog.info("%s", msg)
        pcall(core.log, "[Auto BG] " .. msg)
    end
end
M._map_fail, M._map_ok = map_fail, map_ok

--- True while this map is held as "no navigation map here".
function M.no_map(t) return (t or now()) < mapw.until_t end

-- Dest-Z floor cache (XY only: stacked battleground ramps share a cell).
-- Packed in one table so the chunk stays under LuaJIT's 200-local limit.
local Z = {
    SAME = 2.0, TTL = 8.0, cache = {},
    RETRY = { unreachable = true, no_path = true, start_off_mesh = true, partial_path = true },
}
Z.key = function(p)
    return map_key() .. string.format(":%d:%d", math.floor((p.x or 0) / 2), math.floor((p.y or 0) / 2))
end
Z.cached = function(p, t)
    local st = Z.cache[Z.key(p)]
    if st and (t or now()) - st.t <= Z.TTL and type(st.list) == "table" then return st.list, st end
    return nil, st
end
Z.store = function(p, t, list)
    local k = Z.key(p)
    local st = Z.cache[k]
    if not st then
        st = { tried = {} }
        Z.cache[k] = st
    end
    st.t, st.list = t or now(), list or {}
    return st
end
--- Walkable floor at dest XY: the guessed layer when that XY is on it, else
--- the player's layer (stacked WSG roof vs ground), else nearest to the guess.
Z.pick = function(floors, guess_z, player_z)
    if type(floors) ~= "table" or #floors == 0 then return nil end
    local function nearest(z)
        local best, bd = floors[1], math.abs(floors[1] - z)
        for i = 2, #floors do
            local d = math.abs(floors[i] - z)
            if d < bd then best, bd = floors[i], d end
        end
        return best, bd
    end
    local gz = tonumber(guess_z) or 0
    local pz = tonumber(player_z) or gz
    local gbest, gd = nearest(gz)
    if gd <= Z.SAME then return gbest end
    local pbest, pd = nearest(pz)
    if pd <= Z.SAME then return pbest end
    return gbest
end
M._pick_floor = Z.pick
Z.next = function(g)
    local list, st = Z.cached(g, now())
    if not list or not st then return nil end
    st.tried = st.tried or {}
    st.tried[#st.tried + 1] = g.z
    for i = 1, #list do
        local v, fresh = list[i], true
        for j = 1, #st.tried do
            if math.abs(v - st.tried[j]) <= Z.SAME then fresh = false break end
        end
        if fresh then return v end
    end
    return nil
end

-- -------------------------------------------------------------------- gate --
local gate = { busy = false, token = 0, cell = nil, t = 0 }
-- Retire obsolete requests without cancelling Sentinel's own in-flight path.
function gate.want(goal, purpose, guid, moved_yd)
    local key = map_key() .. "|" .. tostring(purpose) .. "|" .. tostring(guid)
    if gate.intent ~= key or not gate.goal or d3(gate.goal, goal) >= (moved_yd or 5) then
        gate.busy, gate.token = false, gate.token + 1
        gate.intent, gate.goal = key, xyz(goal)
    end
end
local function rejection_key(p, origin)
    local start = origin or m(me(), "get_position")
    return map_key() .. "|" .. (start and cell(start) or "?") .. ">" .. cell(p)
end
local rejected = {}                      -- cell -> until
-- 2.34.0 (user log 2026-10-26: "HTTP 422: No path found between positions" every ~10 s for
-- 3 minutes): a cell refused again and again was asked again every REJECT_S (10 s) - each
-- ask ~6 s of library retries. Each repeat refusal of the same cell DOUBLES its wait, up
-- to REJECT_MAX_S; a walk that arrives clears the count.
local REJECT_MAX_S = 120
local rejected_n = {}                    -- cell -> refusals in a row
local function reject_cell(p, t, origin)
    local k = rejection_key(p, origin)
    local n = (rejected_n[k] or 0) + 1
    rejected_n[k] = n
    local wait = math.min(REJECT_MAX_S, REJECT_S * 2 ^ (n - 1))
    rejected[k] = (t or now()) + wait
    if n >= 3 then
        ilog.write("reject_" .. k, 10, "goal %.0f %.0f %.0f has no path %d times - not asked for %d s", p.x, p.y, p.z or 0, n, wait)
    end
    return wait
end
M._reject_cell, M._rejected_n = reject_cell, rejected_n

-- 2.61.0 (session log 2026-10-28: ~45 "HTTP 422: No path found between
-- positions" in one Warsong Gulch match, two retries each at 2 s and 4 s -
-- about four minutes of the match spent waiting on path requests the server was
-- never going to answer).
--
-- 2.34.0 built the backoff above for this exact log line, but nothing was
-- reaching it:
--   * walk_end only called reject_cell for HARD[code], and HARD is
--     `unreachable` alone - a `no_path` / `start_off_mesh` / `partial_path`
--     ending backed nothing off. Fixed below, where NOPATH now backs off too.
--   * and an off-mesh goal does not always END in a failure: the library
--     retries for ~6 s and then SNAPS to the nearest mesh point, so the
--     callback reports SUCCESS. walk_end then went down the success branch and
--     CLEARED the cell's refusal count, so the same spot was asked again a
--     minute later, at full price, for the whole match.
--
-- So the retries themselves are the signal, not the ending. The library's own
-- state says when they are running (S.path_pending: awaiting_path / repathing),
-- and the timing is documented - retry 2 at 2 s, retry 3 at 4 s - so a walk
-- still waiting SLOW_PATH_S after the move_to has been refused at least once.
-- That cell is then not asked again for SLOW_WAIT_S.
--
-- This is a THROTTLE, not a veto: it only slows how often a hard spot is asked
-- for, the goal itself is untouched, and the pickers at the two sites that read
-- `rejected` already step to another point. Sentinel stays the only thing that
-- walks, as always.
local SLOW_PATH_S = 4.0                  -- past retry 2 (2 s) and into retry 3 (4 s)
local SLOW_WAIT_S = 20                   -- no fixed doubling: a snap-success is not a refusal
local function mark_slow(p, t)
    if type(p) ~= "table" or type(p.x) ~= "number" then return end
    local k = rejection_key(p)
    local untl = (t or now()) + SLOW_WAIT_S
    if (rejected[k] or 0) >= untl then return end
    rejected[k] = untl
    ilog.write("slow_" .. k, 20, "goal %.0f %.0f %.0f is still waiting for a path after %.0f s "
        .. "(the server is retrying) - not asked again for %d s", p.x, p.y, p.z or 0, SLOW_PATH_S, SLOW_WAIT_S)
end
local slow_token = nil                   -- the walk already counted as slow
M._mark_slow = mark_slow
M._slow = function() return slow_token end

-- 2.11.2 APPROACH FALLBACK (log 2026-10-21 19:47, Warsong Gulch base: 30+
-- drop_at_goal / unreachable / no_path in a row - the point max_range short of
-- the enemy on the straight line lay on another floor, and the player never
-- closed in): each refused approach point moves the next one closer to the
-- enemy (its floor). In range, or a new target, starts over at full range.
local APPROACH_STEPS = { 1.0, 0.5, 0.2 }
local APPROACH_MIN_YD = 3
local approach = { guid = nil, level = 1, fails = 0 }
-- 2.11.4: APPROACH_FAILS refusals on one enemy -> it is not approached for
-- UNREACHABLE_S (pvp.lua passes over it; still fought once in range and sight).
local APPROACH_FAILS, UNREACHABLE_S = 4, 15
local unreachable = {}                   -- guid string -> until
local function approach_refused()
    local t = now()
    if approach.last_guid == approach.guid and t - (approach.last_fail or -1e9) < 0.5 then return end
    approach.last_guid, approach.last_fail = approach.guid, t
    approach.level = math.min(approach.level + 1, #APPROACH_STEPS)
    approach.fails = approach.fails + 1
    if approach.guid and approach.fails >= APPROACH_FAILS then
        unreachable[approach.guid] = now() + UNREACHABLE_S
        ilog.write("unreachable_" .. approach.guid, 5, "enemy not reachable (%d approaches refused) - passed over for %d s",
            approach.fails, UNREACHABLE_S)
        approach.guid, approach.level, approach.fails = nil, 1, 0
    end
end
--- 2.11.4: true while the enemy with this guid is passed over as an approach goal.
function M.unreachable(guid)
    return guid ~= nil and (unreachable[tostring(guid)] or 0) > now()
end
M._approach = approach                   -- read by the tests

local note_path_fail                    -- 2.11.6 (defined with the escape bookkeeping)
local NOPATH = { no_path = true, start_off_mesh = true, unreachable = true, partial_path = true }

local function reject(why, goal, t, origin)
    gate.busy = false
    local base = tostring(why):gsub("^unreachable_", "")
    if NOPATH[base] or NOPATH[tostring(why)] then note_path_fail(base, goal) end
    if gate.purpose == "approach" then approach_refused() end
    reject_cell(goal, t, origin)                              -- 2.34.0: doubling
    M.stats.rejected = M.stats.rejected + 1
    M.last_reject = why
    ilog.write("gate_" .. why, 5, "movement gate: %s - goal %.0f %.0f %.0f not walked", why, goal.x, goal.y, goal.z or 0)
end

-- 2.13.7 (crash 2026-10-22 18:09, the game closed right after leave_battlefield):
-- a navigation answer can come in after the port call, while the world unloads.
-- main.lua clears this flag from the port arm through the loading screen
-- (set_render_ok): no new walk, no player read from an answer until the player
-- reads valid again.
local render_ok = true
M.world_ok = function() return render_ok end

-- 2.21.1: a server code (server_timeout, ...) is the server's, not the goal's.
-- The goal cell is not rejected; no new request goes out for SERVER_BACKOFF s,
-- then is_server_available() gates it.
local SERVER_CODES = { server_down = true, server_timeout = true, map_not_loaded = true }
local server_until = -1e9
local function server_trouble(code)
    if not SERVER_CODES[tostring(code)] then return false end
    server_until = now() + SERVER_BACKOFF
    M.last_reject = "server: " .. tostring(code)
    return true
end
M.server_backoff_left = function() return math.max(0, server_until - now()) end

-- 2.17.0: while Sentinel recovers from stuck, our walk is not replaced unless the
-- goal moved RECOVER_KEEP_YD (its own recovery runs to its end).
local RECOVER_KEEP_YD = 8
M.recovering = function()
    local c = client()
    return c ~= nil and S.recovering(c)
end

-- 2.17.0 APPROACH PICK: APPROACH_BEARINGS candidate points round the enemy at
-- the wanted range, one S.find_path each (2.22.0: Sentinel has no batch query;
-- 6 bearings instead of 8, asked together, at most every PICK_FRESH_S s). A
-- complete path counts; a partial one counts too when its END is within the
-- opener's range of the enemy (an enemy off the navmesh) - that end is then
-- walked as a normal goal. Cheapest wins: path length + PICK_HEIGHT_COST per yd
-- of height off the enemy (line of sight).
local APPROACH_BEARINGS = { 0, 45, -45, 100, -100, 180 }
-- 2.26.0 (user log 2026-10-25 157:56: 18 path queries at once, all "No path found between
-- positions" - each a ~6 s library retry): the straight-line point is asked ALONE first; the
-- other bearings only when it has no path. Every candidate without a path is remembered
-- (rejected for REJECT_S), so the next pick does not ask it again.
local PICK_FRESH_S, PICK_MOVE_YD, PICK_HEIGHT_COST = 2.0, 3.0, 2.0
local PICK_STUCK_COST = 40              -- 2.19.0: yd added for a path crossing a stuck spot
local pick = { key = nil, t = -1e9, epos = nil, busy = false, busy_t = -1e9, token = 0, result = nil, pt = nil, bearing = nil }
M._pick = pick                           -- read by the tests
M.stats.picks, M.stats.partial_ends, M.stats.recover_keeps = 0, 0, 0

local function path_len(points)
    local n = 0
    for i = 2, #points do n = n + d3(points[i - 1], points[i]) end
    return n
end

--- "ready", point | "wait" | "none" | "nobatch" (no path query on this client).
local approach_pick
approach_pick = function(c, mp, o, want, t)
    local key = tostring(m(o.unit, "get_guid")) .. "|" .. tostring(approach.level) .. "|" .. string.format("%.1f", want)
    key = key .. "|" .. map_key() .. "|" .. cell(mp)
    if pick.key == key and pick.result and pick.epos and d3(pick.epos, o.pos) <= PICK_MOVE_YD
        and t - pick.t < PICK_FRESH_S then
        return pick.result, pick.pt
    end
    if pick.busy and (pick.key ~= key or not pick.epos or d3(pick.epos, o.pos) > PICK_MOVE_YD) then
        pick.busy, pick.token = false, pick.token + 1
    end
    if pick.busy and t - pick.busy_t < STEP_TIMEOUT then return "wait" end
    if q_count(t) + #APPROACH_BEARINGS > MAX_INFLIGHT then return "wait" end       -- 2.25.0
    local base = math.atan2(mp.y - o.pos.y, mp.x - o.pos.x)
    local cands, bearings = {}, {}
    local line_only = pick.line_failed ~= key                     -- 2.26.0: the line first
    for _, deg in ipairs(APPROACH_BEARINGS) do
      if (deg == 0) == line_only then
        local a = base + math.rad(deg)
        local pt = { x = o.pos.x + math.cos(a) * want, y = o.pos.y + math.sin(a) * want, z = o.pos.z or 0 }
        local fl = Z.cached(pt, t)
        local hz = fl and Z.pick(fl, pt.z, mp.z)
        if hz then pt.z = hz end
        if (rejected[rejection_key(pt)] or 0) <= t and not bgpaths.in_stuck(pt) then      -- 2.19.0: never into a stuck spot
            cands[#cands + 1], bearings[#bearings + 1] = pt, deg
        end
      end
    end
    if #cands == 0 and line_only then
        -- the line point is a known no-path cell: straight to the other bearings
        pick.line_failed = key
        return approach_pick(c, mp, o, want, t)
    end
    if #cands == 0 then
        pick.key, pick.t, pick.epos, pick.result, pick.pt = key, t, xyz(o.pos), "none", nil
        return "none"
    end
    pick.key, pick.epos = key, xyz(o.pos)
    pick.busy, pick.busy_t, pick.token = true, t, pick.token + 1
    local token, epos, from = pick.token, xyz(o.pos), xyz(mp)
    local accept = (tonumber(o.maxr) or 0) > 0 and (o.maxr - 0.5) or (want + 1)
    local results, left, sent_any = {}, #cands, false
    local function finish()
        pick.busy = false
        local best, best_cost, best_deg, best_partial = nil, nil, nil, false
        for i = 1, #cands do
            local r = results[i]
            local pts = r and r.points
            if not (type(pts) == "table" and #pts >= 2) then
                reject_cell(cands[i], nil, from)                                   -- 2.26.0 / 2.34.0: not asked again soon
            end
            if type(pts) == "table" and #pts >= 2 then
                map_ok()
                local partial = type(r.info) == "table" and r.info.partial == true
                local goal = cands[i]
                if partial then
                    local e = pts[#pts]
                    goal = (type(e) == "table" and type(e.x) == "number" and d3(e, epos) <= accept) and xyz(e) or nil
                end
                if goal and bgpaths.in_stuck(goal) then goal = nil end
                if goal then
                    local cost = path_len(pts) + math.abs((goal.z or 0) - (epos.z or 0)) * PICK_HEIGHT_COST
                    if bgpaths.path_hits_stuck(pts, from) then cost = cost + PICK_STUCK_COST end
                    if not best_cost or cost < best_cost then
                        best, best_cost, best_deg, best_partial = goal, cost, bearings[i], partial
                    end
                end
            end
        end
        if not best and line_only then
            -- 2.26.0: the line had no path - the other bearings on the next pick
            pick.line_failed, pick.key, pick.result = key, nil, nil
            return
        end
        if best and line_only then pick.line_failed = nil end
        pick.key, pick.t, pick.epos = key, now(), epos
        pick.result, pick.pt, pick.bearing = best and "ready" or "none", best, best_deg
        if best then
            M.stats.picks = M.stats.picks + 1
            if best_partial then M.stats.partial_ends = M.stats.partial_ends + 1 end
            if best_deg ~= 0 or best_partial then
                ilog.write("approach_pick", 5, "approach: %s at %d deg round the enemy%s", best_partial and "a partial path's end"
                    or "a point", best_deg or 0, best_partial and " (the enemy is off the navmesh)" or "")
            end
        end
    end
    for i = 1, #cands do
        local qt = q_sent(t)
        local sent = S.find_path(c, from, cands[i], function(pts, ok, info)
            q_done(qt)
            if token ~= pick.token or results[i] ~= nil then return end
            results[i] = { points = ok and pts or nil, info = info }
            left = left - 1
            if left == 0 and pick.busy then finish() end
        end)
        if sent then
            sent_any = true
        elseif results[i] == nil then
            q_done(qt)
            results[i] = { points = nil }
            left = left - 1
        end
    end
    if not sent_any then pick.busy = false return "nobatch" end
    if left == 0 and pick.busy then finish() end
    if pick.busy then return "wait" end
    if pick.result == nil then return "wait" end                  -- 2.26.0: the other bearings next
    return pick.result, pick.pt
end

-- A graveyard descent is an intentional one-way exit, not a general cliff policy.
-- Capture the actual resurrection position instead of guessing coordinates/map.
local graveyard_exit = nil
function M.graveyard_exit(pos, team, t)
    graveyard_exit = nil
    if team ~= 1 or not pos then return end
    graveyard_exit = { pos = xyz(pos), world = map_key(), until_t = (t or now()) + 90 }
    ilog.info("Alliance graveyard exit armed at %.1f %.1f %.1f (90s)", pos.x, pos.y, pos.z)
    rejected = {} -- an earlier cliff refusal must not block this newly permitted exit
end
local function graveyard_drop(a, b)
    local g = graveyard_exit
    if not g then return false end
    local p = me()
    local pos = p and m(p, "get_position")
    if now() > g.until_t or map_key() ~= g.world or not pos or m(p, "is_dead") == true
        or (pos.x-g.pos.x)^2 + (pos.y-g.pos.y)^2 > 90^2 or pos.z < g.pos.z - 25 then
        ilog.info("Alliance graveyard exit ended at %.1f %.1f %.1f", pos and pos.x or 0, pos and pos.y or 0, pos and pos.z or 0)
        graveyard_exit = nil
        return false
    end
    -- Only downward segments on the nearby graveyard face; other cliffs stay blocked.
    local allowed = a and b and a.z > b.z and a.z <= g.pos.z + 6 and b.z >= g.pos.z - 40
        and (a.x-g.pos.x)^2 + (a.y-g.pos.y)^2 <= 90^2
        and (b.x-g.pos.x)^2 + (b.y-g.pos.y)^2 <= 115^2
    if allowed then
        ilog.write("graveyard_drop", 5, "Alliance graveyard descent allowed: %.1f -> %.1f (anchor %.1f)", a.z, b.z, g.pos.z)
    end
    return allowed
end

--- Run the gate on `goal`, then `on_pass(points, via)`. False when it cannot start now.
--- `leg_yd` is unused (kept so callers of the 2.30.0 signature still compile).
local function run_gate(c, p, goal, unit, t, on_pass, _)
    if not render_ok then return false end   -- 2.13.7: no walk through a port / loading screen
    if gate.busy and t - gate.t < STEP_TIMEOUT then return false end
    if gate.busy then                    -- 2.9.0: an answer that never came: that goal is dropped
        gate.busy, gate.token = false, gate.token + 1
        M.last_reject = "timeout"
    end
    local requested = xyz(goal)
    goal = xyz(goal)
    if (rejected[rejection_key(goal)] or 0) > t then return false end
    if t < server_until then return false end             -- 2.21.1: server back-off
    -- 1. server
    if not S.server_up(c) then
        server_until = t + SERVER_BACKOFF
        M.last_reject = "server not available"
        ilog.write("gate_server", 10, "movement gate: the navigation server is not answering - waiting")
        return false
    end
    -- 2. a navigation map here (2.22.0 map watch)
    if M.no_map(t) then
        M.last_reject = "no navigation map here"
        return false
    end
    -- 3. the goal unit
    if unit ~= nil and (m(unit, "is_valid") ~= true or m(unit, "is_dead") == true) then return false end
    local swim = swimming()
    -- Dest Z is snapped for every walk, including combat. The callback holds
    -- only copied {x,y,z} (crash 2026-11-02 18-26 closed over a freed unit).
    local snap_z = not swim
    if snap_z and (gate_out(t) or q_count(t) + 1 > MAX_INFLIGHT) then
        M.stats.gate_budget = (M.stats.gate_budget or 0) + 1
        return false
    end
    if not snap_z and q_count(t) >= MAX_INFLIGHT then
        M.stats.gate_budget = (M.stats.gate_budget or 0) + 1
        return false
    end
    M.stats.gates = M.stats.gates + 1
    gate.busy, gate.t, gate.token = true, t, gate.token + 1
    local token = gate.token
    local mp = xyz(m(p, "get_position") or goal)
    local lg = ledge(p, t)
    local world = map_key()
    local function live()
        if token ~= gate.token or not gate.busy then return false end
        local current = me()
        local pos = current and m(current, "get_position")
        if world ~= map_key() or not pos or d3(pos, mp) > 8 then
            gate.busy, gate.token = false, gate.token + 1
            return false
        end
        return true
    end
    local function pass(points, via)
        gate.busy = false
        M.stats.passed = M.stats.passed + 1
        on_pass(points, via)
    end
    -- 3.0.0: dest Z on walkable terrain, then Sentinel move_to plans. No find_path
    -- pre-query (Sentinel plans the path).
    -- 3.3.0: combat / unit walks snap dest Z too. Missing height still move_to
    -- (Sentinel snaps). Stacked floors prefer the player's layer when the
    -- guessed enemy Z is not on this XY.
    local function apply_floors(floors)
        if not live() then return end
        local z = Z.pick(floors, goal.z, mp.z)
        if type(z) ~= "number" then
            ilog.write("gate_no_height", 10, "movement gate: no floor at the goal - AXIOM plans anyway")
            return pass({ mp, goal })
        end
        if math.abs(z - goal.z) > Z.SAME then
            ilog.write("gate_floor", 10, "movement gate: dest z %.1f -> floor %.1f", goal.z, z)
        end
        goal.z = z
        local drop = (mp.z or 0) - z
        local gflat = math.sqrt((goal.x - mp.x) ^ 2 + (goal.y - mp.y) ^ 2)
        if drop > lg and drop > gflat * MAX_DOWN_SLOPE and not graveyard_drop(mp, goal) then
            return reject("drop_at_goal", requested, now(), mp)
        end
        if gflat > 0 and (z - mp.z) / gflat > MAX_CLIMB then
            ilog.write("gate_climb", 10, "movement gate: steep climb to the goal - AXIOM plans the path")
        end
        pass({ mp, goal })
    end
    local function step4()
        if not snap_z then return pass({ mp, goal }) end
        local cached = Z.cached(goal, now())
        if cached then return apply_floors(cached) end
        local qh = gate_q(now())
        local sent = S.floors(c, goal, function(floors)
            q_done(qh)
            Z.store(goal, now(), floors)
            apply_floors(floors)
        end)
        if sent then return end
        sent = S.height(c, goal, function(z)
            q_done(qh)
            local list = type(z) == "number" and { z } or {}
            Z.store(goal, now(), list)
            apply_floors(list)
        end)
        if not sent then q_done(qh) pass({ mp, goal }) end
    end
    local okv = pcall(step4)
    if not okv then gate.busy = false return false end
    return true
end

-- ------------------------------------------------------------ start holds --
local mount_ids = nil                    -- spell id -> true, built once
local function mount_set()
    if mount_ids then return mount_ids end
    mount_ids = {}
    local okc, n = pcall(core.spell_book.get_mount_count)
    if okc and type(n) == "number" then
        for i = 1, n do
            local oki, info = pcall(core.spell_book.get_mount_info, i)
            if oki and type(info) == "table" and type(info.spell_id) == "number" then mount_ids[info.spell_id] = true end
        end
    end
    return mount_ids
end

local heal_ids = nil                     -- the plugin's own heal list (pvp_rot.HEALS_BY_CLASS) as ids
local function heal_set(p)
    if heal_ids and next(heal_ids) ~= nil then return heal_ids end
    heal_ids = {}
    local okr, H = pcall(require, "pvp_rot")
    local oks, spells = pcall(require, "spells")
    local list = okr and type(H) == "table" and H.HEALS_BY_CLASS and H.HEALS_BY_CLASS[m(p, "get_class")] or nil
    if type(list) == "table" and oks and type(spells) == "table" and type(spells.find_name) == "function" then
        for _, name in ipairs(list) do
            local okf, id = pcall(spells.find_name, name)
            if okf and type(id) == "number" then heal_ids[id] = true end
        end
    end
    return heal_ids
end

local cast_hold = { why = nil, end_ms = nil, after = 0 }
local function game_ms()
    local ok, t = pcall(core.game_time)
    return (ok and type(t) == "number") and t or nil
end

--- Why a NEW walk may not start now (nil = it may).
local function start_hold(p)
    local mt = package.loaded["mount"]
    if mt and type(mt.pending) == "function" and mt.pending(p) then return "mount attempt" end
    local channel = m(p, "is_channelling_spell") == true
    local casting = m(p, "is_casting_spell") == true
    if casting or channel then
        local id = channel and m(p, "get_active_channel_spell_id") or m(p, "get_active_spell_id")
        if type(id) == "number" and mount_set()[id] then return "mount cast" end
        local tgt = m(p, "get_active_spell_target")
        local why = nil
        if tgt ~= nil and m(tgt, "is_valid") == true then
            local enemy = m(p, "is_enemy_with", tgt) == true
            if enemy and m(tgt, "is_player") == true then
                why = "cast at an enemy player"
            elseif not enemy then
                local inc = m(tgt, "get_incoming_heals_from", p)
                if (type(inc) == "number" and inc > 0) or (type(id) == "number" and heal_set(p)[id]) then why = "heal on an ally" end
            end
        end
        if why then
            local e = channel and m(p, "get_active_channel_cast_end_time") or m(p, "get_active_spell_cast_end_time")
            cast_hold.why, cast_hold.end_ms, cast_hold.after = why, type(e) == "number" and e or nil, 2
            return why
        end
    end
    if cast_hold.why then
        local now_ms = game_ms()
        if cast_hold.end_ms and now_ms and now_ms <= cast_hold.end_ms then return cast_hold.why end
        if cast_hold.after > 0 then                 -- not on the tick it ends, nor the next: one start after
            cast_hold.after = cast_hold.after - 1
            return cast_hold.why
        end
        cast_hold.why = nil
    end
    return nil
end
M.hold = nil                             -- this update's start hold (nil = none)
M.frozen_enabled = true                  -- the frozen-position ladder (the test harness turns it off)

-- ------------------------------------------------------------- the walks --
local frozen_clear_block, frozen_after_stuck      -- 2.9.0 (defined with the frozen sample)
local walk = { active = false, goal = nil, t = -1e9, leg_t = -1e9, token = 0, why = nil, done = nil,
    ended_t = -1e9, handover = false }
M._walk = walk                           -- read by the tests
local stop_req = nil                     -- { t, reason }: a stop waiting for a safe moment
local HARD = { unreachable = true }
local GIVE_UP = { max_stuck_exceeded = true, max_repath_exceeded = true }

--- One of our walks ended (its callback, or the pulse for a walk closed without one).
-- 2.26.0: a follow walk Sentinel dropped (no path - "No path found between positions"
-- answered after ~6 s of library retries) is not re-sent for FOLLOW_FAIL_S
local FOLLOW_FAIL_S = 4.0
local follow_fail_until = -1e9
-- 2.34.0: a follow walk dropped again and again (a raid member on a ledge / in a spot
-- with no path) backs off twice as long each time, up to FOLLOW_FAIL_MAX_S; arriving resets
local FOLLOW_FAIL_MAX_S = 60
local follow_fails = 0
local function follow_backoff(t)
    follow_fails = follow_fails + 1
    follow_fail_until = (t or now()) + math.min(FOLLOW_FAIL_MAX_S, FOLLOW_FAIL_S * 2 ^ (follow_fails - 1))
end
M.follow_backoff_left = function() return math.max(0, follow_fail_until - now()) end

local function walk_end(g, success, code, done)
    S.note_route_result(client(), success)
    if not success and walk.why == "follow" then follow_backoff() end          -- 2.34.0: doubling
    -- 2.61.0: did this walk sit in the library's path retries?
    local was_slow = slow_token ~= nil and slow_token == walk.token
    if was_slow then
        slow_token = nil
        mark_slow(g)                     -- even on success: the snap cost ~6 s
    end
    if success then
        follow_fails = 0
        -- 2.61.0: ...but a cell that needed retries does NOT get its count wiped.
        -- Clearing it on a snap-success is what let the same spot be asked again
        -- at full price all match.
        if not was_slow then
            rejected_n[rejection_key(g)] = nil                            -- 2.34.0: reached - its count starts over
        end
    end
    walk.active, walk.handover = false, false
    walk.ended_t = now()
    code = tostring(code or (success and "arrived" or "failed"))
    if success then
        map_ok()
    else
        server_trouble(code)                                   -- 2.21.1: back off, the goal stays
        -- 2.61.0: NOPATH as well as HARD. HARD is `unreachable` alone, so a
        -- `no_path` ending - the 422 the server actually answers with - backed
        -- nothing off and the cell was asked again every time it came up.
        if HARD[code] or NOPATH[code] then reject_cell(g) end    -- 2.34.0: doubling
        if walk.why == "approach into range" and (HARD[code] or NOPATH[code]) then
            approach_refused()
        end
        if code == "unreachable" or code == "map_not_loaded" or names_map(code) then map_fail(code, code) end
    end
    if not render_ok then return end          -- 2.13.7: an answer during a port - nothing read
    if not success then
        ilog.write("navsm_end_" .. code, 5, "walk (%s) to %.0f %.0f %.0f ended: %s", tostring(walk.why), g.x, g.y, g.z or 0, code)
        if NOPATH[code] then note_path_fail(code, g) end            -- 2.11.6 / 2.12.2
        if GIVE_UP[code] then
            reject_cell(g)                                           -- remembered for this session's gate
            frozen_after_stuck(g)
        end
    end
    pcall(bgpaths.on_walk_end, success == true, code)        -- 2.12.0: path memory
    if done then pcall(done, success == true, code) end
end

local function issue_move(c, goal, why, t, done, force)
    if not force and (S.path_pending(c) or (walk.t and t - walk.t < walk_gap(why))) then return false end
    if not render_ok then return false end   -- 2.13.7
    walk.token = walk.token + 1
    local token = walk.token
    local g = xyz(goal)
    local was = walk.active
    walk.active, walk.goal, walk.t, walk.leg_t, walk.why, walk.done, walk.handover = true, g, t, t, why, done, false
    walk.enemy_pos, walk.pending_enemy_pos = walk.pending_enemy_pos, nil      -- 2.10.2: the enemy when it was sent
    stop_req = nil                           -- a new walk replaces a pending stop
    pcall(bgpaths.on_walk_start, token)       -- 2.12.0: path memory (one stuck confirm per cell per walk)
    local label = tostring(why)
    local land_route = not swimming() and not label:find("combat", 1, true)
        and (label:find("group", 1, true) or label:find("objective", 1, true) or label:find("roam", 1, true)) ~= nil
    -- 3.16.0: mount = true for a long walk that should ride (mount.want_ride: never a chase)
    local ride = false
    do
        local mt = package.loaded["mount"]
        local p = me()
        if mt and type(mt.want_ride) == "function" and p then
            local okr, yes = pcall(mt.want_ride, p, g, label, t)
            if not okr then ilog.write("ride_err", 60, "mount.want_ride error: %s", tostring(yes)) end
            ride = okr and yes == true
        end
    end
    local ok = S.move_to(c, g, function(success, reason)
        if token ~= walk.token then return end
        if not success then
            local code = tostring(reason or "failed")
            if Z.RETRY[code] and render_ok then
                local nxt = Z.next(g)
                if nxt then
                    local c2 = client()
                    ilog.write("navsm_floor_retry", 5, "walk (%s) ended %s at z %.1f - trying floor %.1f",
                        tostring(walk.why), code, g.z or 0, nxt)
                    if c2 and issue_move(c2, { x = g.x, y = g.y, z = nxt }, walk.why, now(), done, true) then
                        return
                    end
                end
            end
        end
        walk_end(g, success, reason, done)
    end, land_route, ride)
    if not ok then
        if token == walk.token then walk.active = false end
        return false
    end
    M.stats.moves = M.stats.moves + 1
    if was then M.stats.retargets = M.stats.retargets + 1 end
    ilog.write("navsm_move_" .. tostring(why), 3, "move_to (%s) %.0f %.0f %.0f%s", tostring(why), g.x, g.y, g.z,
        was and " (retarget)" or "")
    return true
end

-- 2.40.0 LOCAL APPROACH A*: one off-mesh leg toward an enemy the navmesh cannot
-- reach - Sentinel's move_direct to a single waypoint the A* search found with
-- rays (never a steering key). Tracked like any of our walks (walk.token), so a
-- retarget / stop / in-range cancels it. The gate (find_path / height) is skipped
-- on purpose: the A* already judged the leg walkable, and the navmesh has no path.
local ASTAR_LEG_GAP = 1.0                 -- s between two legs (the <=1 req/s rule)
local astar_guid = nil                    -- the enemy the running A* is reaching
local function issue_direct(c, goal, why, t, done)
    if not render_ok or swimming() then return false end
    walk.token = walk.token + 1
    local token = walk.token
    local g = xyz(goal)
    walk.active, walk.goal, walk.t, walk.leg_t, walk.why, walk.done, walk.handover = true, g, t, t, why, done, false
    stop_req = nil
    local ok = S.move_direct(c, g, function(success, reason)
        if token ~= walk.token then return end
        walk_end(g, success, reason, done)
    end)
    if not ok then
        if token == walk.token then walk.active = false end
        return false
    end
    M.stats.moves = M.stats.moves + 1
    ilog.write("navsm_direct_" .. tostring(why), 3, "move_direct (%s) %.0f %.0f %.0f", tostring(why), g.x, g.y, g.z)
    return true
end
AS.leg_fn = function(x, y, z)
    local c = client()
    local p = me()
    if not c or not p then return false end
    if M.hold or start_hold(p) then return false end          -- a cast / mount hold: no leg now
    if walk.active and S.moving(c) and now() - (walk.leg_t or -1e9) < ASTAR_LEG_GAP then return false end
    return issue_direct(c, { x = x, y = y, z = z }, "astar approach", now())
end

--- Start (or report) a local A* approach to `pt` (a point short of an off-mesh
--- enemy). cb on failure refuses the approach so the usual hold / pass-over runs.
local function start_astar(c, o, pt, t)
    if not AS.enabled() or AS.active() then return AS.active() end
    local p = me()
    local mp = p and m(p, "get_position")
    if not mp or not pt then return false end
    local started = AS.start(pt, function(ok)
        if not ok and not M.hold then approach_refused() end
    end)
    if started then
        astar_guid = tostring(m(o.unit, "get_guid"))
        M.stats.astar = (M.stats.astar or 0) + 1
        ilog.write("astar_start", 5, "approach A*: enemy off the navmesh %.0f yd - a local path", d3(mp, pt))
    end
    return started
end

--- A stop may go out now: the walk follows its path and is not fresh.
local function safe_to_stop(c)
    if S.path_pending(c) then return false end
    return now() - (walk.leg_t or -1e9) >= FRESH_LEG
end

--- Stop Sentinel's walk (ours): at once when safe, else deferred to the pulse
--- unless `force` (Stop / GUI close / unload).
local function nav_stop(c, reason, force)
    if AS.active() then AS.cancel(reason or "stop") astar_guid = nil end   -- 2.40.0: end any local approach A*
    walk.token = walk.token + 1          -- the stopped walk's callback, should one come, is ignored
    local was = walk.active
    walk.active, walk.handover = false, false
    if was then
        walk.ended_t = now()
        pcall(bgpaths.on_walk_end, false, "cancelled")      -- nothing learned from a stopped walk
    end
    if not c or (not S.moving(c) and not S.path_pending(c)) then stop_req = nil return end
    if force == true or safe_to_stop(c) then
        S.stop(c)
        stop_req = nil
        M.stats.stops = M.stats.stops + 1
    else
        if not stop_req then M.stats.deferred_stops = M.stats.deferred_stops + 1 end
        stop_req = stop_req or { t = now(), reason = reason, next_t = now() + 0.5 }
    end
end
M._stop_req = function() return stop_req end   -- the tests

--- Every update: the deferred stop, and a walk Sentinel ended without a callback.
-- 2.43.0 CHECK_PATH (user: "check_path (running-path validation)"): while a walk of
-- ours runs, the path Sentinel is following is validated every CHECK_GAP s, and an
-- unambiguous "no longer valid" asks for a SOFT re-plan at once (no stop, so the run
-- never pauses) instead of waiting for the stuck ladder. Never on a fresh leg or while
-- a path request is in flight (the crash rule), never through a hold or a pending stop,
-- and never over an A* approach leg. The adapter answers nil for any shape it cannot
-- read, and nil never re-plans - a spurious re-plan is worse than a late one.
local CHECK_GAP = 2.0
local check_t, check_logged = -1e9, false
local function check_running_path(c, t)
    if t - check_t < CHECK_GAP then return end
    if not walk.active or stop_req or M.hold or AS.active() then return end
    if walk.why == "astar approach" or walk.why == "approach into range" then return end
    if not S.moving(c) or S.path_pending(c) then return end
    if t - (walk.leg_t or -1e9) < FRESH_LEG then return end
    local p = me()
    local mp = p and m(p, "get_position")
    if not mp then return end
    local pts = S.current_path(c)
    if type(pts) ~= "table" or #pts < 2 then return end
    check_t = t
    local token, world = walk.token, map_key()
    S.check_path(c, mp, pts, function(verdict, shape)
        local current = client()
        if token ~= walk.token or world ~= map_key() or not walk.active or not render_ok
            or M.hold or stop_req or not current or S.path_pending(current) or S.recovering(current) then return end
        if not check_logged then
            check_logged = true
            ilog.write("navsm_check_shape", 300, "check_path first answer: %s", tostring(shape))
        end
        if verdict ~= false then return end
        if S.soft_replan(current, "check_path") then
            M.stats.checks = (M.stats.checks or 0) + 1
            ilog.write("navsm_check_replan", 10, "check_path: the running path is no longer valid - soft re-plan")
        end
    end)
end

-- Stop-only drain: no path checks, A*, rays, recovery, facing or new movement.
local function drain_stop(c, t)
    if not stop_req then return end
    if not S.moving(c) and not S.path_pending(c) then
        stop_req = nil
    elseif not S.path_pending(c) and t - (walk.leg_t or -1e9) >= FRESH_LEG
        and t >= (stop_req.next_t or 0) then
        stop_req.next_t = t + 0.5
        if S.stop(c) then
            M.stats.stops = M.stats.stops + 1
            ilog.write("navsm_deferred_stop", 5, "deferred stop sent (%s)", tostring(stop_req.reason))
            stop_req = nil
        end
    end
end
function M.drain(t)
    local c = client()
    if c then drain_stop(c, t or now()) end
end
local function pulse(c, t)
    check_running_path(c, t)
    drain_stop(c, t)
    if walk.active and t - walk.t >= LOST_WALK and not S.moving(c) then
        local st = S.state(c)
        local g = walk.goal or { x = 0, y = 0, z = 0 }
        walk.token = walk.token + 1
        M.stats.lost = M.stats.lost + 1
        ilog.write("navsm_lost", 5, "walk (%s) ended without a callback (state %s)", tostring(walk.why), tostring(st))
        if walk.why == "follow" then follow_backoff(t) end                          -- 2.26.0 / 2.34.0
        walk_end(g, st == "arrived", st == "arrived" and "arrived" or "closed", walk.done)
    end
end

--- A gated walk to `goal`. True while it runs / is being checked.
local function gated_walk(c, p, goal, unit, why, t, done, _, retarget_ok)
    gate.want(goal, why, unit and m(unit, "get_guid"))
    local position = m(p, "get_position")
    if not unit and position and d3(position, goal) <= 2 then
        if walk.active then nav_stop(c, "at destination") end
        return false
    end
    if S.path_pending(c) or t - walk.t < walk_gap(why) then return walk.active end
    if M.hold then return false end      -- 2.9.0: no new walk through a cast / heal / mount hold
    local busy = S.moving(c)
    -- 2.17.0: Sentinel's stuck recovery runs to its end
    if walk.active and busy and walk.goal and d3(walk.goal, goal) < RECOVER_KEEP_YD and S.recovering(c) then
        M.stats.recover_keeps = M.stats.recover_keeps + 1
        return true
    end
    if walk.active and busy and (retarget_ok or walk.handover) then
        -- 2.10.0 APPROACH: the caller decided; a handed-over walk is replaced at once
    elseif walk.active and busy then
        -- a walk runs: replaced only for a goal that moved, at most once a second
        if walk.goal and d3(walk.goal, goal) < RETARGET_YD then return true end
        if t - walk.t < RETARGET_S then return true end
    elseif busy and not stop_req then
        return true                       -- someone's walk (the Sentinel UI): no second one
    end
    if not gate.busy then gate.purpose = (why == "approach into range") and "approach" or nil end
    return run_gate(c, p, goal, unit, t, function(points, via)
        local c2 = client()
        if not c2 or M.hold or not render_ok then return end
        frozen_clear_block()
        issue_move(c2, via or (points and points[#points]) or goal, via and (tostring(why) .. " - detour round a stuck spot") or why, now(), done)
    end) or gate.busy
end

-- ---------------------------------------------------------------- handler --
local look = { locked = false, t = -1e9 }
local out_since = nil
local cast_pause = false
local function unlock()
    if look.locked then mh_call("unlock_look_at", 0) end
    look.locked, look.angle, look.t = false, nil, -1e9
    if cast_pause then mh_call("resume_movement", 0) cast_pause = false end
end

-- ------------------------------------------------------------------ follow --
local fol = { active = false, name = nil, stopped_t = -1e9, unit = nil, blocked = nil, standing = false }
local near_set = nil                     -- the follow distance in use (2.9.0)
local FOLLOW_GAP = 0.75                   -- 2.8.0: s between a follow stop and the next start of the same player
local FOLLOW_CHECK_S, FOLLOW_DETOUR_S = 1.0, 5.0   -- 2.19.0: follow path vs stuck spots; our own walk that long
local FOLLOW_RETARGET_YD, FOLLOW_RETARGET_S = 1.5, 1.0   -- moving leader, at most one request a second
local FOLLOW_HYST = 1.5                  -- 2.22.0: yd past the follow distance before a standing follower walks again

--- 2.19.0: Sentinel's current path from the waypoint being walked on, the player first.
local function follow_path_ahead(c, p)
    local path = S.current_path(c)
    if type(path) ~= "table" or #path < 1 then return nil end
    local idx = S.path_index(c) or 1
    local mp = m(p, "get_position")
    local out = {}
    if mp then out[1] = xyz(mp) end
    for i = math.max(1, idx), #path do
        local q = path[i]
        if type(q) == "table" and type(q.x) == "number" then out[#out + 1] = xyz(q) end
    end
    return #out >= 2 and out or nil
end

--- Follow off. `hand`: its walk is handed to the next walk (not stopped - the
--- next move_to replaces it).
local function follow_stop(c, hand)
    if fol.active then fol.stopped_t, M.stats.follow_stops = now(), (M.stats.follow_stops or 0) + 1 end
    if walk.active and walk.why == "follow" then
        if hand then walk.handover = true else nav_stop(c, "follow off") end
    end
    -- 2.13.3: the frozen ladder's own choice (override) ends with its follow
    fol.active, fol.name, fol.override, fol.standing = false, nil, false, false
end

--- One follow tick: stand inside the follow distance, else a move_to to the
--- ally - retargeted once it moved FOLLOW_RETARGET_YD, at most every FOLLOW_RETARGET_S s.
local function follow_walk(c, p, unit, t)
    local up, mp = m(unit, "get_position"), m(p, "get_position")
    if not up or not mp then return end
    local near = near_set or 3
    local d = d3(up, mp)
    local mine = walk.active and walk.why == "follow"
    if d <= near then
        if mine then nav_stop(c, "follow: in range") end
        fol.standing = true
        return
    end
    if M.hold then return end                -- 2.9.0: no move_to through a cast / heal / mount hold
    if t < follow_fail_until then return end                     -- 2.26.0: a dropped follow walk backs off
    if not mine then
        if fol.standing and d <= near + FOLLOW_HYST then return end
        if M.no_map(t) or t < server_until or not render_ok then return end
        if not S.server_up(c) then server_until = t + SERVER_BACKOFF return end
        if S.moving(c) and not walk.active and not stop_req then return end   -- someone's walk
        fol.standing = false
        local dest = xyz(up)
        local fl = Z.cached(dest, t)
        local hz = fl and Z.pick(fl, dest.z, mp.z)
        if hz then dest.z = hz end
        issue_move(c, dest, "follow", t)
        return
    end
    if walk.goal and d3(walk.goal, up) >= FOLLOW_RETARGET_YD and t - walk.t >= FOLLOW_RETARGET_S then
        if S.recovering(c) and d3(walk.goal, up) < RECOVER_KEEP_YD then
            M.stats.recover_keeps = M.stats.recover_keeps + 1
            return
        end
        local dest = xyz(up)
        local fl = Z.cached(dest, t)
        local hz = fl and Z.pick(fl, dest.z, mp.z)
        if hz then dest.z = hz end
        issue_move(c, dest, "follow", t)
    end
end

--- A follow of `name` starts (the walk on this update).
local function start_follow(c, p, unit, name, t, override)
    fol.active, fol.name, fol.unit, fol.last_name, fol.override, fol.standing = true, name, unit, name, override == true, false
    M.state = "FOLLOW"
    M.stats.follows = M.stats.follows + 1
    follow_walk(c, p, unit, t)
end

local function stop_all(c, reason, force)
    M.combat_target, M.combat_enemies = nil, nil
    S.invalidate()
    pick.busy, pick.token, pick.result = false, pick.token + 1, nil
    unlock()                                 -- 2.7.1: look lock and cast pause released too
    follow_stop(c)
    if AS.active() then AS.cancel(reason or "stop_all") astar_guid = nil end   -- 2.40.0: end A* between legs too
    -- force only on Stop / GUI close / unload (M.stop_all). Holds keep the
    -- FRESH_LEG deferral so a combat pause cannot stop() a path-pending walk.
    if walk.active or (c and S.moving(c)) then nav_stop(c, reason or "auto_bg", force == true) end
    walk.active, walk.handover = false, false
    gate.busy, gate.token = false, gate.token + 1
    keys_up()
    M._esc_cancel()
end

-- --------------------------------------------------------------- escape --
-- 2.11.6 GRAVEYARD ESCAPE (a move_direct to a random_point when every path from one
-- spot failed): 2.22.0 - gone. move_direct and nav_client:random_point are not
-- verified on Sentinel v0.24, and Sentinel snaps off-mesh starts and recovers by
-- itself (no straight-line fallback walker, port rule 2). The failure count stays:
-- ESC_FAILS failures from one spot toward goals ESC_SPREAD apart are logged once
-- (where the bot stands cut off), and the walks keep going through the gate.
local ESC_FAILS, ESC_WINDOW_S, ESC_SPOT_YD = 5, 20, 3
local ESC_SPREAD = math.rad(45)
local esc = { spot = nil, fails = 0, first_t = 0, goals = {}, ngoals = 0, active = false, next_t = -1e9,
    tries = 0, token = 0, bearings = {} }
M._esc = esc                             -- read by the tests
M.stats.escapes = 0

local function esc_d2(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return dx * dx + dy * dy
end

local function my_pos()
    local p = me()
    local pos = p and m(p, "get_position")
    return pos and xyz(pos) or nil
end

note_path_fail = function(code, goal)
    if not render_ok then return end           -- 2.13.7: no player read through a port
    local pos = my_pos()
    if not pos then return end
    local t = now()
    if not esc.spot or esc_d2(pos, esc.spot) > ESC_SPOT_YD * ESC_SPOT_YD or t - esc.first_t > ESC_WINDOW_S then
        esc.spot, esc.fails, esc.first_t, esc.goals, esc.ngoals, esc.bearings = pos, 0, t, {}, 0, {}
    end
    esc.fails = esc.fails + 1
    local gk = (type(goal) == "table" and type(goal.x) == "number") and cell(goal) or ("?" .. esc.fails)
    if not esc.goals[gk] then esc.goals[gk], esc.ngoals = true, esc.ngoals + 1 end
    if type(goal) == "table" and type(goal.x) == "number" and esc_d2(goal, esc.spot) > 1 then
        esc.bearings[#esc.bearings + 1] = math.atan2(goal.y - esc.spot.y, goal.x - esc.spot.x)
    end
end
M._note_path_fail = function(code, goal) note_path_fail(code, goal) end   -- the tests

function M._esc_cancel()
    if esc.active then esc.active, esc.token = false, esc.token + 1 end
end
function M.escaping() return esc.active end

--- 2.11.7: two failed goals at least ESC_SPREAD apart in bearing.
local function esc_spread()
    local b = esc.bearings
    if #b < 2 then return #b == 0 and esc.ngoals >= 2 end
    for i = 1, #b do
        for j = i + 1, #b do
            local d = math.abs(b[i] - b[j])
            if d > math.pi then d = 2 * math.pi - d end
            if d >= ESC_SPREAD then return true end
        end
    end
    return false
end

--- Every update: the cut-off-spot check (said once per spot, nothing walked).
local function esc_tick(p, t)
    local pos = my_pos()
    if esc.spot and pos and esc_d2(pos, esc.spot) > 8 * 8 then        -- off the spot for good
        esc.spot, esc.fails, esc.goals, esc.ngoals, esc.tries, esc.bearings = nil, 0, {}, 0, 0, {}
    end
    if esc.fails >= ESC_FAILS and esc.ngoals >= 2 and t - esc.first_t <= ESC_WINDOW_S and esc_spread() then
        ilog.write("cut_off", 30, "every path from %.0f %.0f %.0f failed (%d answers, %d goals) - AXIOM recovers on its own; "
            .. "no straight-line walk", esc.spot.x, esc.spot.y, esc.spot.z or 0, esc.fails, esc.ngoals)
        esc.fails, esc.goals, esc.ngoals, esc.bearings = 0, {}, 0, {}
        esc.tries = esc.tries + 1
    end
end

--- Render callback: the movement handler's own pump (no other work).
function M.on_render()
    if render_ok and mh_call("on_render") then release_pending = false end
end
function M.release_pending() return release_pending end
-- Only main's safe render callback may drain scheduled releases. Navigation
-- callbacks remain quiet throughout this drain; no travel or drawing runs.
function M.drain_render()
    if release_pending and mh_call("on_render") then
        release_pending = false
        ilog.info("match-end movement-handler releases processed by render")
    end
end
--- 2.7.1: main.lua says each update whether the player is there (no loading screen).
function M.set_render_ok(v, passive)
    v = v == true
    if render_ok and not v and not passive then unlock() end
    if render_ok ~= v then
        gate.busy, gate.token = false, gate.token + 1
        pick.busy, pick.token, pick.result = false, pick.token + 1, nil
    end
    render_ok = v
    S.set_quiet(not v)                       -- 2.30.0: Sentinel answers dropped through a port / loading screen
end

-- ------------------------------------------------------------------ events --
local regen = { disabled = false, enabled = false }
function M.on_event(name)
    if name == "PLAYER_REGEN_DISABLED" then regen.disabled = true
    elseif name == "PLAYER_REGEN_ENABLED" then regen.enabled = true end
end

-- -------------------------------------------------------- frozen position --
local frz = { pos = nil, t = 0, step = 0, after_stuck = false, failed_pt = nil, retarget = false, mode = nil }
M._frz = frz                             -- read by the tests
local STUCK_DEFAULT = { outdoor = 1.5, indoor = 2.0, swim = 2.5 }

local function stuck_window()
    if swimming() then return STUCK_DEFAULT.swim end
    return indoor.value and STUCK_DEFAULT.indoor or STUCK_DEFAULT.outdoor
end

local function hdist2(a, b)
    if type(a.squared_dist_to_ignore_z) == "function" then
        local ok, v = pcall(a.squared_dist_to_ignore_z, a, b)
        if ok and type(v) == "number" then return v end
    end
    local dx, dy = a.x - b.x, a.y - b.y
    return dx * dx + dy * dy
end

frozen_clear_block = function() fol.blocked = nil end
frozen_after_stuck = function(goal)
    frz.step = math.max(frz.step, 1)
    frz.after_stuck = true
    frz.failed_pt = goal
end

--- 2.9.0 step 2: the next party member in slot order (seen, alive, not us, not an enemy).
-- 2.11.4: every member that froze is remembered FROZEN_MEMBER_S - the ladder never
-- switches back to one of them, and M.follow does not start one again.
local FROZEN_MEMBER_S = 20
local frozen_members = {}                -- guid string -> until
M._frozen_members = frozen_members       -- read by the tests
local function member_frozen(guid, t)
    return guid ~= nil and (frozen_members[guid] or 0) > (t or now())
end
local function switch_member(c, p, t)
    local okp, list = pcall(function() return require("follow").party_records() end)   -- 2.14.0
    local failed = fol.unit and tostring(m(fol.unit, "get_guid")) or nil     -- 2.11.2: strings
    local my = tostring(m(p, "get_guid"))
    local tn = now()
    if failed then frozen_members[failed] = tn + FROZEN_MEMBER_S end
    local orig_name, orig_pos = fol.name, fol.unit and m(fol.unit, "get_position") or nil
    if okp and type(list) == "table" then
        for _, mem in ipairs(list) do
            local o = type(mem) == "table" and mem.object or nil
            if o ~= nil and m(o, "is_valid") == true and m(o, "is_dead") ~= true and type(mem.name) == "string"
                and tostring(m(o, "get_guid")) ~= failed and tostring(m(o, "get_guid")) ~= my and m(p, "is_enemy_with", o) ~= true
                and not member_frozen(tostring(m(o, "get_guid")), tn) then
                follow_stop(c, true)
                start_follow(c, p, o, mem.name, t, true)
                ilog.info("frozen while following %s - following %s now", tostring(orig_name), mem.name)
                return true
            end
        end
    end
    -- nobody else: stay stopped until the original player moves or a new path passes the gate
    follow_stop(c)
    if orig_name then fol.blocked = { name = orig_name, pos = orig_pos and xyz(orig_pos) or nil } end
    M.state = "IDLE"
    ilog.info("frozen while following %s - no other party member to try (in sight, not frozen), waiting", tostring(orig_name))
    return false
end

--- 2.9.0 step 3 (2.22.0: no kite / flee / random_point - not verified on v0.24): a
--- point NEW_POINT_YD beside the player, away from the enemy first, through the gate.
local NEW_POINT_YD = 6
local NEW_POINT_BEARINGS = { 60, -60, 120, -120, 0, 180 }
local function new_combat_point(c, p, t)
    local mp = m(p, "get_position")
    if not mp then return end
    local failed = frz.failed_pt or walk.goal
    follow_stop(c, true)                 -- 2.10.3: never a move_to while a follow runs
    if walk.active then walk.handover = true end
    frz.retarget = true                  -- pvp: another valid enemy from its own list, if any
    local tgt = M.combat_target
    local tpos = tgt and m(tgt, "get_position") or nil
    local base = tpos and math.atan2(mp.y - tpos.y, mp.x - tpos.x) or ((tonumber(m(p, "get_rotation")) or 0) + math.pi)
    for _, deg in ipairs(NEW_POINT_BEARINGS) do
        local a = base + math.rad(deg)
        local pt = { x = mp.x + math.cos(a) * NEW_POINT_YD, y = mp.y + math.sin(a) * NEW_POINT_YD, z = mp.z or 0 }
        local near_failed = failed and hdist2(pt, failed) < 4 and math.abs((pt.z or 0) - (failed.z or 0)) < 2
        if not near_failed and (rejected[rejection_key(pt)] or 0) <= t and not bgpaths.in_stuck(pt) then
            gated_walk(c, p, pt, nil, "frozen: a new point beside", t)
            return
        end
    end
end

local function frozen_action(c, p, t)
    -- 2.19.0: the frozen spot is blacklisted (bgpaths stuck cell) - every walk paths round it
    do
        local fp = m(p, "get_position")
        if fp then
            local r = bgpaths.confirm_frozen(xyz(fp))
            if r then ilog.write("frozen_stuck", 5, "stuck spot blacklisted at %.0f %.0f (radius %.0f yd)", r.cx, r.cy, r.radius) end
        end
    end
    -- 2.11.7: a freeze of the other kind (combat after follow, or back) starts its own ladder
    local kind = (M.state == "COMBAT_HOLD" or M.state == "COMBAT_MOVE" or M.state == "APPROACH") and "combat" or "follow"
    if frz.mode and frz.mode ~= kind then frz.step, frz.mode = 0, nil end
    frz.step = frz.after_stuck and math.max(frz.step, 2) or (frz.step + 1)
    frz.after_stuck = false
    M.stats.frozen = (M.stats.frozen or 0) + 1
    if frz.step == 1 or not frz.mode then frz.mode = kind end
    if frz.step == 1 then
        if walk.active and walk.goal and S.moving(c) then
            -- a fresh path to the same goal (a second move_to re-plans; no stop)
            issue_move(c, walk.goal, walk.why, t, walk.done)
            ilog.write("frozen_replan", 5, "position frozen - a fresh path to the same goal")
        elseif fol.active and fol.unit and m(fol.unit, "is_valid") == true then
            local up = m(fol.unit, "get_position")
            local unit = fol.unit
            follow_stop(c, true)
            M.state = "IDLE"
            if up then gated_walk(c, p, up, unit, "frozen: path to the followed player", t, nil, nil, true) end
            ilog.write("frozen_follow", 5, "position frozen while following - a gated path to the player")
        end
        return
    end
    if frz.mode == "follow" then
        switch_member(c, p, t)
    else
        new_combat_point(c, p, t)
    end
end

--- Every update (after the hold): the frozen-position sample.
local function frozen_tick(c, p, t, controlled)
    -- 2.10.1: the follower standing inside its distance is not a move that failed -
    -- a follow counts only while the followed player is past it + 3 yd
    local requested = S.moving(c)
    if not requested and fol.active and fol.unit then
        local up, mp = m(fol.unit, "get_position"), m(p, "get_position")
        if up and mp and d3(up, mp) > (near_set or 3) + 3 then requested = true end
    end
    local casting = m(p, "is_casting_spell") == true or m(p, "is_channelling_spell") == true
    -- 2.17.0: Sentinel recovering from stuck is not frozen - its own recovery runs first
    -- 2.65.0: nor is a walk still waiting for its path - standing still then is
    -- the server thinking, and re-issuing the walk every window reset walk.t,
    -- so the 2.61.0 slow-path throttle (SLOW_PATH_S) could never fire
    if not requested or M.hold or casting or controlled then
        frz.pos = nil                     -- not attempting / not a failed path
        return false
    end
    local pos = m(p, "get_position")
    if not pos then return false end
    if frz.after_stuck and not S.recovering(c) and not S.path_pending(c) then
        frozen_action(c, p, t)
        frz.pos, frz.t = xyz(pos), t
        return true
    end
    if not frz.pos then frz.pos, frz.t = xyz(pos), t return false end
    local d2 = hdist2(pos, frz.pos)
    if d2 >= 9 then                       -- 3 yd travelled
        frz.pos, frz.t, frz.step, frz.failed_pt, frz.mode = xyz(pos), t, 0, nil, nil
        fol.override = false              -- pvp's own choice of ally applies again
        return false
    end
    if S.recovering(c) or S.path_pending(c) then return false end
    if t - frz.t < math.max(15, stuck_window()) then return false end
    if d2 < 9 then
        frz.after_stuck = true -- avoid another identical re-plan after library recovery
        frozen_action(c, p, t)
        frz.pos, frz.t = xyz(pos), t      -- one action, then a full window again
        return true
    end
    frz.pos, frz.t = xyz(pos), t
    return false
end

--- pvp: the frozen ladder asked for another target from its own enemy list.
function M.take_retarget()
    local v = frz.retarget
    frz.retarget = false
    return v
end

-- ------------------------------------------------------------- per update --
local where = { map = nil, inst = nil }
local in_combat = false

--- Every update: the deferred stop / lost walk, the map / instance watch, combat edges.
-- 2.33.0 (user: "Remove Raycast and traceline rules ... that Sentinel can use"): the ray
-- walk assistant (trace.lua, Desktop\Helper trace.lua) - Sentinel walking with no progress
-- and the way ahead blocked: a low obstacle is jumped, a wall gets an avoidance zone and a
-- soft re-plan (Sentinel walks round it). One context table, reused.
local TRC = require("trace")
local TRC_CTX = { no_jump = true } -- Sentinel owns all travel keys, including jumps.
-- 2.55.0 (user: "Always dismount when attempting to enter doorways"): mount.lua is
-- required lazily here - it reaches bgnav (which requires this file) inside one of
-- its own functions, so a top-level require would close a load-time cycle.
TRC_CTX.dismount = function()
    local mt = package.loaded["mount"]
    if mt == nil then
        local ok, mod = pcall(require, "mount")
        mt = ok and mod or nil
    end
    local p = me()
    if type(mt) == "table" and p then pcall(mt.dismount, p) end
end
-- 2.65.0: zones are added here and ONE soft re-plan follows the trace tick
-- (M.tick) - a wall gap places up to GAP_ZONES zones in one go, and each used
-- to fire its own path request outside the query budget.
TRC_CTX.avoid = function(p, r, why)
    -- More outdoor clearance; preserve narrow indoor doorways and corridors.
    local player = me()
    if player and m(player, "is_indoors") == false then r = r + 1.0 end
    local c = client()
    local soft_edge = player and m(player, "is_indoors") == false
        and tostring(why):find("^corner") ~= nil
    if c then S.add_zone(c, p, r, soft_edge) end
end

function M.tick(t)
    t = t or now()
    local c = client()
    S.watch_events(c)
    local p = me()
    if not c or not p then return end
    -- 3.16.0: AXIOM's mount_here / dismount_needed are acted on here, on the update
    do
        local mt = package.loaded["mount"]
        if mt and type(mt.ride_tick) == "function" then
            local okr, err = pcall(mt.ride_tick, p, t, S.mount_here(c), S.dismount_needed(c))
            if not okr then ilog.write("ride_err", 60, "mount.ride_tick error: %s", tostring(err)) end
        end
    end
    pulse(c, t)
    -- 2.61.0: our walk is still waiting for a path SLOW_PATH_S after the
    -- move_to - the library is inside its retry ladder (2 s, then 4 s). Counted
    -- once per walk; walk_end turns it into the throttle.
    if walk.active and walk.goal and slow_token ~= walk.token
        and t - (walk.t or t) >= SLOW_PATH_S and S.path_pending(c) then
        slow_token = walk.token
        mark_slow(walk.goal, t)
    end
    -- 2.65.0: not "walking" while the path is still pending - the player stands
    -- still then, and the stall detector placed zones and re-planned mid-request
    TRC_CTX.walking = S.moving(c) and not S.path_pending(c) and not S.recovering(c) and m(p, "is_dead") ~= true
    if TRC_CTX.walking then
        TRC_CTX.no_jump = true
        TRC_CTX.mounted_flying = m(p, "is_flying") == true
        TRC_CTX.riding = m(p, "is_mounted") == true      -- 2.55.0: was never set (no mounted jump either)
    end
    TRC.tick(t, TRC_CTX)
    S.soft_replan(c)
    pcall(AS.tick, t)                        -- 2.40.0: local approach A* - one ray-budgeted slice a frame
    local okm, map = pcall(core.get_map_id)
    local oki, inst = pcall(core.get_instance_id)
    map, inst = okm and map or nil, oki and inst or nil
    if (where.map ~= nil and map ~= where.map) or (where.inst ~= nil and inst ~= where.inst) then
        stop_all(c, "map changed")
        unlock()
        M.state = "IDLE"
        for k in pairs(frozen_members) do frozen_members[k] = nil end      -- 2.11.4: a new battle
        for k in pairs(unreachable) do unreachable[k] = nil end
        rejected = {}
        for k in pairs(rejected_n) do rejected_n[k] = nil end
        mapw.ok, mapw.fails, mapw.until_t = 0, 0, -1e9                      -- 2.22.0: a new map
    end
    where.map, where.inst = map, inst
    if m(p, "is_dead") == true then
        stop_all(c, "player died")
        unlock()
        M.state = "IDLE"
        return
    end
    local cb = m(p, "is_in_combat") == true
    if regen.disabled then cb, regen.disabled = true, false end
    if regen.enabled then regen.enabled = false end
    in_combat = cb
    -- 2.9.0: the start hold first (a cast at an enemy player, a heal, a mount outrank a freeze)
    M.hold = start_hold(p)
    local loc = m(p, "get_loss_of_control_info")
    local controlled = type(loc) == "table" and loc.valid == true
    pcall(esc_tick, p, t)
    if not M.hold and M.frozen_enabled then frozen_tick(c, p, t, controlled) else frz.pos = nil end
end

function M.in_combat() return in_combat end
function M.busy()
    local c = client()
    return (c ~= nil and S.moving(c)) or walk.active or gate.busy
end

--- 2.22.0: the navigation line for the window ("Sentinel: ..."), and whether it can walk.
function M.nav_status()
    local c, why = S.usable()
    if not c then return "AXIOM: " .. tostring(why), false end
    if not S.server_up(c) then return "AXIOM: server not answering", false end
    if M.no_map() then return "AXIOM: no navigation map here (this battleground)", false end
    local txt = M.status_text(M.live_status(c))       -- 2.23.0: the live status
    return "AXIOM: connected" .. (txt and (" - " .. txt) or ""), true
end

-- 2.23.0 LIVE SENTINEL STATUS (restedXP_questing 4.14.0 improvement 11): the
-- walk's progress (get_progress: percent, waypoint i / n) and the distance to
-- its destination (get_destination). Read at most every STATUS.GAP s, on the
-- update tick only (main.lua refresh -> nav_status); the window reads the
-- cached string. nil without a client.
local STATUS = { GAP = 0.5, t = -1e9, v = nil }
M._status = STATUS                       -- read by the tests
function M.live_status(c)
    local t = now()
    if (t - STATUS.t) < STATUS.GAP then return STATUS.v end
    STATUS.t = t
    c = c or S.usable()
    if not c then STATUS.v = nil return nil end
    local v = { progress = S.progress(c), state = S.state(c) }
    local d = S.destination(c)
    local p = my_pos()
    if d and p then v.dest_yd = d3(p, d) end
    STATUS.v = v
    return v
end

--- One line for the window from a status table (no game call), or nil.
function M.status_text(v)
    if type(v) ~= "table" or v.state ~= "navigating" then return nil end
    local parts = {}
    local pr = v.progress
    if pr and pr.total and pr.total > 0 then
        parts[#parts + 1] = string.format("%.0f%% (wp %d/%d)", pr.percent or 0, pr.index or 0, pr.total)
    end
    if v.dest_yd then parts[#parts + 1] = string.format("%.0f yd to go", v.dest_yd) end
    if #parts == 0 then return nil end
    return table.concat(parts, ", ")
end

-- 2.23.0 FLEE (restedXP_questing 4.14.0 improvement 3): a path AWAY from every
-- threat from Sentinel's nav_client:flee, FLEE.DISTANCE yd long. cb(point |
-- nil) - the path's last point (pvp.lua walks there through go_to, the gate
-- included). The first answer of another shape switches fleeing off for the
-- session (logged). True when asked.
local FLEE = { DISTANCE = 30, off = false, said = false }
M.FLEE = FLEE
M.stats.flees = 0
function M.flee(from, threats, cb)
    if FLEE.off or type(from) ~= "table" or type(threats) ~= "table" or #threats < 1 then return false end
    local c = client()
    if not c or M.no_map() then return false end
    local qf = q_sent(now())                  -- 2.30.0: counted like every other query (bg.settled waits for it)
    local asked = S.flee(c, xyz(from), threats, FLEE.DISTANCE, function(pts, ok, info)
        q_done(qf)
        if info and info.shape_bad then
            FLEE.off = true
            if not FLEE.said then
                FLEE.said = true
                ilog.info("AXIOM flee answered in an unknown shape (%s) - fleeing off for this session", tostring(info.got))
            end
            pcall(cb, nil)
            return
        end
        local last = pts and pts[#pts] or nil
        local okx, x, y, z = false, nil, nil, nil
        if last ~= nil then okx, x, y, z = pcall(function() return last.x, last.y, last.z end) end
        if okx and type(x) == "number" and type(y) == "number" then
            M.stats.flees = M.stats.flees + 1
            pcall(cb, { x = x, y = y, z = tonumber(z) or 0 })
        else
            if info and info.error then ilog.write("flee_none", 5, "flee: no point (%s)", tostring(info.error)) end
            pcall(cb, nil)
        end
    end)
    if not asked then q_done(qf) end
    return asked
end

-- -------------------------------------------------------------- the states --
--- FOLLOW: the named party / raid member (not an enemy, alive, valid), out of combat.
--- 2.9.0 (user: "following ally TOO CLOSE"): the follower stands this far off.
-- 2.11.7 FLUID FOLLOW (user: "Keep the players movement fluid when following -
-- prevent run pause run"): ally STANDING (still FOLLOW_STILL_S) - the slider's
-- distance; ally MOVING - min(slider, FOLLOW_MOVING_NEAR), so the follower keeps
-- running instead of stop / start at the edge. 2.22.0: kept by Auto BG itself
-- (the follow walk stops inside it) - nothing is written to the navigation.
local FOLLOW_MOVING_NEAR, FOLLOW_STILL_S = 5, 1.0
local follow_mode = { moving = false, moved_t = -1e9, sent = nil }
M._follow_mode = follow_mode             -- read by the tests

function M.set_follow_distance(yd, ally_moving, t)
    yd = tonumber(yd)
    if not yd then return end
    t = t or now()
    if ally_moving == true then follow_mode.moved_t = t end
    local moving = t - follow_mode.moved_t < FOLLOW_STILL_S
    local near = moving and math.min(yd, FOLLOW_MOVING_NEAR) or yd
    local key = string.format("%.1f|%s", near, moving and "m" or "s")
    if key == follow_mode.sent then return end
    follow_mode.sent, follow_mode.moving, near_set = key, moving, near
    ilog.write("follow_mode", 2, "follow: %s - stands within %.0f yd", moving and "ally moving (keep running)" or "ally standing", near)
end

--- The distance the follower stands within now (nil before the first set_follow_distance).
function M.follow_distance() return near_set end

function M.follow(ally_unit, ally_name, t)
    t = t or now()
    local c = client()
    local p = me()
    if not c or not p then return false end
    if in_combat then return M.hold_idle("in combat") end
    if not ally_unit or m(ally_unit, "is_valid") ~= true or m(ally_unit, "is_dead") == true
        or m(p, "is_enemy_with", ally_unit) == true or type(ally_name) ~= "string" or ally_name == "" then
        follow_stop(c)
        M.state = "IDLE"
        return false
    end
    if M.no_map(t) then                      -- 2.22.0: no navigation map here - no walk
        follow_stop(c)
        M.state = "IDLE"
        return false
    end
    if M.state == "COMBAT_HOLD" or M.state == "COMBAT_MOVE" or M.state == "APPROACH" or M.state == "RETURN" then
        -- RETURN: look unlocked, cast pause resumed, keys up; a combat walk is handed over
        M.state = "RETURN"
        unlock()
        keys_up()
        if walk.active and walk.why ~= "follow" then walk.handover = true end
    end
    -- 2.19.0: the follow path runs into a blacklisted stuck spot - the follow is swapped
    -- for our gated walk (it detours) for FOLLOW_DETOUR_S
    if fol.active and fol.name == ally_name and t - (fol.check_t or -1e9) >= FOLLOW_CHECK_S then
        fol.check_t = t
        local pts = (walk.active and walk.why == "follow") and follow_path_ahead(c, p) or nil
        local hit = pts and bgpaths.path_hits_stuck(pts, xyz(m(p, "get_position") or pts[1]))
        if hit then
            ilog.write("follow_stuck", 5, "follow path runs into a stuck spot at %.0f %.0f - walking round it", hit.cx, hit.cy)
            follow_stop(c, true)
            fol.detour_until, fol.detour_name = t + FOLLOW_DETOUR_S, ally_name
        end
    end
    if fol.detour_until and fol.detour_name == ally_name and t < fol.detour_until then
        local up = m(ally_unit, "get_position")
        if up then gated_walk(c, p, up, ally_unit, "ally (round a stuck spot)", t) end
        M.state = "FOLLOW"
        return true
    end
    if fol.active and fol.name == ally_name then
        M.state = "FOLLOW"
        fol.unit = ally_unit
        follow_walk(c, p, ally_unit, t)
        return true
    end
    -- 2.11.4: a member that froze is not started again for FROZEN_MEMBER_S
    if not fol.active and member_frozen(tostring(m(ally_unit, "get_guid")), t) then return true end
    -- 2.9.0: the frozen ladder's choices stand: its recovery walk, or the member it switched to
    if walk.active and type(walk.why) == "string" and walk.why:sub(1, 7) == "frozen:" then return true end
    if fol.active and fol.override and fol.unit and m(fol.unit, "is_valid") == true and m(fol.unit, "is_dead") ~= true then
        M.state = "FOLLOW"
        follow_walk(c, p, fol.unit, t)
        return true
    end
    if M.hold then return true end           -- 2.9.0: no start through a cast / heal / mount hold
    -- 2.9.0: after a frozen follow with no other party member: wait until that player moved 3 yd
    if fol.blocked and fol.blocked.name == ally_name then
        local up = m(ally_unit, "get_position")
        if up and fol.blocked.pos and d3(up, fol.blocked.pos) < 3 then return true end
        fol.blocked = nil
    end
    -- 2.13.3: a switch to a DIFFERENT player starts the new follow on this update (no
    -- gap); the gap (2.8.0, against stop / start churn) stays for the SAME player
    local switching = fol.active and fol.name ~= ally_name
    if fol.active then follow_stop(c, true) end
    if walk.active and walk.why ~= "follow" then walk.handover = true end
    local same = fol.last_name == ally_name
    if not switching and same and t - fol.stopped_t < FOLLOW_GAP then return true end
    unlock()
    start_follow(c, p, ally_unit, ally_name, t, false)
    ilog.info("following %s (AXIOM move_to, retargeted at most once a second)", ally_name)
    return true
end

--- Nothing to walk to (no ally, an enemy near, resting, mounting): follow off, walk stopped.
-- 3.21.0: face away from `pos` (a table with x / y) for `secs` s while holding in combat. Only the
-- combat hold turns (never during a walk, AGENTS.md section 5); the caller casts once it reads the facing.
local away = { pos = nil, till = -1e9 }
function M.face_away(pos, secs)
    if type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.y) ~= "number" then return false end
    local okt, t = pcall(core.time)
    away.pos, away.till = { x = pos.x, y = pos.y, z = pos.z }, (okt and t or 0) + (tonumber(secs) or 1.5)
    return true
end
function M.facing_away() return away.pos ~= nil end

function M.hold_idle(why)
    local c = client()
    unlock()                                 -- 2.7.1: no look lock / cast pause left behind
    if not c then return false end
    if fol.active or walk.active or gate.busy then stop_all(c, why or "hold") end
    if M.state == "FOLLOW" or M.state == "RETURN" then M.state = "IDLE" end
    return true
end

--- Swap to combat: follow off (its walk handed over), keys up, the old look unlocked.
local function swap(c)
    if M.state == "COMBAT_HOLD" or M.state == "COMBAT_MOVE" or M.state == "APPROACH" then return true end
    if fol.active then follow_stop(c, true) end
    if walk.active then walk.handover = true end
    keys_up()
    unlock()
    M.state = "COMBAT_HOLD"
    M.stats.swaps = M.stats.swaps + 1
    return true
end

-- 2.39.0 (the Orca A* port's _findPath, user 2026-10-27):
--   * CHARGE HOLD: no new combat walk for CHARGE_HOLD_S after our Charge /
--     Intercept / Feral Charge (pvp_rot H.last) - the charge moves the player;
--     a path asked for mid-charge starts from where the player no longer is.
--   * KEPT PATH REFRESH: a running combat walk whose enemy moved 2 yd or less
--     is kept (as before), but at most SKIP_MAX times (one a APPROACH_GAP s) -
--     then a fresh path, as Orca's skips counter does.
local CHARGE_HOLD_S, SKIP_MAX, REFRESH_WAIT = 2.0, 6, 4.0
local CHARGES = { ["Charge"] = true, ["Intercept"] = true, ["Feral Charge"] = true }
local skip = { n = 0, t = -1e9, force_t = nil }
M.stats.charge_holds, M.stats.refreshes = 0, 0
local function charged_recently(t)
    local H = package.loaded["pvp_rot"]
    if type(H) ~= "table" or not CHARGES[H.last] or type(H.last_t) ~= "number" then return false end
    return t - H.last_t >= 0 and t - H.last_t < CHARGE_HOLD_S
end

--- The fight. `o` = { unit, pos, in_reach, sight, melee, enemies }. Returns
--- ready (the swap is done: target and cast), moving (a walk runs / is checked).
function M.combat(o, t)
    if o and o.pos then
        local key = tostring(o.unit and m(o.unit, "get_guid"))
        if gate.target ~= key or not gate.target_pos or d3(gate.target_pos, o.pos) >= 5 then
            gate.busy, gate.token = false, gate.token + 1
            gate.target, gate.target_pos = key, xyz(o.pos)
        end
    end
    t = t or now()
    local c = client()
    local p = me()
    if not c or not p or not o or not o.unit then return false, false end
    M.combat_target, M.combat_enemies = o.unit, o.enemies
    if M.hold and M.state ~= "COMBAT_HOLD" and M.state ~= "COMBAT_MOVE" and M.state ~= "APPROACH" then return false, walk.active end
    swap(c)
    local casting = m(p, "is_casting_spell") == true or m(p, "is_channelling_spell") == true
    -- 2.66.0 (user: "ensure player is within attacking distance ... before changing to
    -- combat movement"): pvp decides the handoff (pvp.lua handoff_ok), and `o.cap` is
    -- the attacking band it decided it with. Checked again here, because this is where
    -- the running Sentinel walk is stopped and the facing is taken on the handler: a
    -- claim of "in reach" from outside that band must approach instead, never hold.
    local in_reach = o.in_reach == true
    if in_reach and type(o.cap) == "number" and o.cap > 0 and type(o.dist) == "number"
        and o.dist > o.cap + (o.strict_range and 0 or REACH_PAD_YD) then
        in_reach = false
        M.stats.reach_rejects = (M.stats.reach_rejects or 0) + 1
        ilog.write("combat_reach", 5, "combat: 'in reach' at %.0f yd with a %.0f yd band - approaching instead",
            o.dist, o.cap)
    end
    if in_reach and o.sight then
        out_since = nil
        -- COMBAT_HOLD: stay; the handler faces the enemy (only while Sentinel is idle)
        if walk.active or (M.state ~= "COMBAT_HOLD" and S.moving(c)) then
            -- 2.10.0: the first tick in range - the walk stops (deferred while fresh)
            nav_stop(c, "in-range")
            walk.ended_t = t
        end
        M.state = "COMBAT_HOLD"
        approach.level, approach.fails = 1, 0   -- 2.11.2: in range - the next approach starts at full range
        if not S.moving(c) then
            -- 2.11.2: look_at_position holds a vec3 copy - nothing goes stale
            local fp = o.pos and m(o.unit, "is_valid") == true and xyz(o.pos) or nil
            -- 3.21.0 FACE AWAY (rot_mage_frost: Blink away from a melee): while asked, the look point is
            -- mirrored through the player - straight away from `away.pos` - and taken at once (no turn rate)
            local away_on = away.pos ~= nil and t < away.till
            if away_on then
                local mp0 = m(p, "get_position")
                if mp0 then
                    local dx0, dy0 = mp0.x - away.pos.x, mp0.y - away.pos.y
                    local l0 = math.sqrt(dx0 * dx0 + dy0 * dy0)
                    if l0 > 0.1 then
                        fp = { x = mp0.x + dx0 / l0 * 10, y = mp0.y + dy0 / l0 * 10, z = mp0.z or fp and fp.z or 0 }
                    end
                end
            elseif away.pos then
                away.pos = nil
            end
            if not fp then
                unlock()
            elseif away_on then
                local v = fp
                if vec3 and type(vec3.new) == "function" then
                    local okv, vv = pcall(vec3.new, fp.x, fp.y, fp.z)
                    if okv and vv then v = vv end
                end
                look.t, look.angle = t, nil
                look.locked = mh_call("look_at_position", LOOK_LOCK, 0, v)
            elseif t - look.t >= LOOK_REFRESH then
                local mp = m(p, "get_position")
                if mp then
                    local dx, dy = fp.x-mp.x, fp.y-mp.y
                    local desired = math.atan2(dy, dx)
                    -- Start from the actual heading: a previous requested angle may not
                    -- have been applied (manual turn, stun, delayed render).
                    local previous = tonumber(m(p, "get_rotation")) or look.angle or desired
                    local dt = look.locked and math.max(0, math.min(t - look.t, 0.25)) or LOOK_REFRESH
                    local delta = (desired - previous + math.pi) % (2 * math.pi) - math.pi
                    local limit = LOOK_RATE * dt
                    look.angle = previous + math.max(-limit, math.min(limit, delta))
                    local radius = math.max(1, math.sqrt(dx*dx + dy*dy))
                    fp = { x = mp.x + math.cos(look.angle)*radius, y = mp.y + math.sin(look.angle)*radius, z = fp.z }
                end
                look.t = t
                local v = fp
                if vec3 and type(vec3.new) == "function" then
                    local okv, vv = pcall(vec3.new, fp.x, fp.y, fp.z)
                    if okv and vv then v = vv end
                end
                look.locked = mh_call("look_at_position", LOOK_LOCK, 0, v)
            end
            if casting and not cast_pause then mh_call("pause_movement", nil, 0) cast_pause = true end
            if not casting and cast_pause then mh_call("resume_movement", 0) cast_pause = false end
        end
        return true, false
    end
    -- 2.40.0: the local approach A* owns movement while it reaches an off-mesh enemy
    -- (it stopped above once the enemy came into reach). A new enemy ends it.
    if AS.active() then
        if astar_guid and tostring(m(o.unit, "get_guid")) ~= astar_guid then
            AS.cancel("new enemy") astar_guid = nil
        else
            M.state = "APPROACH"
            return true, AS.walking()
        end
    end
    if M.hold then return true, walk.active end     -- 2.9.0: a hold keeps the state, no new walk
    if charged_recently(t) then                       -- 2.39.0: CHARGE HOLD
        M.stats.charge_holds = M.stats.charge_holds + 1
        ilog.write("charge_hold", 5, "combat walk: %s just cast - no new path for %.0f s", tostring(package.loaded["pvp_rot"].last), CHARGE_HOLD_S)
        return true, walk.active
    end
    if M.no_map(t) then                              -- 2.22.0: no navigation map here - no walk
        M.state = "COMBAT_HOLD"
        return true, false
    end
    -- COMBAT_MOVE (2.7.1: only once out of reach for OUT_S, and MOVE_GAP after the last walk)
    if M.state == "COMBAT_HOLD" then
        out_since = out_since or t
        if t - out_since < OUT_S then return true, false end
    end
    if not walk.active and t - walk.ended_t < MOVE_GAP then return true, false end
    if M.state ~= "COMBAT_MOVE" then unlock() end
    M.state = "COMBAT_MOVE"
    -- 2.10.0: one walk per goal - not sent again while Sentinel walks it and the
    -- enemy moved 2 yd or less since it was sent; past that, a retarget
    local moving_now = walk.active and S.moving(c)
    local enemy_moved = not (walk.enemy_pos and o.pos and d3(walk.enemy_pos, o.pos) <= 2)
    -- (a refresh under way - its pick / gate still answering - is not skipped again
    -- until its walk starts or REFRESH_WAIT s pass)
    local refreshing = skip.force_t and walk.t < skip.force_t and t - skip.force_t < REFRESH_WAIT
    if moving_now and not walk.handover and not enemy_moved and not refreshing then
        -- 2.39.0: KEPT PATH REFRESH - SKIP_MAX kept paths, then a fresh one
        if t - skip.t < APPROACH_GAP then return true, true end
        skip.t = t
        skip.n = skip.n + 1
        if skip.n <= SKIP_MAX then return true, true end
        skip.n, skip.force_t = 0, t
        M.stats.refreshes = M.stats.refreshes + 1
        ilog.write("combat_refresh", 5, "combat walk: path kept %d times - a fresh path", SKIP_MAX)
    elseif not refreshing then
        skip.n = 0
    end
    -- 2.64.1 (audit): only while the answer can still come. A gate answer dropped (S.quiet
    -- across a player_ready flicker) left gate.busy set, and the STEP_TIMEOUT clean-up lives
    -- in run_gate, which this early return never reached - combat reported "moving" with no
    -- walk until the fight ended. Past STEP_TIMEOUT the walk below runs run_gate, which drops it.
    if gate.busy and t - gate.t < STEP_TIMEOUT then return true, true end
    local mp = m(p, "get_position")
    if not mp or not o.pos then return true, false end
    -- 2.10.0: APPROACH - a point on the line from the enemy to the player at o.approach
    -- yd (1 yd inside the opener's max range; melee 2 yd), never the enemy's own spot
    do
        local ex, ey = mp.x - o.pos.x, mp.y - o.pos.y
        local len = math.sqrt(ex * ex + ey * ey)
        local want = tonumber(o.approach) or (o.melee and 2) or nil
        local eg = tostring(m(o.unit, "get_guid"))           -- a string: fresh reads need not be ==
        if eg ~= approach.guid then approach.guid, approach.level, approach.fails = eg, 1, 0 end
        -- 2.11.5: spell range is 3D - the flat offset leaves room for the height; and
        -- standing on the point still out of range moves the next one a step closer.
        local function scaled(base)
            if not base or base <= APPROACH_MIN_YD then return base end
            local w = math.max(APPROACH_MIN_YD, base * APPROACH_STEPS[approach.level])
            local dz = math.abs((o.pos.z or 0) - (mp.z or 0))
            if dz > 1 then w = math.max(APPROACH_MIN_YD, math.sqrt(math.max(0, w * w - dz * dz))) end
            return w
        end
        local base_want = want
        want = scaled(base_want)
        if want and len > 0.5 and want > APPROACH_MIN_YD and not walk.active and not S.moving(c) then
            local qx, qy = o.pos.x + ex / len * want, o.pos.y + ey / len * want
            if (mp.x - qx) ^ 2 + (mp.y - qy) ^ 2 < 2.5 * 2.5 and approach.level < #APPROACH_STEPS then
                approach.level = approach.level + 1
                want = scaled(base_want)
            end
        end
        if want and len > 0.5 then
            -- (inside the min range the point lies behind the player: it backs off)
            local pt = { x = o.pos.x + ex / len * want, y = o.pos.y + ey / len * want, z = o.pos.z or 0 }
            -- 2.10.2: a running approach is retargeted at most every APPROACH_GAP s
            local running = moving_now and not walk.handover
            if running and t - walk.t < APPROACH_GAP then return true, true end
            -- 3.5.0: Sentinel move_to plans the first combat walk. find_path
            -- bearings only after a walk to this enemy ended with no path.
            if approach.fails > 0 then
                local pst, ppt = approach_pick(c, mp, o, want, t)
                if pst == "wait" then return true, walk.active end
                if pst == "none" then
                    if not walk.active then
                        if start_astar(c, o, pt, t) then
                            M.state = "APPROACH"
                            return true, true
                        end
                        if not M.hold then approach_refused() end
                        M.state = "COMBAT_HOLD"
                        return true, false
                    end
                    return true, true
                end
                if pst == "ready" and ppt then pt = ppt end
            end
            -- 2.11.0: a walked battleground path toward this point, when this
            -- unit's own positions have not been recorded yet
            local guided = bgpaths.step(mp, pt, o.unit)
            if guided then pt = guided end
            M.state = "APPROACH"
            -- 2.11.1: set BEFORE the gate - a gate that answers at once sends the walk
            -- inside gated_walk, and issue_move reads it there
            walk.pending_enemy_pos = xyz(o.pos)
            local started = gated_walk(c, p, pt, o.unit, "approach into range", t, function()
                if M.state == "APPROACH" then M.state = "COMBAT_HOLD" end
            end, nil, true)
            if not started and not walk.active and not gate.busy then
                -- 2.11.1: refused (a rejected cell, a hold): no walk runs, so not APPROACH
                walk.pending_enemy_pos = nil
                -- Gate budgets, cooldowns and cached rejection cells are not new path failures.
                M.state = "COMBAT_HOLD"
                return true, false
            end
            return true, true
        end
    end
    -- 2.10.0: no approach goal (should not happen): hold
    M.state = "COMBAT_HOLD"
    return true, false
end

-- 2.30.0 HANDOFF BACK (user: "seamless handoff combat movement logic"): a fight ended and
-- the bot walks again (raid pack, flag carrier, roam): the COMBAT_HOLD look lock and cast
-- pause are released and the keys go up first - movement_handler must not hold the facing
-- over a Sentinel walk (rule 4). A combat walk still running is handed over: the next
-- move_to replaces it, no stop (the other way round, swap() does the same).
function M.release_combat()
    if M.state == "COMBAT_HOLD" or M.state == "COMBAT_MOVE" or M.state == "APPROACH" or M.state == "RETURN" then
        if AS.active() then AS.cancel("release combat") astar_guid = nil end   -- 2.40.0: the fight ended
        unlock()
        keys_up()
        if walk.active then walk.handover = true end
        out_since = nil
        M.state = "IDLE"
    end
end

-- ROUTE: one Sentinel move_to to the destination after dest-Z snap. Sentinel
-- plans the whole walk. A moving objective must shift ROUTE_MOVED_YD to replace
-- the walk, at most once a second. Combat approaches keep their own gap.
local LEG_YD, LEG_NEXT_YD, ROUTE_MOVED_YD, ROUTE_GAP = 120, 40, 8, 1.0
M.LEG_YD, M.LEG_NEXT_YD = LEG_YD, LEG_NEXT_YD
local rt = { goal = nil, why = nil, points = nil, leg_end = nil, final = false, t = -1e9 }
M._rt = rt                               -- read by the tests
M.stats.legs = 0

--- `points` cut `yd` yd along: the points up to there (the cut point last), and true
--- when the cut is the path's own end.
local function cut_path(points, yd)
    local out = { xyz(points[1]) }
    local run = 0
    for i = 2, #points do
        local a, b = points[i - 1], points[i]
        local s = d3(a, b)
        if run + s >= yd then
            local f = s > 0 and (yd - run) / s or 0
            out[#out + 1] = { x = a.x + (b.x - a.x) * f, y = a.y + (b.y - a.y) * f,
                z = (a.z or 0) + ((b.z or 0) - (a.z or 0)) * f }
            return out, (i == #points and f >= 0.999)
        end
        run = run + s
        out[#out + 1] = xyz(b)
    end
    return out, true
end
M._cut_path = cut_path

--- The route leg being walked (its points, the player's start first), or nil.
function M.route_points()
    if rt.points and walk.active and walk.why == rt.why then return rt.points end
    return nil
end

--- Walk to `pos` with one Sentinel move_to (dest Z snapped by the gate).
function M.route_to(pos, why, t, unit)
    t = t or now()
    local c = client()
    local p = me()
    if not c or not p or type(pos) ~= "table" then return false end
    if M.hold then return walk.active end    -- no new walk through a cast / heal / mount hold
    if fol.active then follow_stop(c, true) end
    M.release_combat()
    if M.state == "FOLLOW" then M.state = "IDLE" end
    if M.no_map(t) or not render_ok then return false end
    local mp = m(p, "get_position")
    if not mp then return false end
    local goal = xyz(pos)
    gate.want(goal, why, unit and m(unit, "get_guid"), ROUTE_MOVED_YD)
    -- Arrival is positional, so an unchanged destination cannot start a new
    -- walk each frame. A moving goal or displacement releases the latch.
    if d3(mp, goal) <= 2 then
        if walk.active then nav_stop(c, "at route destination") end
        return false
    end
    if S.path_pending(c) or t - rt.t < ROUTE_GAP then return walk.active or gate.busy end
    local busy = S.moving(c)
    if walk.active and busy and walk.why == why and rt.goal then
        local moved = d3(rt.goal, goal) >= ROUTE_MOVED_YD
        if not moved then
            if S.recovering(c) then
                M.stats.recover_keeps = M.stats.recover_keeps + 1
            end
            return true
        end
        if t - rt.t < ROUTE_GAP then return true end
    elseif busy and not walk.active and not stop_req then
        return true                       -- someone's walk (the Sentinel UI): no second one
    end
    if gate.busy and t - gate.t < STEP_TIMEOUT then return true end     -- 2.64.1: as in M.combat
    rt.t = t
    -- 2.64.1 (audit): a route walk is not an approach. gate.purpose was only ever written by
    -- gated_walk, so after one "approach into range" every refused route ran
    -- approach_refused() and could mark the last enemy unreachable for 15 s.
    gate.purpose = nil
    return run_gate(c, p, goal, unit, t, function(points, via)
        local c2 = client()
        if not c2 or M.hold or not render_ok then return end
        frozen_clear_block()
        local dest = via or goal
        local leg = { xyz(mp), xyz(dest) }
        -- Only publish route metadata when Sentinel accepted the handoff. A
        -- deferred transition must leave the current walk and its endpoint intact.
        if not issue_move(c2, dest, why, now()) then return end
        rt.goal, rt.why, rt.points, rt.leg_end, rt.final = goal, why, leg, xyz(dest), true
        M.stats.legs = M.stats.legs + 1
        ilog.write("route_leg", 3, "route (%s): move_to %.0f %.0f %.0f (%.0f yd)", tostring(why), dest.x, dest.y, dest.z or 0, d3(mp, dest))
    end) or gate.busy
end

--- A plain gated walk (battlemaster, roam): the follow walk handed over first.
function M.go_to(pos, why, t, unit)
    t = t or now()
    local c = client()
    local p = me()
    if not c or not p or type(pos) ~= "table" then return false end
    if M.hold then return walk.active end    -- 2.9.0
    if fol.active then follow_stop(c, true) end
    M.release_combat()                        -- 2.30.0: out of a fight - look lock / cast pause off first
    if M.state == "FOLLOW" then M.state = "IDLE" end
    return gated_walk(c, p, pos, unit, why, t)
end

--- Stop / unload / loading screen: everything released.
function M.stop_all(reason)
    local c = client()
    stop_all(c, reason, true)
    unlock()
    keys_up()
    M.state = "IDLE"
end

--- Our own walk or gate.
function M.own_walk() return walk.active or gate.busy end
--- 2.67.0: the Sentinel avoidance zones of this match dropped (the end-of-match release).
function M.clear_zones()
    local c = client()
    if not c then return false end
    return S.clear_zones(c)
end
function M.client_busy()
    local c = S.client()
    return c ~= nil and (S.moving(c) or S.path_pending(c))
end

function M.walking()
    local c = client()
    return fol.active or walk.active or gate.busy or (c ~= nil and S.moving(c))
end
function M.following() return fol.active, fol.name end
function M.reset_rejects()
    rejected = {}
    Z.cache = {}
    for k in pairs(unreachable) do unreachable[k] = nil end      -- 2.11.4
end

return M
