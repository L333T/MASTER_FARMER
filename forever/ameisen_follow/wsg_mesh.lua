-- ============================================================================
-- Auto BG - wsg_mesh.lua
-- Warsong Gulch structural mesh: intelligent objectives and movement (2.41.0)
-- ============================================================================
-- 2026-10-27 (user: "add waypoint locations into the auto_bg product. Use the
-- example to create intelligent objectives and intelligent movement" - the
-- WSG_Mesh.lua example). data/wsg_mesh.lua holds the nodes and edges; this turns
-- them into real world positions, proves them against Sentinel, and answers
-- routing questions over the graph.
--
-- WHAT THIS ADDS OVER wsg_tracks.lua. A track is one recorded line of waypoints
-- for one job. The mesh is the base's STRUCTURE - flag room floor / balcony /
-- roof / ramp / tunnel / midfield and how they join - so it answers "from wherever
-- I am now, what is the way to X" for any X, and it knows WHICH part of the base
-- a position is in. Tracks stay the first choice (they are recorded from real
-- runs); the mesh answers when no validated track covers the job.
--
-- COORDINATES. data/wsg_mesh.lua stores ui-map fractions (0..1) and a world z.
-- Per node, once, in the match:
--   1. x, y -> core.game_ui.get_world_pos_from_map_pos(443, vec2(x, y)) (world
--      x / y; the stub returns no z);
--   2. the converted point must fall inside FIELD - the field Auto BG's own WSG
--      logs recorded. data/wsg_tracks.lua's bundled midfield (y 1227.8) is the
--      reason this gate exists: bad data is refused before any Sentinel query;
--   3. z picks the FLOOR: Warsong Gulch stacks flag room / balcony / roof over
--      one x / y, so S.floors at that x / y is snapped to the floor nearest the
--      node's z (within FLOOR_PICK_YD). No floor there -> the node is dropped;
--   4. S.find_path from the player to the node must answer a path, exactly as
--      wsg_tracks validates its waypoints. No path -> the node is dropped.
-- A dropped node takes every edge touching it with it. Under MIN_NODES survivors
-- the mesh stays off for the match (logged once) and callers get nil.
--
-- A*. The example's search, with one correction: it normalised z by / 100 because
-- its x / y were 0..1 fractions against a ~360 z. These nodes are world yards by
-- the time they are searched, so the distance here is the plain 3D one. The edge
-- `cost` (stairs 1.2, ramps 1.5, tunnel 1.4) still multiplies the leg, so the
-- search prefers the flat way when two ways are otherwise equal.
--
-- MOVEMENT. The mesh never walks. It hands waypoints to the caller, which walks
-- them with navsm.route_to (Sentinel) one leg at a time - no keys, no second
-- path owner (AGENTS.md rule 4).
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")
local S = require("axiom")

local M = {}

M.ON = true                   -- kill switch
M.QUERY_GAP = 1.0             -- s between two resolve / validation queries
M.QUERY_WAIT = 10.0           -- s for an answer (the library retries ~6 s on a 422)
M.FLOOR_PICK_YD = 8           -- a navmesh floor this near the node's z is its floor
M.REACH_YD = 8                -- a waypoint this close is reached
M.MIN_NODES = 4               -- fewer live nodes than this: the mesh is off this match
-- the field Auto BG's own Warsong Gulch logs recorded (x 1200-1513, y 1395-1555),
-- padded: a converted node outside this is a coordinate error, not a place
M.FIELD = { x0 = 1100, x1 = 1615, y0 = 1295, y1 = 1655 }

local m = follow.m
local data = nil
local st = { key = nil, nodes = {}, adj = {}, qi = 0, pending = false, sent_t = -1e9, last_t = -1e9,
    live = 0, dropped = 0, done = false, off = false }
M._st = st

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function d3(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + ((a.z or 0) - (b.z or 0)) ^ 2)
end

local function load_data()
    if data == nil then
        local ok, d = pcall(require, "data/wsg_mesh")
        data = (ok and type(d) == "table") and d or false
    end
    return data or nil
end

--- Our side in the battleground: "A" / "H" / nil.
local function our_side()
    local ok, f = pcall(core.game_ui.get_battlefield_arena_faction)
    if not ok then return nil end
    if f == 1 then return "A" end
    if f == 0 then return "H" end
    return nil
end

--- This battleground? A new match rebuilds the mesh from scratch.
local function active()
    if not M.ON then return false end
    local d = load_data()
    if not d then return false end
    local okm, map = pcall(core.get_map_id)
    if not okm or map ~= d.instance_map then return false end
    local oki, inst = pcall(core.get_instance_id)
    local key = tostring(map) .. ":" .. tostring(oki and inst or "?")
    if st.key ~= key then
        st.key, st.qi, st.pending = key, 0, false
        st.live, st.dropped, st.done, st.off = 0, 0, false, false
        st.nodes, st.adj = {}, {}
        for id, n in pairs(d.nodes or {}) do
            st.nodes[id] = { id = id, name = n.name, area = n.area, mx = n.x, my = n.y, mz = n.z,
                state = "unchecked", pos = nil }
        end
    end
    return next(st.nodes) ~= nil
end

-- ----------------------------------------------------------------------------
-- resolving a node: map -> world, the field gate, the floor, the path check
-- ----------------------------------------------------------------------------
local function drop(node, why)
    node.state, node.pos = "dropped", nil
    st.dropped = st.dropped + 1
    ilog.write("wsg_mesh_drop_" .. tostring(node.id), 60, "WSG mesh: node %d (%s) dropped - %s",
        node.id, tostring(node.name), tostring(why))
end

--- ui-map fraction -> world x / y (no z). nil when the game cannot convert.
local function to_world(d, node)
    local okv, vec2 = pcall(require, "common/geometry/vector_2")
    if not okv or type(vec2) ~= "table" or type(vec2.new) ~= "function" then return nil end
    local mp = vec2.new(node.mx, node.my)
    local ok, w = pcall(core.game_ui.get_world_pos_from_map_pos, d.ui_map, mp)
    if not ok or type(w) ~= "table" then return nil end
    local wx, wy = tonumber(w.x), tonumber(w.y)
    if not wx or not wy or (wx == 0 and wy == 0) then return nil end
    return wx, wy
end

local function in_field(x, y)
    local f = M.FIELD
    return x >= f.x0 and x <= f.x1 and y >= f.y0 and y <= f.y1
end

--- The next node still to resolve, or nil when every one has been.
local function next_node()
    for id = 1, 64 do
        local n = st.nodes[id]
        if n and n.state ~= "live" and n.state ~= "dropped" then return n end
    end
    return nil
end

--- Build the adjacency from the edges whose BOTH ends are live.
local function build_adj(d)
    st.adj = {}
    for id, n in pairs(st.nodes) do
        if n.state == "live" then st.adj[id] = {} end
    end
    local kept = 0
    for _, e in ipairs(d.edges or {}) do
        local a, b = st.nodes[e.from], st.nodes[e.to]
        if a and b and a.state == "live" and b.state == "live" then
            local cost = tonumber(e.cost) or 1.0
            table.insert(st.adj[e.from], { to = e.to, cost = cost, type = e.type })
            table.insert(st.adj[e.to], { to = e.from, cost = cost, type = e.type })   -- bidirectional
            kept = kept + 1
        end
    end
    return kept
end

local function finish(d)
    st.done = true
    local kept = build_adj(d)
    if st.live < M.MIN_NODES then
        st.off = true
        ilog.write("wsg_mesh_off", 300, "WSG mesh: only %d of %d nodes usable - mesh off for this match",
            st.live, st.live + st.dropped)
        return
    end
    ilog.write("wsg_mesh_ready", 300, "WSG mesh ready: %d nodes, %d edges (%d nodes dropped)",
        st.live, kept, st.dropped)
end

--- Every update in the battleground: at most one query a second, one node at a time.
function M.tick(me)
    if not active() or not me then return end
    if st.done then return end
    local d = load_data()
    local t = now()
    if st.pending then
        if t - st.sent_t < M.QUERY_WAIT then return end
        st.pending = false                                   -- no answer: that node is asked again
    end
    if t - st.last_t < M.QUERY_GAP then return end
    local node = next_node()
    if not node then return finish(d) end
    local c = S.client()
    if not c then return end
    local mp = m(me, "get_position")
    if not mp then return end
    st.last_t = t

    -- 1 + 2. map -> world, then the field gate (no query spent on a bad coordinate)
    if not node.wx then
        local wx, wy = to_world(d, node)
        if not wx then return drop(node, "the game could not convert its map position") end
        if not in_field(wx, wy) then
            return drop(node, string.format("converted to %.0f, %.0f - outside the recorded field", wx, wy))
        end
        node.wx, node.wy = wx, wy
    end

    -- 3. the floor at that x / y nearest the node's z (stacked floors)
    if not node.pos then
        st.pending, st.sent_t = true, t
        local probe = { x = node.wx, y = node.wy, z = node.mz }
        local sent = S.floors(c, probe, function(list)
            st.pending = false
            if not st.nodes[node.id] or node.state == "dropped" then return end
            local best, gap = nil, nil
            for _, fz in ipairs(type(list) == "table" and list or {}) do
                local z = tonumber(type(fz) == "table" and (fz.z or fz.height) or fz)
                if z then
                    local g = math.abs(z - node.mz)
                    if not gap or g < gap then best, gap = z, g end
                end
            end
            if not best or gap > M.FLOOR_PICK_YD then
                return drop(node, "no navmesh floor near z " .. string.format("%.1f", node.mz))
            end
            node.pos = { x = node.wx, y = node.wy, z = best }
        end)
        if not sent then st.pending = false end
        return
    end

    -- 4. Sentinel must have a path to it (as wsg_tracks validates its waypoints)
    st.pending, st.sent_t = true, t
    local sent = S.find_path(c, { x = mp.x, y = mp.y, z = mp.z }, node.pos, function(pts, ok, info)
        st.pending = false
        if not st.nodes[node.id] or node.state == "dropped" then return end
        local good = ok and type(pts) == "table" and #pts >= 2
            and not (type(info) == "table" and info.partial == true)
        if not good then return drop(node, "AXIOM has no path to it") end
        node.state = "live"
        st.live = st.live + 1
    end)
    if not sent then st.pending = false end
end

-- ----------------------------------------------------------------------------
-- the graph
-- ----------------------------------------------------------------------------
--- The mesh is resolved and usable.
function M.ready() return st.done and not st.off and st.live >= M.MIN_NODES end

--- The live node nearest `pos` (its id), or nil.
function M.nearest(pos)
    if not M.ready() or type(pos) ~= "table" then return nil end
    local best, bd = nil, nil
    for id, n in pairs(st.nodes) do
        if n.state == "live" and n.pos then
            local dd = d3(pos, n.pos)
            if not bd or dd < bd then best, bd = id, dd end
        end
    end
    return best, bd
end

--- "Alliance" / "Horde" / "Midfield" for a position (by its nearest node), or nil.
function M.area(pos)
    local id = M.nearest(pos)
    local n = id and st.nodes[id]
    return n and n.area or nil
end

--- A live node: { id, name, area, pos = { x, y, z } }, or nil.
function M.node(id)
    local n = st.nodes[id]
    if not n or n.state ~= "live" or not n.pos then return nil end
    return { id = n.id, name = n.name, area = n.area, pos = n.pos }
end

--- A* over the mesh: the node ids from `a` to `b` (both live), or nil.
--- The example's search; the distance is plain 3D here (world yards, not fractions).
function M.find(a, b)
    if not M.ready() then return nil end
    local na, nb = st.nodes[a], st.nodes[b]
    if not na or not nb or na.state ~= "live" or nb.state ~= "live" then return nil end
    if a == b then return { a } end
    local open, came, g, f = { [a] = true }, {}, {}, {}
    for id, n in pairs(st.nodes) do
        if n.state == "live" then g[id], f[id] = math.huge, math.huge end
    end
    g[a] = 0
    f[a] = d3(na.pos, nb.pos)
    local guard = 0
    while next(open) do
        guard = guard + 1
        if guard > 256 then return nil end                   -- a broken graph never spins
        local cur, best = nil, math.huge
        for id in pairs(open) do
            if f[id] < best then cur, best = id, f[id] end
        end
        if cur == nil then return nil end
        if cur == b then
            local path = {}
            while cur do
                table.insert(path, 1, cur)
                cur = came[cur]
            end
            return path
        end
        open[cur] = nil
        for _, nb2 in ipairs(st.adj[cur] or {}) do
            local to = st.nodes[nb2.to]
            if to and to.state == "live" then
                local try = g[cur] + nb2.cost * d3(st.nodes[cur].pos, to.pos)
                if try < (g[nb2.to] or math.huge) then
                    came[nb2.to] = cur
                    g[nb2.to] = try
                    f[nb2.to] = try + d3(to.pos, nb.pos)
                    open[nb2.to] = true
                end
            end
        end
    end
    return nil
end

--- The way from `pos` to node `to_id` as world waypoints (the node the player is
--- already at is left out), or nil. Walk them with navsm.route_to, one at a time.
function M.route(pos, to_id)
    local from = M.nearest(pos)
    if not from or not to_id then return nil end
    local ids = M.find(from, to_id)
    if not ids then return nil end
    local out = {}
    for i = 1, #ids do
        local n = st.nodes[ids[i]]
        if n and n.pos and not (i == 1 and d3(pos, n.pos) <= M.REACH_YD) then
            out[#out + 1] = { x = n.pos.x, y = n.pos.y, z = n.pos.z, name = n.name, area = n.area }
        end
    end
    if #out == 0 then return nil end
    return out
end

-- ----------------------------------------------------------------------------
-- objectives (named, never a hard-coded index)
-- ----------------------------------------------------------------------------
local function obj(side, what)
    local d = load_data()
    local o = d and d.objectives
    if not o then return nil end
    if what == "mid" then return o.mid end
    local sideo = o[side]
    return sideo and sideo[what] or nil
end

--- The node id of our / the enemy flag room, by our side ("A" / "H").
function M.our_flag_room(side) return obj(side, "flag_room") end
function M.enemy_flag_room(side) return obj(side == "A" and "H" or "A", "flag_room") end
function M.midfield() return obj(nil, "mid") end
--- Our side in this battleground ("A" / "H" / nil) - the callers' convenience.
M.our_side = our_side

--- Waypoints from `pos` to our flag room (carrying home, defending), or nil.
function M.route_home(pos, side)
    return M.route(pos, M.our_flag_room(side or our_side()))
end
--- Waypoints from `pos` to the enemy flag room (going for their flag), or nil.
function M.route_enemy_flag(pos, side)
    return M.route(pos, M.enemy_flag_room(side or our_side()))
end

--- The length in yards of the mesh way from `pos` to node `id` (the walk to the
--- first node included), or nil. Used to judge who reaches a place first.
function M.route_len(pos, id)
    local from = M.nearest(pos)
    if not from or not id then return nil end
    local ids = M.find(from, id)
    if not ids then return nil end
    local total, prev = 0, nil
    for i = 1, #ids do
        local n = M.node(ids[i])
        if n then
            total = total + (prev and d3(prev.pos, n.pos) or d3(pos, n.pos))
            prev = n
        end
    end
    return total
end

--- Waypoints from `pos` to wherever `target` is (its nearest node), or nil. The
--- goal is unchanged - this only walks to it through the base's structure
--- (ramp / tunnel / midfield) instead of straight at it.
function M.route_to_pos(pos, target)
    if type(target) ~= "table" then return nil end
    local id = M.nearest(target)
    if not id then return nil end
    return M.route(pos, id)
end

M.CUT_MARGIN_YD = 10          -- we must beat the carrier to the node by this much

--- 2.42.0 INTERCEPT. The enemy carrier has our flag and is running it to ITS OWN
--- base: walk the way it still has to go and return the first node on it that WE
--- reach at least CUT_MARGIN_YD sooner than it does - cutting it off ahead instead
--- of chasing it from behind. nil when we beat it nowhere (then chase as before).
function M.intercept(pos, efc_pos, side)
    if not M.ready() or type(pos) ~= "table" or type(efc_pos) ~= "table" then return nil end
    local goal = M.enemy_flag_room(side or our_side())       -- our flag goes to their base
    local from = M.nearest(efc_pos)
    if not from or not goal then return nil end
    local ids = M.find(from, goal)
    if not ids then return nil end
    local run, prev = 0, nil
    for i = 1, #ids do
        local n = M.node(ids[i])
        if n then
            run = run + (prev and d3(prev.pos, n.pos) or d3(efc_pos, n.pos))
            prev = n
            local ours = M.route_len(pos, ids[i])
            if ours and ours + M.CUT_MARGIN_YD < run then
                return { x = n.pos.x, y = n.pos.y, z = n.pos.z, name = n.name, area = n.area }
            end
        end
    end
    return nil
end

function M.status()
    if not M.ON then return "off (kill switch)" end
    if st.off then return string.format("off (%d usable nodes)", st.live) end
    if not st.done then return string.format("resolving (%d live, %d dropped)", st.live, st.dropped) end
    return string.format("ready (%d nodes, %d dropped)", st.live, st.dropped)
end

function M.reset()
    st.key, st.nodes, st.adj = nil, {}, {}
    st.qi, st.pending, st.live, st.dropped, st.done, st.off = 0, false, 0, 0, false, false
end

return M
