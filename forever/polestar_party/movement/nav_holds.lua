-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- movement/nav_holds.lua - holds, the walk watchdog and recovery (Axiom has no pause / resume)
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of movement/nav.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local AS, BT, COMBAT_GAP, COMBAT_START_GAP, CP, DETOUR_MAX_S = E.AS, E.BT, E.COMBAT_GAP, E.COMBAT_START_GAP, E.CP, E.DETOUR_MAX_S
    local DETOUR_MAX_YD, DIVE_BELOW, DIVE_MAX, EL, FAIL_WINDOW, FLOOR_FIRST = E.DETOUR_MAX_YD, E.DIVE_BELOW, E.DIVE_MAX, E.EL, E.FAIL_WINDOW, E.FLOOR_FIRST
    local FRESH_LEG, HEIGHT_SCAN_HOLD, MEM, MT, N, NS = E.FRESH_LEG, E.HEIGHT_SCAN_HOLD, E.MEM, E.MT, E.N, E.NS
    local PRE, QUIET_STOP, R, RETARGET_GAP, S, SAME_DEST = E.PRE, E.QUIET_STOP, E.R, E.RETARGET_GAP, E.S, E.SAME_DEST
    local SAME_DEST_GUIDE, SERVER_BACKOFF, START_GAP, STORM, UG, UNDERFOOT = E.SAME_DEST_GUIDE, E.SERVER_BACKOFF, E.START_GAP, E.STORM, E.UG, E.UNDERFOOT
    local Z, depth_kept, detour_owns, floors_for, issue_walk, key_of = E.Z, E.depth_kept, E.detour_owns, E.floors_for, E.issue_walk, E.key_of
    local mem_black, path_options, preserve_height, record_fail, start_blocked, stats = E.mem_black, E.path_options, E.preserve_height, E.record_fail, E.start_blocked, E.stats
    local swimming, walk_again, walk_at_floor = E.swimming, E.walk_again, E.walk_at_floor
-- ----------------------------------------------------------------------------
-- holds (Axiom has no pause / resume)
-- ----------------------------------------------------------------------------
function N.holding() return next(NS.held.reasons) ~= nil end

--- Walk to `dest`. True when a walk there is running or was started (also
--- when `dest` is underfoot, or remembered for after a hold); false when
--- refused (combat / rest / backpedal, a blacklisted area, the same spot just
--- failed, no Axiom). Safe to call every tick.
function N.pack_blocks(path)
    local targeting = package.loaded["targeting"]
    return targeting and targeting.pack_on_approach and targeting.pack_on_approach(R.me(), path)
end

-- 0.1.61 (R2): a ranged fighter out of sight walks to the nearest spot that sees the target (AXIOM move_to_sight) instead of
-- straight at it. A combat walk like N.nav_to(..., "combat"): cur.mode "combat", cur.x/y/z = the target, so the chase's
-- re-aim and stop rules apply unchanged. No spot, or AXIOM's static collision calling a line clear that the game refused
-- (doors), blocks the sight walk SIGHT_BACKOFF s: the plain chase runs.
N.SIGHT_BACKOFF = 5
local sight_fail_t = -1e9
function N.sight_walk(dest, range, min_range)
    if S.travel_active() then return false end
    if R.now() - sight_fail_t < N.SIGHT_BACKOFF then return false end
    local c = N.client()
    if not c or not S.sight_supported(c) then return false end
    local x, y, z = R.xyz(dest)
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return false end
    if type(range) ~= "number" or range <= 0 then return false end
    if EL.riding() or BT.riding() then return false end
    if N.pack_blocks({ { x = x, y = y, z = z } }) then return false end
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = x, y, z, R.now(), "combat", nil, false
    NS.cur.leg_t = R.now()
    NS.stop_req = nil
    NS.cur.scanning, NS.cur.pre = nil, nil
    stats.issued = stats.issued + 1
    local opts = { range = range }
    if type(min_range) == "number" and min_range > 0 and min_range < range then opts.min_range = min_range end
    local sent = S.move_to_sight(c, { x = x, y = y, z = z }, function(success, reason)
        if NS.cur.id ~= id then return end
        NS.cur.done = true
        if reason ~= "arrived" then
            sight_fail_t = R.now()                -- no spot, or "in_sight" while the game says no: the plain chase next
            R.trail("nav", "sight walk: %s - chasing for %d s", tostring(reason), N.SIGHT_BACKOFF)
        end
        MEM.walk_ended(success == true)
    end, opts)
    if not sent then NS.cur.done = true return false end
    R.trail("nav", "sight walk to a spot that sees (%.0f, %.0f) within %.0f yd", x, y, range)
    return true
end
N._sight_reset = function() sight_fail_t = -1e9 end

-- 0.1.62 (R4, API audit 2026-12-09): one entry for every destination. A trip destination (guide.travel_destination marks
-- it `trip = true`, with the world map_id) is AXIOM's travel_to - the documented command for Forever trips (ships, zeppelins,
-- Skycutters, the Deeprun Tram, lifts; "a move_to alone never takes a lift"), which is a plain walk when nothing helps. A
-- repeat of the running trip keeps it (axiom.lua S.travel_to). Guide waypoints carry a UI map_id and no `trip`: never a trip.
function N.trip_to(dest)
    local x, y, z = R.xyz(dest)
    local okm, map = pcall(function() return dest.map_id end)
    if type(x) ~= "number" or type(y) ~= "number" or not okm or type(map) ~= "number" then return false end
    if EL.active() or BT.active() then N.trip_refusal = "a lift / boat run of ours is active" return false end
    if not S.travel_supported(N.client()) then N.trip_refusal = "AXIOM travel_to is not supported here" return false end
    return N.travel_to({ x = x, y = y, z = tonumber(z) or 0, map_id = map }) == true
end

-- 0.1.89 / Party 0.2.71 (log 2026-12-12 10:02-10:23: Pilot Longbeard 4,676 yd and Caitlin Grassman 5,500 yd away on the same
-- continent were walked in 150-500 yd legs that never take the Deeprun Tram or a ship, and both steps were skipped after 5
-- minutes; user 2026-12-12: "1,500 yd or more"): a guide walk N.TRIP_FAR yd or more away on this map is AXIOM's travel_to
-- (map_id = core.get_map_id(), the same map) - a plain walk when nothing quicker exists. The running trip to the same place
-- is kept however near it has come.
N.TRIP_FAR = 1500
function N.far_trip(dest)
    local x, y, z = R.xyz(dest)
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    local hx, hy = R.here()
    if not hx then return nil end
    local okm, map = pcall(core.get_map_id)
    if not okm or type(map) ~= "number" then return nil end
    local asked = type(S.trip_asked) == "function" and S.trip_asked() or nil
    local running = type(asked) == "table" and asked.map_id == map and type(asked.x) == "number"
        and R.dist2(asked.x, asked.y, x, y) < 30
    if not running and R.dist2(hx, hy, x, y) < N.TRIP_FAR then return nil end
    if EL.active() or BT.active() or not S.travel_supported(N.client()) then return nil end
    return { x = x, y = y, z = tonumber(z) or 0, map_id = map }
end

function N.nav_to(dest, direct, mode)
    do
        local okt, trip = pcall(function() return dest.trip end)
        if okt and trip == true then return N.trip_to(dest) end
    end
    if not direct and (mode == nil or mode == "guide" or mode == "indoor") then
        local place = N.far_trip(dest)
        if place and N.travel_to(place) == true then return true end
    end
    if S.travel_active() then return false end
    local x, y, z = R.xyz(dest)
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number"
        or x ~= x or y ~= y or z ~= z or math.abs(x) >= 20000 or math.abs(y) >= 20000 or math.abs(z) >= 20000 then return false end
    if (mode == "combat" or mode == "party") and N.pack_blocks({ {x = x, y = y, z = z} }) then
        if NS.cur.mode == mode and NS.cur.x and not NS.cur.done then N.stop("unsafe mob pack", true) end
        return false
    end
    -- 0.1.93 / Party 0.2.75 (Phase 4, I18 / I19, world.lua): a goal in a portal-only area (Rut'theran Village, Wizard's
    -- Sanctum, Rohashi Spires) is reached by its portal - walk to the entry, then the straight step in; a goal a walk
    -- failed to reach is walked along a Polestar chain, or through the cave / building entrance near it first
    if mode == nil or mode == "guide" or mode == "npc" or mode == "move" then
        local okw, Wd = pcall(require, "world")
        local hx, hy, hz = R.here()
        if okw and type(Wd) == "table" and hx then
            local here, goal = { x = hx, y = hy, z = hz }, { x = x, y = y, z = z }
            local leg = Wd.portal_leg(goal, here)
            local lift = not leg and Wd.lift_between(goal, here) or nil
            if lift then
                -- a lift between the player and the goal: AXIOM's travel_to rides it (move_to never takes a lift);
                -- without travel_to the walk below runs as before
                local c0 = N.client()
                local okm, map = pcall(core.get_map_id)
                if c0 and okm and type(map) == "number" and S.travel_supported(c0) then
                    if N.lift_said ~= lift.to then
                        N.lift_said = lift.to
                        R.trail("nav", "(%.0f, %.0f, %.0f) is across the %s lift - travel_to rides it", x, y, z, tostring(lift.from.lift))
                    end
                    if N.travel_to({ x = x, y = y, z = z, map_id = map }) then return true end
                    if S.travel_active() then return true end
                end
            end
            if leg then
                if N.portal_said ~= leg.portal.id then
                    N.portal_said = leg.portal.id
                    R.trail("nav", "(%.0f, %.0f) is in %s - only a portal goes there: taking %s", x, y, tostring(leg.area.name),
                        tostring(leg.portal.id))
                end
                if R.dist2(hx, hy, leg.x, leg.y) <= Wd.PORTAL_STEP then return N.step_into(leg, "portal") end
                x, y, z = leg.x, leg.y, leg.z
            elseif N.fail_count(x, y) >= 1 then
                local pts, ch = Wd.chain_points(goal, here)
                if pts and N.chain_walk(pts, ch, x, y) then return true end
                if not pts then
                    local e = Wd.entrance(goal, here)
                    if e then
                        if N.entrance_said ~= e then
                            N.entrance_said = e
                            R.trail("nav", "walk to (%.0f, %.0f) failed before - through the %s entrance %s first", x, y,
                                tostring(e.kind), tostring(e.name))
                        end
                        x, y, z = e.x, e.y, e.z
                    end
                end
            end
        end
    end
    -- Indoors, another reachable floor is not an alternative destination.
    -- Exact interactions already have their own mode and observed height.
    if mode == nil or mode == "guide" or mode == "npc" then
        local me = R.me()
        local ok, indoors = pcall(function()
            return me and me:is_valid() and me:is_indoors()
        end)
        if ok and indoors == true then mode = "indoor" end
    end
    -- 1.22.0 / 1.66.0 LIFTS (movement/elevator): a walk that crosses Telredor's cap
    -- or Shattrath's Aldor Rise is the matching lift run; the run's own legs are mode "elevator"
    if mode ~= "elevator" then
        -- an imported guide NPC (repairer / innkeeper / flight master: merchants.lua
        -- from_db) has no height - the player's own stands in; under the cap it is
        -- the town's. Guide points are corrected in quest/guide.lua to_world; real
        -- unit positions, corpses and combat walks keep their height.
        local okz, fz = pcall(function() return dest.from_db end)
        if okz and fz == true then
            local cz = EL.cap_z(x, y, z)
            if cz then z = cz end
        end
        if EL.riding() then return true end                 -- nothing moves the player on the lift (combat too)
        if BT.riding() and mode ~= "boat" then return true end    -- 1.2.32: nor on the ship
        if mode ~= "combat" then
            local hx, hy, hz = R.here()
            local dir = EL.wants(hx, hy, hz, x, y, z)
            if dir then
                -- 2026-12-06: AXIOM's travel_to rides the lifts itself (docs: "A move_to alone never takes a lift: use
                -- travel_to"); movement/elevator's own boarding (long straight steps onto the platform) is the fallback
                -- for clients without it
                local c0 = N.client()
                local okm, map = pcall(core.get_map_id)
                if c0 and okm and type(map) == "number" and S.travel_supported(c0) then
                    if N.travel_to({ x = x, y = y, z = z, map_id = map }) then return true end
                    if S.travel_active() then return true end
                end
                return EL.run(dir, { x = x, y = y, z = z })
            end
        end
    end
    -- 1.2.80 UNDERGROUND CHECK (user: "player not entering cave"; log 17:25: the Death Cap object at z 69.7 sat 20 yd below the mesh floor
    -- at its xy (89.9), the walk stayed in awaiting_path 40 s, three times): once per goal, 40+ yd away, the mesh floors under it are
    -- asked and the answer is LOGGED - no floor / a floor far above / on the mesh - so a cave interior (a goal Axiom's mesh has no
    -- layer for) is named instead of guessed at. A goal 6+ yd below its nearest floor is flagged underground: its no-path ladder runs
    -- at half the waits (N.is_underground).
    if preserve_height(mode) then      -- interaction / indoor walks never ask the floors themselves; the others do
        local hx0, hy0 = R.here()
        local ugk = key_of(x, y)
        if hx0 and R.dist2(hx0, hy0, x, y) > 40 and UG.seen[ugk] == nil and not NS.zfix[ugk] then
            local cc = N.client()
            if cc then
                UG.seen[ugk] = true
                if UG.n > 200 then UG.seen, UG.under, UG.n = {}, {}, 0 end
                UG.n = UG.n + 1
                floors_for(cc, ugk, x, y, z, function(list)
                    local best, bd = nil, nil
                    for _, h in ipairs(list or {}) do
                        local dz = math.abs(h - z)
                        if not bd or dz < bd then best, bd = h, dz end
                    end
                    if not best then
                        R.trail("nav", "underground check (%.0f, %.0f, z %.1f): the mesh has NO floor there - Axiom cannot plan a path to it (off the mesh)", x, y, z)
                    elseif z < best - 6 then
                        UG.under[ugk] = true
                        R.trail("nav", "underground check (%.0f, %.0f, z %.1f): %.0f yd BELOW the nearest mesh floor (z %.1f) - underground (a cave): the mesh has no layer at its height", x, y, z, best - z, best)
                    else
                        R.trail("nav", "underground check (%.0f, %.0f, z %.1f): on the mesh (nearest floor z %.1f, %.1f yd off)", x, y, z, best, bd)
                    end
                end)
            end
        end
    end
    -- 1.73.0: do not path up a mountain to a flyer / cliff mesh
    -- (Naphthal'ar at z 79 while the thicket is at 12). Elevator dests already
    -- returned above. A lake dest is decided after the mesh floors are known.
    if mode ~= "elevator" and not preserve_height(mode) then
        local hx, hy, hz = R.here()
        if N.too_high(x, y, z, hz, mode) then
            R.trail("nav", "(%.0f, %.0f): dest z %.1f is %.0f yd above the player - walking at z %.1f (not up the mountain)",
                x, y, z, z - hz, hz)
            z = hz
        end
    end
    -- 1.30.0: the local A* search / walk to this goal runs; another walk ends it
    if AS.active() then
        if not preserve_height(mode) and mode ~= "combat" and AS.for_goal({ x = x, y = y }) then return true end
        AS.cancel(mode == "combat" and "a combat walk" or "a new destination")
    end
    if not preserve_height(mode) and detour_owns(x, y) then return true end           -- 1.7.23: a stuck detour runs
    -- 3.7.1: a sharp turn is being made - the next leg starts after it
    if R.turning and mode ~= "combat" then
        if NS.held.dest then NS.held.dest = { x = x, y = y, z = z, mode = mode, direct = direct } end
        stats.refused = stats.refused + 1
        return true
    end
    local why = N.refusal()
    -- combat walks always go; an NPC approach (movement.interact) goes
    -- through its own NPC hold
    if why and mode ~= "combat" and not (mode == "npc" and why == "npc") and not (mode == "boat" and why == "boat") and not (mode == "combat" and why == "front") then
        stats.refused = stats.refused + 1
        return false
    end
    if not preserve_height(mode) then
        local fz = NS.zfix[key_of(x, y)]
        if fz then
            local _, _, pz = R.here()
            -- 1.2.41: a cached floor was picked on purpose (walk_at_floor takes the floor nearest the player; retry_at_ground
            -- the next one when that failed), so it is used however far above the player it is. 1.2.40 only trusted a lone
            -- floor: with two found, every guide tick clamped the walk back to the player's z and Axiom answered 422 again.
            z = fz
        end
    end
    local hx, hy, hz = R.here()
    if hx and R.dist2(hx, hy, x, y) <= UNDERFOOT and math.abs(hz - z) < 3 then
        return true
    end
    if Z.blocks_walk(x, y, direct, mode) then
        record_fail("blacklisted")
        return false
    end
    -- 1.2.94: a guide goal whose plan FAILED within the last 10 minutes is not asked again (a slow or ended-short plan only marks it
    -- for the patrol; a guide goal may be walked up to)
    if not direct and mode == "guide" and S.is_bad(x, y, { failed = true }) then
        record_fail("blacklisted")
        return false
    end
    if not direct and mode ~= "combat" and MEM.goal_blocked(x, y, z) then   -- 1.9.0: a black goal cell
        record_fail("blacklisted")
        return false
    end
    local k = key_of(x, y)
    local fe = NS.fails_at[k]
    if fe and fe.n > 0 and (R.now() - fe.t) < 5 and (NS.fail.offmesh or NS.fail.give_up) then return false end
    -- PP 0.2.95 / PQ 0.1.105 (audit docs/POLESTAR_PARTY_TWO_CLIENT_AUDIT_2026-12-15.md L2: 115 and 116 "starts" in 12 s toward a turn-in
    -- given up as too steep): guide walks come here with direct = true (waypoint_walk), skipped this hold, were counted as walk
    -- starts below and then refused by issue_walk's own steep hold every tick. The hold is now read here for every walk
    -- issue_walk would hold (all but combat / flee / elevator / boat), before a start is counted.
    if (not direct or (mode ~= "combat" and mode ~= "flee" and mode ~= "elevator" and mode ~= "boat"))
        and N.steep_held(x, y) then                           -- 0.1.70: a goal given up for steep ground stays held
        stats.refused = stats.refused + 1
        return false
    end
    local c = N.client()
    if not c then return false end
    -- server back-off, then is_server_available()
    if NS.fail.server_until then
        if R.now() < NS.fail.server_until then
            stats.refused = stats.refused + 1
            return false
        end
        if not S.server_up(c) then
            NS.fail.server_until = R.now() + SERVER_BACKOFF
            stats.refused = stats.refused + 1
            return false
        end
        NS.fail.server_until = nil
    end
    -- a hold (cast, loot, mana gem): remembered, walked when it lifts
    if N.holding() then
        NS.held.dest = { x = x, y = y, z = z, mode = mode, direct = direct }
        return true
    end
    local busy = S.moving(c)
    local same = (mode == "guide" or mode == "npc") and SAME_DEST_GUIDE or SAME_DEST
    -- plan_route is asynchronous and does not put the library into a moving
    -- state. Repeated guide ticks must not replace that outstanding plan.
    local pending_plan = NS.cur.pre
    if pending_plan and pending_plan.id == NS.cur.id and pending_plan.planning
        and not pending_plan.started and not pending_plan.done and not NS.cur.done
        and R.now() - (pending_plan.plan_t or pending_plan.t0) <= (pending_plan.wait or PRE.WAIT_S)
        and NS.cur.x and NS.cur.mode == mode and R.dist2(NS.cur.x, NS.cur.y, x, y) <= same
        and (not depth_kept(mode, z) or math.abs((NS.cur.z or z) - z) <= 1) then
        return true
    end
    if busy and NS.cur.x and R.dist2(NS.cur.x, NS.cur.y, x, y) <= same
        and (not depth_kept(mode, z) or (NS.cur.mode == mode and math.abs((NS.cur.z or z) - z) <= 1)) then
        if NS.cur.mode ~= "route" then return true end
        -- a saved / planned route already walking this dest
        if NS.cur.route then return true end
    end
    -- its floors are being asked for (walk_at_floor / retry_at_ground)
    if NS.cur.scanning and NS.cur.scanning == NS.cur.id and (R.now() - (NS.cur.scan_t or 0)) < HEIGHT_SCAN_HOLD
        and NS.cur.x and R.dist2(NS.cur.x, NS.cur.y, x, y) <= SAME_DEST
        and (not depth_kept(mode, z) or math.abs((NS.cur.z or z) - z) <= 1) then
        return true
    end
    -- 2026-12-05 (Polestar Party follow-up C): a "party" walk follows a moving unit (the party leader / the followed player), so it
    -- is retargeted and restarted at the combat pace (0.5 s, the AXIOM "Follow a unit" recipe), not once a second: the follower
    -- log had its requests 1.02 s apart and the follower trailing 14 yd behind its own goal.
    if busy and (R.now() - NS.cur.t) < ((mode == "combat" or mode == "party") and COMBAT_GAP or RETARGET_GAP) then return true end
    -- Exact object approaches retain their observed Z; Axiom owns routing and recovery.
    -- 1.20.1: at most one walk START a second (combat two), busy or not
    -- 1.2.58 WALK RESTART STORM. A stop / start loop (the 12:29-12:30 danger hold: one walk start a second for over a minute, each a
    -- stop, a path query and a follow_path) passed this gate every second. Five starts toward one goal in STORM.S s limit
    -- the starts to one per STORM.GAP s for STORM.HOLD s - a legitimate re-plan is a few a minute, never five in 12 s.
    local start_gap = ((mode == "combat" or mode == "party") and COMBAT_START_GAP or START_GAP)
    if mode ~= "combat" then
        local now = R.now()
        if STORM.key ~= k then STORM.key, STORM.ts, STORM.until_t = k, {}, -1e9 end
        if now < STORM.until_t then start_gap = STORM.GAP end
    end
    if NS.cur.leg_t and (R.now() - NS.cur.leg_t) < start_gap then
        stats.paced = (stats.paced or 0) + 1
        return true
    end
    if not busy then
        local blocked = start_blocked(c, mode)
        if blocked then stats.refused = stats.refused + 1 return false end
    end
    -- 3.8.0: before an out-of-combat walk of MIN_WALK yd or more starts, mount
    -- (or Travel Form) first - the player stands for the cast meanwhile
    if not busy and mode ~= "combat" and mode ~= "npc" and hx and MT.wants(R.dist2(hx, hy, x, y)) then
        if MT.begin(R.me(), x, y) then return true end         -- 1.2.63: walk on foot first, mount after 15 yd
    end
    -- 1.2.201: only a start that goes ahead is counted. Refused tries (in
    -- combat, mounting) were counted every tick: "5 starts" with no walk sent,
    -- then one start per 4 s for 30 s - the stop-and-go in the logs
    if mode ~= "combat" then
        local now = R.now()
        local ts = STORM.ts
        ts[#ts + 1] = now
        while #ts > 0 and now - ts[1] > STORM.S do table.remove(ts, 1) end
        if #ts >= STORM.N and now >= STORM.until_t then
            STORM.until_t = now + STORM.HOLD
            stats.storms = (stats.storms or 0) + 1
            R.trail("nav", "walk restart storm: %d starts toward (%.0f, %.0f) in %d s - starts limited to one per %.0f s for %d s",
                #ts, x, y, STORM.S, STORM.GAP, STORM.HOLD)
        end
    end
    -- 1.67.0: a stored valid / good path to this dest is walked as follow_path
    -- (Axiom does not re-query the mesh). Same dest while a route runs is
    -- already a no-op above.
    if mode ~= "combat" and not preserve_height(mode) and hx and not swimming() then
        local saved = MEM.find_good(x, y, z, hx, hy, N._pickup_index)
        if not saved then saved = MEM.find_valid(nil, hx, hy, x, y, N._pickup_index) end
        if type(saved) == "table" and #saved >= 2 then
            return N.follow_route(saved, true)
        end
    end
    -- 1.67.0: last yards of a narrow recorded corridor: move_direct (the mesh
    -- snaps a door / portal walk). Widths from get_corridor_widths; missing
    -- table = no opinion.
    if not busy and (mode == "guide" or mode == "npc") and hx and R.dist2(hx, hy, x, y) <= 8 then
        local widths = S.corridor_widths(c)
        local w = nil
        if type(widths) == "table" and #widths > 0 then
            local idx = S.path_index(c)
            w = (type(idx) == "number" and widths[idx]) or widths[#widths]
        end
        if type(w) == "number" and w > 0 and w < 2.5 then
            return N.step_into({ x = x, y = y, z = z })
        end
    end
    -- 1.67.0: guide / npc walks ask the floors at any distance (talk / accept
    -- a few yards off a landing used to skip the query). Combat and zfix stay,
    -- except a dest in the lake-depth band under the player still asks so the
    -- walk is issued at the walkable mesh floor (not the underwater dest z).
    local dive_band = hx and hz and (hz - z) > DIVE_BELOW and (hz - z) < DIVE_MAX
    local need_floor = not preserve_height(mode) and hx and not NS.zfix[k] and not swimming()
        and (dive_band or (mode ~= "combat" and (mode == "guide" or mode == "npc" or R.dist2(hx, hy, x, y) >= FLOOR_FIRST)))
    if need_floor then
        local st = NS.zscan[k]
        -- audit 1.19.0: a floor query unanswered HEIGHT_SCAN_HOLD s no longer
        -- holds the walk (it re-queued on the stuck query until FAIL_WINDOW)
        local stale = st and st.asking and (R.now() - st.t) >= HEIGHT_SCAN_HOLD
        if not stale and not (st and st.checked and (R.now() - st.t) <= FAIL_WINDOW) then
            return walk_at_floor(c, x, y, z, mode)
        end
    end
    return issue_walk(c, x, y, z, mode)
end

--- 1.20.0: the 1.4.0 / 1.5.0 "one walk per guide waypoint key, rechecked every
--- 5 s" gate is gone - the guide is one continuous Axiom walk (the guide's
--- chain in quest/engine). Kept for the movement surface: a guide nav_to (same
--- destination while moving = no-op, a new one = one retarget, no stop); the
--- key is ignored. Its refusals stay: a black goal cell (1.9.0), a give-up /
--- server back-off (audit S3).
function N.waypoint_walk(dest, key)
    local x, y, z = R.xyz(dest)
    if not x then return false end
    if AS.active() then                                  -- 1.30.0: the local A* walk to this goal runs
        if AS.for_goal({ x = x, y = y }) then return true end
        AS.cancel("a new guide destination")
    end
    if detour_owns(x, y) then return true end           -- 1.7.23: a stuck detour runs
    if MEM.goal_blocked(x, y, z) then                    -- 1.9.0: the goal cell is a black point
        record_fail("blacklisted")
        return false
    end
    -- audit S3: a give-up (max_stuck / max_repath) or a server back-off is not
    -- retried at once - the same 5 s give-up window nav_to uses
    local now = R.now()
    if (NS.fail.give_up and (now - (NS.fail.t or 0)) < 5) or (NS.fail.server_until and now < NS.fail.server_until) then
        return false
    end
    return N.nav_to(dest, true, "guide")
end

function N.waypoint_forget() end                    -- 1.20.0: nothing kept per key

--- 1.7.9: the running walk's own path from the point being walked, up to
--- `yards` along it (the player's position first): Axiom's
--- get_current_path from get_path_index. {} plus the player when idle.
function N.path_ahead(yards)
    yards = tonumber(yards) or 40
    local out = {}
    local hx, hy, hz = R.here()
    if hx then out[1] = { x = hx, y = hy, z = hz } end
    local c = N.client()
    if not c or not S.moving(c) then return out end
    local pts = S.current_path(c)
    if type(pts) ~= "table" then return out end
    local idx = S.path_index(c)
    idx = (type(idx) == "number" and idx >= 1) and math.floor(idx) or 1
    local walked, px, py, pz = 0, hx, hy, hz
    for i = idx, #pts do
        local p = pts[i]
        local okp, x, y, z = pcall(function() return p.x, p.y, p.z end)
        if okp and type(x) == "number" and type(y) == "number" then
            local span = px and R.dist2(px, py, x, y) or 0
            if px and span > 0 and walked + span > yards then
                local f=math.max(0,(yards-walked)/span)
                out[#out+1]={x=px+(x-px)*f,y=py+(y-py)*f,
                    z=type(pz)=="number" and type(z)=="number" and pz+(z-pz)*f or z}
                break
            end
            walked=walked+span
            out[#out + 1] = { x = x, y = y, z = z }
            px, py, pz = x, y, z
            if walked >= yards then break end
        end
    end
    return out
end

--- Preserve the depth of an explicitly underwater destination.
function N.swim_to(pos)
    return N.nav_to(pos, false, "swim")
end

--- 1.2.200 (flee.lua): run to `dest` in a fight, with `zones` (AXIOM avoid_zones)
--- around the mobs not to be run into. Its own mode: not a travel walk (those are
--- refused in combat) and not the fight's chase.
function N.flee_walk(dest, zones)
    local x, y, z = R.xyz(dest)
    if not x or swimming() or EL.riding() or BT.riding() or R.resting then return false end
    local c = N.client()
    if not c or not S.server_up(c) then return false end
    N.flee_options = { avoid_mobs = true, filter_water = 4,
        avoid_zones = (type(zones) == "table" and #zones > 0) and zones or nil }
    walk_at_floor(c, x, y, z, "flee")
    return true
end

--- 1.30.0: one leg of the local A* path (movement/astar) - Axiom's
--- move_direct, a single waypoint (as the swim / portal step), never a key. One
--- leg start a second at most (START_GAP); holds and the lift are respected.
function N.astar_leg(x, y, z)
    if swimming() then return false end
    if EL.riding() or R.resting or R.backpedal_until then return false end
    local c = N.client()
    if not c or N.holding() or NS.stop_req then return false end
    if NS.cur.leg_t and (R.now() - NS.cur.leg_t) < START_GAP then return false end
    -- 0.1.33 (audit NAV-05): a leg is a new walk - no leg in combat or while the route server is down
    if start_blocked(c, "astar") then return false end
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = x, y, z, R.now(), "astar", nil, false
    NS.cur.leg_t = R.now()
    NS.cur.scanning = nil
    stats.issued = stats.issued + 1
    R.trail("nav", "move_direct (astar leg) %.1f %.1f %.1f", x, y, z)
    local ok = S.move_direct(c, { x = x, y = y, z = z }, function()
        if NS.cur.id ~= id then return end
        NS.cur.done = true
    end)
    if not ok then NS.cur.done = true end
    return ok
end
AS.leg_fn = N.astar_leg

--- 1.7.7: the last yards INTO a portal. The portal is not on the navmesh (a
--- move_to would be snapped back onto it), so this is Axiom's move_direct -
--- a single waypoint, no pathfinding (doc v0.0.8). The loading screen ends it.
--- 2026-12-06: move_direct is only "for the last yard or two" (AXIOM docs). A target farther than
--- S.DIRECT_STEP_YD is walked with move_to to a point that far short of it on the line from the player
--- (no_direct), and the rest is the straight step. Modes "boat" / "elevator" (movement/boat, movement/elevator,
--- used only when AXIOM's travel_to cannot ride the ship / lift) step onto an off-map deck as before.
function N.step_into(pos, mode)
    mode = mode or "portal"
    local x, y, z = R.xyz(pos)
    if not x then return false end
    local c = N.client()
    if not c then return false end
    if S.moving(c) then return true end            -- this step, or the walk to the entry, still runs
    if start_blocked(c, mode) then return false end
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = x, y, z, R.now(), mode, nil, false
    NS.cur.leg_t = R.now()
    NS.stop_req = nil
    NS.cur.scanning = nil                      -- audit 1.19.0: as issue_walk
    stats.issued = stats.issued + 1
    local transport = mode == "boat" or mode == "elevator"
    local function step()
        R.trail("nav", "%s final approach to (%.0f, %.0f, %.0f)", mode, x, y, z)
        local ok = S.move_direct(c, { x = x, y = y, z = z }, function(success, reason)
            if NS.cur.id ~= id then return end
            NS.cur.done = true
            R.trail("nav", "%s final approach ended: %s", mode, success and "arrived" or tostring(reason))
        end, transport and { transport = true } or nil)
        if not ok then NS.cur.done = true end
        return ok
    end
    local hx, hy, hz = R.here()
    local d = hx and R.dist3(hx, hy, hz, x, y, z) or nil
    if transport or not d or d <= S.DIRECT_STEP_YD then return step() end
    local flat = R.dist2(hx, hy, x, y)
    if flat < 0.5 then return step() end
    local back = S.DIRECT_STEP_YD - 0.5
    local sx, sy = x + (hx - x) / flat * back, y + (hy - y) / flat * back
    stats.step_approaches = (stats.step_approaches or 0) + 1
    R.trail("nav", "%s: %.1f yd to (%.0f, %.0f, %.0f) - walking to %.1f yd short of it, then the straight step",
        mode, d, x, y, z, back)
    local ok = S.move_to(c, { x = sx, y = sy, z = z }, function(success, reason)
        if NS.cur.id ~= id then return end
        local px, py, pz = R.here()
        if px and R.dist3(px, py, pz, x, y, z) <= S.DIRECT_LIMIT_YD then
            if not step() then R.trail("nav", "%s: the straight step was refused", mode) end
            return
        end
        NS.cur.done = true
        R.trail("nav", "%s: the walk up to the step ended %s and the target is still out of a step's reach", mode,
            success and "arrived" or tostring(reason))
    end, { no_direct = true })
    if not ok then NS.cur.done = true end
    return ok
end

-- 1.7.22 PICK UP THE PATH WHERE THE PLAYER IS: the point nearest the player
-- within [lo, hi]; when the player is already past it (nearer the next point
-- than it is), the next one.
local function pickup_index(pts, lo, hi)
    if type(pts) ~= "table" or #pts == 0 then return 1 end
    lo = math.max(1, math.floor(lo or 1))
    hi = math.min(#pts, math.floor(hi or #pts))
    local x, y = R.here()
    if not x or lo > hi then return lo end
    local best, bd = nil, nil
    for i = lo, hi do
        local p = pts[i]
        if type(p) == "table" and p.x then
            local d = R.dist2(x, y, p.x, p.y)
            if bd == nil or d < bd then best, bd = i, d end
        end
    end
    if not best then return lo end
    local p, n = pts[best], pts[best + 1]
    if n and R.dist2(x, y, n.x, n.y) < R.dist2(p.x, p.y, n.x, n.y) then best = best + 1 end
    return best
end
N._pickup_index = pickup_index

--- Walk a recorded route (array of {x,y,z}) with follow_path, picked up at
--- its point nearest the player, black points left out. The same table while
--- it runs is a no-op unless `replace`. True when accepted.
function N.follow_route(list, replace)
    if type(list) ~= "table" or #list < 1 then return false end
    if N.refusal() then return false end
    local c = N.client()
    if not c then return false end
    if N.holding() then
        NS.held.dest = { route = list }
        return true
    end
    if not replace and NS.cur.route == list and S.moving(c) then return true end
    local all = {}
    for i = 1, #list do
        local x, y, z = R.xyz(list[i])
        if not x then return false end
        all[i] = { x = x, y = y, z = z }
    end
    local from = pickup_index(all, 1, #all)
    local pts = {}
    for i = from, #all do pts[#pts + 1] = all[i] end
    if from > 1 then R.trail("nav", "route picked up at point %d of %d (the nearest)", from, #all) end
    local dropped
    pts, dropped = MEM.filter(pts)                           -- 1.9.0: no point in a black point
    if dropped > 0 then R.trail("nav", "route: %d point(s) in black points left out", dropped) end
    if #pts < 1 or (#pts < 2 and #all >= 2 and dropped > 0) then
        record_fail("black_point")
        return false
    end
    local hx, hy, hz = R.here()
    local audit = {}
    if hx then audit[1] = {x=hx,y=hy,z=hz} end
    for _, point in ipairs(pts) do audit[#audit+1] = point end
    if N.steep_at(audit) then
        record_fail("unsafe_slope")
        R.trail("nav", "recorded route rejected: unsafe slope")
        return false
    end
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    local last = pts[#pts]
    NS.cur.x, NS.cur.y, NS.cur.z, NS.cur.t, NS.cur.mode, NS.cur.route, NS.cur.done = last.x, last.y, last.z, R.now(), "route", list, false
    NS.cur.leg_t = R.now()
    NS.stop_req = nil
    NS.cur.scanning = nil                      -- audit 1.19.0: as issue_walk
    stats.issued = stats.issued + 1
    local ok = S.follow_path(c, pts, function(success, reason)
        if NS.cur.id ~= id then return end
        NS.cur.done = true
        if success then MEM.walk_ended(true) return end
        R.trail("nav", "route walk ended: %s", tostring(reason))
        record_fail(reason or "failed", nil, nil, nil, true)
        MEM.walk_ended(false)
    end, path_options("route"))
    if not ok then NS.cur.done = true end
    return ok
end

--- 1.7.22: the running walk picks the path up again from where the player
--- is: Axiom plans from the player on every move_to, so the current
--- destination is issued again (a recorded route from its nearest point).
function N.rejoin(why)
    return N.replan_fresh(why or "rejoin")
end

--- A fresh path from where the player stands to the walk's own goal: the
--- same destination issued again (another move_to re-plans without a stop).
NS.recovery_budget = { count = 0, t = -1e9 }
function N.replan_fresh(why)
    local c = N.client()
    if not c or not NS.cur.x then return false end
    if N.pending() or S.recovering(c) or N.leg_fresh() then return false end
    local px, py, pz = R.here()
    if not px then return false end
    local key = key_of(NS.cur.x, NS.cur.y) .. ":" .. tostring(NS.cur.z)
    local b = NS.recovery_budget
    if b.key ~= key or not b.x or R.dist2(px, py, b.x, b.y) >= 4 or math.abs(pz-b.z) >= 4 then
        b.key,b.x,b.y,b.z,b.count,b.t = key,px,py,pz,0,-1e9
    end
    if b.count >= 3 or R.now()-b.t < 3 then return false end
    -- audit N6: no new walk in combat (out-of-combat walks), with the server
    -- down or mid-pivot
    if start_blocked(c, NS.cur.mode) or R.turning then return false end
    b.count,b.t = b.count+1,R.now()
    local d = { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, route = NS.cur.route }
    -- 1.9.0: the second stuck re-plan of the same corridor is a black point
    if type(why) == "string" and why:find("stuck", 1, true) then
        local px, py, pz = R.here()
        if px then mem_black(MEM.note_replan(px, py, pz, d.x, d.y), "re-planned twice") end
    end
    NS.det = nil
    -- 1.67.0: a running walk to this dest is client:replan(reason) (recorded;
    -- no invented {soft=true}). A recorded route / idle walk still re-issues.
    if S.moving(c) and not d.route and not S.path_pending(c)
        and (R.now() - (NS.cur.leg_t or 0)) >= FRESH_LEG then
        if S.soft_replan(c, why or "stuck") then
            NS.cur.leg_t = R.now()
            stats.issued = stats.issued + 1
            R.trail("nav", "a fresh path to (%.0f, %.0f, %.0f) - %s", d.x, d.y, d.z, tostring(why or "stuck"))
            return true
        end
    end
    -- 2026-12-06: the same goal again is a new route only if AXIOM does not take it as a repeat (it ignores those):
    -- the adapter ends our own walk first when the re-issue below is a same-place, same-options move_to
    S.fresh_next(c)
    walk_again(c, d, why or "stuck")
    return true
end

--- Walk to `pt` (a checked detour point), then on to the walk's own goal.
function N.detour(pt, why, opts)
    local c = N.client()
    if not c or not NS.cur.x or type(pt) ~= "table" or not pt.x then return false end
    if start_blocked(c, NS.cur.mode) or R.turning then return false end          -- audit N6
    local hx, hy = R.here()
    if not hx or R.dist2(hx, hy, pt.x, pt.y) > ((opts and opts.max_yd) or DETOUR_MAX_YD) then return false end   -- audit N2
    local dest = { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, route = NS.cur.route }
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.route, NS.cur.done = nil, false                 -- cur.x stays the real goal
    NS.cur.t, NS.cur.leg_t = R.now(), R.now()
    NS.stop_req = nil
    NS.cur.scanning = nil                      -- audit 1.19.0: as issue_walk
    stats.issued = stats.issued + 1
    NS.det = { x = pt.x, y = pt.y, z = pt.z, dest = dest, id = id, until_t = R.now() + ((opts and opts.max_s) or DETOUR_MAX_S) }
    R.trail("nav", "%s to (%.0f, %.0f) - %s", (opts and opts.label) or "stuck re-navigation: detour", pt.x, pt.y, tostring(why))
    local ok = S.move_to(c, { x = pt.x, y = pt.y, z = pt.z }, function(success, reason)
        if NS.cur.id ~= id then return end
        NS.cur.done = true
        if not NS.det or NS.det.id ~= id then return end
        NS.detour_done(success and "reached" or tostring(reason))
    end)
    if not ok then NS.det, NS.cur.done = nil, true return false end
    return true
end

function N.detour_active() return NS.det ~= nil end

--- 1.7.24: every navmesh floor under `pos` (Axiom get_all_heights, nearest
--- pos.z first) -> cb(list of heights). False when it could not be asked.
function N.all_heights(pos, cb)
    local c = N.client()
    if not c or type(pos) ~= "table" or type(cb) ~= "function" then return false end
    return S.floors(c, { x = pos.x, y = pos.y, z = pos.z or 0 }, function(list) pcall(cb, list) end)
end

-- 1.7.29 / 1.7.30 STEEP GROUND: a path's own points (Axiom find_path
-- waypoints carry their z) checked for a climb over UP (35 deg) or a drop over
-- DOWN (55 deg), or a STEP_DZ wall in under a yard. Pure geometry - the stuck
-- fan (movement.lua) refuses a detour over steep ground. Axiom plans its
-- own walks; this layer no longer re-routes them.
-- STEEP GROUND: the shared terrain model (movement/core R.TERRAIN), ported from Forever Questing.
local function indoors()
    local me = R.me()
    local ok, inside = pcall(function() return me and me:is_indoors() end)
    return ok and inside == true
end

local TM = R.TERRAIN                      -- the shared terrain model (movement/core)
local ST = { UP = R.TERRAIN.UP, UP_IN = R.TERRAIN.UP_IN, DOWN = R.TERRAIN.DOWN, MIN_RUN = R.TERRAIN.MIN_RUN,
    STEP_DZ = R.TERRAIN.STEP_DZ }
N.STEEP = ST

-- 1.28.146 GHOSTS FALL FOR FREE. A dead player takes no fall damage, so a
-- steep descent or a drop is no hazard on a corpse run (log 2026-11-06: 7 of
-- 38 slope vetoes were descents, each costing a recovery cycle). Every ASCENT
-- limit stays: a ghost cannot climb a wall. Read at most twice a second -
-- ST.grade / ST.first_steep run over whole point lists.
local ghost_cache = { t = -1e9, v = false }
local function ghost_now()
    local t = R.now()
    if t - ghost_cache.t >= 0.5 or t < ghost_cache.t then
        ghost_cache.t = t
        local ok, v = pcall(function() return R.me():is_ghost() end)
        ghost_cache.v = ok and v == true
    end
    return ghost_cache.v
end
N.ghost_now = ghost_now

function ST.grade(a, b, inside)
    if inside == nil then inside = indoors() end
    local up = inside and ST.UP_IN or ST.UP
    local run = R.dist2(a.x, a.y, b.x, b.y)
    local dz = (b.z or 0) - (a.z or 0)
    if run >= ST.MIN_RUN then
        local g = dz >= 0 and dz / run or (-dz / run) * (ST.UP / ST.DOWN)
        return g, dz >= 0 and dz/run > up
            or (dz < -ST.STEP_DZ and -dz/run > ST.DOWN and not ghost_now())
    end
    if dz > ST.STEP_DZ or (dz < -ST.STEP_DZ and not ghost_now()) then return 99, true end   -- a wall to climb, not a step
    return 0, false
end
--- The first steep stretch of `points`: its index (points[i] -> points[i+1]), or nil.
function ST.first_steep(points, inside, progress_check)
    if type(points) ~= "table" then return nil end
    if inside == nil then inside = indoors() end
    -- Indoor risers are judged across three yards of stair treads. Keep
    -- immediate vertical-wall and downhill checks; never relax cliff drops.
    -- Keep enough dense nodes to detect a sustained descent after allowing
    -- an isolated <=2 yard step; a one-yard window could hide that descent.
    local window,up = 3, inside and ST.UP_IN or ST.UP
    local ghost = ghost_now()
    local first,run = 1,0
    for i=1,#points-1 do
        local a,b=points[i],points[i+1]
        if type(a)=="table" and type(b)=="table" and a.z and b.z then
            local edge=R.dist2(a.x,a.y,b.x,b.y)
            local dz=b.z-a.z
            local _,steep=ST.grade(a,b,inside)
            if steep and (not inside or dz<=0 or edge>=window
                or (edge<ST.MIN_RUN and dz>ST.STEP_DZ)) then return i,i+1 end
            run=run+edge
            while first<i do
                local p,q=points[first],points[first+1]
                local n=R.dist2(p.x,p.y,q.x,q.y)
                if run-n<window then break end
                run,first=run-n,first+1
            end
            local rise=b.z-points[first].z
            if ((run>=window and rise>up*run)
                or (not ghost and run>=ST.MIN_RUN and -rise>ST.STEP_DZ and -rise>ST.DOWN*run)
                or (run<ST.MIN_RUN and (rise>ST.STEP_DZ or (not ghost and -rise>ST.STEP_DZ)))
                or (i==#points-1 and run>=ST.MIN_RUN and rise>up*run))
                then return first,i+1 end
        else first,run=i+1,0 end
    end
    return nil
end
N.steep_at = ST.first_steep

-- 1.2.58 DANGER AUDIT (no avoidance zones on the live stub): the first stretch of a plan inside the aggro circle of an
-- enemy the rules avoid (an elite at the player's level or above, a mob 5+ levels above: targeting.danger_mobs) is judged
-- like a steep span - the via routes of try_sides (15 .. 140 yd either side) are asked and audited, the clean shorter one is
-- walked. A player already standing inside a circle is not held to it. Returns i, e (first / last point index of the stretch),
-- dangers or nil.
local function seg_dist(px, py, ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    local l2 = dx * dx + dy * dy
    local t = l2 > 0 and math.max(0, math.min(1, ((px - ax) * dx + (py - ay) * dy) / l2)) or 0
    local qx, qy = ax + t * dx, ay + t * dy
    return math.sqrt((px - qx) ^ 2 + (py - qy) ^ 2)
end
function N.danger_at(points, dangers)
    if type(points) ~= "table" or #points < 2 then return nil end
    if dangers == nil then
        local TG = package.loaded["targeting"]
        local me = R.me()
        if type(TG) ~= "table" or type(TG.danger_mobs) ~= "function" or not me then return nil end
        local ok, list = pcall(TG.danger_mobs, me, TG.PATH_SCAN or 90, TG.DANGER_LEVELS or 5, true, true)
        dangers = ok and list or {}
        -- 1.2.74 ESP (pathing): camps of 4+ linked mobs, elites and much higher levels are hazards for the path as well
        local ES = package.loaded["esp"]
        if type(ES) == "table" and type(ES.hazards) == "function" then
            local okh, hz = pcall(ES.hazards)
            if okh and type(hz) == "table" then
                local merged = {}
                for _, d in ipairs(dangers) do merged[#merged + 1] = d end
                for _, h in ipairs(hz) do
                    local dup = false
                    for _, d in ipairs(dangers) do
                        if d.x and R.dist2(d.x, d.y, h.x, h.y) < 12 then dup = true break end
                    end
                    if not dup then merged[#merged + 1] = h end
                end
                dangers = merged
            end
        end
    end
    local first, last, hit
    for _, d in ipairs(dangers) do
        local r = (d.r or 20) + 4
        if R.dist2(points[1].x, points[1].y, d.x, d.y) > r then
            for k = 1, #points - 1 do
                local a, b = points[k], points[k + 1]
                if seg_dist(d.x, d.y, a.x, a.y, b.x, b.y) <= r then
                    if not first or k < first then first, hit = k, d end
                    break
                end
            end
        end
    end
    if not first then return nil end
    last = first
    for k = first + 1, #points - 1 do
        if seg_dist(hit.x, hit.y, points[k].x, points[k].y, points[k + 1].x, points[k + 1].y) <= (hit.r or 20) + 4 then last = k else break end
    end
    return first, last + 1, dangers, hit
end

-- 1.2.46 Short, walkable-by-mesh steep spans: run <= RAMP_RUN yd, climb grade <= RAMP_MAX (the client's ~50 deg limit),
-- a drop of at most RAMP_DROP yd, at most RAMP_SPANS of them. Anything longer / steeper / more numerous stays a wall.
N.RAMP_MAX, N.RAMP_RUN, N.RAMP_DROP, N.RAMP_SPANS = 1.19, 6, 3, 3
-- 0.1.88: when no via route can be planned at all (the plan is the mesh's only way, a switchback road), any number of short ramps
N.RAMP_SPANS_ONLY = 60
function N.tolerable_steep(points, max_spans)
    local k, spans = 1, 0
    while k < #points do
        local sub = {}
        for n = k, #points do sub[#sub + 1] = points[n] end
        local i, e = ST.first_steep(sub)
        if not i then return true end
        e = e or i + 1
        local a, b = sub[i], sub[e]
        local run = R.dist2(a.x, a.y, b.x, b.y)
        local dz = (b.z or 0) - (a.z or 0)
        if run > N.RAMP_RUN or run < 0.5 then return false end
        if dz >= 0 then
            if dz / run > N.RAMP_MAX then return false end
        elseif -dz > N.RAMP_DROP then
            return false
        end
        spans = spans + 1
        if spans > (max_spans or N.RAMP_SPANS) then return false end
        k = k + e - 1
    end
    return true
end

--- A stop may go out now: the walk follows its path and is not fresh.
local function safe_to_stop(c)
    if S.path_pending(c) then return false end
    return (R.now() - (NS.cur.leg_t or 0)) >= FRESH_LEG
end

--- Stop the walk this layer started. Cheap when idle. A walk still waiting
--- for its path or younger than FRESH_LEG s is stopped by the pulse later
--- unless `force` (Stop / GUI close / unload: callbacks will not pulse again).
-- 1.2.70 STOP TRACE (user: "pathing is stopping and starting", log 15:47: a new walk to the same goal every 3-4 s, "Nav settle"
-- after each stop, and no line saying who stopped it): every stop of a running walk is logged once with its reason, the walk's
-- age, whether it was forced and the calling file:line (the debug library when the sandbox has it).
local STOP_LOG_T = -1e9
local function stop_callers()
    local dbg = rawget(_G, "debug")
    if type(dbg) ~= "table" or type(dbg.getinfo) ~= "function" then return "?" end
    local out = {}
    for lvl = 3, 7 do
        local ok, info = pcall(dbg.getinfo, lvl, "Sl")
        if not ok or type(info) ~= "table" then break end
        local src = tostring(info.short_src or "?"):match("([^/" .. string.char(92) .. "]+)$") or "?"
        out[#out + 1] = src .. ":" .. tostring(info.currentline or "?")
        if #out >= 3 then break end
    end
    return table.concat(out, " < ")
end

local STOP_IDLE_T = -1e9
function N.stop(reason, force)
    -- The original stop already retired the route and invalidated its replies.
    -- Repeated range/cast ticks must not create another deferred cancellation.
    if NS.stop_req and force ~= true then return end
    if S.travel_active() and not S.stop(S.client()) then
        NS.stop_req = { t = R.now(), reason = reason, retry_at = R.now() + 0.5 }
    end
    do
        local cs = N.client()
        if cs and CP.in_fight and CP.in_fight() and NS.cur.x and not NS.cur.done then pcall(CP.save, cs, reason) end
    end
    -- 1.2.83: a stop with nothing to stop (no walk, no pending path, no detour, no deferred stop, nothing held) is a no-op at most
    -- every 0.5 s - the loot wait called it ten times a second (flight recorder: nav_stop x10 per heartbeat)
    do
        local c0 = N.client()
        local busy0 = c0 ~= nil and (S.moving(c0) or S.path_pending(c0))
        if not busy0 and not NS.det and not NS.stop_req and NS.held.dest == nil and NS.cur.done ~= false and R.now() - STOP_IDLE_T < 0.5 then return end
        if not busy0 then STOP_IDLE_T = R.now() end
    end
    do
        local fr = package.loaded["actlog"]
        if fr then fr.note("nav_stop", tostring(reason)) end
        local nowt = R.now()
        if NS.cur.x and not NS.cur.done and nowt - STOP_LOG_T >= 0.5 then
            STOP_LOG_T = nowt
            R.trail("nav", "walk stop requested: %s%s - walk %.1f s old, mode %s, from %s", tostring(reason),
                force == true and " (forced)" or "", nowt - (NS.cur.t or nowt), tostring(NS.cur.mode), stop_callers())
        end
    end
    NS.held.dest = nil -- a later cast/loot release must not restart a cancelled walk
    S.invalidate()
    if N._node_reset then N._node_reset() end           -- 1.2.71: the dropped plan reply must not leave the patrol "pending"
    NS.det = nil                               -- 1.7.23
    if NS.cur.mode ~= "astar" or reason ~= "astar leg" then AS.cancel(reason or "stop") end   -- 1.30.0
    local c = N.client()
    local was = c ~= nil and (S.moving(c) or S.path_pending(c))
    if c and was then
        if force == true or safe_to_stop(c) then
            if S.stop(c) then NS.stop_req = nil
            else NS.stop_req = { t = R.now(), reason = reason, retry_at = R.now() + 0.5 } end
        else
            NS.stop_req = { t = R.now(), reason = reason }
            stats.deferred_stops = stats.deferred_stops + 1
        end
    end
    MEM.walk_ended(false)                   -- 1.9.0
    NS.cur.id = NS.cur.id + 1                     -- the stopped walk's callback, if any, is ignored
    NS.cur.x, NS.cur.mode, NS.cur.route, NS.cur.done = nil, nil, nil, true
    NS.cur.t = -1e9                            -- the next walk is not a retarget: it goes at once (and replaces a deferred stop)
    NS.cur.scanning = nil
    -- 3.7.1: a deliberate stop also ends a sharp turn in progress
    if R.turning then R.turn_cancel, R.turning = true, false end
    if was then R.quiet_until = R.now() + QUIET_STOP end
end

--- Hold the walk for `reason` (a cast, loot, a mana gem): stopped, its
--- destination remembered.
function N.pause(reason)
    reason = reason or "hold"
    MEM.on_pause(reason)                    -- 1.9.0: a loot / conjure / cast pause holds the memory
    local first = not N.holding()
    NS.held.reasons[reason] = true
    if first and NS.cur.x and N.busy() then
        local dest = { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, route = NS.cur.route, direct = true }
        local turning = R.turning
        N.stop("hold " .. reason)
        NS.held.dest = dest -- only a deliberate pause may restore this destination
        R.turning = turning                     -- a sharp-turn hold keeps its turn
        R.turn_cancel = false
    end
end

--- Lift `reason`; when no hold is left the remembered destination is walked again.
function N.resume(reason)
    reason = reason or "hold"
    MEM.on_resume(reason)
    NS.held.reasons[reason] = nil
    if N.holding() then return end
    local d = NS.held.dest
    NS.held.dest = nil
    if not d then return end
    if d.nodes then
        N.follow_nodes(d.nodes)
    elseif d.route then
        N.follow_route(d.route, true)
    else
        N.nav_to(d, d.direct, d.mode)
    end
end

-- 1.40.0 CHECK_PATH (user: "check_path (running-path validation)"): while a walk of
-- ours runs, the path Axiom is following is validated every CHECK_GAP s, and an
-- unambiguous "no longer valid" takes a FRESH path at once instead of waiting for the
-- walk to stall into the stuck ladder. Never on a fresh leg or while a path request is
-- in flight (the crash rule), never through a hold or a pending stop, and never over
-- the local A* legs. The adapter answers nil for any shape it cannot read, and nil
-- never re-plans - a spurious re-plan is worse than a late one.
-- 1.2.78 (user: "lengthen our path check to avoid duplicating Axiom's"): Axiom's own Path Validation (Movement tab) checks the
-- running path every 5 s and repaths on a bad answer (2 retries, a budget of 3), so a check of ours every 3 s asked the server
-- the same question twice as often and could start a second re-plan over Axiom's. Ours now runs every 10 s - twice Axiom's
-- interval, so it only catches what Axiom's pass missed - and never while Axiom itself is repathing (the state tests below).
local CHECK_GAP = 10.0
NS.check_t = -1e9
NS.check_logged = false
NS.check_replan = nil
local function check_running_path(c, t)
    if t - NS.check_t < CHECK_GAP then return end
    if not NS.cur.x or NS.cur.done or NS.stop_req or N.holding() then return end
    if NS.cur.mode == "astar" then return end
    if not S.moving(c) or S.path_pending(c) or S.recovering(c) then return end
    if (t - (NS.cur.leg_t or 0)) < FRESH_LEG then return end
    local pts = S.current_path(c)
    if type(pts) ~= "table" or #pts < 2 then return end
    local hx, hy, hz = R.here()
    if not hx then return end
    NS.check_t = t
    local checked_id = NS.cur.id
    local first = math.max(1, math.floor(tonumber(S.path_index(c)) or 1))
    if first > #pts then return end
    local ahead = {{x=hx, y=hy, z=hz}}
    local last = pts[#pts]
    -- player + remaining-path samples + the dest: 8 points bound
    local room = S.CHECK_POINTS - 2
    if room < 1 then room = 1 end
    for i = first, math.min(#pts, first + room - 1) do
        ahead[#ahead + 1] = pts[i]
    end
    if last and type(last.x) == "number" then
        local e = ahead[#ahead]
        if not (e and e.x == last.x and e.y == last.y) then
            if #ahead >= S.CHECK_POINTS then
                ahead[S.CHECK_POINTS] = last
            else
                ahead[#ahead + 1] = last
            end
        end
    end
    S.check_path(c, { x = hx, y = hy, z = hz }, ahead, function(verdict, shape)
        if NS.cur.id ~= checked_id or NS.cur.done or NS.stop_req or S.client() ~= c or S.path_pending(c) then return end
        if not NS.check_logged then
            NS.check_logged = true
            R.trail("nav", "check_path first answer: %s", tostring(shape))
        end
        if verdict ~= false or S.recovering(c) then return end
        -- Reissuing an identical route every three seconds resets Axiom's
        -- stuck recovery. One validation replan per stationary destination;
        -- physical progress or a different destination permits another.
        if NS.check_replan then
            local dx,dy,dz=hx-NS.check_replan.x,hy-NS.check_replan.y,hz-NS.check_replan.z
            local gx,gy=(NS.cur.x or 0)-NS.check_replan.gx,(NS.cur.y or 0)-NS.check_replan.gy
            if dx*dx+dy*dy+dz*dz < 16 and gx*gx+gy*gy < 16 then return end
        end
        NS.check_replan = {x=hx,y=hy,z=hz,gx=NS.cur.x or 0,gy=NS.cur.y or 0}
        R.trail("nav", "check_path: the running path is no longer valid - taking a fresh one")
        N.replan_fresh("check_path: the path is no longer valid")
    end)
end

--- Per frame: event-flag stops, the deferred stop, walks ended without a
--- callback, the detour timeout, the nav memory.

    return {
        check_running_path = check_running_path,
    }
end

return P
