-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- movement/nav_replan.lua - zones for hazard spans and path re-generation
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of movement/nav.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local CP, FRESH_LEG, LONG, LOST_WALK, MEM, N = E.CP, E.FRESH_LEG, E.LONG, E.LOST_WALK, E.MEM, E.N
    local NR, NS, R, S, TRAVEL, UG = E.NR, E.NS, E.R, E.S, E.TRAVEL, E.UG
    local check_running_path, event_flags, floors_for, hint_tick, key_of, patch = E.check_running_path, E.event_flags, E.floors_for, E.hint_tick, E.key_of, E.patch
    local pf_tick, pre_watch, preserve_height, ps_report, record_fail, retry_at_ground = E.pf_tick, E.pre_watch, E.preserve_height, E.ps_report, E.record_fail, E.retry_at_ground
    local start_blocked, stats, swimming, walk_again, walk_at_floor = E.start_blocked, E.stats, E.swimming, E.walk_again, E.walk_at_floor
-- ----------------------------------------------------------------------------
-- ZONES FOR HAZARD SPANS, PATH RE-GENERATION (ported from Forever Questing 1.29.0)
-- ----------------------------------------------------------------------------
--- Re-generate the running walk's path (a zone, a hazard, a loop): a precomputed walk plans a
--- fresh path from the player's spot and swaps it in; any other walk asks Axiom to re-plan softly.
function N.regen(c, reason)
    local st = NS.cur.pre
    if st and st.id == NS.cur.id and not st.done and st.started and NS.cur.x and not NS.cur.done then
        return st.again(reason) == true
    end
    return S.soft_replan(c, reason)
end

--- A hazard point as one avoidance zone. Not placed on the player or on the goal (that would
--- trap the walk). "new" when a zone was just added, true when one already covers it.
function N.zone_point(p, r, kind)
    -- 2026-11-29: the precomputed plan is find_path / plan_route, which take no avoid_zones
    -- (AXIOM docs): a zone cannot change that plan, so a re-plan would return the same steep
    -- span. The plan audit's own side routes (try_sides) go round it instead.
    return false
end

--- A hazard span a -> b (steep ground / a drop) as one zone at its middle: radius from its length
--- (2.5 .. 6 yd, 3.5+ for a drop).
function N.zone_span(a, b, kind)
    local mx, my = (a.x + b.x) / 2, (a.y + b.y) / 2
    local r = math.max(2.5, math.min(6, R.dist2(a.x, a.y, b.x, b.y) / 2 + 1.5))
    if kind == "unsupported ground / drop" then r = math.max(r, 3.5) end
    return N.zone_point({ x = mx, y = my, z = ((a.z or 0) + (b.z or 0)) / 2 }, r, kind)
end

-- ROLLING PATH HORIZON (ported from Forever Questing 1.29.0; user: "calculates and creates
-- pathing 20 yards ahead of the player ... the player movement isn't waiting on a generated
-- path"). A walk never lets its planned path run out under the player: while Axiom walks, the
-- path left ahead is measured every LA.GAP s, and when it is shorter than the horizon (LA.H = 20
-- yd at least) while the goal is still farther than the path's end, the walk is issued AGAIN at
-- once - a precomputed walk plans a fresh path while the old one is still walked, any other walk
-- is a second move_to, which Axiom re-plans without stopping. The horizon grows with the
-- measured path latency and walking speed (speed * (latency + 0.5 s)), capped at LA.H_MAX.
-- Guard: needs 4 yd of progress toward the goal between two asks, at most LA.MAX per goal chain.
-- Off for combat, NPC, portal, swim, A*, elevator, corpse and recorded-route walks and while a
-- detour runs. Axiom does the planning; this only decides WHEN to ask.
local LA = { REFRESH_S = 25, REFRESH_YD = 60, REFRESH_MOVED = 15, H = 20, H_MAX = 40, GAP = 0.25, SHORT_YD = 3.0, MIN_GOAL = 25, PROGRESS = 4.0, MAX = 12, CHAIN_S = 60,
    speed = 7, latency = 0.3, last_t = -1e9, id = -1, lat_done = true, pos = nil, pos_t = 0,
    key = nil, n = 0, goal_d = nil, chain_t = -1e9 }
N.LA = LA
local LA_SKIP = { combat = true, npc = true, portal = true, swim = true, astar = true, route = true, corpse = true,
    elevator = true, boat = true }

--- The walk running may be replaced now: it follows its path and is not fresh.
local function replaceable(c)
    if S.path_pending(c) then return false end
    return (R.now() - (NS.cur.leg_t or 0)) >= FRESH_LEG
end

--- The horizon in yards for the speed and path latency measured so far.
function LA.horizon()
    return math.max(LA.H, math.min(LA.H_MAX, LA.speed * (LA.latency + 0.5)))
end

--- Yards of planned path left ahead of the player and the path's last point.
function LA.path_left()
    local pts = N.path_ahead(300)
    if #pts < 2 then return nil end
    local len = 0
    for i = 2, #pts do len = len + R.dist2(pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y) end
    return len, pts[#pts]
end

-- 1.2.57 NO PATH GENERATED. Log 12:15-12:21 (Stormwind -> Goldshire, 1213 yd): the precomputed plan got no reply in 3 s,
-- Axiom sat in navigating.awaiting_path with the player standing, and nothing ever looked at that wait: the walk ended
-- 40 s later "stuck", a back-off detour re-asked the SAME long query, and the loop ran for 8 minutes (walks 1-3 refused / no
-- reply, distance to the goal 1212-1215 yd the whole time). A walk that waits for its path longer than it should climbs a ladder:
--   rung 1 (NP.WAIT[1] s)  the goal's other floors (retry_at_ground: the floor guess picks the one nearest the PLAYER's z,
--                          which means nothing 1200 yd away; the next floor is asked, or the local A*);
--   rung 2 (NP.WAIT[2] s)  a STAGED LEG: a shorter query to a point NP.ANCHORS[1] yd along the way, checked with
--                          validate_destination (reachable + the server's path distance) so a long query that the server
--                          cannot finish becomes two it can; then the real goal again from there;
--   rung 3 (NP.WAIT[3] s)  the same with the shorter anchor NP.ANCHORS[2];
--   rung 4 (NP.WAIT[4] s)  stop the pending walk and retry the waypoint after a short backoff.
-- Staged legs per goal are capped (NP.MAX_STAGES); the ladder starts again after NP.RESET_S s without a wait.
local NP = { WAIT = { 10, 24, 40, 58 }, ANCHORS = { 380, 150 }, MAX_STAGES = 3, RESET_S = 600, GAP = 3.0, MAX_STAGE_S = 70,
    key = nil, t0 = nil, seen = -1e9, rung = 0, stages = 0, stage_t = -1e9, asking = false }
N.NP = NP
local NP_SKIP = { combat = true, swim = true, astar = true, boat = true, elevator = true, portal = true, route = true }

--- Candidate anchor points along the line to the goal (and 45 yd either side of it).
function NP.candidates(hx, hy, gx, gy, yd)
    local dx, dy = gx - hx, gy - hy
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 40 then return {} end
    local f = math.min(yd, len * 0.6)
    local ux, uy = dx / len, dy / len
    local ax, ay = hx + ux * f, hy + uy * f
    local px, py = -uy * 45, ux * 45
    return { { x = ax, y = ay }, { x = ax + px, y = ay + py }, { x = ax - px, y = ay - py } }
end

local function np_stage(c, yd, why, far)
    local hx, hy, hz = R.here()
    if not hx or NP.asking then return false end
    if not far and NP.stages >= NP.MAX_STAGES then return false end
    local list = NP.candidates(hx, hy, NS.cur.x, NS.cur.y, yd)
    if #list == 0 then return false end
    NP.asking = true
    local id = NS.cur.id
    local i = 0
    local function try_next()
        i = i + 1
        if NS.cur.id ~= id or (NS.cur.done and not far) then NP.asking = false return end
        local cand = list[i]
        if not cand then
            NP.asking = false
            NP.last_fail = R.now()
            R.trail("nav", "no path generated: no reachable anchor %.0f yd along the way (%s)", yd, tostring(why))
            return
        end
        floors_for(c, key_of(cand.x, cand.y), cand.x, cand.y, hz, function(fl)
            if NS.cur.id ~= id or (NS.cur.done and not far) then NP.asking = false return end
            local z = fl and fl[1]
            if not z then return try_next() end
            local pt = { x = cand.x, y = cand.y, z = z }
            local sent = S.validate(c, pt, function(ok, reason, distance)
                if NS.cur.id ~= id or (NS.cur.done and not far) then NP.asking = false return end
                local walk_d = tonumber(distance)
                if ok ~= true or (walk_d and walk_d > yd * 3) then
                    R.trail("nav", "no path generated: anchor (%.0f, %.0f) %s%s", pt.x, pt.y, tostring(reason or "not reachable"),
                        walk_d and string.format(" (path %.0f yd)", walk_d) or "")
                    return try_next()
                end
                NP.asking = false
                if not far then NP.stages = NP.stages + 1 end
                NP.stage_t = R.now()
                NS.cur.done = false
                stats.np_stages = (stats.np_stages or 0) + 1
                if not N.detour(pt, string.format("no path for the whole way (%s): a staged leg, path %s yd", tostring(why),
                        walk_d and string.format("%.0f", walk_d) or "?"), { max_yd = yd + 80, max_s = NP.MAX_STAGE_S,
                        label = "staged leg" }) then
                    R.trail("nav", "no path generated: the staged leg to (%.0f, %.0f) could not start", pt.x, pt.y)
                end
            end)
            if not sent then NP.asking = false try_next() end
        end)
    end
    try_next()
    return true
end

-- 1.2.60 FAR GOALS. Log 2026-11-19 14:05-14:06 (Ironforge -> Redridge, 5389 yd): the whole-route query gets no path (Axiom idle,
-- 8 walks, "walk loop"), and the goal's area was blacklisted. A goal NP.FAR_MIN yd away that failed so is walked in staged legs:
-- each leg an anchor NP.FAR_ANCHOR yd along the way, checked with validate_destination (reachable, path <= 3x the leg), then the
-- real goal is asked again from there. Within NP.FAR_MIN yd the whole route is asked as usual.
NP.far, NP.FAR_MIN, NP.FAR_ANCHOR, NP.FAR_S, NP.last_fail = {}, 900, 450, 900, -1e9

--- Mark the goal as far when the player is NP.FAR_MIN yd or more from it. True when marked.
function NP.far_mark(x, y, hx, hy)
    if not hx or R.dist2(hx, hy, x, y) < NP.FAR_MIN then return false end
    NP.far[key_of(x, y)] = R.now()
    return true
end

--- A goal marked far, still NP.FAR_MIN yd away: ask the next staged leg. True while a leg is asked / walked
--- (the caller does not issue the whole walk).
function NP.far_gate(c, x, y, mode)
    if mode == "combat" or NP_SKIP[mode or "move"] or NS.det or NS.stop_req then return false end
    if not NS.cur.x or NS.cur.x ~= x or NS.cur.y ~= y then return false end
    local k = key_of(x, y)
    local t = NP.far[k]
    if not t then return false end
    local now = R.now()
    local hx, hy = R.here()
    if now - t > NP.FAR_S or not hx or R.dist2(hx, hy, x, y) < NP.FAR_MIN then NP.far[k] = nil return false end
    if NP.asking then return true end
    if now - NP.last_fail < 20 then return false end
    stats.far_stages = (stats.far_stages or 0) + 1
    return np_stage(c, NP.FAR_ANCHOR, string.format("far goal, %.0f yd", R.dist2(hx, hy, x, y)), true) == true
end

function NP.tick(c, now)
    if not NS.cur.x or NS.cur.done or NP_SKIP[NS.cur.mode or "move"] or NS.stop_req or N.holding() or NS.det or R.turning then
        if not NS.det then NP.t0 = nil end
        return
    end
    if not S.path_pending(c) then
        if NP.t0 and now - NP.seen > NP.GAP then NP.t0, NP.rung = nil, 0 end
        return
    end
    local key = key_of(NS.cur.x, NS.cur.y)
    if NP.key ~= key or now - NP.seen > NP.RESET_S then
        NP.key, NP.t0, NP.rung, NP.stages = key, nil, 0, 0
    end
    NP.seen = now
    if not NP.t0 then NP.t0 = now end
    local waited = now - NP.t0
    local next_rung = NP.rung + 1
    local need = NP.WAIT[next_rung]
    if need and UG.under[key] then need = need * 0.5 end              -- 1.2.80: an underground goal gives up at half the waits
    if not need or waited < need then return end
    NP.rung = next_rung
    stats.np_rungs = (stats.np_rungs or 0) + 1
    local px, py = R.here()
    R.trail("nav", "no path generated: Axiom has been awaiting a path for %.0f s (rung %d), goal %.0f yd away", waited, next_rung,
        px and R.dist2(px, py, NS.cur.x, NS.cur.y) or -1)
    if next_rung == 1 then
        if not retry_at_ground(c, NS.cur.id, NS.cur.x, NS.cur.y, NS.cur.z, "no_path", NS.cur.mode) then np_stage(c, NP.ANCHORS[1], "rung 1 skipped") end
    elseif next_rung == 2 then
        if not np_stage(c, NP.ANCHORS[1], "awaiting a path " .. string.format("%.0f", waited) .. " s") then NP.rung = 2 end
    elseif next_rung == 3 then
        if not np_stage(c, NP.ANCHORS[2], "awaiting a path " .. string.format("%.0f", waited) .. " s") then NP.rung = 3 end
    else
        stats.np_giveups = (stats.np_giveups or 0) + 1
        NR.by[key] = { n = 0, t = now, until_t = now + 15 }
        record_fail("plan_timeout")
        R.trail("nav", "no path generated for %.0f s - giving the goal (%.0f, %.0f) up for a while", waited, NS.cur.x, NS.cur.y)
        NP.t0, NP.rung = nil, 0
        N.stop("no path generated", true)   -- forced: a walk that awaits its path is otherwise stopped "later"
    end
end

function LA.tick(c)
    local now = R.now()
    if now - LA.last_t < LA.GAP then return end
    LA.last_t = now
    if not NS.cur.x or NS.cur.done or LA_SKIP[NS.cur.mode or "move"] or NS.det or NS.stop_req or N.holding() or R.turning
        or not S.moving(c) then
        LA.pos, LA.still_t, LA.still_logged = nil, nil, false
        return
    end
    local px, py = R.here()
    if not px then return end
    -- walking speed (only while actually moving) and a stall log: the player stands on a running walk
    if LA.pos and now > LA.pos_t then
        local v = R.dist2(px, py, LA.pos.x, LA.pos.y) / (now - LA.pos_t)
        if v > 1 and v < 40 then LA.speed = LA.speed * 0.8 + v * 0.2 end
        if v < 0.5 then
            LA.still_t = LA.still_t or now
            if not LA.still_logged and now - LA.still_t >= 0.6 then
                LA.still_logged = true
                stats.stalls = (stats.stalls or 0) + 1
                R.trail("nav", "stall: standing %.1f s on a running walk - state %s, leg %.1f s old, mode %s, last ask: %s",
                    now - LA.still_t, tostring(S.full_state(c)), now - (NS.cur.leg_t or now), tostring(NS.cur.mode),
                    tostring(LA.last_ask or "-"))
            end
        else
            LA.still_t, LA.still_logged = nil, false
        end
    end
    LA.pos, LA.pos_t = { x = px, y = py }, now
    pcall(NP.tick, c, now)          -- 1.2.57: a path that never comes
    if LA.id ~= NS.cur.id then
        LA.id, LA.lat_done = NS.cur.id, false
        LA.ref_t, LA.ref_x, LA.ref_y = NS.cur.t, px, py          -- 1.2.20: the rolling re-plan measures progress from the walk's start
    end
    if S.path_pending(c) then return end
    -- 1.2.12: an audited-prefix segment is a short path BY DESIGN (it ends before a steep span) and its own
    -- finish handler plans the next one. The horizon used to see "12 yd of path left, want 20" at once and
    -- replace the segment mid-walk (log 17:31:58-17:32:53: a new path every 1-2 s, 21 + 12 + 3 yd walked).
    if NS.cur.prefix_id == NS.cur.id then return end
    if not LA.lat_done then
        LA.lat_done = true
        LA.latency = LA.latency * 0.7 + math.max(0, math.min(5, now - NS.cur.t)) * 0.3
    end
    local fs = S.full_state(c) or ""
    if fs:find("recovering", 1, true) or fs:find("repathing", 1, true) then return end
    local goal_d = R.dist2(px, py, NS.cur.x, NS.cur.y)
    if goal_d < LA.MIN_GOAL or not replaceable(c) then return end
    -- 1.2.13 ROLLING RE-PLAN: a long walk is planned again from where the player stands every REFRESH_S seconds, whatever
    -- path is left, so a plan that went stale (a door, a steep span met on the way, a stuck stretch) never leaves the
    -- player on a dead path. Not for a short remainder, and not while the walk is only a few seconds old.
    if goal_d >= LA.REFRESH_YD and (now - (LA.ref_t or NS.cur.t or now)) >= LA.REFRESH_S then
        -- 1.2.20: a walk that is getting somewhere is left alone. Replacing a healthy walk every 25 s made Axiom stop and
        -- "recover" each time (log 18:50-18:58); only a walk that moved under REFRESH_MOVED yd in REFRESH_S s is planned again.
        local rx, ry = LA.ref_x, LA.ref_y
        local moved = rx and R.dist2(px, py, rx, ry) or 0
        local age = now - (LA.ref_t or NS.cur.t or now)
        LA.ref_t, LA.ref_x, LA.ref_y = now, px, py
        if rx and moved >= LA.REFRESH_MOVED then return end
        LA.n = 0
        stats.refreshes = (stats.refreshes or 0) + 1
        R.trail("nav", "rolling re-plan: %.0f yd to the goal, only %.0f yd covered in %.0f s - planning again from here", goal_d, moved, age)
        LA.last_ask = "rolling re-plan"
        walk_again(c, { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, route = NS.cur.route }, "rolling re-plan")
        return
    end
    local key = key_of(NS.cur.x, NS.cur.y)
    if LA.key ~= key or now - LA.chain_t > LA.CHAIN_S then LA.key, LA.n, LA.goal_d = key, 0, nil end
    if LA.n >= LA.MAX then return end
    if LA.goal_d and goal_d > LA.goal_d - LA.PROGRESS then return end      -- no progress since the last ask
    local left, last = LA.path_left()
    local H = LA.horizon()
    if NS.cur.pre_partial == NS.cur.id then H = math.max(H, LONG.PARTIAL_H) end   -- 1.2.75: a partial path is extended 150 yd before its end
    if not left or left >= H then return end
    if R.dist2(last.x, last.y, NS.cur.x, NS.cur.y) <= LA.SHORT_YD then return end   -- the path reaches the goal
    LA.n, LA.goal_d, LA.chain_t = LA.n + 1, goal_d, now
    stats.horizon = (stats.horizon or 0) + 1
    R.trail("nav", "horizon: %.0f yd of path left (want %.0f: speed %.1f, latency %.2f s), goal %.0f yd away - next path requested while walking",
        left, H, LA.speed, LA.latency, goal_d)
    LA.last_ask = "path horizon"
    N._splice_req = { x = NS.cur.x, y = NS.cur.y, t = now }      -- 1.2.75: the next stretch is spliced onto the running path
    walk_again(c, { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, route = NS.cur.route }, "path horizon")
end

--- 1.2.189: end a running trip as soon as `fn` answers true (a quest NPC met on the way)
local travel_stop = { fn = nil, next_t = 0 }
function N.travel_until(fn) travel_stop.fn, travel_stop.next_t = fn, 0 end
function N.travel_phase()
    local status = S.travel_active() and S.travel_status(S.client()) or nil
    return status and status.phase or nil
end

-- PP 0.3.2 / PQ 0.1.108 (log 2026-12-15 10:31: the leader stood at the Menethil Harbor dock, its goal in Theramore, and the
-- quest engine paused "on another continent" for 90 s with no travel_to sent and no reason logged): every refusal of a trip
-- now leaves its reason in N.trip_refusal (nil after a trip was sent), read by the quest engine's pause note.
N.trip_refusal = nil
function N.travel_to(place, done)
    local function no(why) N.trip_refusal = why return false end
    if not S.travel_active() then
        local ok, map = pcall(core.get_map_id)
        local x, y, z = R.here()
        if ok and map == place.map_id and x and R.dist3(x, y, z, place.x, place.y, place.z) <= 5 then
            return no("already at the place")
        end
    end
    local c = N.client()
    if not S.travel_ready(c, place) then return no("AXIOM travel_to not ready (no client / version / the same trip failed < 60 s ago)") end
    if not S.server_up(c) then return no("AXIOM server not available") end
    local held = start_blocked(c, "guide")
    if held then return no(tostring(held)) end
    if R.backpedal_until or R.turning then return no("backing up / turning") end
    if not S.travel_active() and N.busy() then
        N.stop("Axiom transport handoff")
        if N.busy() then return no("the walk before it is still stopping") end
    end
    travel_stop.fn = nil
    if S.travel_to(c, place, done) then
        -- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, N6): a stop deferred for an EARLIER walk is not this trip's - the next
        -- pulse sent it and ended the new trip at once
        NS.stop_req = nil
        N.trip_refusal = nil
        return true
    end
    return no("AXIOM refused the travel_to command")
end

N.travel_active = S.travel_active
--- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, N7): where a trip of ours WALKS now - its asked place while get_travel's phase
--- is "walk" on the place's own map - else nil. The handoff stop clears N.destination for a trip, so longstuck's 5-minute
--- clock saw no goal during a trip's walk and never ran.
function N.trip_walk_dest()
    if not S.travel_active() then return nil end
    local status = S.travel_status(N.client())
    if type(status) ~= "table" or status.phase ~= "walk" then return nil end
    local asked = type(S.trip_asked) == "function" and S.trip_asked() or nil
    if type(asked) ~= "table" or type(asked.x) ~= "number" or type(asked.y) ~= "number" then return nil end
    local ok, map = pcall(core.get_map_id)
    if not ok or asked.map_id == nil or map ~= asked.map_id then return nil end
    return asked.x, asked.y
end
--- 0.1.89: an AXIOM trip of ours runs and is not walking on land (get_travel phase: waiting for, riding or leaving a ship,
--- the tram or a lift) - the quest engine's no-progress clock does not run then.
function N.trip_riding()
    if not S.travel_active() then return false end
    local status = S.travel_status(N.client())
    return type(status) == "table" and type(status.phase) == "string" and status.phase ~= "walk" and status.phase ~= "to_dock"
end
--- 2026-12-06: AXIOM travel_to can be used on this client (it rides ships and lifts itself).
function N.travel_supported() return S.travel_supported(N.client()) end

function N.pulse()
    S.poll_events(N.client())
    if S.travel_active() then
        do  -- 2026-12-06: the trip's destination height (axiom.lua); an error is reported by errorlog.guard
            local el = package.loaded["errorlog"]
            if el and type(el.guard) == "function" then el.guard("axiom_travel_tick", S.travel_tick, S.client())
            else pcall(S.travel_tick, S.client()) end
        end
        if NS.stop_req and R.now() >= (NS.stop_req.retry_at or 0) then
            if S.stop(S.client()) then NS.stop_req = nil
            else NS.stop_req.retry_at = R.now() + 0.5 end
        end
        if travel_stop.fn and R.now() >= travel_stop.next_t then
            travel_stop.next_t = R.now() + 0.25
            local ok, met = pcall(travel_stop.fn)
            if ok and met == true then
                travel_stop.fn = nil
                N.stop("Axiom trip: what it was taken for is here", true)
            end
        end
        return
    end
    if NS.cur.x and not NS.cur.done and (NS.cur.mode == "combat" or NS.cur.mode == "party" or TRAVEL[NS.cur.mode or "move"])
        and R.now() >= (NS.cur.pack_check_at or 0) then
        NS.cur.pack_check_at = R.now() + 0.25
        if N.pack_blocks(N.path_ahead(45)) then
            N.stop("unsafe mob pack", true)
            return
        end
    end
    -- 1.2.88: a fight pauses a travel walk (its route kept); nothing here starts one in combat (start_blocked)
    do
        local cc = N.client()
        if cc and NS.cur.x and not NS.cur.done and TRAVEL[NS.cur.mode or "move"] and not NS.cur.route and CP.in_fight() and S.moving(cc)
            and not S.path_pending(cc) and (R.now() - (NS.cur.leg_t or 0)) >= FRESH_LEG then
            CP.save(cc, "combat started")
            N.stop("combat pause")
        end
    end
    -- 0.1.56: off the ledge (see patch.N): asked here, on the update tick, never from inside a walk's callback
    if patch.want and R.now() >= patch.until_t then
        local c = N.client()
        local dest = patch.want
        patch.want = nil
        local hx, hy = R.here()
        if c and hx and not CP.in_fight() then
            patch.tried_x, patch.tried_y, patch.tried_t = hx, hy, R.now()
            local sent = S.leave_patch(c, dest.x and dest or nil, function(ok, reason, info)
                patch.until_t = -1e9
                local spot = type(info) == "table" and info.spot or nil
                R.trail("nav", "leave_patch: %s%s%s", ok and "off the ledge" or ("not done - " .. tostring(reason)),
                    (type(spot) == "table" and spot.x) and string.format(" at (%.0f, %.0f, %.0f)", spot.x, spot.y or 0, spot.z or 0) or "",
                    (type(info) == "table" and info.why) and (" - " .. tostring(info.why)) or "")
            end)
            if sent then
                patch.until_t = R.now() + patch.HOLD
                NS.cur.done = true
                R.trail("nav", "stuck %d times at (%.0f, %.0f): AXIOM leave_patch - to the nearest floor off the ledge",
                    patch.n, hx, hy)
            end
        end
    end
    pre_watch()
    hint_tick()
    do local cpf = N.client() if cpf then pcall(pf_tick, cpf) end end        -- 1.2.77
    ps_report(R.now())
    pcall(LA.tick, N.client())
    -- death or a loading screen flagged by the event callback: the walk stops
    -- here, on the update tick (Axiom does not stop on death / loading)
    local nf = event_flags()
    if nf and nf.stop then
        local why = nf.stop
        nf.stop = nil
        NS.held.reasons, NS.held.dest = {}, nil
        N.stop(why)
        R.trail("nav", "walk stopped: %s", why)
    end
    local c = N.client()
    if not c then return end
    local blocked = S.request_blocked(c)
    if blocked then
        -- 1.67.0: do not stop a running walk on 414. Oversized zone / check_path
        -- payloads stay gated; travel (move_to / replan) continues.
        if NS.request_warned ~= blocked then NS.request_warned = blocked R.log(blocked) end
        if not N.leg_fresh() and not S.moving(c) and S.recover_request(c) then
            NS.request_warned = nil
            R.log("Axiom avoidance request rebuilt; resuming guide travel")
        end
    else
        NS.request_warned = nil
        N.restore_stuck_zones()
        N.flush_avoidance(c)
        check_running_path(c, R.now())            -- 1.40.0: the running path validated
        -- 1.67.0: a partial path_received means the mesh stopped short - ask
        -- the floors at the dest once so the next issue_walk is at ground.
        local info = S.path_info()
        if info and info.partial == true and NS.cur.x and not NS.cur.done
            and NS.cur.mode ~= "combat" and not preserve_height(NS.cur.mode) and NS.cur.partial_id ~= NS.cur.id
            and (info.t or 0) >= (NS.cur.t or 0) then
            NS.cur.partial_id = NS.cur.id
            local pk = key_of(NS.cur.x, NS.cur.y)
            if not NS.zfix[pk] and not swimming() then
                R.trail("nav", "path_received partial to (%.0f, %.0f) - asking floors", NS.cur.x, NS.cur.y)
                walk_at_floor(c, NS.cur.x, NS.cur.y, NS.cur.z or 0, NS.cur.mode or "move")
            end
        end
    end
    if NS.stop_req then
        if not S.moving(c) and not S.path_pending(c) then
            NS.stop_req = nil
        -- audit 1.19.0: never while the path request is in flight (port guide
        -- rule 5); a timeout never bypasses the safe stop conditions
        elseif R.now() >= (NS.stop_req.retry_at or 0) and not S.path_pending(c)
            and (R.now() - (NS.cur.leg_t or 0)) >= FRESH_LEG then
            if S.stop(c) then
                R.trail("nav", "deferred stop sent (%s)", tostring(NS.stop_req.reason))
                NS.stop_req = nil
            else
                NS.stop_req.retry_at = R.now() + 0.5
            end
        end
    end
    -- a walk of ours that Axiom ended without a callback (its UI stopped it,
    -- another consumer took over): closed here. Planning does not change the
    -- client motion state; detour replies must retain ownership while idle.
    if NS.cur.x and not NS.cur.done and not NS.cur.scanning and not N.pending()
        and (R.now() - math.max(NS.cur.t, NS.cur.leg_t or NS.cur.t)) >= LOST_WALK then
        local st = S.state(c)
        if st == "idle" or st == "arrived" then
            NS.cur.done = true
            R.trail("nav", "walk to (%.0f, %.0f) ended without a callback (state %s)", NS.cur.x, NS.cur.y, st)
        elseif st == "failed" then
            NS.cur.done = true
            record_fail("failed", NS.cur.x, NS.cur.y, NS.cur.z)
        end
    end
    -- 1.7.23: a detour leg that ended (any way) or took too long: the goal again
    if NS.det and (NS.cur.done or R.now() > NS.det.until_t) then
        NS.detour_done(NS.cur.done and "ended" or "took too long")
    end
    -- 1.9.0: the memory loads with the first client; a walk past a black
    -- point counts; changed snapshots are written (every 10 s at most)
    MEM.load()
    if NS.cur.mode ~= "combat" and S.moving(c) then MEM.tick(R.here()) end
    MEM.flush()
end

    return {
    }
end

return P
