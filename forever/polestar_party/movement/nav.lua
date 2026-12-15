-- ============================================================================
-- Master Farmer - Polestar Questing
-- movement/nav.lua - travel through Axiom Navigation
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================
-- 1.10.0 AXIOM PORT (docs/SENTINEL_PORT_GUIDE.md; the reference is
-- an older quest product 4.7.0 movement/nav.lua). Axiom Navigation / Axiom are
-- gone from this layer: no the Axiom client, no the Axiom UI (input driver,
-- stuck window), no query.find_path(s), no exact 5 yd / 15 yd window walk
-- (movement/guide_path is retired), no straight-line fallback walker. Every
-- Axiom call goes through movement/axiom.lua (S.*). Axiom walks its
-- own path: this layer hands it destinations and reads how they end.
--
-- WALK = move_to(target, cb(success, reason)). A new destination while a walk
-- runs is another move_to - Axiom re-plans without stopping (0.12 s,
-- recorded) - at most every RETARGET_GAP s (combat COMBAT_GAP s): one path
-- request a second, never per frame. The same destination (within SAME_DEST
-- yd) while walking is a no-op, so callers can ask every tick.
--
-- WALKS ARE OURS TO TRACK: a walk replaced by a newer move_to, or stopped,
-- gets NO callback (recorded). Each walk carries a token (cur.id); a newer
-- walk or a stop retires it and its callback, should one ever come, is
-- ignored. A walk the Axiom UI ended (no callback) is closed by the pulse
-- from get_state().
--
-- HEIGHTS: an off-mesh target costs ~6 s of library retries before Axiom
-- snaps it (recorded), so an out-of-combat walk of FLOOR_FIRST yd or more asks
-- the navmesh floors there first (get_all_heights, one request per spot,
-- nearest the guess) and walks at that height. A walk that still ends
-- "unreachable" tries the next floor (retry_at_ground). The height found is
-- kept (N.reach_z).
--
-- HOLDS: Axiom has no pause / resume. A hold (a cast, loot, a mana gem)
-- stops the walk and remembers where it went; when the last hold lifts the
-- same destination is walked again.
--
-- STOPS: never on a walk still waiting for its path or younger than
-- FRESH_LEG s (the 2.181.0 / 3.7.1 crash pattern). Such a stop is deferred to
-- the pulse (after the path is ready); a new walk meanwhile replaces it.
--
-- FAILURES: the reason of the last failed walk is kept (last_fail_reason /
-- last_fail_offmesh). "unreachable" twice at one spot in FAIL_WINDOW s
-- blacklists it (movement/zones); "server_timeout" backs off SERVER_BACKOFF s.
-- A walk that ENDED max_stuck_exceeded / unreachable confirms the player's spot
-- as a black point of movement/memory (bookkeeping kept from 1.9.x; it goes to
-- this session's zones too, so the spot is refused at once).
--
-- GUIDE SURFACE (what movement.lua / quest/engine call), mapped on Axiom:
--   waypoint_walk(dest, key)  1.20.0: a guide nav_to (key ignored, no per-key
--                             gate); the quest walker walks the guide's chain
--   step_into(pos)            the last yards into a portal: move_direct (doc)
--   path_ahead(yards)         Axiom's get_current_path from get_path_index
--   replan_fresh / rejoin     the current destination issued again (a fresh
--                             Axiom path from here, no stop)
--   detour(pt) / detour_active  walk pt, then the destination again
--   all_heights(pos, cb)      get_all_heights through the adapter
--   steep_at(points)          slope check of a path's own points (pure)
--   mem_black(rec, why)       a movement/memory black point -> session zones
--
-- NO AXIOM (library missing, no maps for this game version): no movement
-- at all, and the reason is logged (once per reason).
-- ============================================================================

local R = require("movement/core")
local Z = require("movement/zones")
local MT = require("movement/mount")         -- 3.8.0: mount for travel (the 1-60 way)
local MEM = require("movement/memory")       -- 1.9.0: black points (bookkeeping)
local S = require("movement/axiom")       -- 1.10.0: every Axiom call
local EL = require("movement/elevator")      -- 1.22.0 / 1.66.0: Telredor and Aldor Rise lifts
local BT = require("movement/boat")          -- 1.2.32: Stormwind Harbor <-> Auberdine boat
local FR = require("movement/front")         -- 1.2.34: Simple Movement facing / keeping enemies in front
local AS = require("movement/astar")         -- 1.30.0: local A* fallback (opt-in, off by default)

local N = {}

local SAME_DEST = 2.0          -- yd: the same destination
local SAME_DEST_GUIDE = 6.0    -- 1.67.0: guide / npc walks retarget less (talk/accept jitter)
local RETARGET_GAP = 1.0       -- s between two travel retargets (one path request a second)
local COMBAT_GAP = 0.5         -- s between two combat retargets (a moving target)
local UNDERFOOT = 1.0          -- yd: a destination this close is reached
local QUIET_STOP = 0.3         -- s callers wait after a real stop (is_quiet)
-- 1.20.1: was 40 - the 1.20.0 patrol ring puts points 25 yd off a lone waypoint at the
-- CENTRE's height; on uneven ground those were off-mesh targets (Axiom retries one
-- ~6 s, then snaps it and ends the walk "arrived" short of it)
local FLOOR_FIRST = 20         -- yd: farther travel walks ask the floors there first
N.FLOOR_LAYER = 8              -- 1.67.0: a mesh floor farther than this from the measured height is another layer
local HEIGHT_SAME = 2.0        -- yd: a height this close to a tried one is the same
-- 1.73.0 / 1.74.0: dest this far ABOVE the player is a flyer / cliff mesh
-- (Naphthal'ar at z 79 while the thicket is at 12) - walk the player's floor,
-- not up the mountain. Dest this far BELOW the player still asks the mesh
-- floors so the walk is on walkable terrain (Axiom move_to), not a flyer /
-- lake-bed Z. Off-mesh dests snap to the nearest reachable point.
local CLIMB_ABOVE = 45
local DIVE_BELOW = 12
local DIVE_MAX = 45
local HEIGHT_SCAN_HOLD = 10.0  -- s: a floor query with no answer holds new walks there no longer
local FAIL_WINDOW = 120
local REACH_TTL, REACH_TTL_BAD, REACH_GAP = 120, 45, 0.25
local REACH_TRUST_FAR = 150    -- yd: farther answers are guesses, never "unreachable"
local FRESH_LEG = 1.0          -- s: a leg younger than this is never stopped (3.7.1)
local LOST_WALK = 2.0          -- s: an idle client this long after our walk began = it ended
local DETOUR_MAX_S = 15        -- 1.7.23: a detour leg ends after this at the latest
local DETOUR_MAX_YD = 40       -- audit N2: farther detour points are refused

-- Axiom failure reasons (doc): unreachable, server_timeout,
-- max_stuck_exceeded, max_repath_exceeded
local OFFMESH = { unreachable = true }
local SERVER_CODES = { server_timeout = true, server_down = true, map_not_loaded = true, plan_timeout = true }
local SERVER_BACKOFF = 3.5
local GIVE_UP_CODES = { max_stuck_exceeded = true, max_repath_exceeded = true }
local HEIGHT_RETRY = { unreachable = true }
-- 1.2.40: the server's HTTP 422 "Position not on navmesh" is a wrong-height destination, like "unreachable":
-- the floors at the spot are tried (log 2026-11-18: 7 walks in a row to z 311 under a z 406 hill, 20 s each)
local function mesh_code(code) return type(code) == "string" and code:find("navmesh", 1, true) ~= nil end

-- the walk this layer asked for
-- 0.1.62 (R10): walk state the movement/nav_* parts read and write too (was file locals)
local NS = {}
NS.cur = { id = 0, x = nil, y = nil, z = nil, mode = nil, t = 0, route = nil, done = false }
NS.fail = { reason = nil, offmesh = false, t = 0 }
NS.fails_at = {}            -- dest key -> { n, t }
-- 0.1.56 OFF THE LEDGE (user 2026-12-09, AXIOM console: "Stuck detected (8/7) near (-9478.2, -3530.3, 169.1)" /
-- "Navigation failed: max_stuck_exceeded" every 12 s for 50 minutes on a Redridge ledge, each vendor a new walk from
-- the same spot). AXIOM's client:leave_patch(place, done) walks to the nearest floor it can reach, lower first. Its
-- docs: a trapped walk already tries it, do not force routine escapes - so it is asked only after patch.N walks in a
-- row ended max_stuck_exceeded within patch.YD of one spot (patch.WINDOW s), at most once per patch.GAP s there; new
-- walks wait while it runs (patch.HOLD s at most).
local patch = { N = 2, YD = 8, WINDOW = 120, GAP = 90, HOLD = 20, x = nil, y = nil, n = 0, t = -1e9, tried_x = nil, tried_y = nil, tried_t = -1e9, want = nil, until_t = -1e9 }
N.PATCH = patch
NS.zfix = {}                -- dest key -> corrected z
NS.zscan = {}               -- dest key -> { tried = { z, ... }, t, list, asking }
local stats = { issued = 0, refused = 0, floors = 0, deferred_stops = 0 }
N.stats = stats
NS.stop_req = nil           -- { t, reason } a stop waiting for a safe moment
NS.held = { reasons = {}, dest = nil }
NS.det = nil                -- 1.7.23: { x, y, z, dest = { x, y, z, mode, route }, id, until_t }

-- fails_at / zfix / zscan are keyed per destination and would grow for a whole
-- session; past CACHE_MAX keys each is emptied (all are re-learnt).
local CACHE_MAX = 256
NS.cache_n = { fails = 0, zfix = 0, zscan = 0 }
local function cache_put(tbl, which, k, v)
    if tbl[k] == nil then
        NS.cache_n[which] = NS.cache_n[which] + 1
        if NS.cache_n[which] > CACHE_MAX then
            for key in pairs(tbl) do tbl[key] = nil end
            NS.cache_n[which] = 1
        end
    end
    tbl[k] = v
end

-- ----------------------------------------------------------------------------
-- the client
-- ----------------------------------------------------------------------------
NS.request_warned = nil
NS.warned = nil             -- the last "no navigation" reason logged

--- Discover the shared client at runtime so a plugin reload can recover travel.
function N.client()
    local c = S.client()
    if not c or type(c.find_path) ~= "function" then
        local why = S.unavailable()
        if NS.warned ~= why then
            NS.warned = why
            R.log(why)
        end
        return nil
    end
    NS.warned = nil
    return c
end

--- Why the bot cannot navigate now (for the GUI), or nil.
function N.unavailable() return S.unavailable() end

-- Legacy input-driver compatibility: Axiom has no driver setting and
-- its UI owns the tuning - kept as no-ops so gui Start / Stop, mapwalk and
-- unload stay as they are.
function N.want_input_driver(_) end
function N.driver_claimed() return false end
function N.release_driver_now() end

local function key_of(x, y)
    local mok, map = pcall(core.get_map_id)
    local iok, instance = pcall(core.get_instance_id)
    return tostring(mok and map or "unknown") .. ":" .. tostring(iok and instance or "unknown")
        .. ":" .. string.format("%d|%d", math.floor(x / 4), math.floor(y / 4))
end

-- ----------------------------------------------------------------------------
-- gates: who may start a walk now
-- ----------------------------------------------------------------------------
--- Why travel is refused now, or nil. Combat owns the player while a fight
--- asks for it every tick (movement/combat sets R.combat_until); a rest or a
--- backpedal holds everything.
function N.transport_blocked()
    local c = S.client()
    return c and S.request_blocked(c) or nil
end

--- 1.2.51: Axiom is still planning this walk's path (the server is slow, not
--- the walk stuck). The quest stall clock waits for it, within a cap.
function N.awaiting_path()
    local c = S.client()
    return c ~= nil and S.path_pending(c) or false
end

function N.refusal()
    -- 1.67.0: HTTP 414 is an oversized zone / check_path payload, not a
    -- travel refusal. move_to / replan still run; add_zone / find_path /
    -- check_path stay gated in the adapter.
    if EL.riding() then return "elevator" end            -- 1.22.0: on / stepping onto the lift
    if BT.riding() then return "boat" end                -- 1.2.32: boarding / riding / leaving the ship
    if FR.active() then return "front" end               -- 1.2.34: a Simple Movement turn / kite owns the keys
    if R.resting then return "resting" end
    if R.backpedal_until then return "backpedal" end
    if (R.combat_until or 0) > R.now() then return "combat" end
    -- 3.0.2: standing at an NPC (movement.interact) - its window / gossip /
    -- purchase gets NPC_HOLD s before any walk starts again
    if (R.npc_until or 0) > R.now() then
        -- the game answered "too far away": nothing opened, the caller walks
        -- up to the NPC - the hold is lifted for that walk
        local ev = package.loaded["events"]
        if R.npc_ev_t and type(ev) == "table" and type(ev.too_far_since) == "function"
            and ev.too_far_since(R.npc_ev_t) == true then
            R.npc_until, R.npc_ev_t = nil, nil
            return nil
        end
        return "npc"
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- state
-- ----------------------------------------------------------------------------
--- Axiom is navigating (is_moving: true only while "navigating").
function N.busy()
    local c = S.client()
    -- 0.1.32 (audit INT-02): an unreadable motion state is busy (locks, casts and turns wait), not idle
    return c ~= nil and (S.maybe_moving(c) or S.path_pending(c))
end

--- The walk's own goal (a detour keeps the real goal here), or nil.
function N.destination()
    if NS.cur.x and N.busy() then return NS.cur.x, NS.cur.y, NS.cur.z end
    return nil
end

function N.mode() return N.busy() and NS.cur.mode or nil end

--- 0.1.66: a walk of ours was sent and has not ended yet (its done callback not run) and is younger than `secs` (default 5):
--- AXIOM may move the player in the next frames even while its motion state still reads idle (the sight walk of the
--- 2026-12-09 log: Frostbolt sent 0.6 s after the request, "Can't do that while moving").
--- 0.2.87: the walk this product sent last while its done callback has not run: x, y, mode and its age in s; nil when none.
--- N.destination / N.mode read nil until AXIOM reports motion, so a chase that only asked those re-sent its walk every tick
--- while AXIOM was still planning it (log 2026-12-14 20:23:13: 3 sight walks a second).
function N.sent_walk()
    if NS.cur.x == nil or NS.cur.done ~= false or type(NS.cur.t) ~= "number" then return nil end
    return NS.cur.x, NS.cur.y, NS.cur.mode, R.now() - NS.cur.t
end

function N.walk_pending(secs)
    return NS.cur.x ~= nil and NS.cur.done == false and type(NS.cur.t) == "number"
        and (R.now() - NS.cur.t) < (tonumber(secs) or 5)
end

function N.dismount_needed()
    local c = N.client()
    return c ~= nil and NS.cur.x ~= nil and not NS.cur.done and S.dismount_needed(c)
end

--- Axiom's dotted state, or nil.
function N.full_state()
    local c = N.client()
    return c and S.full_state(c) or nil
end

--- Axiom's own stuck recovery runs (navigating.recovering.*).
function N.recovering()
    local c = N.client()
    return c ~= nil and S.recovering(c)
end

--- The path Axiom follows (vec3[]) and the index being walked to, or nil.
function N.path_points()
    local c = N.client()
    return c and S.current_path(c) or nil
end
function N.path_index()
    local c = N.client()
    return c and S.path_index(c) or nil
end

-- 1.9.0: a black point (movement/memory) also goes to this session's zones at
-- its radius, so the walk refuses the spot at once; the file is the copy that
-- survives a reload
local function mem_black(rec, why)
    if rec and MEM.active(rec) then
        Z.blacklist_area({ x = rec.cx, y = rec.cy, z = rec.cz }, rec.radius, "stuck here (" .. tostring(why) .. ")")
    end
    return rec
end
N.mem_black = mem_black                  -- 1.9.2: movement.lua's stuck-episode confirm

--- `walked`: a walk ENDED with `code` (a move_to / follow_path callback), not a
--- planning answer - only then can the player's spot be a black point.
local function record_fail(code, x, y, z, walked)
    if code == "cancelled" or code == "banned" then return end
    if walked and code == "max_stuck_exceeded" then
        local px, py, pz = R.here()
        if px then mem_black(MEM.confirm_stuck(px, py, pz, code), code) end
        if px then                                   -- 0.1.56: the same spot again -> leave_patch (N.pulse)
            local now = R.now()
            if patch.x and R.dist2(px, py, patch.x, patch.y) <= patch.YD and now - patch.t <= patch.WINDOW then
                patch.n = patch.n + 1
            else
                patch.x, patch.y, patch.n = px, py, 1
            end
            patch.t = now
            local again = patch.tried_x and R.dist2(px, py, patch.tried_x, patch.tried_y) <= patch.YD
                and now - patch.tried_t < patch.GAP
            if patch.n >= patch.N and not again and not patch.want then
                patch.want = { x = x, y = y, z = z }
            end
        end
    end
    NS.fail.reason, NS.fail.offmesh, NS.fail.t = tostring(code or "failed"), OFFMESH[code] == true, R.now()
    if SERVER_CODES[code] then NS.fail.server_until = R.now() + SERVER_BACKOFF end
    NS.fail.give_up = GIVE_UP_CODES[code] == true
    if not x then return end
    local k = key_of(x, y)
    local e = NS.fails_at[k]
    local t = R.now()
    if not e or (t - e.t) > FAIL_WINDOW then e = { n = 0, t = t } cache_put(NS.fails_at, "fails", k, e) end
    e.n, e.t = e.n + 1, t
end

-- ----------------------------------------------------------------------------
-- fresh legs (3.7.1, crash logs 2026-10-16 17:30 - 18:06)
-- ----------------------------------------------------------------------------
local FALSE_ARRIVAL = 5.0      -- yd: an "arrived" farther from the goal is not one
-- 1.20.1 RAPID WALKS (crash 2026-10-25 14:54, 1.20.0, ~2 s into a fresh walk after a walk
-- that ended "arrived" 5 yd short): 1.20.0 dropped the 1.5.0 one-walk-per-waypoint gate,
-- and nav_to paced retargets only WHILE Axiom walks. A goal Axiom snaps (off the
-- navmesh) ends "arrived" short at once; the quest walker, still short of it, asked
-- again the next tick - a loop of sub-second walks (the 2.181.0 / 3.7.1 crash pattern).
--   * START_GAP: a new walk never starts within START_GAP s of the last one (combat
--     COMBAT_START_GAP), Axiom busy or not - at most one walk a second;
--   * SHORT: an "arrived" SHORT_OK yd or less short of the goal is where the navmesh
--     ends - N.reached_short(pos) says so for SHORT_HOLD s (quest/engine near() counts
--     it as there); farther short is a failure of the place ("arrived_short", off-mesh).
local START_GAP, COMBAT_START_GAP = 1.0, 0.5
local STORM = { key = nil, ts = {}, until_t = -1e9, N = 5, S = 12, GAP = 4.0, HOLD = 30 }   -- 1.2.58
N.STORM = STORM
local SHORT_OK, SHORT_HOLD = 15, 10
local short = { key = nil, t = -1e9 }
N.START_GAP, N.SHORT_OK = START_GAP, SHORT_OK

--- Seconds since the running leg started (huge when none runs).
function N.leg_age()
    if not NS.cur.leg_t or not N.busy() then return 1e9 end
    return R.now() - NS.cur.leg_t
end
function N.leg_fresh() return N.leg_age() < FRESH_LEG end

--- 0.1.93 / Party 0.2.75 (Phase 4, I22): the player is falling (game_object:is_falling, core 2.127+).
function N.falling()
    local me = R.me()
    if not me then return false end
    local ok, f = pcall(function() return me:is_valid() and me:is_falling() end)
    return ok and f == true
end

--- 0.1.93 / Party 0.2.75 (Phase 4, I21): the first surface under (x, y) from 10 yd above z
--- (core.get_height_for_position: a ray from a little above pos straight down; 0 on a miss), or nil.
N.GROUND_PROBE = 10
function N.ground_z(x, y, z)
    if type(core) ~= "table" or type(core.get_height_for_position) ~= "function" then return nil end
    local okv, v3 = pcall(require, "common/geometry/vector_3")
    if not okv or type(v3) ~= "table" or type(v3.new) ~= "function" then return nil end
    local ok, h = pcall(function() return core.get_height_for_position(v3.new(x, y, (z or 0) + N.GROUND_PROBE)) end)
    if ok and type(h) == "number" and h ~= 0 and h == h then return h end
    return nil
end

--- A height within HEIGHT_SAME of one already tried at this spot (retry_at_ground's state).
function N.tried_near(st, v)
    for j = 1, #(st.tried or {}) do
        if math.abs(v - st.tried[j]) <= HEIGHT_SAME then return true end
    end
    return false
end

--- An "arrived" far from the goal is not counted (logged once per leg).
--- 0.1.93 / Party 0.2.75 (Phase 4): never while falling (third return "falling": the walk is simply issued again),
--- and a walk to a known height (`exact_z`: a mesh floor read there) arrives only within Z_ARRIVE yd of it.
N.Z_ARRIVE = 8
function N.false_arrival(x, y, z, exact_z)
    local hx, hy, hz = R.here()
    if not hx or not x then return false end
    if N.falling() then
        R.trail("nav", "walk ended as 'arrived' while falling, (%.0f, %.0f) - not counted", x, y)
        return true, nil, "falling"
    end
    local d = R.dist2(hx, hy, x, y)
    if type(z) == "number" and hz then
        local oks, sw = pcall(function() return core.character.is_swimming() end)
        if oks and sw == true then d = R.dist3(hx, hy, hz, x, y, z) end
    end   -- 2026-12-02: depth counts in the water
    if d <= FALSE_ARRIVAL then
        if exact_z and type(z) == "number" and hz and math.abs(hz - z) > N.Z_ARRIVE then
            R.trail("nav", "walk ended as 'arrived' %.0f yd off the height of (%.0f, %.0f, %.0f) - not counted", math.abs(hz - z), x, y, z)
            return true, nil, "height"
        end
        return false
    end
    R.trail("nav", "walk ended as 'arrived' %.0f yd short of (%.0f, %.0f) - not counted", d, x, y)
    return true, d
end

-- ----------------------------------------------------------------------------
-- heights: the navmesh floors at a spot
-- ----------------------------------------------------------------------------
local function swimming()
    local ok, v = pcall(function() return core.character.is_swimming() end)
    return ok and v == true
end

--- The floors at (x, y), asked once per spot per FAIL_WINDOW s: cb(list).
--- True when the list is known or the query went out.
local function floors_for(c, k, x, y, z, cb)
    local st = NS.zscan[k]
    if st and (R.now() - st.t) > FAIL_WINDOW then st = nil end
    if not st then
        st = { tried = {}, t = R.now(), list = nil, asking = false, waiting = {} }
        cache_put(NS.zscan, "zscan", k, st)
    end
    if st.list then cb(st.list, st) return true end
    st.waiting[#st.waiting + 1] = cb
    if st.asking then return true end
    st.asking = true
    stats.floors = stats.floors + 1
    local sent = S.floors(c, { x = x, y = y, z = z }, function(list)
        if NS.zscan[k] ~= st or R.now() - st.t >= HEIGHT_SCAN_HOLD then return end
        st.asking, st.list = false, list
        local w = st.waiting
        st.waiting = {}
        for i = 1, #w do pcall(w[i], list, st) end
    end)
    if not sent then
        st.asking, st.list, st.waiting = false, {}, {}
        cb(st.list, st)
    end
    return true
end
N._floors_for = floors_for     -- tests

local function untried(st)
    for i = 1, #(st.list or {}) do
        local v, fresh = st.list[i], true
        for j = 1, #st.tried do
            if math.abs(v - st.tried[j]) <= HEIGHT_SAME then fresh = false break end
        end
        if fresh then return v end
    end
    return nil
end

-- 1.30.0 LOCAL A* FALLBACK (movement/astar, opt-in): a walk Axiom ends
-- "arrived" short of its goal or "unreachable", with the goal within AS.MAX_YD of
-- the player, is handed to the local grid search; its path is walked leg by leg
-- (N.astar_leg, Axiom move_direct). Its failure is the old outcome (as close
-- as the navmesh goes / the recorded failure).
local function astar_try(x, y, z, mode, code)
    if mode == "combat" or mode == "astar" or mode == "swim" or mode == "portal" then return false end
    -- 0.1.33 (audit NAV-05): no forced search for guide / NPC walks any more (1.67.0 ran it with the GUI box off).
    -- AXIOM documents move_direct only for a known-clear last yard or two, never as a fallback for a refused route;
    -- the local grid walk stays an explicit opt-in (the A* box).
    local force = false
    return AS.start({ x = x, y = y, z = z }, function(ok, why)
        if ok then
            NS.fail.reason, NS.fail.offmesh = nil, false
            short.key = nil
            return
        end
        if code == "arrived_short" then
            short.key, short.t = key_of(x, y), R.now()          -- as close as the mesh goes, as before
        else
            record_fail(code, x, y, z, false)
        end
    end, force)
end

-- ----------------------------------------------------------------------------
-- issuing walks
-- ----------------------------------------------------------------------------
local issue_walk
NS.detour_done = nil

--- "unreachable" at (x, y, z): walk again at the next floor found there.
--- True when a retry is under way (it reports the failure itself).
local function retry_at_ground(c, id, x, y, z, code, mode)
    if swimming() then return false end          -- R9.2 (the floor query answers the bed)
    local k = key_of(x, y)
    NS.cur.scanning, NS.cur.scan_t = id, R.now()
    floors_for(c, k, x, y, z, function(list, st)
        if NS.cur.scanning == id then NS.cur.scanning = nil end
        st.tried[#st.tried + 1] = z
        if NS.cur.id ~= id then return end           -- superseded meanwhile (the list is kept)
        local hz = untried(st)
        if hz then
            cache_put(NS.zfix, "zfix", k, hz)
            R.trail("nav", "(%.0f, %.0f): %s at z %.1f - walking again at a floor there, z %.1f (%d found)",
                x, y, tostring(code), z, hz, #list)
            issue_walk(c, x, y, hz, mode, true)
        else
            -- 0.1.93 / Party 0.2.75 (Phase 4, I21): no mesh floor worked - the ground under the spot (a ray), then the
            -- player's own height (AXIOM needs a height; ours lets it end on the floor nearest us), each once
            if not st.ground_tried then
                st.ground_tried = true
                local gz = N.ground_z(x, y, z)
                if gz and not N.tried_near(st, gz) then
                    R.trail("nav", "(%.0f, %.0f): %s - walking again at the ground there, z %.1f", x, y, tostring(code), gz)
                    issue_walk(c, x, y, gz, mode, true)
                    return
                end
            end
            if not st.own_tried then
                st.own_tried = true
                local _, _, pz = R.here()
                if pz and not N.tried_near(st, pz) then
                    R.trail("nav", "(%.0f, %.0f): %s - walking again at the player's height, z %.1f", x, y, tostring(code), pz)
                    issue_walk(c, x, y, pz, mode, true)
                    return
                end
            end
            NS.zfix[k] = nil                         -- no floor worked: no height is kept for the route
            if not st.spent then
                st.spent = true
                R.trail("nav", "(%.0f, %.0f): no floor with a path found (%d found) - %s", x, y, #list, tostring(code))
            end
            if astar_try(x, y, z, mode, code) then return end                  -- 1.30.0
            record_fail(code, x, y, z, mode ~= "combat")
        end
    end)
    return true
end

-- PRECOMPUTED PATHS (ported from Forever Questing 1.29.0). A move_to makes Axiom go
-- awaiting_path and ask its server AFTER the walk is issued; here the path is planned
-- FIRST with the declared plan_route (planning only - nothing walks, the player keeps
-- running the old walk meanwhile, so a retarget never stops) and only then handed to
-- Axiom as follow_path(waypoints), a path it already has.
--   * anything the plan cannot answer (no path, an error, WAIT_S with no reply, no
--     plan_route in the library, a plan that ends END_YD short of the goal) is a plain
--     move_to, exactly as before - Axiom plans that walk itself;
--   * walks of MIN_YD or more in the "move" and "guide" modes only; short hops, combat,
--     NPC, corpse, portal, swim, A*, elevator and recorded-route walks are not touched;
--   * steep ground on the plan becomes an avoidance zone (N.zone_span) and the path is planned
--     again, up to PRE.TRIES times; the zone call is the adapter's guarded add_zone.
N.PRECOMPUTE = true
local SEG = { key = nil, last = nil, n = 0 }     -- audited-prefix segments walked toward one goal
local SIDE_BATCH = 1                              -- Two alternatives at a time; leave capacity for Axiom recovery.
local SIDE_OFFSETS = { 15, 30, 55, 90, 140 }      -- 1.2.39: yd beside a steep span, nearest ring first
local PRE = { MIN_PREFIX = 12, MAX_SEGMENTS = 80, MIN_YD = 15, WAIT_S = 8.0, END_YD = 6, TRIES = 2, REGEN_GAP = 1.5, MODES = { move = true, guide = true } }
N.PRE = PRE

-- 1.2.19 THE SAME STEEP SPAN, AGAIN AND AGAIN. A route whose plan crosses ground this layer judges impassable was planned,
-- walked up to the span, planned again (the same span), for ever: the log shows 8 audited-prefix segments toward one inn and
-- Axiom hand-offs that ended "navigating.recovering". The third time the same span (within SB_SPAN yd) blocks the same
-- goal inside SB_TTL s, reject that route. A ghost on a corpse run is exempt from this slope check.
local SB = { key = nil, x = nil, y = nil, n = 0, t = -1e9 }
local SB_SPAN, SB_MAX, SB_TTL = 25, 2, 600
local function steep_block(x, y, z, sx, sy, force)
    if type(N.ghost_now) == "function" and N.ghost_now() then return false end
    local now = R.now()
    local k = key_of(x, y)
    if SB.key ~= k or now - SB.t > SB_TTL or not SB.x or R.dist2(SB.x, SB.y, sx, sy) > SB_SPAN then
        SB.key, SB.x, SB.y, SB.n = k, sx, sy, 0
    end
    SB.n, SB.t = SB.n + 1, now
    if force then SB.n = SB_MAX end
    if SB.n < SB_MAX then return false end
    SB.key, SB.n = nil, 0
    local hx, hy = R.here()
    SB.held[k] = { t = now, x = hx or sx, y = hy or sy }
    stats.steep_giveups = (stats.steep_giveups or 0) + 1
    R.trail("nav", "the route to (%.0f, %.0f) crosses ground too steep to walk - giving this destination up for a while", x, y)
    return true
end
N._steep_block = steep_block

-- 0.1.70 (log 2026-12-10 22:05, Tanaris -> Shimmering Flats turn-in): "giving this destination up for a while" lasted the 5 s
-- give-up window - the same goal was planned again (1 plan + 10 via routes, the same steep span) every 5 s, 16 times. A
-- destination given up for steep ground is now held SB.HOLD s while the player stays within SB_SPAN yd of where it was given
-- up; the quest engine's own no-progress recovery acts meanwhile. A ghost is never held (steep_block exempts it).
SB.held, SB.HOLD = {}, 45
function N.steep_held(x, y)
    if type(N.ghost_now) == "function" and N.ghost_now() then return false end
    local k = key_of(x, y)
    local h = SB.held[k]
    if not h then return false end
    local hx, hy = R.here()
    if R.now() - h.t > SB.HOLD or (hx and R.dist2(hx, hy, h.x, h.y) > SB_SPAN) then
        SB.held[k] = nil
        return false
    end
    return true
end

--- The planned points from the one nearest the player on (the point the player already
--- stands on is dropped), as plain {x, y, z}.
local function pre_trim(points)
    local hx, hy = R.here()
    local first = 1
    if hx then
        local best, bd = 1, math.huge
        for i = 1, #points do
            local d = R.dist2(hx, hy, points[i].x, points[i].y)
            if d < bd then best, bd = i, d end
        end
        first = (bd < 2 and best < #points) and best + 1 or best
    end
    local out = {}
    for i = first, #points do
        local p = points[i]
        if type(p) == "table" and tonumber(p.x) and tonumber(p.y) then
            out[#out + 1] = { x = p.x, y = p.y, z = p.z or 0 }
        end
    end
    return out
end

-- 1.2.75 LONG ROUTES AND SPLICED RE-PLANS (user: "paths should be able to be generated for long distances, 500+ yards at a time,
-- while regenerating while the player is running without stopping, by looking ahead").
--
--   ANCHORED PLANS. Axiom's server answers a SHORT query fast and may never answer a very long one (a 1213 yd and a 5389 yd
--   query got no reply in the logs). plan_route takes a LIST of nodes and plans leg by leg, so a goal more than LONG.MIN_YD
--   away is planned as start -> anchor -> anchor -> goal: anchors every LONG.SEG_YD yd along the line, each snapped to a
--   real mesh floor (floors_for, the floor nearest the interpolated height). One request, one reply, 500+ yd of path.
--   An anchor without a floor is dropped; an anchored plan that fails is asked again plainly (st.no_anchor), then the old ladder.
--   PARTIAL PLANS. A plan that ends short of the goal but gets LONG.PARTIAL_GAIN yd closer is walked as far as it goes and the
--   rolling horizon (LA, 150 yd for a partial path) plans the next stretch while the player is still running.
--   SPLICED RE-PLANS. The horizon's re-plan starts at a SPLICE POINT on the running path, speed x (latency + 1 s) yd ahead of the
--   player (25 - 70 yd), not at the player: when the reply comes the running path up to the splice point is kept and the new
--   plan continues from it, so the player never backtracks or stops. A failed splice leaves the running path alone.
-- 1.2.77 PLAN LATENCY, HEDGED PLANS, NEXT-LEG PREFETCH (user: "watch the logs for the time Axiom takes to create paths; find a
-- quicker method of generating and regenerating paths to the guide waypoints").
--   LOGS (222 sessions, 983 plan requests, 2026-11-09..19): when the server answers it answers FAST - median 0.05 s, p90 0.10 s,
--   independent of the path's length (0-400 points: 0.04-0.05 s). 55 requests (about 7 %) got NO reply in 3 s, and what followed
--   was slow: 35 ended in a walk-loop blacklist after 12-105 s, 9 got a plan after 22-97 s, only 5 recovered at once. The cost
--   is the tail, not the typical plan.
--   HEDGED PLANS: a plan with no reply after HEDGE_AT[1] s (10x the median) is not waited for - a second request goes out at once,
--   a third at HEDGE_AT[2]: a far goal (300+ yd) gets a short first leg (a partial plan the horizon continues), a near goal
--   another mesh floor of the goal. The first valid reply wins, later replies are ignored, a failed reply waits for the others.
--   PREFETCH: while a leg runs, the path to the guide's NEXT waypoint (N.hint_next) is planned from this leg's end and kept; when
--   the guide asks for that waypoint the path is already there (no wait at all at a waypoint change).
-- 1.2.91 ONE REQUEST IN FLIGHT (user: "totally rework the navigation" - the planning layer simplified, Axiom stays the only travel
-- system). Console log: the library answers an HTTP 422 only after its own retries (2 s + 4 s, ~7 s in all) and queues requests behind
-- it, so the 1.2.77 hedges (0.3 s / 0.8 s) and the 2 s timeout only piled requests onto a busy client. Now: a plan waits up to 8 s;
-- a failed reply asks the next shorter leg (150 yd, 80 yd) once each; no reply in 8 s = the short-leg fallback; 3 unanswered asks of
-- one goal give it up (NR); an unanswered goal is not asked again for NR.BACKOFF s.
local PS = { n = 0, lat = {}, hedged = 0, hedge_wins = 0, prefetch_asked = 0, prefetch_used = 0, no_reply = 0, t0 = nil }
N._PS = PS
local PF = { NEAR = 140, MAX_AGE = 120, plan = nil, asking = false, key = nil }
N._PF = PF

local function ps_report(now)
    PS.t0 = PS.t0 or now
    if now - PS.t0 < 120 then return end
    local n = #PS.lat
    if n > 0 or PS.hedged > 0 then
        local a = {}
        for i = 1, n do a[i] = PS.lat[i] end
        table.sort(a)
        R.trail("nav", "plan stats (%.0f s): %d plan(s), median %.2f s, p90 %.2f s, max %.2f s; hedged %d (won %d), prefetch %d asked / %d used",
            now - PS.t0, n, n > 0 and a[math.ceil(n * 0.5)] or 0, n > 0 and a[math.max(1, math.ceil(n * 0.9))] or 0, n > 0 and a[n] or 0,
            PS.hedged, PS.hedge_wins, PS.prefetch_asked, PS.prefetch_used)
    end
    PS.lat, PS.hedged, PS.hedge_wins, PS.prefetch_asked, PS.prefetch_used, PS.t0 = {}, 0, 0, 0, 0, now
end
N._ps_report = ps_report

-- 1.2.79 LEG-LIMITED PLANNING (user: "build it" after the 17:05 log): plans of up to ~200 yd answer in 0.01-0.06 s, but 500-840 yd
-- queries (one anchor, or none) got NO reply 14 times in one trip, and every spliced re-plan asked for the whole remaining goal, so
-- the re-plans failed the same way. Replies are instant or never, so the server is now never asked for more than LEG.YD yd: a goal
-- farther than LEG.DIRECT is planned as start -> (bypass points) -> a floor-snapped LEG POINT LEG.YD yd along the way; the plan is
-- walked as a partial path and the horizon plans the next leg from a splice point 150 yd before this one ends. A leg that gets
-- no reply or no path is asked again at once with a shorter leg (LEG.HEDGE yd), and a far goal that cannot be planned at all is
-- walked as a short leg (N.detour) instead of being handed to Axiom's own long plan (10-66 s of awaiting_path in the logs).
local UG = { seen = {}, under = {}, n = 0 }          -- 1.2.80: goals asked about / flagged underground
function N.is_underground(x, y) return UG.under[key_of(x, y)] == true end
local NR = { N = 3, TTL = 600, BACKOFF = 3, by = {} }          -- 1.2.79c: unanswered plans per goal
N._NR = NR
local LEG = { YD = 1000, DIRECT = 1500, HEDGE = { 150, 80 }, WAIT_S = 8.0, NEAR_LEG_MIN = 180 }
N.LEG = LEG

local LONG = { MIN_YD = 450, SEG_YD = 320, LAST_YD = 150, MAX_ANCHORS = 6, FLOOR_DZ = 60, PARTIAL_GAIN = 120, PARTIAL_SHORT = 80, WAIT_S = 8.0,
    AHEAD_MIN = 25, AHEAD_MAX = 70, PARTIAL_H = 150 }
N.LONG = LONG

--- Anchor points along the line start -> goal: { x, y, z0 } every SEG_YD yd, none within LAST_YD of the goal.
function LONG.anchors(sx, sy, sz, gx, gy, gz)
    local dx, dy = gx - sx, gy - sy
    local len = math.sqrt(dx * dx + dy * dy)
    local out = {}
    if len <= LONG.MIN_YD then return out end
    local d = LONG.SEG_YD
    local ES = package.loaded["esp"]
    while d <= len - LONG.LAST_YD and #out < LONG.MAX_ANCHORS do
        local f = d / len
        local ax, ay = sx + dx * f, sy + dy * f
        -- 1.2.78: an anchor never sits inside a remembered camp / elite / much higher level mob's circle
        if type(ES) == "table" and type(ES.push_out) == "function" then
            local okp, px, py = pcall(ES.push_out, ax, ay)
            if okp and type(px) == "number" then ax, ay = px, py end
        end
        out[#out + 1] = { x = ax, y = ay, z0 = sz + ((gz or sz) - sz) * f }
        d = d + LONG.SEG_YD
    end
    return out
end

--- 1.2.78 ESP BYPASS POINTS (user: the ESP returns navigation data for the Axiom plan generation): hazards on the way (camps of
--- 4+, elites, much higher levels - remembered as well as seen) become VIA nodes of the very first plan_route request, one point
--- beside each on the side away from it, so the plan is made around them instead of through them and audited afterwards.
--- { x, y, z0, why } nearest the start first; empty when the way is clear or the ESP knows nothing.
function LONG.hazard_vias(sx, sy, sz, gx, gy, gz)
    local ES = package.loaded["esp"]
    if type(ES) ~= "table" or type(ES.bypass) ~= "function" then return {} end
    local ok, list = pcall(ES.bypass, sx, sy, gx, gy)
    if not ok or type(list) ~= "table" then return {} end
    local len = R.dist2(sx, sy, gx, gy)
    local out = {}
    for _, v in ipairs(list) do
        local f = len > 0 and math.min(1, math.max(0, (v.along or 0) / len)) or 0
        out[#out + 1] = { x = v.x, y = v.y, z0 = sz + ((gz or sz) - sz) * f, why = v.why, along = v.along or 0 }
    end
    return out
end

-- 0.1.70 ADAPTIVE LEG (logs 2026-12-10 21:34 / 22:07, Stonetalon -> Desolace, 2473 yd): every horizon asked a fresh 1000 yd
-- leg, it failed (no path, 0.3-4.8 s), and the 150 yd hedge won - 12 times in a row on one goal, 74 "bad point" records. A leg
-- that fails for a goal halves the next leg for that goal (1000 -> 500 -> 250, never under the first hedge) for FAIL_TTL s;
-- a full leg that is answered restores LEG.YD.
LEG.FAIL_TTL = 120
LEG.fails = {}

--- The leg length to ask for the goal `key` at time `now`.
function LEG.length_for(key, now)
    local f = key and LEG.fails[key]
    if not f then return LEG.YD end
    if (now or 0) - f.t > LEG.FAIL_TTL then
        LEG.fails[key] = nil
        return LEG.YD
    end
    return math.max(LEG.HEDGE[1] * 2 - 50, math.floor(f.yd / 2))
end

--- A leg of `yd` got no path for the goal `key`.
function LEG.note_fail(key, yd, now)
    if not key then return end
    LEG.fails[key] = { yd = math.min(tonumber(yd) or LEG.YD, LEG.length_for(key, now)), t = now or 0 }
end

--- A leg of `yd` was answered for the goal `key`: a full-length answer forgets the failures.
function LEG.note_ok(key, yd)
    if key and (tonumber(yd) or 0) >= LEG.YD then LEG.fails[key] = nil end
end

--- The leg point `yd` along the line start -> goal (pushed out of a remembered hazard circle): { x, y, z0 }.
function LEG.point(sx, sy, sz, gx, gy, gz, yd)
    local dx, dy = gx - sx, gy - sy
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 1 then return nil end
    local f = math.min(1, yd / len)
    local lx, ly = sx + dx * f, sy + dy * f
    local ES = package.loaded["esp"]
    if type(ES) == "table" and type(ES.push_out) == "function" then
        local okp, px, py = pcall(ES.push_out, lx, ly)
        if okp and type(px) == "number" then lx, ly = px, py end
    end
    return { x = lx, y = ly, z0 = sz + ((gz or sz) - sz) * f }
end

--- Snap each anchor to a mesh floor (all asked at once); cb(list of { x, y, z }) - anchors without a floor are dropped.
function LONG.resolve(c, anchors, cb)
    local n, done, out = #anchors, 0, {}
    if n == 0 then return cb({}) end
    local function one_done()
        done = done + 1
        if done < n then return end
        local list = {}
        for i = 1, n do if out[i] then list[#list + 1] = out[i] end end
        cb(list)
    end
    for i = 1, n do
        local a = anchors[i]
        local asked = floors_for(c, key_of(a.x, a.y), a.x, a.y, a.z0, function(fl)
            local best, bd = nil, nil
            for _, h in ipairs(fl or {}) do
                local dz = math.abs(h - a.z0)
                if dz <= LONG.FLOOR_DZ and (not bd or dz < bd) then best, bd = h, dz end
            end
            -- 1.2.79: an EMPTY answer is "floors unknown" (the query failed): the interpolated height is used and a shorter leg follows
            -- when the plan has no path; floors that exist but none near the height drop the point
            if not best and (not fl or #fl == 0) then best = a.z0 end
            if best then out[i] = { x = a.x, y = a.y, z = best } end
            one_done()
        end)
        if not asked then one_done() end
    end
end

--- A point on the RUNNING path `ahead` yd beyond the player (the splice point): { x, y, z } or nil.
function N.splice_point(c)
    local pts, idx = S.current_path(c), S.path_index(c)
    if type(pts) ~= "table" or #pts < 2 or not idx then return nil end
    idx = math.max(1, math.min(#pts, math.floor(idx)))
    local hx, hy = R.here()
    if not hx then return nil end
    local ahead = math.max(LONG.AHEAD_MIN, math.min(LONG.AHEAD_MAX, (N.LA and N.LA.speed or 7) * ((N.LA and N.LA.latency or 0.3) + 1.0)))
    local acc = R.dist2(hx, hy, pts[idx].x, pts[idx].y)
    local k = idx
    while acc < ahead and k < #pts do
        acc = acc + R.dist2(pts[k].x, pts[k].y, pts[k + 1].x, pts[k + 1].y)
        k = k + 1
    end
    -- 1.2.78: a splice point never sits inside a remembered hazard: the next path point out of every circle is taken
    local ES = package.loaded["esp"]
    if type(ES) == "table" and type(ES.inside) == "function" then
        local tries = 0
        while k < #pts and tries < 40 do
            local okh, hz = pcall(ES.inside, pts[k].x, pts[k].y, 0)
            if not okh or not hz then break end
            k, tries = k + 1, tries + 1
        end
    end
    local p = pts[k]
    if type(p) ~= "table" or not tonumber(p.x) then return nil end
    return { x = p.x, y = p.y, z = p.z or 0 }
end

--- The running path from the player's index up to the point nearest `sp` (within 4 yd), as {x,y,z}; nil when the splice point
--- is no longer ahead on that path.
local function running_to(c, sp)
    local pts, idx = S.current_path(c), S.path_index(c)
    if type(pts) ~= "table" or not idx then return nil end
    idx = math.max(1, math.min(#pts, math.floor(idx)))
    local found
    for k = idx, #pts do
        if R.dist2(pts[k].x, pts[k].y, sp.x, sp.y) <= 4 then found = k break end
    end
    if not found then return nil end
    local out = {}
    for k = idx, found do out[#out + 1] = { x = pts[k].x, y = pts[k].y, z = pts[k].z or 0 } end
    return out
end

--- Start walk `id` to (x, y, z) as plan -> audit -> follow_path. True when the plan request
--- went out (its reply starts the walk, or falls back to move_to); false when this walk is not
--- eligible and the caller issues the move_to.
-- 1.2.88 COMBAT PAUSE (user: "pause pathing if the player enters combat, use the same route that was calculated after combat has
-- ended"): when a fight displaces or stops a travel walk, the not-yet-walked part of its path is kept here; the next travel walk to
-- the same destination (after the fight, within TTL s, player within NEAR yd of the path) walks the SAME path again instead of
-- asking Axiom for a new plan. Functions are defined below start_blocked.
local CP = { TTL = 240, NEAR = 90, snap = nil }
-- 1.2.88 FLATTEST TERRAIN (user: "choosing the flattest terrain regardless if it adds more distance"): a plan whose path climbs / drops
-- more than TRIGGER yd per yd walked (total |dz| steps over the length) is walked at once, and the via routes round it are asked;
-- the FLATTEST one (least total |dz|, not the shortest) that is at most GAIN of the plan's roughness replaces it.
local FLAT = { TRIGGER = 0.10, MIN_YD = 40, MAX_YD = 450, GAIN = 0.8, MAX_LONGER = 1.25, MOVED_YD = 30 }
local function roughness(list)
    local rg, ln, worst, wd = 0, 0, 1, 0
    for i = 2, #list do
        local a, b = list[i - 1], list[i]
        local dz = math.abs((tonumber(b.z) or 0) - (tonumber(a.z) or 0))
        if dz < 0.05 then dz = 0 end
        rg = rg + dz
        ln = ln + math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
        if dz > wd then wd, worst = dz, i - 1 end
    end
    return rg, ln, worst
end
-- 0.1.47 (user: elite guards get a wider aggro range): every walk that bends round red mobs also sends
-- avoid_ring = avoidance.ring (AXIOM walk-options: a function(unit, info), yards or nil for the built-in rule)
local function with_ring(o)
    if type(o) == "table" and o.avoid_mobs and o.avoid_ring == nil then
        local av = package.loaded["avoidance"]
        if type(av) == "table" and type(av.ring) == "function" then
            local out = {}
            for k, v in pairs(o) do out[k] = v end
            out.avoid_ring = av.ring
            return out
        end
    end
    return o
end
local function walk_options(mode)
    if mode == "swim" or swimming() then return { swim = "bottom" } end
    if mode == "flee" then return with_ring(N.flee_options or { avoid_mobs = true }) end    -- 1.2.200
    if mode == "gather" then return with_ring({ no_direct = true, avoid_mobs = true, filter_water = 4 }) end
    if mode == "indoor" or mode == "interaction" then return { no_direct = true } end
    if mode == "guide" or mode == "move" or mode == nil then
        local o = with_ring({ avoid_mobs = true, filter_water = 4 })
        -- 0.1.61 (R1): AXIOM's mount handshake on travel walks (move_to only: follow_path documents no mount option)
        if N.mount_handshake_ok() then o.mount = true end
        -- 0.1.61 (R3): the per-walk jump option (AxiomWalkOptions.jump_fences, "prefer opts on each walk"), when ticked
        if N.jump_fences_on() then o.jump_fences = true end
        return o
    end
end
N._walk_options = walk_options

--- 0.1.61 (R3): the General tab's "Jump Low Fences" box (off by default).
function N.jump_fences_on()
    local gui = package.loaded["gui"]
    if type(gui) ~= "table" or type(gui.is_on) ~= "function" then return false end
    local ok, v = pcall(gui.is_on, "jump_fences", false)
    return ok and v == true
end

--- 0.1.61 (R1): may a travel walk carry { mount = true }? The client documents the handshake and movement/mount finds a
--- real mount this character may ride now (movement/mount M.handshake_ok).
function N.mount_handshake_ok()
    local c = S.client()
    if not c or not S.mount_supported(c) then return false end
    local me = R.me()
    return me ~= nil and type(MT.handshake_ok) == "function" and MT.handshake_ok(me) == true
end
--- True while our walk under way was sent with { mount = true } (the foot rule leaves it to AXIOM).
function N.mount_walk()
    local c = S.client()
    return c ~= nil and S.mount_walk(c) == true
end
--- AXIOM waits at the get-on point of our mount walk: its detail table, else nil.
function N.mount_here()
    local c = S.client()
    return c and S.mount_here(c) or nil
end

-- 2026-11-29: the walks that carry the avoidance zones (AXIOM avoid_zones) - travel, not a
-- fight, an NPC / object reach, a swim, a portal / lift / boat step or a local A* leg.
local ZONED_MODES = { guide = true, move = true, gather = true, route = true, npc = true, indoor = true }
local function zoned(mode) return ZONED_MODES[mode or "move"] == true and not swimming() end
N._zoned = zoned

local function path_options(mode)
    local options = walk_options(mode)
    -- 0.1.60 (audit 2026-12-09): follow_path documents avoid_mobs AND avoid_ring ("as move_to's", AXIOM reference). The
    -- product's ring (avoidance.ring: elite guards wider, or a flee walk's own ring) was dropped on every precomputed walk, so
    -- AXIOM used only its built-in ring there. Both documented keys are passed now, nothing else.
    if (options and options.avoid_mobs) or mode == "route" then
        return with_ring({ avoid_mobs = true, avoid_ring = options and options.avoid_ring or nil })
    end
end
N._path_options = path_options

-- 0.1.53 (debug log 2026-12-08: a guide walk from Ratchet north went straight through Crossroads twice). The precomputed
-- plan (find_path, then follow_path) carries no avoid_zones - AXIOM documents the walk options for move_to and says
-- "If entry is forbidden by product policy, audit the returned route before walking it" (docs/axiom-navigation/api.md).
-- A plan that enters an enemy / hostile town (avoidance.towns) the walk neither starts nor ends in is not walked: the
-- goal goes to Axiom's own move_to with the town zones (S.zone_options), and that goal skips the precomputed plan for
-- TOWN_SKIP_S s.
N.TOWN_SKIP_S = 600
local town_skip = {}
N._town_skip = town_skip

--- The enemy / hostile town `list` ({x, y} points) enters, when neither its first point nor (gx, gy) is inside it.
function N.town_crossing(list, gx, gy)
    if type(list) ~= "table" or #list == 0 then return nil end
    local okA, A = pcall(require, "avoidance")
    if not okA or type(A) ~= "table" or type(A.towns) ~= "function" then return nil end
    local p1 = list[1]
    local okm, map = pcall(function() return core.get_instance_id() end)
    if not okm or map == nil then return nil end
    local okt, towns = pcall(A.towns, p1.x, p1.y, map)
    if not okt or type(towns) ~= "table" then return nil end
    for _, t in ipairs(towns) do
        local start_in = R.dist2(p1.x, p1.y, t.x, t.y) <= t.r
        local goal_in = type(gx) == "number" and R.dist2(gx, gy, t.x, t.y) <= t.r
        if not start_in and not goal_in then
            for k = 1, #list do
                local q = list[k]
                if R.dist2(q.x, q.y, t.x, t.y) <= t.r then return t end
            end
        end
    end
    return nil
end

local function pre_start(c, id, x, y, z, finished)
    if not N.PRECOMPUTE or not PRE.MODES[NS.cur.mode or "move"] or swimming() then return false end
    local hx, hy = R.here()
    if not hx or R.dist2(hx, hy, x, y) < PRE.MIN_YD then return false end
    do
        local until_t = town_skip[key_of(x, y)]
        if until_t and R.now() < until_t then return false end
    end
    local goal = { x = x, y = y, z = z }
    local st = { id = id, done = false, started = false, planning = false, tries = 0, t0 = R.now(), regen_t = -1e9 }
    -- 1.2.75: the horizon asked for the NEXT stretch of the walk that is running to this very goal - spliced, not from the player
    local req = N._splice_req
    N._splice_req = nil
    if req and R.now() - req.t < 1.0 and R.dist2(req.x, req.y, x, y) < 3 and S.moving(c) and not S.path_pending(c) then
        st.splice = N.splice_point(c)
    end
    local request
    local function fallback(why)
        if st.done or NS.cur.id ~= id then return end
        st.done = true
        if st.splice then
            -- 1.2.75: a spliced re-plan that found nothing. A LONG goal (the server may never answer a plain query for it) keeps
            -- the running path - it is walked to its end and the horizon asks again; a nearer goal falls back to Axiom's own plan
            local fx0, fy0 = R.here()
            if fx0 and R.dist2(fx0, fy0, x, y) > LONG.MIN_YD then
                stats.splice_fails = (stats.splice_fails or 0) + 1
                R.trail("nav", "spliced re-plan unavailable (%s) - the running path stays", tostring(why))
                return
            end
        end
        if NS.cur.scanning == id then NS.cur.scanning = nil end
        stats.pre_fallbacks = (stats.pre_fallbacks or 0) + 1
        if st.sent_any and not st.winner then pcall(S.log_unanswered, c, tostring(why), x, y, st.sent_t and st.sent_t[1]) end
        -- Missing planner replies are transport trouble, not proof that terrain is blocked.
        if st.sent_any and not st.answered then
            local key = key_of(x, y)
            local tnow = R.now()
            local retry = NR.by[key]
            if not retry or tnow - retry.t > NR.TTL then retry = { n = 0 } end
            retry.n, retry.t = retry.n + 1, tnow
            NR.by[key] = retry
            if retry.n >= NR.N then
                retry.until_t = tnow + 15
                stats.pre_nr_giveups = (stats.pre_nr_giveups or 0) + 1
                R.trail("nav", "planner unanswered at (%.0f, %.0f) - keeping the waypoint and retrying after backoff", x, y)
                record_fail("plan_timeout")
                NS.cur.done = true
                return
            end
        end
        -- 1.2.79: a FAR goal is never handed to Axiom as one long plan (10-66 s of awaiting_path in the logs): a short leg is
        -- walked (N.detour: the leg, then the real goal again, planned from there)
        local fx0, fy0, fz0 = R.here()
        if fx0 and st.sent_any and R.dist2(fx0, fy0, x, y) > LEG.NEAR_LEG_MIN and not st.leg_fallback then
            st.leg_fallback = true
            local lp = LEG.point(fx0, fy0, fz0, x, y, z, LEG.HEDGE[1])
            if lp then
                R.trail("nav", "plan unavailable (%s) for a goal %.0f yd away - walking a short leg (%d yd) instead of a long Axiom plan",
                    tostring(why), R.dist2(fx0, fy0, x, y), LEG.HEDGE[1])
                local asked = floors_for(c, key_of(lp.x, lp.y), lp.x, lp.y, lp.z0, function(fl)
                    if NS.cur.id ~= id then return end
                    local best, bd = nil, nil
                    for _, h in ipairs(fl or {}) do
                        local dz = math.abs(h - lp.z0)
                        if dz <= LONG.FLOOR_DZ and (not bd or dz < bd) then best, bd = h, dz end
                    end
                    if best then
                        NS.cur.done = false
                        if N.detour({ x = lp.x, y = lp.y, z = best }, "no plan for a far goal", { max_yd = LEG.YD + 80, max_s = 70, label = "short leg" }) then
                            return
                        end
                    end
                    local sent2 = S.move_to(c, goal, finished, walk_options(NS.cur.mode), zoned(NS.cur.mode))
                    if not sent2 then NS.cur.done = true end
                end)
                if asked then return end
            end
        end
        R.trail("nav", "precomputed path unavailable (%s) - Axiom plans this walk itself", tostring(why))
        local sent = S.move_to(c, goal, finished, walk_options(NS.cur.mode), zoned(NS.cur.mode))
        if not sent then NS.cur.done = true end
    end
    st.fallback = fallback
    -- 0.1.53: a plan through an enemy town is not walked - Axiom's move_to with the town zones instead
    local function town_refused(list)
        local t = N.town_crossing(list, x, y)
        if not t then return false end
        town_skip[key_of(x, y)] = R.now() + N.TOWN_SKIP_S
        st.done = true
        stats.pre_town = (stats.pre_town or 0) + 1
        R.trail("nav", "plan audit: the path enters %s %s (%.0f yd across) - walking with Axiom's move_to and the town zones instead",
            tostring(t.kind), tostring(t.label), (t.r or 0) * 2)
        local sent = S.move_to(c, goal, finished, walk_options(NS.cur.mode), zoned(NS.cur.mode))
        if not sent then NS.cur.done = true end
        return true
    end
    local launch
    st.launch_saved = function(list)
        if town_refused(list) then return true end
        if N.pack_blocks(list) then
            st.done, NS.cur.done = true, true
            record_fail("unsafe_pack", x, y, z, false)
            return false
        end
        if not S.follow_path(c, list, finished, path_options(NS.cur.mode)) then CP.snap = nil return false end
        st.started = true
        NS.cur.leg_t = R.now()
        if st.partial then NS.cur.pre_partial = id end
        stats.pre_walks = (stats.pre_walks or 0) + 1
        return true
    end
    function launch(list)
        if town_refused(list) then return end
        if N.pack_blocks(list) then
            st.done, NS.cur.done = true, true
            record_fail("unsafe_pack", x, y, z, false)
            return false
        end
        if not S.follow_path(c, list, finished, path_options(NS.cur.mode)) then
            if st.started then return end
            return fallback("follow_path refused")
        end
        local first = not st.started
        st.started = true
        NS.cur.leg_t = R.now()
        if st.partial then NS.cur.pre_partial = id end
        if first then
            stats.pre_walks = (stats.pre_walks or 0) + 1
            R.trail("nav", "precomputed path: %d points planned in %.2f s, walked with follow_path", #list, R.now() - st.t0)
        else
            stats.pre_regens = (stats.pre_regens or 0) + 1
        end
    end
    -- 1.2.39 ROUTE AROUND STEEP GROUND, EITHER DIRECTION. The zone replans (PRE.TRIES) can leave a steep span on the plan
    -- (Darkshore: ~2 "too steep" give-ups per 4 min). Before the audited prefix / give-up, Axiom is asked for routes THROUGH
    -- a via point beside the span, on BOTH sides (left = +1, right = -1; WoW x is north, y is west; perpendicular to the climb, SIDE_OFFSETS yd out, nearest ring first). Each
    -- answer is audited like any plan; at a ring the shorter clean route wins and is walked with follow_path. Nothing here
    -- walks: Axiom plans (plan_route with a via node), this layer only picks. `after(false)` hands back to the old ladder.
    local function try_sides(audit, i, e, after)
        local a = audit[i]
        local b = audit[e or i + 1] or a
        local dx, dy = b.x - a.x, b.y - a.y
        local len = math.sqrt(dx * dx + dy * dy)
        if len < 0.5 then
            dx, dy = x - audit[1].x, y - audit[1].y
            len = math.sqrt(dx * dx + dy * dy)
        end
        if len < 0.5 then return after(false) end
        local px, py = -dy / len, dx / len
        local mx, my = (a.x + b.x) / 2, (a.y + b.y) / 2
        local ring = 0
        local function plan_len(list)
            local d, qx, qy = 0, audit[1].x, audit[1].y
            for k = 1, #list do d = d + R.dist2(qx, qy, list[k].x, list[k].y) qx, qy = list[k].x, list[k].y end
            return d
        end
        -- 1.2.87: a PARTIAL plan (a 300 yd leg of a long walk) is re-routed to the END OF THE LEG, never to the far goal: the via
        -- routes were asked as start -> via -> (goal 1680 yd away) - a long query, which Axiom never answers (log 18:17: 7
        -- plan_route calls a second, no reply, a restart storm, then a 150 yd short leg)
        local tgt = (st.partial and audit[#audit]) or goal
        local next_ring
        local why_n = { noplan = 0, short = 0, steep = 0 }      -- 1.2.44: why the via routes were unusable (logged when none was)
        local function ask(sign, off, done)
            local via = { x = mx + px * sign * off, y = my + py * sign * off, z = a.z or audit[1].z or 0 }
            if not st.flat then st.planning, st.plan_t = true, R.now() end
            local sent = S.plan_route(c, { { x = audit[1].x, y = audit[1].y, z = audit[1].z }, via, { x = tgt.x, y = tgt.y, z = tgt.z } }, function(ok, data)
                if st.done or NS.cur.id ~= id or NS.cur.done or (st.started and not st.flat) then return end
                local pts = (ok == true and type(data) == "table" and type(data.waypoints) == "table") and data.waypoints or nil
                local last = pts and pts[#pts]
                if not pts or #pts < 2 then why_n.noplan = why_n.noplan + 1 return done(nil) end
                if type(last) ~= "table" or not tonumber(last.x) or not tonumber(last.y)
                    or R.dist2(last.x, last.y, tgt.x, tgt.y) > PRE.END_YD then
                    why_n.short = why_n.short + 1
                    return done(nil)
                end
                local list = pre_trim(pts)
                if #list == 0 then return done(nil) end
                local chk = { { x = audit[1].x, y = audit[1].y, z = audit[1].z } }
                for _, q in ipairs(list) do chk[#chk + 1] = q end
                if N.steep_at(chk) or (st.danger_mode and N.danger_at(chk, st.danger_list)) then why_n.steep = why_n.steep + 1 return done(nil) end
                local rgh, flen = roughness(chk)
                -- 1.2.181: ...and not much longer (592 yd was taken to climb 9 yd less)
                if st.flat and (rgh > st.flat.base * FLAT.GAIN or flen > st.flat.len * FLAT.MAX_LONGER) then
                    why_n.steep = why_n.steep + 1 return done(nil)
                end
                return done({ list = list, len = plan_len(list), rough = rgh })
            end)
            if not sent then st.planning = false why_n.noplan = why_n.noplan + 1 return done(nil) end
        end
        -- Both sides of one offset are requested together, then the next ring if needed.
        -- This avoids six speculative requests competing with Axiom recovery. Later offsets
        -- one ring (both sides) at a time. The nearest ring that has a clean route still wins (the shorter side of it): as the answers
        -- arrive the rings are judged in order, and a ring is decided as soon as its two sides are both answered and every nearer ring
        -- has been. (Measured: left-then-right ring by ring took 0.45 s per plan; replies are instant or never, so asking together
        -- costs one reply time, not six.)
        next_ring = function()
            local first = ring + 1
            if not SIDE_OFFSETS[first] then
                R.trail("nav", "plan audit: no way around the steep span at (%.0f, %.0f): %d via routes asked out to %d yd - no plan %d, ended short %d, still steep %d",
                    mx, my, 2 * #SIDE_OFFSETS, SIDE_OFFSETS[#SIDE_OFFSETS], why_n.noplan, why_n.short, why_n.steep)
                return after(false, why_n)
            end
            local last = first == 1 and math.min(SIDE_BATCH, #SIDE_OFFSETS) or first
            ring = last
            local res, left_n, settled = {}, 0, false
            for r = first, last do res[r] = { pending = 2 } end
            local function judge()
                if settled then return end
                for r = first, last do
                    local q = res[r]
                    if q.pending > 0 then return end                   -- a nearer ring is not decided yet
                    local best, best_side = q.l, "left"
                    if q.r and (not best or (st.flat and q.r.rough < best.rough) or (not st.flat and q.r.len < best.len)) then best, best_side = q.r, "right" end
                    if best then
                        settled = true
                        if st.flat then
                            local px0, py0 = R.here()
                            if st.done or NS.cur.id ~= id or not px0 or R.dist2(px0, py0, audit[1].x, audit[1].y) > FLAT.MOVED_YD then return end
                            stats.pre_flat = (stats.pre_flat or 0) + 1
                            R.trail("nav", "flat terrain: a flatter route on the %s (%d yd out) - %.0f yd of climbing instead of %.0f, %.0f yd walk instead of the plan's",
                                best_side, SIDE_OFFSETS[r], best.rough, st.flat.base, best.len)
                            return launch(best.list)
                        end
                        stats.pre_sides = (stats.pre_sides or 0) + 1
                        R.trail("nav", "plan audit: %s at (%.0f, %.0f) - routed around it on the %s (%d yd out, %d points, %.0f yd walk)",
                            st.danger_mode and "an excluded enemy" or "steep span", mx, my, best_side, SIDE_OFFSETS[r], #best.list, best.len)
                        st.planning = false
                        return launch(best.list)
                    end
                end
                settled = true
                st.planning = false
                return next_ring()
            end
            for r = first, last do
                for _, side in ipairs({ 1, -1 }) do
                    if settled then break end
                    ask(side, SIDE_OFFSETS[r], function(rr)
                        if settled then return end
                        local q = res[r]
                        q.pending = q.pending - 1
                        if side == 1 then q.l = rr else q.r = rr end
                        judge()
                    end)
                end
            end
        end
        next_ring()
    end

    request = function(initial)
        st.tries = st.tries + 1
        local fx, fy, fz = R.here()
        if not fx then return fallback("no position") end
        st.planning, st.plan_t = true, R.now()
        if initial then NS.cur.scanning, NS.cur.scan_t = id, R.now() end      -- before the call: a reply may be synchronous
        -- 1.2.75: where the plan starts - the splice point ahead on the running path, else the player
        local sx, sy, sz = fx, fy, fz
        if st.splice then sx, sy, sz = st.splice.x, st.splice.y, st.splice.z end
        -- 1.2.77: a fresh race of plan requests (the first valid reply wins)
        st.winner, st.inflight, st.serial, st.sent_t, st.hedge_n, st.hedge_busy = nil, 0, 0, {}, 0, false
        local handle
        handle = function(ok, data)
            if st.done or NS.cur.id ~= id or NS.cur.done then return end
            st.planning = false
            if initial and NS.cur.scanning == id then NS.cur.scanning = nil end
            local function unusable(why)
                if st.started then return end              -- a swap that found nothing: the old path runs on
                return fallback(why)
            end
            local pts = (ok == true and type(data) == "table" and type(data.waypoints) == "table") and data.waypoints or nil
            -- 1.2.75: an anchored plan that failed is asked again plainly (the anchors may sit on a disconnected island)
            if (not pts or #pts < 2) and st.anchored and not st.started and not st.no_anchor then
                st.no_anchor, st.anchored = true, false
                R.trail("nav", "anchored plan to (%.0f, %.0f) got no path - asking the plain plan", x, y)
                return request(initial)
            end
            if not pts or #pts < 2 then return unusable("no plan") end
            local last = pts[#pts]
            local end_short = type(last) ~= "table" or not tonumber(last.x) or not tonumber(last.y)
                or R.dist2(last.x, last.y, x, y) > PRE.END_YD
            -- 1.2.75 PARTIAL PLAN: ends short but gets well closer - walked as far as it goes, the horizon plans the rest
            if end_short and type(last) == "table" and tonumber(last.x) then
                local gain = R.dist2(sx, sy, x, y) - R.dist2(last.x, last.y, x, y)
                if gain >= LONG.PARTIAL_GAIN and R.dist2(last.x, last.y, x, y) >= LONG.PARTIAL_SHORT then
                    st.partial = true
                    stats.pre_partials = (stats.pre_partials or 0) + 1
                    R.trail("nav", "partial plan: %d points, ends %.0f yd short of the goal, %.0f yd closer - walked, the next stretch is planned while running",
                        #pts, R.dist2(last.x, last.y, x, y), gain)
                    end_short = false
                end
            end
            if end_short then
                if st.anchored and not st.started and not st.no_anchor then
                    st.no_anchor, st.anchored = true, false
                    R.trail("nav", "anchored plan ends short of the goal - asking the plain plan")
                    return request(initial)
                end
                return unusable("plan ends short of the goal")
            end
            -- 1.2.75 SPLICE: keep the running path up to the splice point, continue with this plan from it
            if st.splice then
                local tail = {}
                for _, p in ipairs(pts) do
                    if type(p) == "table" and tonumber(p.x) and tonumber(p.y) then tail[#tail + 1] = { x = p.x, y = p.y, z = p.z or 0 } end
                end
                if #tail > 0 and R.dist2(tail[1].x, tail[1].y, st.splice.x, st.splice.y) <= 3 then table.remove(tail, 1) end
                if #tail == 0 then return unusable("empty tail") end
                local chk = { { x = st.splice.x, y = st.splice.y, z = st.splice.z } }
                for _, q in ipairs(tail) do chk[#chk + 1] = q end
                if N.steep_at(chk) then
                    R.trail("nav", "spliced re-plan crosses steep ground - the running path stays")
                    st.done = true
                    return
                end
                local old = running_to(c, st.splice)
                local list = {}
                if old then for _, q in ipairs(old) do list[#list + 1] = q end end
                for _, q in ipairs(tail) do list[#list + 1] = q end
                stats.pre_splices = (stats.pre_splices or 0) + 1
                R.trail("nav", "spliced re-plan: %d yd of the running path kept (%d points), %d new points from %.0f, %.0f%s", old and #old or 0,
                    old and #old or 0, #tail, st.splice.x, st.splice.y, st.partial and " (partial)" or "")
                st.splice_done = true
                return launch(list)
            end
            local list = pre_trim(pts)
            if #list == 0 then return unusable("empty plan") end
            -- audit: a steep span on the plan becomes an avoidance zone and the path is planned again
            st.in_reply = true
            local zoned = false
            -- Include the connector from the player, before trimming away its
            -- first point: otherwise the initial climb can escape the audit.
            local audit = {{x=fx,y=fy,z=fz}}
            for _, point in ipairs(list) do audit[#audit+1] = point end
            local i, e = N.steep_at(audit)
            if i and st.tries <= PRE.TRIES then
                zoned = N.zone_span(audit[i], audit[e or i + 1], "unsafe slope") == "new"
                if zoned then
                    R.trail("nav", "plan audit: steep span (rise %.1f / run %.1f) - zone, planning again",
                        (audit[e or i + 1].z or 0) - (audit[i].z or 0), R.dist2(audit[i].x, audit[i].y, audit[e or i + 1].x, audit[e or i + 1].y))
                end
            elseif i then
                R.trail("nav", "plan audit: steep span at point %d of %d, no zone left to try", i, #list)
            end
            st.in_reply = false
            if zoned then return request(initial) end
            if i and not st.sides_tried and not st.started then
                st.sides_tried = true
                return try_sides(audit, i, e, function(found, why)
                    if found == false then
                        -- 0.1.88 (log 2026-12-11 23:34, Nijel's Point turn-in): every via route had NO plan (none short, none steep)
                        -- - the mesh has no other way, Axiom's switchback road is the route. Its spans were each a short ramp under the
                        -- client limit, but more than RAMP_SPANS of them, so the destination was given up and the step skipped. The
                        -- only route is walked when each span is a short ramp, however many; Axiom's stuck handling covers a real wall.
                        -- 0.1.89 / Party 0.2.71 (log 2026-12-12 09:09, Prospector Whelgar: no plan 5, still steep 5, ended short 0 - the
                        -- step skipped after 6 minutes; user 2026-12-12 "walk it"): no via route ENDED SHORT of the span, so none avoids it
                        -- - whether the others had no plan or were steep too, the plan is the only way.
                        local only = type(why) == "table" and (why.short or 0) == 0 and ((why.noplan or 0) + (why.steep or 0)) > 0
                        if only and N.tolerable_steep(audit, N.RAMP_SPANS_ONLY) and not st.started then
                            stats.pre_tolerated = (stats.pre_tolerated or 0) + 1
                            R.trail("nav", "plan audit: no other route exists round the steep span at point %d (every via route unplannable) - its spans are short ramps under the %.2f client limit, walking the plan as Axiom made it", i, N.RAMP_MAX)
                            return launch(list)
                        end
                        -- 1.2.46 A SHORT MESH RAMP IS NOT A WALL. Every side route crossed the same span (log 2026-11-18 09:34: rise 3.2 over
                        -- 2.8 yd, grade 1.14, 10/10 via routes still steep): it is the only way out, the navmesh calls it walkable (the
                        -- client's own limit is ~50 deg = 1.19) and the old ladder then walked only the 29 yd before it and gave the
                        -- destination up. A plan whose steep spans are all short, under that limit, and few is walked as planned.
                        if N.tolerable_steep(audit) and not st.started then
                            stats.pre_tolerated = (stats.pre_tolerated or 0) + 1
                            R.trail("nav", "plan audit: no way around the steep span at point %d - it is a short mesh ramp (under the %.2f client limit), walking the plan as Axiom made it", i, N.RAMP_MAX)
                            return launch(list)
                        end
                        st.tries = PRE.TRIES + 1 return handle(ok, data)      -- no clean side route: the old ladder
                    end
                end)
            end
            if not i and not st.danger_tried and not st.started and NS.cur.mode ~= "combat" then
                st.danger_tried = true
                local di, de, dl, dd = N.danger_at(audit)
                if di then
                    st.danger_mode, st.danger_list = true, dl
                    stats.pre_danger = (stats.pre_danger or 0) + 1
                    R.trail("nav", "plan audit: the path enters the aggro circle of %s (level %s, %.0f yd) at point %d of %d - asking for a route round it",
                        tostring(dd and dd.unit and select(2, pcall(function() return dd.unit:get_name() end)) or (dd and dd.name and (dd.name .. (dd.pack and " (a camp)" or ""))) or "an excluded enemy"),
                        tostring(dd and dd.level), (dd and dd.r) or 0, di, #audit)
                    return try_sides(audit, di, de, function(found)
                        if found == false then
                            R.trail("nav", "plan audit: no clean route round the excluded enemy - the plan is walked as planned")
                            return launch(list)
                        end
                    end)
                end
            end
            -- 1.2.88: a hilly plan (no span steep enough to reject) is walked, and flatter routes round it are asked
            if not i and not st.sides_tried and not st.started and not st.splice and (NS.cur.mode == "guide" or NS.cur.mode == "move") then
                local rg, ln, wi = roughness(audit)
                if ln >= FLAT.MIN_YD and ln <= FLAT.MAX_YD and rg / ln > FLAT.TRIGGER and audit[wi + 1] then
                    st.sides_tried = true
                    st.flat = { base = rg, len = ln }
                    R.trail("nav", "flat terrain: the plan climbs / drops %.0f yd over %.0f yd (%.2f per yd) - walking it, flatter via routes are asked", rg, ln, rg / ln)
                    launch(list)
                    return try_sides(audit, wi, wi + 1, function() end)
                end
            end
            if i then
                -- LONG PATHS (action log 2026-11-15 17:02, a 1510 yd corpse run): any steep span anywhere on a long plan
                -- rejected the WHOLE plan, the walk never started and the player stood still for ever. The steep span
                -- is never walked, but the audited part BEFORE it is: follow that prefix, then plan again from where it
                -- ends (the next plan is audited the same way; a plan whose first steep span is near the start is still
                -- rejected, so a real wall is never walked at).
                local prefix, plen, px, py = {}, 0, fx, fy
                for k = 2, i do                         -- audit[1] is the player, audit[2..i] are safe points
                    local q = audit[k]
                    prefix[#prefix + 1] = { x = q.x, y = q.y, z = q.z }
                    plen = plen + R.dist2(px, py, q.x, q.y)
                    px, py = q.x, q.y
                end
                if not st.started and steep_block(x, y, z, audit[i].x, audit[i].y) then
                    st.done, NS.cur.done = true, true
                    record_fail("unsafe_slope", x, y, z, false)
                    NS.fail.give_up, NS.fail.t = true, R.now()
                    return
                end
                SEG.key = SEG.key == key_of(x, y) and SEG.key or key_of(x, y)
                if SEG.key ~= SEG.last then SEG.last, SEG.n = SEG.key, 0 end
                if #prefix >= 1 and plen >= PRE.MIN_PREFIX and SEG.n < PRE.MAX_SEGMENTS and not st.started then
                    SEG.n = SEG.n + 1
                    local sb = audit[e or i + 1] or audit[i]
                    R.trail("nav", "plan audit: steep span at point %d of %d (rise %.1f over %.1f yd, grade %.2f, at %.0f, %.0f) - walking the audited %.0f yd before it (segment %d), then planning again",
                        i, #list, (sb.z or 0) - (audit[i].z or 0), R.dist2(audit[i].x, audit[i].y, sb.x, sb.y),
                        ((sb.z or 0) - (audit[i].z or 0)) / math.max(R.dist2(audit[i].x, audit[i].y, sb.x, sb.y), 0.01),
                        audit[i].x, audit[i].y, plen, SEG.n)
                    local function prefix_finished(success, reason)
                        if NS.cur.id ~= id then return end
                        if success then
                            NS.cur.done = true
                            return issue_walk(c, x, y, z, NS.cur.mode or "move")
                        end
                        return finished(success, reason)
                    end
                    if S.follow_path(c, prefix, prefix_finished, path_options(NS.cur.mode)) then
                        st.started = true
                        NS.cur.prefix_id = id
                        NS.cur.leg_t = R.now()
                        stats.pre_walks = (stats.pre_walks or 0) + 1
                        return
                    end
                end
                -- A rejected plan must never fall through to follow_path or
                -- blind move_to of the same goal. Keep a prior audited path
                -- during regeneration; otherwise report a bounded refusal.
                -- 1.2.13 NEVER STAND STILL ON A LONG WALK. The 17:38 log: 107 yd walked, then "plan rejected: unsafe
                -- slope within 0 yd of the start" and the corpse run (428 yd) stood still for ever. The audit is this
                -- layer's own extra caution; Axiom's mesh plan is walkable by construction and Axiom steers and
                -- recovers on its own. So a steep span at the start hands the walk to Axiom (move_to), and the
                -- rolling horizon / replan keep asking for the next stretch until the destination is reached.
                if not st.started then
                    -- 1.2.22: a living player is NOT handed a route that starts on steep ground (the 19:27 log: Axiom walked 340 yd
                    -- of "recovering", stuck at a cliff). Only a ghost on a corpse run is handed to Axiom (it falls for free).
                    if steep_block(x, y, z, fx, fy, true) then
                        st.done, NS.cur.done = true, true
                        record_fail("unsafe_slope", x, y, z, false)
                        NS.fail.give_up, NS.fail.t = true, R.now()
                        return
                    end
                    R.trail("nav", "plan audit: steep span within %.0f yd of the start - Axiom plans and walks this leg itself", plen)
                    return fallback("steep span at the start")
                end
                R.trail("nav", "plan audit: steep span within %.0f yd of the start - the running path stays", plen)
                return
            end
            launch(list)
        end
        local function race_cb(sn)
            return function(ok, data)
                if st.done or NS.cur.id ~= id or NS.cur.done then return end
                if st.winner and st.winner ~= sn then return end             -- a later reply of a lost race
                st.answered = true
                NR.by[key_of(x, y)] = nil
                st.inflight = math.max(0, (st.inflight or 1) - 1)
                local valid = ok == true and type(data) == "table" and type(data.waypoints) == "table" and #data.waypoints >= 2
                if not valid and st.inflight > 0 then return end             -- the others are still out
                -- 1.2.79: a leg with no path: the next shorter leg at once (no waiting for the clock)
                if not valid and st.leg and (st.hedge_n or 0) < #LEG.HEDGE and not st.started and st.do_hedge then
                    if (st.hedge_n or 0) == 0 then LEG.note_fail(key_of(x, y), st.leg_yd, R.now()) end
                    st.hedge_n = (st.hedge_n or 0) + 1
                    R.trail("nav", "leg plan got no path - asking a shorter leg (%d yd)", LEG.HEDGE[st.hedge_n])
                    pcall(st.do_hedge, st.hedge_n)
                    return
                end
                local lat = R.now() - (st.sent_t[sn] or st.plan_t or R.now())
                if valid then
                    PS.lat[#PS.lat + 1] = lat
                    PS.n = PS.n + 1
                    st.winner = sn
                    if st.leg and sn == 1 and (st.hedge_n or 0) == 0 then LEG.note_ok(key_of(x, y), st.leg_yd) end
                    if sn > 1 then
                        PS.hedge_wins = PS.hedge_wins + 1
                        R.trail("nav", "hedged plan won: request %d answered in %.2f s (the first had no reply)", sn, lat)
                        if st.alt_floor and st.alt_floor[sn] then
                            cache_put(NS.zfix, "zfix", key_of(x, y), st.alt_floor[sn])
                        end
                    end
                end
                return handle(ok, data)
            end
        end
        local function send(nodes, is_hedge, alt_z)
            if st.done or NS.cur.id ~= id or NS.cur.done then return false end
            st.serial = st.serial + 1
            local sn = st.serial
            st.sent_t[sn] = R.now()
            if not is_hedge then st.plan_t = R.now() end
            if alt_z then st.alt_floor = st.alt_floor or {} st.alt_floor[sn] = alt_z end
            st.inflight = (st.inflight or 0) + 1
            local sent = S.plan_route(c, nodes, race_cb(sn), walk_options(NS.cur.mode))
            if sent then st.sent_any = true end
            if not sent then
                st.inflight = math.max(0, st.inflight - 1)
                if is_hedge then return false end
                st.planning = false
                if st.started then return false end
                fallback("plan not sent")
                return false
            end
            return true
        end
        --- 1.2.91: the next shorter leg / another floor - asked only after a FAILED reply (race_cb), never on a clock.
        st.do_hedge = function(n)
            if st.done or NS.cur.id ~= id or NS.cur.done or st.started or st.winner then return end
            local dist = R.dist2(sx, sy, x, y)
            local start0 = { x = sx, y = sy, z = sz }
            PS.hedged = PS.hedged + 1
            if n == 1 then PS.no_reply = PS.no_reply + 1 end
            if dist > LEG.DIRECT then
                local leg = LEG.HEDGE[n] or LEG.HEDGE[#LEG.HEDGE]
                local f = leg / dist
                local ax, ay, az0 = sx + (x - sx) * f, sy + (y - sy) * f, sz + ((z or sz) - sz) * f
                R.trail("nav", "plan: asking a shorter leg - the first %d yd of the way", leg)
                floors_for(c, key_of(ax, ay), ax, ay, az0, function(fl)
                    if st.done or NS.cur.id ~= id or NS.cur.done or st.started or st.winner then return end
                    local best, bd = nil, nil
                    for _, h in ipairs(fl or {}) do
                        local dz = math.abs(h - az0)
                        if dz <= LONG.FLOOR_DZ and (not bd or dz < bd) then best, bd = h, dz end
                    end
                    if best then
                        send({ start0, { x = ax, y = ay, z = best } }, true)
                    elseif n >= #LEG.HEDGE and (st.inflight or 0) == 0 then
                        -- 1.2.79: no floor for any leg point and nothing out: do not wait for the clock
                        fallback("no mesh floor for any leg point")
                    end
                end)
            else
                R.trail("nav", "plan: asking another floor of the goal")
                floors_for(c, key_of(x, y), x, y, z, function(fl)
                    if st.done or NS.cur.id ~= id or NS.cur.done or st.started or st.winner then return end
                    local alts = {}
                    for _, h in ipairs(fl or {}) do
                        if math.abs(h - z) > HEIGHT_SAME then alts[#alts + 1] = h end
                    end
                    local pick = alts[n] or alts[1]
                    if pick and not (n >= 2 and dist >= LEG.NEAR_LEG_MIN) then
                        send({ start0, { x = x, y = y, z = pick } }, true, pick)
                    elseif n >= 2 and dist >= LEG.NEAR_LEG_MIN then
                        -- 1.2.79b: no other floor and still no reply: the goal itself may be unreachable (log 17:16, Darkshore
                        -- 54,33: 5 asks, no answer, while a 175 yd leg was planned at once) - a leg TOWARD it, so the player
                        -- gets close and arrives short instead of standing
                        local lp = LEG.point(sx, sy, sz, x, y, z, LEG.HEDGE[1])
                        if lp then
                            R.trail("nav", "plan: still no reply - a hedge request for a %d yd leg toward the goal", LEG.HEDGE[1])
                            floors_for(c, key_of(lp.x, lp.y), lp.x, lp.y, lp.z0, function(fl2)
                                if st.done or NS.cur.id ~= id or NS.cur.done or st.started or st.winner then return end
                                local best, bd = nil, nil
                                for _, h in ipairs(fl2 or {}) do
                                    local dz = math.abs(h - lp.z0)
                                    if dz <= LONG.FLOOR_DZ and (not bd or dz < bd) then best, bd = h, dz end
                                end
                                if not best and (not fl2 or #fl2 == 0) then best = lp.z0 end
                                if best then send({ start0, { x = lp.x, y = lp.y, z = best } }, true) end
                            end)
                        end
                    end
                end)
            end
        end
        local start = { x = sx, y = sy, z = sz }
        -- 1.2.77 PREFETCH HIT: the path to this waypoint was planned while the previous leg ran - no request at all
        if not st.splice and not st.prefetch_tried then
            st.prefetch_tried = true
            local pf = PF.plan
            if pf and R.now() - pf.t < PF.MAX_AGE and R.dist2(pf.tx, pf.ty, x, y) < 3 and R.dist2(sx, sy, pf.fx, pf.fy) < 35 then
                PF.plan = nil
                PS.prefetch_used = PS.prefetch_used + 1
                R.trail("nav", "prefetched path used: %d points planned while the last leg ran - no wait", #pf.pts)
                st.winner = 1
                return handle(true, { waypoints = pf.pts })
            end
        end
        -- 1.2.78 / 1.2.79: the ESP's bypass points (hazards on the way), and for a far goal a LEG - never a query longer than LEG.YD
        local dist_goal = R.dist2(sx, sy, x, y)
        -- 0.1.60 (audit 2026-12-09): the leg planner is S.plan_route, built on client:find_path (AXIOM 1.29+). The gate tested
        -- client.plan_route, which the AXIOM reference lists as REMOVED ("move_to each place in turn"): when the shim goes, every
        -- far goal would have lost its leg plan silently. It now tests the call the planner really makes.
        if not st.no_anchor and dist_goal > 60 and type(c.find_path) == "function" then
            -- 1.2.94 THE CORPSE-RUN SHAPE (user: "send one plain 2-node start -> goal plan ... add vias only when a hazard actually
            -- crosses the path"): measured on a fresh server a 2-node 1190 yd plan answers in 0.14 s, and the corpse run (1279 yd, one
            -- plan) in 0.25 s; the 1.2.79 300 yd leg points, floor queries and pre-planned ESP vias were answers to "no reply" bursts
            -- that were queue pile-ups. No vias are planned in advance: the audit of the reply (N.danger_at -> try_sides) asks for a
            -- route round a hazard that really crosses the path. Only a goal beyond LEG.DIRECT is asked as a LEG.YD leg.
            local vias = {}
            local far = dist_goal > LEG.DIRECT
            local leg_yd = LEG.length_for(key_of(x, y), R.now())
            local leg = far and LEG.point(sx, sy, sz, x, y, z, leg_yd) or nil
            if far and not leg then far = false end
            if far or #vias > 0 then
                local items = {}
                for _, v in ipairs(vias) do
                    if not far or (v.along or 0) < leg_yd - 20 then items[#items + 1] = v end
                end
                if far then
                    leg.along = leg_yd
                    items[#items + 1] = leg
                end
                table.sort(items, function(p, q) return (p.along or 0) < (q.along or 0) end)
                st.anchored, st.leg, st.wait, st.leg_yd = true, far, LEG.WAIT_S, leg_yd
                local nvia = #vias
                return LONG.resolve(c, items, function(list)
                    if st.done or NS.cur.id ~= id or NS.cur.done then return end
                    if far and (#list == 0 or math.abs(list[#list].x - leg.x) > 0.5 or math.abs(list[#list].y - leg.y) > 0.5) then
                        -- the leg point has no mesh floor: the shorter leg is asked instead
                        if (st.hedge_n or 0) == 0 then LEG.note_fail(key_of(x, y), leg_yd, R.now()) end
                        st.hedge_n = (st.hedge_n or 0) + 1
                        R.trail("nav", "leg point (%.0f, %.0f) has no mesh floor - asking a shorter leg", leg.x, leg.y)
                        if st.hedge_n <= #LEG.HEDGE then return pcall(st.do_hedge, st.hedge_n) end
                        return fallback("no floor for a leg point")
                    end
                    local nodes = { start }
                    for _, a in ipairs(list) do nodes[#nodes + 1] = a end
                    if not far then nodes[#nodes + 1] = goal end
                    stats.pre_legs = (stats.pre_legs or 0) + (far and 1 or 0)
                    if far then
                        R.trail("nav", "leg route: %.0f yd to the goal, planned %d yd of it%s (a leg, never a long query)", dist_goal, leg_yd,
                            nvia > 0 and string.format(" around %d hazard(s)", nvia) or "")
                    else
                        local why = {}
                        for _, v in ipairs(vias) do why[#why + 1] = v.why end
                        R.trail("nav", "ESP: %d hazard(s) on the way (%s) - planned through %d point(s) around them", nvia, table.concat(why, "; "), #list)
                    end
                    send(nodes)
                end)
            end
        end
        send({ start, goal })
    end
    --- re-generation (a zone, a hazard): a fresh path from where the player stands, swapped in
    st.again = function(why)
        if st.done or not st.started or st.in_reply or NS.cur.id ~= id then return false end
        if st.planning and R.now() - (st.plan_t or 0) < PRE.WAIT_S then return false end
        if R.now() - st.regen_t < PRE.REGEN_GAP then return false end
        st.regen_t, st.tries = R.now(), 0
        R.trail("nav", "path re-generated while walking (%s)", tostring(why))
        request(false)
        return true
    end
    NS.cur.pre = st
    -- 1.2.88: the route that was calculated before the fight, walked again
    do
        local list, partial, info = CP.take(x, y)
        if list then
            st.partial = partial
            st.planning = false
            R.trail("nav", "combat over: walking the SAME route as before the fight - %s", info)
            stats.cp_resumed = (stats.cp_resumed or 0) + 1
            st.t0 = R.now()
            return st.launch_saved(list)
        end
    end
    request(true)
    return true
end

--- Called every pulse: a first plan with no reply after WAIT_S becomes a plain move_to.
local function pre_watch()
    local st = NS.cur.pre
    -- 1.2.91: ONE plan in flight. No time-driven hedge requests any more (each extra request queued behind the library's own
    -- HTTP 422 retry chain); a plan with no reply is waited for until its wait ends, a FAILED reply asks the next shorter leg.
    local wait = st and st.wait or PRE.WAIT_S                        -- 1.2.75: an anchored (long) plan gets longer
    if st and st.id == NS.cur.id and st.planning and not st.started and not st.done
        and (R.now() - (st.plan_t or R.now())) > wait then
        local c = N.client()
        if c and S.recovering(c) then return end
        st.planning = false
        local axiom_state = S.diagnostic()
        if axiom_state then R.trail("nav", "plan timeout: Axiom %s", axiom_state) end
        st.fallback("no reply in " .. tostring(wait) .. " s")
    end
end

-- NEXT-WAYPOINT HINT (ported from Forever Questing 1.29.0). The engine says which point it
-- will walk after the current one (N.hint_next, cheap, every route tick). While the player
-- walks a guide leg and that point is FLOOR_FIRST yd or more away, its floors are asked
-- once, so the chain-ahead retarget finds the floor already known and issues its walk
-- (and its precomputed path) without a floor query first.
local hint = nil
local HINT_TTL = 3.0
function N.hint_next(pos, key)
    local x, y, z = R.xyz(pos)
    if not x or not key then return false end
    if not hint or hint.key ~= key then
        hint = { key = key, x = x, y = y, z = z, floors = false }
    end
    hint.t = R.now()
    return true
end

local function prefetch_floor(c, x, y, z)
    local k = key_of(x, y)
    if NS.zfix[k] then return end
    local st = NS.zscan[k]
    if st and st.checked and (R.now() - st.t) <= FAIL_WINDOW then return end
    floors_for(c, k, x, y, z, function(list, st2)
        if #list >= 2 then return end          -- stacked floors: the normal walk picks by reachability
        st2.checked = true
        if #list == 1 then cache_put(NS.zfix, "zfix", k, list[1]) end
    end)
end

local function hint_tick()
    if not hint or hint.floors or R.now() - hint.t > HINT_TTL then return end
    if (NS.cur.mode ~= "guide" and NS.cur.mode ~= "move") or not NS.cur.x or NS.cur.done or swimming() then return end
    local c = N.client()
    if not c or not S.moving(c) then return end
    local hx, hy = R.here()
    if not hx or R.dist2(NS.cur.x, NS.cur.y, hint.x, hint.y) < 3 then return end
    if R.dist2(hx, hy, hint.x, hint.y) >= FLOOR_FIRST then
        hint.floors = true
        prefetch_floor(c, hint.x, hint.y, hint.z)
    end
end

--- 1.2.77 PREFETCH: while the running leg has less than PF.NEAR yd of path left, the path from this leg's goal to the guide's next
--- waypoint (the hint) is planned once and kept (PF.plan); request() uses it when the guide asks for that waypoint.
local function pf_tick(c)
    if PF.asking or not hint or R.now() - hint.t > HINT_TTL then return end
    if NS.cur.mode ~= "guide" or not NS.cur.x or NS.cur.done or NS.det or swimming() or not S.moving(c) or S.path_pending(c) then return end
    if R.dist2(NS.cur.x, NS.cur.y, hint.x, hint.y) < 20 then return end
    local pf = PF.plan
    if pf and R.dist2(pf.tx, pf.ty, hint.x, hint.y) < 3 and R.dist2(pf.fx, pf.fy, NS.cur.x, NS.cur.y) < 3 then return end   -- already have it
    local key = string.format("%d|%d|%d|%d", math.floor(NS.cur.x), math.floor(NS.cur.y), math.floor(hint.x), math.floor(hint.y))
    if PF.key == key then return end
    local left = N.LA and N.LA.path_left and N.LA.path_left() or nil
    if not left or left > PF.NEAR then return end
    PF.key, PF.asking = key, true
    PS.prefetch_asked = PS.prefetch_asked + 1
    local fx, fy, fz, tx, ty, tz = NS.cur.x, NS.cur.y, NS.cur.z or 0, hint.x, hint.y, hint.z or NS.zfix[key_of(hint.x, hint.y)] or NS.cur.z or 0
    local sent = S.plan_route(c, { { x = fx, y = fy, z = fz }, { x = tx, y = ty, z = tz } }, function(ok, data)
        PF.asking = false
        if ok == true and type(data) == "table" and type(data.waypoints) == "table" and #data.waypoints >= 2 then
            local pts = {}
            for _, p in ipairs(data.waypoints) do
                if type(p) == "table" and tonumber(p.x) and tonumber(p.y) then pts[#pts + 1] = { x = p.x, y = p.y, z = p.z or 0 } end
            end
            local last = pts[#pts]
            if last and R.dist2(last.x, last.y, tx, ty) <= PRE.END_YD then
                PF.plan = { fx = fx, fy = fy, tx = tx, ty = ty, pts = pts, t = R.now() }
            end
        end
    end)
    if not sent then PF.asking = false end
end

local function preserve_height(mode)
    return mode == "interaction" or mode == "indoor" or mode == "swim"
end

--- 2026-12-02: a submerged player's destination well below / above them keeps its depth in the
--- "same destination" checks: a target that only moved up or down is a new destination.
local function depth_kept(mode, z)
    if preserve_height(mode) then return true end
    if type(z) ~= "number" or not swimming() then return false end
    local _, _, hz = R.here()
    return hz ~= nil and math.abs(z - hz) > 1.5
end

--- 1.2.176: is the height z at (x, y) too high above hz to be believed? Never once the floor
--- query has confirmed a floor at that height here (a vendor up a hill was walked at the
--- player's height, failed at once and was sent again, 105 times in a minute).
function N.too_high(x, y, z, hz, mode)
    if not hz or (z - hz) <= CLIMB_ABOVE then return false end
    -- 0.1.66 (log 2026-12-09 21:50: the ghost at the graveyard z 58, the body at z 155 - "96 yd above the player - walking at
    -- z 58", then the floor query at z 58 found only the mountain top z 264 and the corpse run ended 100 yd short for minutes):
    -- a corpse height is the body's own (get_corpse_position / where it fell), never a flyer / cliff guess
    if mode == "corpse" then return false end
    local k = key_of(x, y)
    if NS.zfix[k] and math.abs(NS.zfix[k] - z) <= HEIGHT_SAME then return false end
    local st = NS.zscan[k]
    for i = 1, #(st and st.list or {}) do
        if math.abs(st.list[i] - z) <= HEIGHT_SAME then return false end
    end
    return true
end

-- 1.2.43 WALK LOOP BREAKER. Log 2026-11-18 09:03-09:06: a supply run to an inn 1,100 yd away was re-issued every second, 100+ times,
-- while the player stood on one spot (-5516, -4061) for over two minutes. No walk ever ran long enough to fail or be reported (a
-- replaced walk gets no callback), the stuck ladder and the 5-minute hearth rule both need a RUNNING walk, and Auto Load saw "has
-- not moved for 5 minutes" and reloaded. The same destination asked LOOP_N times within a window while the player has not moved
-- LOOP_MOVE yd is a loop: pace retries for that destination while keeping the waypoint eligible.
local LP = { key = nil, n = 0, t0 = 0, x = nil, y = nil }
local LOOP_N, LOOP_MIN_S, LOOP_MOVE = 8, 6.0, 4.0
local function walk_loop(c, x, y, z, mode)
    if mode == "combat" or mode == "elevator" or mode == "boat" or mode == "swim" or mode == "portal" or mode == "astar" then return false end
    local hx, hy = R.here()
    if not hx then return false end
    local now = R.now()
    local k = key_of(x, y)
    if LP.key ~= k or not LP.x or R.dist2(hx, hy, LP.x, LP.y) > LOOP_MOVE or (now - LP.t0) > 60 then
        LP.key, LP.n, LP.t0, LP.x, LP.y = k, 1, now, hx, hy
        return false
    end
    LP.n = LP.n + 1
    if LP.n < LOOP_N or (now - LP.t0) < LOOP_MIN_S then return false end
    local state = c and S.full_state(c) or nil
    R.trail("nav", "walk loop: %d walks to (%.0f, %.0f) in %.0f s and the player moved %.1f yd (Axiom state %s, mode %s) - giving this destination up for a while",
        LP.n, x, y, now - LP.t0, R.dist2(hx, hy, LP.x, LP.y), tostring(state), tostring(mode))
    stats.walk_loops = (stats.walk_loops or 0) + 1
    LP.key, LP.n = nil, 0
    -- 1.2.60: a goal 900+ yd away that Axiom will not plan (log 14:06: 5389 yd, state idle, 8 walks) is walked in staged legs
    if N.NP and N.NP.far_mark(x, y, hx, hy) then
        R.trail("nav", "walk loop: the goal (%.0f, %.0f) is %.0f yd away - Axiom plans no path that long, walking it in staged legs", x, y, R.dist2(hx, hy, x, y))
        return "stage"
    end
    NR.by[k] = { n = 0, t = now, until_t = now + 8 }
    record_fail("plan_timeout")
    return true
end
N._walk_loop = walk_loop

issue_walk = function(c, x, y, z, mode, keep_z)
    if mode == "combat" and NS.cur.mode ~= "combat" and NS.cur.x and not NS.cur.done then pcall(CP.save, c, "the fight's first step") end
    if N.NP and N.NP.far_gate(c, x, y, mode) then return false end         -- 1.2.60
    -- 1.2.91 BACK-OFF AFTER AN UNANSWERED PLAN (console log: the library retries HTTP 422 "Position not on navmesh" at 2 s and 4 s, ~6 s
    -- in all, and answers nothing meanwhile; the bot asked again every 2-4 s, and each ask can restart that chain - unanswered bursts of
    -- 30 s, median 27 s to the next reply). A goal whose last plan went unanswered is not asked again for NR.BACKOFF s; the walk is
    -- reported handled and the guide asks again on its next tick. A combat walk never waits.
    if mode ~= "combat" and mode ~= "flee" and mode ~= "elevator" and mode ~= "boat" then
        local ne = NR.by[key_of(x, y)]
        if ne and R.now() < (ne.until_t or ne.t + NR.BACKOFF) then
            stats.refused = stats.refused + 1
            return true
        end
        -- 0.1.89 / Party 0.2.71 (log 2026-12-12 09:12-09:14: "giving this destination up for a while", then the same goal planned
        -- again every 5 s, 78 times, through walk paths that never read the hold): every walk honours the steep hold
        if N.steep_held(x, y) then
            stats.refused = stats.refused + 1
            return false
        end
    end
    local wl = walk_loop(c, x, y, z, mode)
    if wl == "stage" then
        if N.NP.far_gate(c, x, y, mode) then return false end
        wl = true
    end
    if wl then NS.cur.done = true return false end
    -- 1.73.0: combat / a floor pick can still hand us a cliff z; keep the walk
    -- on the player's floor so check_path does not keep re-issuing z 79.
    -- 1.2.40: keep_z = the height IS a mesh floor read at this spot (walk_at_floor / retry_at_ground): never
    -- clamped back to the player's own, there is no floor there (HTTP 422 "Position not on navmesh").
    local zf_cached = NS.zfix[key_of(x, y)]
    if zf_cached and math.abs(zf_cached - z) <= HEIGHT_SAME then keep_z = true end      -- 1.2.40: a cached mesh floor
    if mode ~= "elevator" and not preserve_height(mode) and not keep_z then
        local hx, hy, hz = R.here()
        if N.too_high(x, y, z, hz, mode) then
            R.trail("nav", "(%.0f, %.0f): dest z %.1f is %.0f yd above the player - walking at z %.1f (not up the mountain)",
                x, y, z, z - hz, hz)
            z = hz
        end
    end
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = x, y, z, R.now(), mode or "move", nil, false
    NS.cur.leg_t = R.now()
    NS.stop_req = nil                                -- a new walk replaces a pending stop
    NS.cur.scanning = nil                            -- audit 1.19.0: a new walk ends any floor scan (a stale one blocked the lost-walk check)
    NS.cur.pre = nil
    stats.issued = stats.issued + 1
    pcall(function()
        require("actlog").event("nav", "request", nil, { operation = id, mode = mode or "move", x = x, y = y, z = z })
    end)
    -- 1.20.1: each new destination is logged (a crash log shows the walks before it)
    local wk = key_of(x, y)
    if wk ~= NS.cur.logged_key then
        NS.cur.logged_key = wk
        local hx, hy, hz = R.here()
        R.trail("nav", "move_to (%s) %.0f %.0f %.0f, %.0f yd", tostring(mode or "move"), x, y, z,
            hx and R.dist3(hx, hy, hz, x, y, z) or -1)
    end
    local finished = function(success, reason)
        if NS.cur.id ~= id then return end
        NS.cur.done = true
        if success and preserve_height(mode) then
            local px, py, pz = R.here()
            local wrong_floor = mode ~= "swim" and (not px or not pz or math.abs(pz - z) > 2.5)   -- a swim ends where AXIOM arrives (5 yd, depth included); movement/swim finishes the dive
            if wrong_floor or (mode == "interaction" and R.dist3(px, py, pz, x, y, z) > 4) then
                success, reason = false, mode == "interaction" and "interaction_out_of_reach" or "wrong_floor"
                pcall(function()
                    require("actlog").event("nav", "floor_mismatch", reason,
                        { operation=id, target_z=z, player_z=pz, mode=mode })
                end)
            end
        end
        if success then
            local fa, sd, why = N.false_arrival(x, y, z, keep_z == true)
            if fa and why == "falling" then return end     -- 0.1.93: the next tick walks again once landed
            if fa then
                MEM.walk_ended(false)
                if sd and sd <= SHORT_OK then
                    short.key, short.t = key_of(x, y), R.now()            -- 1.20.1: as close as the mesh goes
                    return
                end
                if not preserve_height(mode) and astar_try(x, y, z, mode, "arrived_short") then return end   -- 1.30.0
                record_fail("arrived_short")                          -- 1.20.1: off-mesh, no blacklist
                NS.fail.offmesh = true
                return
            end
            NS.fail.reason, NS.fail.offmesh = nil, false
            MEM.walk_ended(true)                      -- 1.9.0: the black points passed count ok
            pcall(function()
                require("actlog").event("nav", "arrived", nil, { x = math.floor(x), y = math.floor(y), z = math.floor(z),
                    operation = id, mode = mode or "move", secs = tonumber(string.format("%.1f", R.now() - (NS.cur.t or R.now()))) })
            end)
            return
        end
        local code = reason or "failed"
        if not preserve_height(mode) and (HEIGHT_RETRY[code] or mesh_code(code)) and retry_at_ground(c, id, x, y, z, code, mode) then return end
        R.trail("nav", "walk to (%.0f, %.0f, %.0f) ended: %s", x, y, z, tostring(code))
        pcall(function()
            require("actlog").event("nav", "walk_failed", tostring(code), { x = math.floor(x), y = math.floor(y), z = math.floor(z),
                operation = id, mode = mode or "move", secs = tonumber(string.format("%.1f", R.now() - (NS.cur.t or R.now()))) })
        end)
        if not preserve_height(mode) and (OFFMESH[code] or mesh_code(code)) and astar_try(x, y, z, mode, code) then MEM.walk_ended(false) return end   -- 1.30.0
        record_fail(code, x, y, z, mode ~= "combat")  -- 1.9.0: a short combat step is no black point
        MEM.walk_ended(false)
    end
    if not preserve_height(mode) and pre_start(c, id, x, y, z, finished) then return true end
    local options = walk_options(mode)
    local sent = S.move_to(c, { x = x, y = y, z = z }, finished, options, zoned(mode))
    if not sent then NS.cur.done = true end
    return sent
end

--- Out of combat and FLOOR_FIRST yd or more away with an unchecked height:
--- the floors there first, then the walk at the nearest one. True while it runs.
local function walk_at_floor(c, x, y, z, mode)
    local k = key_of(x, y)
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = x, y, z, R.now(), mode or "move", nil, false
    NS.cur.scanning, NS.cur.scan_t = id, R.now()
    NS.stop_req = nil
    return floors_for(c, k, x, y, z, function(list, st)
        if NS.cur.scanning == id then NS.cur.scanning = nil end
        st.checked = true
        if NS.cur.id ~= id then return end
        local hz = list[1]
        local px, py, pz = R.here()
        -- 0.1.66 (log 2026-12-09 20:39 / 21:43: flee runs sent to z 230 / 241 / 264 - a cliff top 74-110 yd above the player, the
        -- only floor at that spot - "nearest reachable floor reached, 69 yd from the destination"; the corpse run at z 264): a
        -- corpse height is exact and a flee runs on the player's own layer - a floor more than FLOOR_LAYER off the asked height is
        -- not that place; the walk keeps the asked height and AXIOM ends it at the nearest reachable point
        if (mode == "corpse" or mode == "flee") and (not hz or math.abs(hz - z) > N.FLOOR_LAYER) then
            if hz then
                R.trail("nav", "(%.0f, %.0f): nearest mesh floor %.1f is %.0f yd off the %s height %.1f - keeping the height", x, y,
                    hz, math.abs(hz - z), mode, z)
            end
            issue_walk(c, x, y, z, mode, mode == "corpse")
            return
        end
        -- a cliff / flyer floor far above the player: take the floor nearest us
        if pz and hz and (hz - pz) > CLIMB_ABOVE then
            local best = hz
            for i = 1, #list do
                if math.abs(list[i] - pz) < math.abs(best - pz) then best = list[i] end
            end
            if best ~= hz then
                R.trail("nav", "(%.0f, %.0f): mesh floor %.1f is a mountain - walking the player's floor %.1f", x, y, hz, best)
            end
            hz = best
        end
        if hz and math.abs(hz - z) > HEIGHT_SAME then
            cache_put(NS.zfix, "zfix", k, hz)
            R.trail("nav", "(%.0f, %.0f): walking at the floor there, z %.1f (guess %.1f, %d floor(s))", x, y, hz, z, #list)
            issue_walk(c, x, y, hz, mode, true)
        else
            issue_walk(c, x, y, z, mode)
        end
    end)
end

local function event_flags()
    local ev = package.loaded["events"]
    return type(ev) == "table" and type(ev.navflags) == "table" and ev.navflags or nil
end

local function in_fight()
    local nf = event_flags()
    local me0 = R.me()
    local okc, fighting = pcall(function() return me0 and me0:is_in_combat() == true end)
    return (nf and nf.in_combat) or (okc and fighting == true) or false
end
CP.in_fight = in_fight
local TRAVEL = { guide = true, move = true }
--- Keep the unwalked rest of the running travel path (called as a fight displaces / stops the walk).
function CP.save(c, why)
    if not c or not NS.cur.x or NS.cur.done or not TRAVEL[NS.cur.mode or "move"] or NS.cur.route then return end
    if NS.det or S.path_pending(c) then return end
    local pts = S.current_path(c)
    local idx = tonumber(S.path_index(c)) or 1
    if type(pts) ~= "table" or #pts < 2 then return end
    idx = math.max(1, math.min(#pts, math.floor(idx)))
    local rem = {}
    for i = idx, #pts do
        local q = pts[i]
        local qx, qy, qz = R.xyz(q)
        if qx then rem[#rem + 1] = { x = qx, y = qy, z = qz or 0 } end
    end
    if #rem < 2 then return end
    local len = 0
    for i = 2, #rem do len = len + R.dist2(rem[i - 1].x, rem[i - 1].y, rem[i].x, rem[i].y) end
    if len < 15 then return end
    CP.snap = { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, pts = rem, partial = NS.cur.pre_partial == NS.cur.id, t = R.now() }
    stats.cp_saved = (stats.cp_saved or 0) + 1
    R.trail("nav", "combat pause (%s): %d points / %.0f yd of the planned route kept for after the fight", tostring(why), #rem, len)
end
--- The kept route for a travel walk to (x, y), cut at the point nearest the player; nil when none fits.
function CP.take(x, y)
    local sn = CP.snap
    if not sn then return nil end
    if R.now() - sn.t > CP.TTL or R.dist2(sn.x, sn.y, x, y) > 4 or in_fight() then
        if R.now() - sn.t > CP.TTL then CP.snap = nil end
        return nil
    end
    local hx, hy = R.here()
    if not hx then return nil end
    local k, kd = nil, 1e9
    for i = 1, #sn.pts do
        local d = R.dist2(hx, hy, sn.pts[i].x, sn.pts[i].y)
        if d < kd then k, kd = i, d end
    end
    if not k or kd > CP.NEAR or k >= #sn.pts then CP.snap = nil return nil end
    local list = {}
    for i = k, #sn.pts do list[#list + 1] = sn.pts[i] end
    CP.snap = nil
    return list, sn.partial, string.format("%d points, %.0f yd from the path", #list, kd)
end
function CP.clear() CP.snap = nil end
N.CP = CP

--- Why a NEW walk may not start now, or nil. A walk already running is a
--- retarget, not a new start. A cast is no reason: Axiom defers a walk
--- asked for while casting by itself (navigating.deferred, doc).
local function start_blocked(c, mode)
    if R.now() < patch.until_t then return "leaving a ledge" end     -- 0.1.56: leave_patch runs
    -- 0.1.77 (plan 2026-12-11 section 2): a CONFIRMED root / stun / fear holds every new walk of ours (travel, chase,
    -- flee, follow, re-plan, detour) - refused, never counted as a failed route. A running AXIOM walk is not touched.
    do
        local ck = package.loaded["combatcheck"]
        if type(ck) == "table" and type(ck.immobilized) == "function" then
            local ok, v = pcall(ck.immobilized)
            if ok and v == true then return "immobilized" end
        end
    end
    -- 1.7.5: no new travel walk in combat - only the fight's own walks (mode "combat")
    if mode ~= "combat" then
        local nf = event_flags()
        local me0 = R.me()
        local okc, fighting = pcall(function() return me0 and me0:is_in_combat() == true end)
        if (nf and nf.in_combat) or (okc and fighting == true) then return "in combat" end
    end
    if not S.server_up(c) then
        NS.fail.server_until = R.now() + SERVER_BACKOFF
        return "server down"
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- 1.7.23 detours (movement.lua's stuck fan): a walk to a checked point beside
-- the blocked stretch, then the real goal again. While a detour runs the
-- walk's destination (cur.x) stays the real goal, so the guide asking for the
-- same goal every tick leaves the detour alone; another goal ends it.
-- ----------------------------------------------------------------------------
--- The guide asks for `x, y` while a detour runs: the same goal - leave the
--- detour alone (true); another goal - the detour is over (false).
local function detour_owns(x, y)
    if not NS.det then return false end
    if x and R.dist2(x, y, NS.det.dest.x, NS.det.dest.y) <= 8 then return true end
    NS.det = nil
    return false
end

--- The walk's own goal walked again from here (a fresh Axiom path; a
--- running walk is re-planned by the new move_to, never stopped).
local function walk_again(c, d, why)
    if d.route and type(d.route) == "table" then
        N.follow_route(d.route, true)
    else
        issue_walk(c, d.x, d.y, d.z, d.mode or "move")
    end
    R.trail("nav", "a fresh path to (%.0f, %.0f, %.0f) - %s", d.x, d.y, d.z, tostring(why))
end

NS.detour_done = function(reason)
    local d = NS.det
    if not d then return end
    NS.det = nil
    local c = N.client()
    if c then walk_again(c, d.dest, "after a detour (" .. tostring(reason) .. ")") end
end

-- 0.1.62 (R10): movement/nav_holds - holds, the walk watchdog and recovery (Axiom has no pause / resume)
local P_nav_holds = require("movement/nav_holds").install({
    AS = AS, BT = BT, COMBAT_GAP = COMBAT_GAP, COMBAT_START_GAP = COMBAT_START_GAP, CP = CP, DETOUR_MAX_S = DETOUR_MAX_S,
    DETOUR_MAX_YD = DETOUR_MAX_YD, DIVE_BELOW = DIVE_BELOW, DIVE_MAX = DIVE_MAX, EL = EL, FAIL_WINDOW = FAIL_WINDOW, FLOOR_FIRST = FLOOR_FIRST,
    FRESH_LEG = FRESH_LEG, HEIGHT_SCAN_HOLD = HEIGHT_SCAN_HOLD, MEM = MEM, MT = MT, N = N, NS = NS,
    PRE = PRE, QUIET_STOP = QUIET_STOP, R = R, RETARGET_GAP = RETARGET_GAP, S = S, SAME_DEST = SAME_DEST,
    SAME_DEST_GUIDE = SAME_DEST_GUIDE, SERVER_BACKOFF = SERVER_BACKOFF, START_GAP = START_GAP, STORM = STORM, UG = UG, UNDERFOOT = UNDERFOOT,
    Z = Z, depth_kept = depth_kept, detour_owns = detour_owns, floors_for = floors_for, issue_walk = issue_walk, key_of = key_of,
    mem_black = mem_black, path_options = path_options, preserve_height = preserve_height, record_fail = record_fail, start_blocked = start_blocked, stats = stats,
    swimming = swimming, walk_again = walk_again, walk_at_floor = walk_at_floor,
})
local check_running_path = P_nav_holds.check_running_path
-- 0.1.62 (R10): movement/nav_replan - zones for hazard spans and path re-generation
local P_nav_replan = require("movement/nav_replan").install({
    CP = CP, FRESH_LEG = FRESH_LEG, LONG = LONG, LOST_WALK = LOST_WALK, MEM = MEM, N = N,
    NR = NR, NS = NS, R = R, S = S, TRAVEL = TRAVEL, UG = UG,
    check_running_path = check_running_path, event_flags = event_flags, floors_for = floors_for, hint_tick = hint_tick, key_of = key_of, patch = patch,
    pf_tick = pf_tick, pre_watch = pre_watch, preserve_height = preserve_height, ps_report = ps_report, record_fail = record_fail, retry_at_ground = retry_at_ground,
    start_blocked = start_blocked, stats = stats, swimming = swimming, walk_again = walk_again, walk_at_floor = walk_at_floor,
})

-- ----------------------------------------------------------------------------
-- failures
-- ----------------------------------------------------------------------------
function N.last_fail_reason() return NS.fail.reason end

--- 0.1.93 / Party 0.2.75 (Phase 4): failed walks to (x, y) inside FAIL_WINDOW s.
function N.fail_count(x, y)
    local e = NS.fails_at[key_of(x, y)]
    if not e or (R.now() - e.t) > FAIL_WINDOW then return 0 end
    return e.n or 0
end

--- 0.1.93 / Party 0.2.75 (Phase 4, I18): a goal a plain walk failed to reach at the far end of one of Polestar's walk
--- chains (world.lua W.chain_points: the Undercity lift, barrow dens, Darkcloud Pinnacle ...) is walked as follow_path
--- along the chain's nodes with their heights. Once per goal per CHAIN.GAP s; true while that walk runs.
N.CHAIN = { key = nil, t = -1e9, GAP = 30 }
function N.chain_walk(points, ch, gx, gy)
    local c = N.client()
    if not c or type(points) ~= "table" or #points < 2 then return false end
    local k = key_of(gx, gy)
    if NS.cur.mode == "chain" and not NS.cur.done and N.CHAIN.key == k then return true end
    local now = R.now()
    if N.CHAIN.key == k and now - N.CHAIN.t < N.CHAIN.GAP then return false end
    if start_blocked(c, "chain") then return false end
    N.CHAIN.key, N.CHAIN.t = k, now
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    local last = points[#points]
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = last.x, last.y, last.z, now, "chain", nil, false
    NS.cur.leg_t = now
    NS.stop_req = nil
    NS.cur.scanning = nil
    stats.issued = stats.issued + 1
    local name = tostring(ch and ch.name or "?")
    R.trail("nav", "walk to (%.0f, %.0f) failed before - following Polestar's %s chain, %d points", gx, gy, name, #points)
    local ok = S.follow_path(c, points, function(success, reason)
        if NS.cur.id ~= id then return end
        NS.cur.done = true
        R.trail("nav", "%s chain walk ended: %s", name, success and "arrived" or tostring(reason))
        if not success then record_fail(reason or "failed", last.x, last.y, last.z, true) end
    end, path_options("move"))
    if not ok then NS.cur.done = true end
    return ok
end
--- 1.20.1: the last walk to `pos` ended "arrived" up to SHORT_OK yd short of it (the
--- navmesh ends there) within SHORT_HOLD s - as close as Axiom can get.
function N.reached_short(pos)
    local x, y = R.xyz(pos)
    if x and AS.for_goal(pos) then return false end                     -- 1.30.0: the local walk runs
    return x ~= nil and short.key == key_of(x, y) and (R.now() - short.t) < SHORT_HOLD
end
function N.last_fail_offmesh() return NS.fail.offmesh == true end
function N.clear_fail() NS.fail.reason, NS.fail.offmesh = nil, false end

--- A walk is being planned or its floors are being asked for - not a stand
--- (quest/engine's route watchdog waits for it).
function N.pending()
    if AS.searching() then return true end                -- 1.30.0: the local A* search (the player stands)
    local plan = NS.cur.pre
    if plan and plan.id == NS.cur.id and plan.planning and not plan.started and not plan.done and not NS.cur.done
        and R.now() - (plan.plan_t or plan.t0) <= (plan.wait or PRE.WAIT_S) then return true end
    local c = N.client()
    if c and NS.cur.x and not NS.cur.done and S.path_pending(c) then return true end
    return NS.cur.scanning ~= nil and NS.cur.scanning == NS.cur.id and (R.now() - (NS.cur.scan_t or 0)) < HEIGHT_SCAN_HOLD
end

--- A failure reason that is the server's, not the place's.
function N.server_trouble(code) return SERVER_CODES[code] == true end

-- 0.1.62 (R10): movement/nav_reach - reachability (validate_destination, cached) and the floor / node checks
local P_nav_reach = require("movement/nav_reach").install({
    DETOUR_MAX_S = DETOUR_MAX_S, DETOUR_MAX_YD = DETOUR_MAX_YD, HEIGHT_SAME = HEIGHT_SAME, LONG = LONG, N = N, NS = NS,
    R = R, REACH_GAP = REACH_GAP, REACH_TRUST_FAR = REACH_TRUST_FAR, REACH_TTL = REACH_TTL, REACH_TTL_BAD = REACH_TTL_BAD, S = S,
    cache_put = cache_put, floors_for = floors_for, key_of = key_of, path_options = path_options, record_fail = record_fail, start_blocked = start_blocked,
    stats = stats,
})

-- ----------------------------------------------------------------------------
-- built-in grind zones (not recorded paths): a short visiting order
-- ----------------------------------------------------------------------------

-- Axiom has no visit-order optimizer. The guide's order remains in use.
function N.plan_grind_route() end

function N.grind_visit_order() return nil end

-- tests
-- ----------------------------------------------------------------------------
-- 1.11.0 AVOID AREAS (user: never walk into the threat range of a mob 3+ levels
-- above the player or an elite - "path-threat avoidance through Axiom
-- avoidance zones + soft re-path"). N.avoid_area(pos, radius, why): a
-- Axiom avoidance zone of `radius` yd there (S.add_zone - every path
-- request after it plans round it) and a SOFT re-path of the walk that runs
-- (S.soft_replan - no stop), at most one re-path every AV.REPLAN_GAP s. A spot
-- already zoned (within AV.SAME yd) is trusted for 110 seconds, below the
-- default 120-second lifetime. The adapter caps admissions over 125 seconds.
-- ----------------------------------------------------------------------------
local AV = { zones = {}, replan_t = -1e9, REPLAN_GAP = 3.0, SAME = 4.0, TTL = 110, dirty = false }
N.AV = AV

--- 2026-11-29: the running walk carries the avoidance zones (a zoned AXIOM move_to).
function N.zoned_walk()
    local c = S.client()
    return c ~= nil and NS.cur.x ~= nil and not NS.cur.done and S.zoned_running(c)
end

function N.avoided(x, y)
    local t = R.now()
    for i = #AV.zones, 1, -1 do
        local z = AV.zones[i]
        if (t - z.t) > AV.TTL then table.remove(AV.zones, i)
        elseif R.dist2(z.x, z.y, x, y) <= AV.SAME then return true end
    end
    return false
end

function N.avoid_area(p, radius, why)
    local x, y, z = R.xyz(p)
    if not x then return false end
    if N.avoided(x, y) then return true end
    if #AV.zones >= S.ZONE_LIMIT then return false end
    local c = N.client()
    if not c or not S.add_zone(c, { x = x, y = y, z = z }, radius) then return false end
    AV.zones[#AV.zones + 1] = { x = x, y = y, t = R.now(), r = radius }
    stats.zones = (stats.zones or 0) + 1
    AV.dirty = true
    R.trail("nav", "avoid %s: Axiom zone %.0f yd at (%.0f, %.0f); replan pending", tostring(why), radius, x, y)
    -- 1.67.0: the next path request must include the zone. replan(reason)
    -- now (recorded equivalent of avoid-and-generate); FRESH_LEG still
    -- protects a walk waiting for its first path.
    N.flush_avoidance(c)
    return true
end

-- Reapply persisted black points after reload and after Axiom's zone TTL.
-- Wait until outside the disk so avoidance cannot enclose the escaping player.
local restore_t = -1e9
function N.restore_stuck_zones()
    local t = R.now()
    if t - restore_t < 2 or type(MEM.active_points) ~= "function" then return end
    restore_t = t
    local x,y,z = R.here()
    if not x then return end
    for _, r in ipairs(MEM.active_points()) do
        local d = R.dist2(x,y,r.cx,r.cy)
        local radius = math.max(6,r.radius)
        if d > radius + 2 and d < 120 and math.abs((z or 0)-r.cz) <= 8 then
            N.avoid_area({x=r.cx,y=r.cy,z=r.cz},radius,"saved stuck position")
        end
    end
end

-- Batch all zones observed in a scan into one paced replan on the next pulse.
function N.flush_avoidance(c)
    if not AV.dirty or NS.cur.mode == "combat" or NS.stop_req or next(NS.held.reasons) or R.resting then return end
    local t = R.now()
    if not NS.cur.x or NS.cur.done or not S.moving(c) or S.path_pending(c)
        or t - (NS.cur.leg_t or t) < FRESH_LEG or t - AV.replan_t < AV.REPLAN_GAP then return end
    AV.replan_t = t
    if S.soft_replan(c, "mf_path_threat") then
        AV.dirty = false
        stats.soft_replans = (stats.soft_replans or 0) + 1
    end
end

function N._reset()
    S.clear_zones()
    NS.recovery_budget = { count = 0, t = -1e9 }
    NS.cur = { id = 0, x = nil, y = nil, z = nil, mode = nil, t = 0, route = nil, done = false }
    NS.fail = { reason = nil, offmesh = false, t = 0 }
    NS.fails_at, NS.zfix, NS.zscan, NS.reach, NS.reach_n = {}, {}, {}, {}, 0
    NS.cache_n = { fails = 0, zfix = 0, zscan = 0 }
    NS.stop_req, NS.held, NS.det = nil, { reasons = {}, dest = nil }, nil
    NS.warned = nil
    short.key, short.t = nil, -1e9                                      -- 1.20.1
    NS.node_job = { key = nil, pending = false }
    AV.zones, AV.replan_t, AV.dirty = {}, -1e9, false
    NS.check_t, NS.check_logged, NS.check_replan = -1e9, false, nil
    AS.reset()                                                          -- 1.30.0
end

return N
