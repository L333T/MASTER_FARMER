-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- movement/nav_reach.lua - reachability (validate_destination, cached) and the floor / node checks
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of movement/nav.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local DETOUR_MAX_S, DETOUR_MAX_YD, HEIGHT_SAME, LONG, N, NS = E.DETOUR_MAX_S, E.DETOUR_MAX_YD, E.HEIGHT_SAME, E.LONG, E.N, E.NS
    local R, REACH_GAP, REACH_TRUST_FAR, REACH_TTL, REACH_TTL_BAD, S = E.R, E.REACH_GAP, E.REACH_TRUST_FAR, E.REACH_TTL, E.REACH_TTL_BAD, E.S
    local cache_put, floors_for, key_of, path_options, record_fail, start_blocked = E.cache_put, E.floors_for, E.key_of, E.path_options, E.record_fail, E.start_blocked
    local stats = E.stats
-- ----------------------------------------------------------------------------
-- reachability (validate_destination, cached; never blocks the caller)
-- ----------------------------------------------------------------------------
NS.reach = {}
NS.reach_n = 0
local reach_next = 0

--- false only once Axiom said "not reachable" (also at the floors there);
--- true while pending, unknown, far, or with no server.
function N.reachable(pos)
    local x, y, z = R.xyz(pos)
    if not x then return true end
    local hx, hy = R.here()
    local far = not hx or R.dist2(hx, hy, x, y) > REACH_TRUST_FAR
    local k = key_of(x, y)
    local t = R.now()
    local e = NS.reach[k]
    if e and (t - e.t) < ((e.ok == false) and REACH_TTL_BAD or REACH_TTL) then
        return e.ok ~= false or far
    end
    local c = N.client()
    if not c or t < reach_next then return true end
    reach_next = t + REACH_GAP
    if NS.reach_n > 300 then NS.reach, NS.reach_n = {}, 0 end
    if not e then NS.reach_n = NS.reach_n + 1 end
    e = { ok = nil, t = t, z = nil }
    NS.reach[k] = e
    S.validate(c, { x = x, y = y, z = z }, function(ok)
        e.t = R.now()
        if ok == nil then return end
        if ok == true then e.ok = true return end
        if far then e.ok = true return end
        -- the height may be the guess: ask at the floors there before saying no
        floors_for(c, k, x, y, z, function(list)
            local gz = nil
            for i = 1, #list do if math.abs(list[i] - z) > HEIGHT_SAME then gz = list[i] break end end
            if not gz then e.ok, e.t = false, R.now() return end
            S.validate(c, { x = x, y = y, z = gz }, function(ok2)
                e.ok, e.t = ok2, R.now()
                if ok2 == true then e.z = gz cache_put(NS.zfix, "zfix", k, gz) end
            end)
        end)
    end)
    return true
end

function N.node_reachable(pos) return N.reachable(pos) end

--- The ground height found at (x, y) when the given one was wrong, or nil.
function N.reach_z(pos)
    local x, y = R.xyz(pos)
    if not x then return nil end
    local z = NS.zfix[key_of(x, y)]
    if R.finite(z) then return z end
    return nil
end

function N.reach_forget(pos)
    local x, y = R.xyz(pos)
    if not x then return end
    local k = key_of(x, y)
    if NS.reach[k] then NS.reach[k] = nil end
end

--- One path query for movement/sight and the stuck fan: cb(points|nil, ok,
--- info). False when there is no client to ask.
function N.path_probe(from, to, cb)
    local c = N.client()
    if not c then return false end
    -- 1.2.79b (log 17:16: `sn_plan_route x1` every second for 8-10 s while a plan to the same goal had no reply): a probe is one
    -- more path query for the server to chew on; none is sent while a plan of ours is unanswered or Axiom awaits its path
    local pre = NS.cur.pre
    if S.path_pending(c) or (pre and pre.id == NS.cur.id and pre.planning and not pre.started and not pre.done) then
        stats.probes_held = (stats.probes_held or 0) + 1
        return false
    end
    -- 2026-12-06: a `from` that is not a position is refused (a nil start means "where the player stands" to AXIOM)
    local a, b = nil, R.point(to)
    if from ~= nil then a = R.point(from) if not a then return false end end
    if not b then return false end
    return S.find_path(c, a, b, cb)
end

--- validate_destination through the adapter. cb(reachable, reason, distance).
function N.validate(pos, cb)
    local c = N.client()
    if not c or type(cb) ~= "function" then return false end
    local p = R.point(pos)
    if not p then return false end
    return S.validate(c, p, cb)
end

--- 1.67.0: navmesh raycast (nav_client:raycast). cb(ok, hit, t). False when
--- the client has no raycast.
function N.raycast(from, to, cb)
    local c = N.client()
    if not c or type(cb) ~= "function" then return false end
    local a, b = R.point(from), R.point(to)
    if not a or not b then return false end
    return S.raycast(c, a, b, cb)
end

--- The height found at (x, y) is this floor: skip a second get_all_heights.
function N.remember_floor(x, y, z)
    z = tonumber(z)
    if not x or not y or not z then return end
    cache_put(NS.zfix, "zfix", key_of(x, y), z)
end

--- false until validate_destination (and its floor retry) has answered.
function N.reach_settled(pos)
    local x, y = R.xyz(pos)
    if not x then return true end
    local e = NS.reach[key_of(x, y)]
    return e ~= nil and e.ok ~= nil
end

--- 1.67.0: plan_route then follow_path of the ordered nodes (not start_route,
--- which is unrecorded on v0.24). True while the plan is in flight or the
--- route is walking.
NS.node_job = { key = nil, pending = false }
-- 1.2.71 (log 15:51-15:56, 4 minutes standing at "patrolling for Redridge Mystic, Redridge Brute (7 points)", 0 walks issued, 0
-- refused): follow_nodes sets node_job.pending while its plan_route is in flight and clears it in the reply. A stop in between
-- (N.stop -> S.invalidate) makes the reply guard DROP that reply, so pending stayed true for ever and every later follow_nodes
-- answered "already planning" - the engine patrolled nothing. A stop now clears the job, and a plan unanswered for NODE_WAIT s
-- is given up (asked again).
local NODE_WAIT = 8.0
-- 1.2.93 PATROL PLANS: ONE IN FLIGHT (log 19:23-19:30: the 7-point patrol plan_route is a TSP - the server answered ok=true but after
-- 25-193 s, and the bot asked again every 8 s, so 35 of them piled up, each answer later than the last (32 s ... 193 s) and the server
-- stopped answering /health). A patrol plan is waited for up to NODE_MAX s, never asked again meanwhile, and an unanswered ask is not
-- repeated for NODE_GAP s even across a stop.
-- 1.2.94 SEQUENTIAL 2-NODE LEGS (user: "replace the 7-node TSP with sequential 2-node legs (the corpse-run shape), and snap ring points
-- to real mesh floors first"). A ring is walked point by point: every point's mesh floors are asked once (points with no floor near
-- their height, and remembered bad points, are dropped), then ONE 2-node plan (player -> next point) is asked, walked with
-- follow_path, and the next point follows when it ends. A plan that fails or comes back slow marks its point (S.mark_bad).
local NODE_MAX = 60.0
local NODE_GAP = 20.0
local NODE_ARRIVE = 12.0
function N._node_reset()
    NS.node_job.key, NS.node_job.pending, NS.node_job.retry_at = nil, false, nil
    NS.node_job.snapped, NS.node_job.snapping, NS.node_job.idx = nil, false, nil
end
local function patrol_snap(c, nodes, key)
    NS.node_job.snapping = true
    local anchors = {}
    for i = 1, #nodes do anchors[i] = { x = nodes[i].x, y = nodes[i].y, z0 = nodes[i].z } end
    LONG.resolve(c, anchors, function(list)
        if NS.node_job.key ~= key then return end
        NS.node_job.snapping = false
        local out = {}
        for _, p in ipairs(list) do
            if not S.is_bad(p.x, p.y) then out[#out + 1] = p end
        end
        if #out < 2 then
            NS.node_job.retry_at = R.now() + 30
            record_fail("no_planned_path")
            R.trail("nav", "patrol: %d of %d ring points have a mesh floor near their height and are not bad points - no patrol (asked again in 30 s)",
                #out, #nodes)
            return
        end
        NS.node_job.snapped, NS.node_job.idx = out, nil
        if #out < #nodes then R.trail("nav", "patrol: %d of %d ring points kept (the others have no mesh floor there or are bad points)", #out, #nodes) end
    end)
    return true
end
local function patrol_leg(c, key)
    local list = NS.node_job.snapped
    local hx, hy, hz = R.here()
    if not hx then return false end
    local n = #list
    local pick
    for _ = 1, n do
        local i
        if not NS.node_job.idx then
            i, NS.node_job.idx = 1, 0
            local bd
            for j = 1, n do
                local d = R.dist2(hx, hy, list[j].x, list[j].y)
                if not bd or d < bd then bd, i = d, j end
            end
            NS.node_job.idx = i - 1
        end
        NS.node_job.idx = NS.node_job.idx % n + 1
        local p = list[NS.node_job.idx]
        if not S.is_bad(p.x, p.y) and R.dist2(hx, hy, p.x, p.y) > NODE_ARRIVE then pick = p break end
    end
    if not pick then
        NS.node_job.retry_at = R.now() + 30
        R.trail("nav", "patrol: no ring point left to walk to (bad points or already there) - asked again in 30 s")
        return false
    end
    if NS.node_job.sent_t and not NS.node_job.replied and R.now() - NS.node_job.sent_t < NODE_GAP then return false end
    NS.node_job.pending, NS.node_job.retry_at, NS.node_job.t = true, nil, R.now()
    NS.node_job.sent_t, NS.node_job.replied, NS.node_job.said = R.now(), false, false
    local ok = S.plan_route(c, { { x = hx, y = hy, z = hz }, { x = pick.x, y = pick.y, z = pick.z } }, function(okp, data)
        if NS.node_job.key ~= key then return end
        NS.node_job.pending, NS.node_job.replied = false, true
        if not okp or type(data) ~= "table" or type(data.waypoints) ~= "table" or #data.waypoints < 2 then
            NS.node_job.retry_at = R.now() + 2
            record_fail("no_planned_path")
            R.trail("nav", "route refused: planning returned no walkable waypoints")
            return
        end
        if not N.follow_route(data.waypoints, true) then
            S.mark_bad(pick.x, pick.y, "failed")           -- an unsafe slope on the way there: skip this point
            NS.node_job.retry_at = R.now() + 2
        end
    end)
    if not ok then
        NS.node_job.pending, NS.node_job.retry_at = false, R.now() + 5
        record_fail("no_planned_path")
        return false
    end
    return true
end
function N.follow_nodes(list)
    if type(list) ~= "table" or #list < 2 then return false end
    if N.refusal() then return false end
    local c = N.client()
    if not c then return false end
    local nodes = {}
    for i = 1, #list do
        local x, y, z = R.xyz(list[i])
        if not x then return false end
        nodes[i] = { x = x, y = y, z = z }
    end
    local last = nodes[#nodes]
    local key = string.format("%d|%d|%d|%d", #nodes, math.floor(last.x), math.floor(last.y), math.floor(nodes[1].x))
    if NS.node_job.key ~= key then
        NS.node_job.key, NS.node_job.pending, NS.node_job.snapping, NS.node_job.snapped, NS.node_job.idx = key, false, false, nil, nil
        NS.node_job.retry_at = nil
    end
    if NS.node_job.retry_at and R.now() < NS.node_job.retry_at then return false end
    if NS.node_job.pending and NS.node_job.t and R.now() - NS.node_job.t > NODE_MAX then
        NS.node_job.pending = false
        NS.node_job.retry_at = R.now() + NODE_GAP
        R.trail("nav", "patrol plan: no reply in %.0f s - given up, asking again in %.0f s", NODE_MAX, NODE_GAP)
        return false
    end
    if NS.node_job.pending and NS.node_job.t and not NS.node_job.said and R.now() - NS.node_job.t > NODE_WAIT then
        NS.node_job.said = true
        R.trail("nav", "patrol plan: no reply in %.0f s - still waiting (one request in flight)", NODE_WAIT)
    end
    if NS.node_job.pending or NS.node_job.snapping then return true end
    -- follow_path is asynchronous: is_moving can still be false during handoff
    -- or path acquisition. Keep ownership until that phase has completed.
    if NS.cur.route and NS.cur.mode == "route" and not NS.cur.done
        and (S.moving(c) or S.path_pending(c) or R.now() - (NS.cur.t or 0) < 1.5) then
        return true
    end
    if N.holding() then
        NS.held.dest = { nodes = nodes }
        return true
    end
    if not NS.node_job.snapped then return patrol_snap(c, nodes, key) end
    return patrol_leg(c, key)
end
N.plan_and_follow = N.follow_nodes

--- 1.67.0: walk a scored path as the stuck detour (follow_path), then the
--- real goal. Falls back to a single-point detour when the list is short.
function N.detour_path(pts, why)
    if type(pts) ~= "table" or #pts < 2 then
        local p = type(pts) == "table" and pts[#pts] or pts
        return N.detour(p, why)
    end
    local c = N.client()
    if not c or not NS.cur.x then return false end
    if start_blocked(c, NS.cur.mode) or R.turning then return false end
    local dest = { x = NS.cur.x, y = NS.cur.y, z = NS.cur.z, mode = NS.cur.mode, route = NS.cur.route }
    local list = {}
    for i = 1, #pts do
        local x, y, z = R.xyz(pts[i])
        if x then list[#list + 1] = { x = x, y = y, z = z } end
    end
    if #list < 2 then return N.detour(pts[#pts], why) end
    if N.steep_at(list) then return false end
    local endp = list[#list]
    local hx, hy = R.here()
    if not hx or R.dist2(hx, hy, endp.x, endp.y) > DETOUR_MAX_YD then return false end
    NS.cur.id = NS.cur.id + 1
    local id = NS.cur.id
    NS.cur.route, NS.cur.done = nil, false
    NS.cur.t, NS.cur.leg_t = R.now(), R.now()
    NS.stop_req = nil
    NS.cur.scanning = nil
    stats.issued = stats.issued + 1
    NS.det = { x = endp.x, y = endp.y, z = endp.z, dest = dest, id = id, until_t = R.now() + DETOUR_MAX_S }
    R.trail("nav", "stuck re-navigation: detour path %d pts to (%.0f, %.0f) - %s", #list, endp.x, endp.y, tostring(why))
    local ok = S.follow_path(c, list, function(success, reason)
        if NS.cur.id ~= id then return end
        NS.cur.done = true
        if not NS.det or NS.det.id ~= id then return end
        NS.detour_done(success and "reached" or tostring(reason))
    end, path_options(dest.mode))
    if not ok then NS.det, NS.cur.done = nil, true return false end
    return true
end

function N.nav_ready()
    local c = N.client()
    return c ~= nil and S.server_up(c)
end

--- 1.12.0 KITE: a ranged retreat point from Axiom's nav_client:kite (a path
--- round the target at KITE.RADIUS yd; the walk goes to its last point).
--- cb(point | nil). The FIRST answer of an unexpected shape switches kiting
--- off for the session (logged with what came back) - the call was read from
--- the v0.0.6 source, so its v0.24 answer is checked live. True when asked.
local KITE = { RADIUS = 15, off = false, said = false }
N.KITE = KITE
function N.kite(from, target, cb)
    if KITE.off then return false end
    local c = N.client()
    if not c then return false end
    return S.kite(c, R.point(from), R.point(target), KITE.RADIUS, function(pts, ok, info)
        if info and info.shape_bad then
            KITE.off = true
            if not KITE.said then
                KITE.said = true
                R.log("Axiom kite answered in an unknown shape (" .. tostring(info.got) .. ") - kiting off for this session")
            end
            pcall(cb, nil)
            return
        end
        local last = pts and pts[#pts] or nil
        local x, y, z                          -- (not `last and R.xyz(last)`: that keeps one value)
        if last then x, y, z = R.xyz(last) end
        if x then
            stats.kites = (stats.kites or 0) + 1
            pcall(cb, { x = x, y = y, z = z })
        else
            if info and info.error then R.trail("nav", "kite: no point (%s)", info.error) end
            pcall(cb, nil)
        end
    end)
end

--- 1.16.0 FLEE (improvement 3 of the API-dump review): a path AWAY from every
--- threat from Axiom's nav_client:flee, FLEE.DISTANCE yd long. cb(point |
--- nil) - the path's last point. Like kite, the first answer of another shape
--- switches fleeing off for the session (logged). True when asked.
local FLEE = { DISTANCE = 30, off = false, said = false }
N.FLEE = FLEE
function N.flee(from, threats, cb)
    if FLEE.off or type(threats) ~= "table" or #threats < 1 then return false end
    local c = N.client()
    if not c then return false end
    local list = {}
    for i = 1, #threats do list[#list + 1] = R.point(threats[i]) end
    return S.flee(c, R.point(from), list, FLEE.DISTANCE, function(pts, ok, info)
        if info and info.shape_bad then
            FLEE.off = true
            if not FLEE.said then
                FLEE.said = true
                R.log("Axiom flee answered in an unknown shape (" .. tostring(info.got) .. ") - fleeing off for this session")
            end
            pcall(cb, nil)
            return
        end
        local last = pts and pts[#pts] or nil
        local x, y, z
        if last then x, y, z = R.xyz(last) end
        if x then
            stats.flees = (stats.flees or 0) + 1
            pcall(cb, { x = x, y = y, z = z })
        else
            if info and info.error then R.trail("nav", "flee: no point (%s)", info.error) end
            pcall(cb, nil)
        end
    end)
end

--- 1.16.0 LIVE AXIOM STATUS (improvements 5 and 11): the walk's progress,
--- the recorded route's progress, the distance to the destination, the
--- avoidance zone count and the consecutive path failures. Read at most every
--- STATUS.GAP s, on the update tick only (movement.lua's snapshot) - the GUI
--- reads the cached table. nil without a client.
local STATUS = { GAP = 0.5, t = -1e9, v = nil }
function N.status()
    local now = R.now()
    if (now - STATUS.t) < STATUS.GAP then return STATUS.v end
    STATUS.t = now
    local c = N.client()
    if not c then STATUS.v = nil return nil end
    local v = { progress = S.progress(c), route = S.route_progress(c), zones = S.zone_count(c),
        failures = S.failures(c), state = S.state(c) }
    local d = S.destination(c)
    local hx, hy, hz = R.here()
    if d and hx then v.dest_yd = R.dist3(hx, hy, hz, d.x, d.y, tonumber(d.z) or hz) end
    STATUS.v = v
    return v
end

--- One line for the GUI from a status table (no game call).
function N.status_text(v)
    if type(v) ~= "table" then return nil end
    local parts = {}
    local pr = v.progress
    if v.state == "navigating" and pr and pr.total and pr.total > 0 then
        parts[#parts + 1] = string.format("%.0f%% (wp %d/%d)", pr.percent or 0, pr.index or 0, pr.total)
    end
    if v.dest_yd then parts[#parts + 1] = string.format("%.0f yd to go", v.dest_yd) end
    if v.route and v.route.percent then parts[#parts + 1] = string.format("route %.0f%%", v.route.percent) end
    if v.zones and v.zones > 0 then parts[#parts + 1] = string.format("%d zone%s", v.zones, v.zones == 1 and "" or "s") end
    if v.failures and v.failures > 0 then parts[#parts + 1] = string.format("%d failed path%s", v.failures, v.failures == 1 and "" or "s") end
    if #parts == 0 then return nil end
    return table.concat(parts, ", ")
end

    return {
    }
end

return P
