-- ============================================================================
-- Auto BG - bgpaths.lua
-- Battleground path memory: a graph of walked navmesh, and stuck cells.
-- ============================================================================
-- 2.12.0 (user spec "Implement battleground path memory"), the pattern of
-- Forever Questing movement/memory.lua. Bookkeeping only: navsm.lua is the one
-- caller of move_to and runs its gate before every walk; nothing here moves the
-- player. No simple_movement / client:update(). 2.22.0: the navigation reads
-- (height, the walked path, the legacy stuck / failed events) are Sentinel's,
-- through sentinel.lua - the one module that touches _G.SentinelNavClient.
--
-- CONTEXT. Every record belongs to (map, instance, indoors):
-- core.get_map_id, core.get_instance_id, player:is_indoors - indoors debounced
-- like navsm.ledge: two identical reads 1 s apart (doorways flicker).
-- core.character.is_swimming is the third profile: no ground-height check and
-- no stuck cell while swimming.
--
-- PROFILES. The active profile's ledge (navsm: outdoor 2.0, indoor 1.2) and
-- its stuck window (2.22.0: the fixed M.STUCK_WINDOW - Sentinel has no settings
-- API for products) classify a step and a stuck event. No settings are written.
--
-- THE GRAPH. A node is a 4 yd cell the player has stood in. An edge joins two
-- cells the player walked between, 8 - 40 yd apart and not crumbs.steep. 2.13.5
-- (user: "Not all paths can be ran in reverse"): an edge is ONE-WAY, from the cell
-- walked from to the cell walked to (a drop off a ledge is not a way back up); a
-- way back is its own edge once it has been walked. Samples:
-- the player each update while bg.in_battleground(), and the points of
-- c:get_current_path() already passed (index <= c:get_path_index()) within 8 yd
-- of the player. A step waits as PENDING and is committed only once the player is
-- past it (EDGE_PAST yd beyond its end) or the walk ended "arrived"; a walk that
-- ends unreachable / stuck drops what is pending. A sample is refused when
--   coords_helper:get_terrain_height(x, y) is more than 8 yd off its z,
--   evade_helper:is_point_safe(point) == false,
--   c:get_height(point) puts the ground more than the profile ledge below it,
--   or the step crosses an active stuck cell.
--
-- STUCK CELLS. From a finished walk at the player position (on_walk_end:
-- max_stuck_exceeded / unreachable / end_off_mesh) or a persistent stuck_detected
-- event once the walk has run a stuck window and moved. One confirm
-- per cell per walk; none during a cast, channel, mount cast, swim or our own
-- c:pause("turn"). An "arrived" walk whose polyline passes a cell counts ok;
-- fail <= ok deletes it. 2.13.5 (user: "update existing saved areas if the player
-- gets stuck"): a confirm also removes the saved area there - every edge that
-- crosses the cell and every node inside it - and rewrites the file; walking it
-- cleanly later records it again. Indoors: 2 yd grid, fixed 2 yd radius, never expired.
-- Outdoors: 4 yd grid, radius 3 -> 7 yd with repeated fails, dropped when unseen
-- 7 days (core.get_server_time).
--
-- REPLAY. step(from, goal, unit): BFS along outgoing edges only, never
-- into an active stuck cell; the next point about HOP yd along a route that ends
-- PROGRESS yd nearer the goal. nil when the unit is recorded (two sightings 8 yd
-- apart), no node within START_NEAR yd, or nothing reachable is nearer.
--
-- FILES (<MASTER_FARMER.data_dir or intelligent_ally>/auto_bg_nav), replaced
-- whole at most every WRITE_GAP s and on flush (unload):
--   paths_<instance>_<map>.txt  v2|map|instance|indoors|x,y,z|x,y,z  (from -> to, one way;
--                               an old v1 line loads as both directions)
--   stuck_<instance>_<map>.txt  v1|map|instance|indoors|cx|cy|cz|fail|ok|radius|seen
-- (seen = server time, the 11th field; a 10-field line loads with seen = now).
-- ============================================================================

local crumbs = require("crumbs")
local S = require("axiom")         -- 2.22.0: the Sentinel adapter

local M = {}

M.CELL, M.IN_CELL = 4, 2
M.GAP, M.JUMP = 8, 40
M.START_NEAR, M.PROGRESS, M.HOP = 18, 6, 20
M.PATH_NEAR = 8               -- yd: passed path points this near the player are samples
M.EDGE_PAST = 4               -- yd past a step's end: the step was walked
M.WRITE_GAP = 10
M.MAX_NODES = 2500
M.TERRAIN_SLACK = 8
M.R_MIN, M.R_MAX, M.IN_R = 3, 7, 2
M.STUCK_TTL = 7 * 24 * 3600   -- s of server time: an outdoor stuck cell unseen this long is dropped
M.LEDGE = { outdoor = 2.0, indoor = 1.2 }      -- navsm LEDGE_OUT / LEDGE_IN
M.STUCK_WINDOW = { outdoor = 1.5, indoor = 2.0, swim = 2.5 }   -- navsm STUCK_DEFAULT
-- 2.24.0 (Sentinel pathing review): only max_stuck_exceeded - Sentinel's own stuck
-- recovery gave up where the player stands - is a stuck spot. "unreachable",
-- "end_off_mesh" and "max_repath_exceeded" speak of the goal / the path, not of the
-- ground under the player (2.22.0 blacklisted the player's spot for them too).
M.STUCK_CODES = { max_stuck_exceeded = true }
M.STUCK_AFTER_WINDOW = {}
-- 2.24.0: Sentinel's legacy "stuck" event fires when its recovery STARTS (stuck check every
-- 1 s, 1 yd); most recoveries free the player. The spot is only a candidate: confirmed
-- when the player is still within STUCK_HOLD_YD of it STUCK_HOLD_S later, our walk still on.
M.STUCK_HOLD_S, M.STUCK_HOLD_YD = 4.0, 3.0
-- 2.24.0: walks detour round a blacklisted cell (2.19.0), so a false one is never walked
-- through again to be credited - a cell that failed once stops counting after
-- STUCK_SINGLE_TTL s of server time (a second fail keeps it for STUCK_TTL as before).
M.STUCK_SINGLE_TTL = 30 * 60

local DIR = (type(MASTER_FARMER) == "table" and MASTER_FARMER.data_dir) or "intelligent_ally"
M.FOLDER = DIR .. "/auto_bg_nav"

-- set key "map|inst|ind" -> { nodes = { cell key -> node }, n = count }
local graphs = {}
-- set key -> { cell key -> { cx, cy, cz, fail, ok, radius, seen } }
local stucks = {}
local loaded = {}             -- file key "inst_map" -> true
local dirty = {}              -- file key -> { map, inst }
local last_write = -1e9
local cur = { map = nil, inst = nil }
local indoor = { t = -1e9, last = nil, v = 0 }
local chain = { key = nil, last = nil, pending = nil }   -- the walk being recorded
local walk = { token = nil, t = 0, start = nil, cells = {}, path = nil }
local trails = {}             -- guid -> { pts }  (observe / recorded)
local listening = nil         -- the client whose events we hear

-- ----------------------------------------------------------------------------
-- helpers
-- ----------------------------------------------------------------------------
local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function server_time()
    local f = core and core.get_server_time
    if type(f) ~= "function" then return 0 end
    local ok, v = pcall(f)
    return (ok and tonumber(v)) or 0
end

local m = require("follow").m

local function num(f)
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f)
    if ok then return tonumber(v) end
    return nil
end

local function d2(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

local function xyz(p) return { x = p.x, y = p.y, z = p.z or 0 } end

local function lib(path, slot)
    if slot ~= nil then return slot end
    local ok, mod = pcall(require, path)
    if ok and type(mod) == "table" then return mod end
    return false
end
local coords, evade
function M.loaded_evade() return evade or nil end

local function client()
    local c = S.usable()                              -- 2.22.0: resolved at use (navsm.client)
    return c
end

local function swimming()
    local okc, ch = pcall(function() return core.character end)
    if not okc or type(ch) ~= "table" or type(ch.is_swimming) ~= "function" then return false end
    local ok, v = pcall(ch.is_swimming)
    return ok and v == true
end

local function local_player()
    local ok, p = pcall(core.object_manager.get_local_player)
    if ok and p then return p end
    return nil
end

-- ----------------------------------------------------------------------------
-- context and profile
-- ----------------------------------------------------------------------------
--- map, instance, indoors (0 / 1): indoors flips only after two identical reads 1 s apart.
function M.ctx(me, t)
    t = t or now()
    local map = num(core and core.get_map_id) or 0
    local inst = num(core and core.get_instance_id) or 0
    if t - indoor.t >= 1.0 then
        indoor.t = t
        local v = m(me or local_player(), "is_indoors") == true and 1 or 0
        if indoor.last == v then indoor.v = v end
        indoor.last = v
    end
    return map, inst, indoor.v
end

local function profile_name(ind)
    if swimming() then return "swim" end
    return ind == 1 and "indoor" or "outdoor"
end

--- The active profile's ledge (yd) - nil while swimming (no ground check).
local function profile_ledge(ind)
    local pn = profile_name(ind)
    if pn == "swim" then return nil end
    local nsm = package.loaded["navsm"]
    local L = (nsm and type(nsm.LEDGE) == "table") and nsm.LEDGE or M.LEDGE      -- navsm's own values first
    return L[pn]
end

--- The active profile's stuck window (navsm.stuck_window; 2.22.0: fixed values).
local function profile_stuck_window(ind)
    return M.STUCK_WINDOW[profile_name(ind)]
end

local function set_key(map, inst, ind) return map .. "|" .. inst .. "|" .. ind end
local function file_key(map, inst) return inst .. "_" .. map end
local function cur_key()
    if cur.map == nil then return nil end
    return set_key(cur.map, cur.inst, indoor.v)
end

local function graph(key)
    local g = graphs[key]
    if not g then g = { nodes = {}, n = 0 } graphs[key] = g end
    return g
end
local function stuck_set(key)
    local s = stucks[key]
    if not s then s = {} stucks[key] = s end
    return s
end
local function mark(map, inst) dirty[file_key(map, inst)] = { map = map, inst = inst } end
local function key_parts(key)
    local a, b, c = key:match("^([^|]+)|([^|]+)|([^|]+)$")
    return tonumber(a), tonumber(b), tonumber(c)
end

local function node_cell(p)
    return string.format("%d|%d|%d", math.floor(p.x / M.CELL), math.floor(p.y / M.CELL), math.floor((p.z or 0) / M.CELL))
end
local function node_pos(p)
    return { x = math.floor(p.x / M.CELL) * M.CELL + M.CELL / 2, y = math.floor(p.y / M.CELL) * M.CELL + M.CELL / 2, z = p.z or 0 }
end

-- ----------------------------------------------------------------------------
-- stuck cells
-- ----------------------------------------------------------------------------
local function stuck_grid(ind) return ind == 1 and M.IN_CELL or M.CELL end
local function stuck_cell(p, ind)
    local c = stuck_grid(ind)
    return math.floor(p.x / c) * c + c / 2, math.floor(p.y / c) * c + c / 2, math.floor((p.z or 0) / c) * c + c / 2
end
local function clamp_r(fail, ok)
    local r = M.R_MIN + (fail - 1) - ok
    if r < M.R_MIN then r = M.R_MIN elseif r > M.R_MAX then r = M.R_MAX end
    return r
end
local function active(r)
    if r.fail <= r.ok then return false end
    -- 2.24.0: a single unconfirmed fail ages out (see STUCK_SINGLE_TTL)
    if r.fail - r.ok == 1 and r.seen and r.seen > 0 then
        local st = server_time()
        if st and st > 0 and st - r.seen > M.STUCK_SINGLE_TTL then return false end
    end
    return true
end

local function inside(r, p)
    if math.abs((p.z or 0) - r.cz) > 6 then return false end
    local dx, dy = p.x - r.cx, p.y - r.cy
    return dx * dx + dy * dy <= r.radius * r.radius
end

--- Does the straight step a -> b pass through stuck cell `r`? (flat distance from
--- the cell centre to the segment, the height at that point within 6 yd)
local function crosses_rec(r, a, b)
    local dx, dy = b.x - a.x, b.y - a.y
    local len2 = dx * dx + dy * dy
    local f = 0
    if len2 > 1e-6 then
        f = ((r.cx - a.x) * dx + (r.cy - a.y) * dy) / len2
        if f < 0 then f = 0 elseif f > 1 then f = 1 end
    end
    local q = { x = a.x + dx * f, y = a.y + dy * f, z = (a.z or 0) + ((b.z or 0) - (a.z or 0)) * f }
    return inside(r, q)
end

--- Does the straight step a -> b cross an active stuck cell of `key`?
local function crosses_stuck(key, a, b)
    local s = stucks[key]
    if not s then return false end
    for _, r in pairs(s) do
        if active(r) and crosses_rec(r, a, b) then return true end
    end
    return false
end

local function in_stuck(key, p)
    local s = stucks[key]
    if not s then return false end
    for _, r in pairs(s) do if active(r) and inside(r, p) then return true end end
    return false
end
M.in_stuck = function(p) local k = cur_key() return k ~= nil and in_stuck(k, p) end

-- 2.19.0 (user: "ensure player blacklists player stuck locations, and repaths avoiding the
-- blacklisted area"): the active stuck cells were only kept out of the saved-path memory -
-- the server's paths (navsm's gated walks, the approach picks, the library follow) walked
-- straight back through them. navsm now asks these before a walk goes out.

--- The first active stuck cell a polyline crosses, or nil. A cell holding `start` (the
--- player stands in it) is not counted - the walk out of it must stay possible.
function M.path_hits_stuck(points, start)
    local key = cur_key()
    local s = key and stucks[key]
    if not s or type(points) ~= "table" or #points < 2 then return nil end
    for i = 2, #points do
        local a, b = points[i - 1], points[i]
        if type(a) == "table" and type(b) == "table" and type(a.x) == "number" and type(b.x) == "number" then
            for _, r in pairs(s) do
                if active(r) and not (start and inside(r, start)) and crosses_rec(r, a, b) then return r end
            end
        end
    end
    return nil
end

M.DETOUR_PAD = 4              -- yd past a stuck cell's radius: where a detour passes it

--- Two detour points beside stuck cell `r`, across the line from -> goal; the side
--- nearer `from` first.
function M.detour_points(r, from, goal)
    local dx, dy = goal.x - from.x, goal.y - from.y
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 0.1 then dx, dy, len = 1, 0, 1 end
    local nx, ny = -dy / len, dx / len
    local off = r.radius + M.DETOUR_PAD
    local a = { x = r.cx + nx * off, y = r.cy + ny * off, z = r.cz }
    local b = { x = r.cx - nx * off, y = r.cy - ny * off, z = r.cz }
    local da = (a.x - from.x) ^ 2 + (a.y - from.y) ^ 2
    local db = (b.x - from.x) ^ 2 + (b.y - from.y) ^ 2
    if db < da then a, b = b, a end
    return { a, b }
end

--- Quiet: no stuck cell is marked now (cast, channel, mount cast, swim, our turn pause).
local function quiet(me)
    me = me or local_player()
    if m(me, "is_casting_spell") == true or m(me, "is_channelling_spell") == true then return true end
    local mt = package.loaded["mount"]
    if mt and type(mt.pending) == "function" and mt.pending(me) then return true end
    if swimming() then return true end
    local nsm = package.loaded["navsm"]
    if nsm and type(nsm._turn) == "table" and nsm._turn.on then return true end
    return false
end

--- Confirm a stuck cell at `p` (the player). One per cell per walk.
local function confirm_stuck(p, code)
    local key = cur_key()
    if not key or type(p) ~= "table" or type(p.x) ~= "number" then return nil end
    if quiet() then return nil end
    local map, inst, ind = key_parts(key)
    local cx, cy, cz = stuck_cell(p, ind)
    local ck = string.format("%d|%d|%d", cx, cy, cz)
    if walk.cells[ck] then return nil end
    walk.cells[ck] = true
    local s = stuck_set(key)
    local r = s[ck]
    if not r then
        r = { cx = cx, cy = cy, cz = cz, fail = 0, ok = 0, radius = ind == 1 and M.IN_R or M.R_MIN, seen = 0 }
        s[ck] = r
    end
    r.fail = r.fail + 1
    r.radius = ind == 1 and M.IN_R or clamp_r(r.fail, r.ok)
    r.seen = server_time()
    M.prune(key, r)                              -- 2.13.5: the saved area here is not walkable
    mark(map, inst)
    chain.pending = nil                          -- the step that led here was not a good one
    return r
end
M._confirm_stuck = confirm_stuck                 -- the tests

--- 2.19.0: navsm's frozen position (no progress while a walk was asked for) is a stuck
--- spot too - it was only replanned, never blacklisted.
function M.confirm_frozen(p) return confirm_stuck(p, "frozen") end

--- An arrived polyline passing a stuck cell counts ok; fail <= ok deletes it.
local function credit_polyline(key, pts)
    local s = stucks[key]
    if not s or type(pts) ~= "table" or #pts == 0 then return end
    local map, inst, ind = key_parts(key)
    for ck, r in pairs(s) do
        local hit = false
        for i = 1, #pts do
            local pa, pb = pts[i], pts[i + 1] or pts[i]
            if type(pa) == "table" and type(pa.x) == "number" and type(pb) == "table" and type(pb.x) == "number"
                and crosses_rec(r, pa, pb) then
                hit = true
                break
            end
        end
        if hit then
            r.ok = r.ok + 1
            r.seen = server_time()
            if r.fail <= r.ok then s[ck] = nil
            elseif ind ~= 1 then r.radius = clamp_r(r.fail, r.ok) end
            mark(map, inst)
        end
    end
end

-- ----------------------------------------------------------------------------
-- the graph
-- ----------------------------------------------------------------------------
local function add_node(key, p)
    local g = graph(key)
    local ck = node_cell(p)
    if g.nodes[ck] then return ck end
    if g.n >= M.MAX_NODES then return nil end
    local c = node_pos(p)
    g.nodes[ck] = { x = c.x, y = c.y, z = c.z, edges = {} }
    g.n = g.n + 1
    return ck
end

local function link(key, a, b)
    local g = graphs[key]
    local na, nb = g and g.nodes[a], g and g.nodes[b]
    if not na or not nb or a == b then return false end
    if na.edges[b] then return false end
    na.edges[b] = true                           -- 2.13.5: one way, a -> b as walked
    local map, inst = key_parts(key)
    mark(map, inst)
    return true
end

--- 2.13.5: drop the saved area at stuck cell `r` from graph `key`: the nodes inside
--- it and every edge into them or crossing it. Returns edges, nodes removed.
function M.prune(key, r)
    local g = graphs[key]
    if not g or type(r) ~= "table" then return 0, 0 end
    local gone = {}
    for k, n in pairs(g.nodes) do if inside(r, n) then gone[k] = true end end
    local ne, nn = 0, 0
    for k, n in pairs(g.nodes) do
        for kb in pairs(n.edges) do
            local b = g.nodes[kb]
            if not b or gone[k] or gone[kb] or crosses_rec(r, n, b) then
                n.edges[kb] = nil
                ne = ne + 1
            end
        end
    end
    for k in pairs(gone) do
        g.nodes[k] = nil
        g.n = g.n - 1
        nn = nn + 1
    end
    if ne > 0 or nn > 0 then
        local map, inst = key_parts(key)
        mark(map, inst)
    end
    return ne, nn
end

local function nearest(key, pos, radius, skip_stuck)
    local g = graphs[key]
    if not g then return nil end
    local best, bd = nil, nil
    for k, n in pairs(g.nodes) do
        local d = d2(pos, n)
        if d <= radius and (not bd or d < bd) and not (skip_stuck and in_stuck(key, n)) then best, bd = k, d end
    end
    return best
end

local function grounded(p)
    coords = lib("common/utility/coords_helper", coords)
    if coords == false or type(coords.get_terrain_height) ~= "function" then return true end
    -- 3.11.1 (API audit): get_terrain_height casts down from the PLAYER's z + extra_height
    -- (default 4) - a point higher than that read the floor under it; start above the point
    local me = require("follow").me()
    local mp = me and m(me, "get_position")
    local extra = mp and math.max(4, (p.z or 0) - mp.z + 4) or nil
    local ok, h = pcall(coords.get_terrain_height, coords, p.x, p.y, extra)
    if not ok or type(h) ~= "number" then return true end
    return math.abs((p.z or 0) - h) <= M.TERRAIN_SLACK
end

local function safe_point(p)
    evade = lib("common/utility/evade_helper", evade)
    if evade == false or type(evade.is_point_safe) ~= "function" then return true end
    local ok, v = pcall(evade.is_point_safe, evade, require("follow").vec3(p))   -- 3.11.1: point: vec3
    return not (ok and v == false)
end

--- Commit the pending step (it was walked).
local function commit_pending()
    local pd = chain.pending
    chain.pending = nil
    if not pd or pd.height_ok == false then return false end
    if crosses_stuck(pd.key, pd.a_pos, pd.b_pos) then return false end
    local ka, kb = add_node(pd.key, pd.a_pos), add_node(pd.key, pd.b_pos)
    if not ka or not kb then return false end
    return link(pd.key, ka, kb)
end

--- One walked sample `p` in context `key`.
local function sample(key, p, ind)
    if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return end
    p = xyz(p)
    if chain.key ~= key then chain.key, chain.last, chain.pending = key, nil, nil end
    -- the pending step is walked once the player is EDGE_PAST yd beyond its end
    if chain.pending and d2(p, chain.pending.b_pos) >= M.EDGE_PAST then commit_pending() end
    local last = chain.last
    if last and d2(last, p) < M.GAP then return end
    if not grounded(p) or not safe_point(p) then return end
    if not last then
        local nk = nearest(key, p, M.CELL * 1.5)
        chain.last = nk and xyz(graph(key).nodes[nk]) or node_pos(p)
        add_node(key, p)
        return
    end
    local dist = d2(last, p)
    local a_pos, b_pos = xyz(last), node_pos(p)
    chain.last = b_pos
    add_node(key, p)                                  -- a cell the player has stood in
    if dist > M.JUMP or crumbs.steep(a_pos, b_pos) or crosses_stuck(key, a_pos, b_pos) then
        chain.pending = nil
        return
    end
    if chain.pending then commit_pending() end        -- a fresh step: the older one is behind us
    local pd = { key = key, a_pos = a_pos, b_pos = b_pos, height_ok = nil }
    chain.pending = pd
    -- the ground under the new end: more than the profile ledge below it = a fall
    local lg = profile_ledge(ind)
    local c = client()
    if lg and c then
        S.height(c, xyz(p), function(z)                -- 2.22.0: Sentinel's { height = N }, read by the adapter
            if type(z) == "number" and (p.z or 0) - z > lg then pd.height_ok = false
            elseif pd.height_ok == nil then pd.height_ok = true end
        end)
    end
end
M._sample = function(p) local k = cur_key() if k then sample(k, p, indoor.v) end end   -- the tests

-- ----------------------------------------------------------------------------
-- walk events (navsm.lua)
-- ----------------------------------------------------------------------------
--- navsm: a move_to / move_direct was sent (token = its walk token).
function M.on_walk_start(token)
    local p = m(local_player(), "get_position")
    walk.token, walk.t, walk.start, walk.cells, walk.path = token, now(), p and xyz(p) or nil, {}, nil
end

--- navsm: that walk ended - success, the detail code.
function M.on_walk_end(success, code)
    local key = cur_key()
    if success == true then
        commit_pending()
        if key and walk.path then credit_polyline(key, walk.path) end
    elseif M.STUCK_CODES[tostring(code)] then
        local p = m(local_player(), "get_position")
        local ran = not M.STUCK_AFTER_WINDOW[tostring(code)] or (walk.t and now() - walk.t >= profile_stuck_window(indoor.v))
        if p and ran then confirm_stuck(xyz(p), code) end
        chain.pending = nil
    else
        chain.pending = nil                            -- cancelled / no_path: nothing learned
    end
    walk.token = nil
end

-- Recovery events only describe an active walk. Its done callback owns the result.
local stuck_cand

local function on_event(kind)
    if walk.token == nil then return end
    local nsm = package.loaded["navsm"]
    if nsm and type(nsm.world_ok) == "function" and not nsm.world_ok() then return end
    if kind == "stuck_recovered" then
        stuck_cand = nil
        return
    end
    if kind ~= "stuck_detected" then return end
    local key = cur_key()
    if not key then return end
    local _, _, ind = key_parts(key)
    if now() - walk.t < profile_stuck_window(ind) then return end
    local p = m(local_player(), "get_position")
    if not p or not walk.start or d2(walk.start, p) < 2 then return end
    if not stuck_cand or stuck_cand.token ~= walk.token then
        stuck_cand = { p = xyz(p), t = now(), token = walk.token }
    end
end
M._on_event = on_event

--- 2.24.0: a "stuck" candidate becomes a stuck cell only when the player is still there
--- STUCK_HOLD_S later with the same walk running; it is dropped once the player moved on.
local function check_stuck_candidate(p, t)
    local c = stuck_cand
    if not c then return end
    if walk.token == nil or walk.token ~= c.token then stuck_cand = nil return end
    local dx, dy = p.x - c.p.x, p.y - c.p.y
    if dx * dx + dy * dy > M.STUCK_HOLD_YD * M.STUCK_HOLD_YD then stuck_cand = nil return end
    if t - c.t < M.STUCK_HOLD_S then return end
    stuck_cand = nil
    confirm_stuck(c.p, "stuck")
end
M._check_stuck_candidate = check_stuck_candidate   -- the tests

local listener_owner

function M.stop_listening()
    local c, owner = listening, listener_owner
    listening, listener_owner, stuck_cand = nil, nil, nil
    if c and owner then S.off(c, owner) end
end

local function listen(c)
    if listening == c then return end
    M.stop_listening()
    if type(c) ~= "table" then return end
    local owner = {}
    listening, listener_owner = c, owner
    local detected = S.on(c, "stuck_detected", function()
        if listener_owner == owner and M.ENABLED then on_event("stuck_detected") end
    end, owner)
    local recovered = S.on(c, "stuck_recovered", function()
        if listener_owner == owner and M.ENABLED then on_event("stuck_recovered") end
    end, owner)
    if not detected or not recovered then M.stop_listening() end
end

-- ----------------------------------------------------------------------------
-- files
-- ----------------------------------------------------------------------------
local function paths_name(inst, map) return M.FOLDER .. "/paths_" .. inst .. "_" .. map .. ".txt" end
local function stuck_name(inst, map) return M.FOLDER .. "/stuck_" .. inst .. "_" .. map .. ".txt" end

local function read(name)
    local ok, s = pcall(core.read_data_file, name)
    return (ok and type(s) == "string") and s or ""
end

local function split(s, sep)
    local out, i = {}, 1
    while true do
        local j = string.find(s, sep, i, true)
        if not j then out[#out + 1] = s:sub(i) return out end
        out[#out + 1] = s:sub(i, j - 1)
        i = j + 1
    end
end

local function parse_xyz(s)
    local f = split(s, ",")
    if #f ~= 3 then return nil end
    local x, y, z = tonumber(f[1]), tonumber(f[2]), tonumber(f[3])
    if not x or not y or not z then return nil end
    return { x = x, y = y, z = z }
end

--- v2|map|instance|indoors|x,y,z|x,y,z (one way) / v1 (both ways, before 2.13.5)
function M.parse_path(ln)
    local v = ln:sub(1, 3)
    if v ~= "v1|" and v ~= "v2|" then return nil end
    local f = split(ln, "|")
    if #f ~= 6 then return nil end
    local map, inst, ind = tonumber(f[2]), tonumber(f[3]), tonumber(f[4])
    local a, b = parse_xyz(f[5]), parse_xyz(f[6])
    if not map or not inst or not ind or not a or not b then return nil end
    return { map = map, inst = inst, ind = ind, a = a, b = b, both = v == "v1|" }
end

--- v1|map|instance|indoors|cx|cy|cz|fail|ok|radius[|seen]
function M.parse_stuck(ln)
    if ln:sub(1, 3) ~= "v1|" then return nil end
    local f = split(ln, "|")
    if #f ~= 10 and #f ~= 11 then return nil end
    local v = {}
    for i = 2, #f do v[i] = tonumber(f[i]) if v[i] == nil then return nil end end
    return { map = v[2], inst = v[3], ind = v[4], cx = v[5], cy = v[6], cz = v[7], fail = v[8], ok = v[9],
        radius = v[10], seen = v[11] }
end

--- Load this map + instance's two files (once per file key).
function M.load(map, inst)
    local fk = file_key(map, inst)
    if loaded[fk] then return end
    loaded[fk] = true
    local st = server_time()
    for ln in read(paths_name(inst, map)):gmatch("[^\r\n]+") do
        local r = M.parse_path(ln)
        if r and r.map == map and r.inst == inst then
            local key = set_key(map, inst, r.ind)
            local ka, kb = add_node(key, r.a), add_node(key, r.b)
            if ka and kb then
                local g = graphs[key]
                g.nodes[ka].edges[kb] = true
                if r.both then g.nodes[kb].edges[ka] = true end
            end
        end
    end
    local dropped = false
    for ln in read(stuck_name(inst, map)):gmatch("[^\r\n]+") do
        local r = M.parse_stuck(ln)
        if r and r.map == map and r.inst == inst then
            r.seen = r.seen or st
            -- outdoors: unseen for STUCK_TTL -> dropped; indoor cells never expire
            if r.ind ~= 1 and st > 0 and r.seen > 0 and st - r.seen > M.STUCK_TTL then
                dropped = true
            else
                local key = set_key(map, inst, r.ind)
                stuck_set(key)[string.format("%d|%d|%d", r.cx, r.cy, r.cz)] = {
                    cx = r.cx, cy = r.cy, cz = r.cz, fail = r.fail, ok = r.ok, seen = r.seen,
                    radius = r.ind == 1 and M.IN_R or r.radius }
            end
        end
    end
    if dropped then mark(map, inst) end
    -- 2.13.5: saved areas through a stuck cell (files of older builds) are dropped on load
    for key, set in pairs(stucks) do
        local km, ki = key_parts(key)
        if km == map and ki == inst then
            for _, r in pairs(set) do if active(r) then M.prune(key, r) end end
        end
    end
end

local function snapshot(map, inst)
    local p, s = {}, {}
    for key, g in pairs(graphs) do
        local km, ki, ind = key_parts(key)
        if km == map and ki == inst then
            for _, n in pairs(g.nodes) do
                for kb in pairs(n.edges) do
                    local b = g.nodes[kb]
                    if b then                                   -- 2.13.5: each direction its own line
                        p[#p + 1] = string.format("v2|%d|%d|%d|%.1f,%.1f,%.1f|%.1f,%.1f,%.1f", map, inst, ind,
                            n.x, n.y, n.z, b.x, b.y, b.z)
                    end
                end
            end
        end
    end
    for key, set in pairs(stucks) do
        local km, ki, ind = key_parts(key)
        if km == map and ki == inst then
            for _, r in pairs(set) do
                s[#s + 1] = string.format("v1|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d", map, inst, ind, r.cx, r.cy, r.cz,
                    r.fail, r.ok, r.radius, r.seen or 0)
            end
        end
    end
    table.sort(p) table.sort(s)
    return table.concat(p, "\n"), table.concat(s, "\n")
end

local function ensure_folder()
    local acc = nil
    for part in M.FOLDER:gmatch("[^/]+") do
        acc = acc and (acc .. "/" .. part) or part
        pcall(core.create_data_folder, acc)
    end
end

local function replace(name, text)
    pcall(core.create_data_file, name)
    pcall(core.write_data_file, name, #text > 0 and (text .. "\n") or "")
end

--- Write the changed files: at most every WRITE_GAP s; `force` (unload) skips the gap.
function M.flush(force)
    if next(dirty) == nil then return false end
    local t = now()
    if force == false and t - last_write < M.WRITE_GAP then return false end
    last_write = t
    ensure_folder()
    for fk, d in pairs(dirty) do
        local pt, stt = snapshot(d.map, d.inst)
        replace(paths_name(d.inst, d.map), pt)
        replace(stuck_name(d.inst, d.map), stt)
        dirty[fk] = nil
    end
    return true
end

-- ----------------------------------------------------------------------------
-- units seen (pvp.lua scan)
-- ----------------------------------------------------------------------------
--- Record `pos` for a player guid. Two samples at least GAP yd apart mean that
--- unit's own positions are recorded (step then leaves the caller's goal alone).
function M.observe(guid, pos, t)
    if guid == nil or type(pos) ~= "table" or type(pos.x) ~= "number" then return end
    guid = tostring(guid)
    local tr = trails[guid]
    if not tr then tr = { pts = {} } trails[guid] = tr end
    local last = tr.pts[#tr.pts]
    local p = xyz(pos)
    if not last then tr.pts[1] = p return end
    local moved = d2(last, p)
    if moved > M.JUMP then
        tr.pts = { p }
    elseif moved >= M.GAP and not crumbs.steep(last, p) then
        tr.pts[#tr.pts + 1] = p
        if #tr.pts > 40 then table.remove(tr.pts, 1) end
    end
end

function M.recorded(unit)
    if unit == nil then return false end
    local g = m(unit, "get_guid")
    if g == nil then return false end
    local tr = trails[tostring(g)]
    return tr ~= nil and #tr.pts >= 2
end

-- ----------------------------------------------------------------------------
-- replay
-- ----------------------------------------------------------------------------
--- Next saved point toward `goal` in the current context, or nil.
function M.step(from, goal, unit)
    if type(from) ~= "table" or type(from.x) ~= "number" then return nil end
    if type(goal) ~= "table" or type(goal.x) ~= "number" then return nil end
    if M.recorded(unit) then return nil end
    local key = cur_key()
    local g = key and graphs[key]
    if not g then return nil end
    local start = nearest(key, from, M.START_NEAR, true)
    if not start then return nil end
    local goal_d = d2(from, goal)
    local best, best_d = nil, goal_d - M.PROGRESS
    local q, seen, parent, qi = { start }, { [start] = true }, {}, 1
    while qi <= #q do
        local k = q[qi]
        qi = qi + 1
        local n = g.nodes[k]
        local dg = d2(n, goal)
        if dg < best_d then best, best_d = k, dg end
        for nk in pairs(n.edges) do
            local nn = g.nodes[nk]
            if not seen[nk] and nn and not in_stuck(key, nn) and not crosses_stuck(key, n, nn) then
                seen[nk] = true
                parent[nk] = k
                q[#q + 1] = nk
            end
        end
    end
    if not best or best == start then return nil end
    local route = { best }
    local k = best
    while parent[k] and parent[k] ~= start and #route < 80 do
        k = parent[k]
        route[#route + 1] = k
    end
    local prev, run, pick = from, 0, nil
    for i = #route, 1, -1 do
        local n = g.nodes[route[i]]
        run = run + d2(prev, n)
        pick, prev = n, n
        if run >= M.HOP then break end
    end
    if not pick or d2(from, pick) < 4 then return nil end
    if d2(pick, goal) > goal_d - M.PROGRESS then return nil end
    return { x = pick.x, y = pick.y, z = pick.z }
end

-- ----------------------------------------------------------------------------
-- per update
-- ----------------------------------------------------------------------------
function M.count()
    local key = cur_key()
    local g = key and graphs[key]
    return g and g.n or 0
end
function M.stuck_count()
    local key = cur_key()
    local n = 0
    for _ in pairs(key and stucks[key] or {}) do n = n + 1 end
    return n
end

--- Every update while bg.in_battleground(): context, samples, events, the write.
function M.tick(me, t)
    if not M.ENABLED then M.stop_listening() return end
    t = t or now()
    local map, inst = M.ctx(me, t)
    if not map or map == 0 then M.stop_listening() return end
    if map ~= cur.map or inst ~= cur.inst then
        if cur.map ~= nil then M.flush(true) end
        M.stop_listening()
        cur.map, cur.inst = map, inst
        chain.key, chain.last, chain.pending = nil, nil, nil
        trails = {}
        M.load(map, inst)
    end
    local key = cur_key()
    local c = client()
    listen(c)
    local dead = m(me, "is_dead") == true or m(me, "is_ghost") == true
    if dead then
        chain.last, chain.pending = nil, nil
    else
        local p = m(me, "get_position")
        if type(p) == "table" and type(p.x) == "number" then
            check_stuck_candidate(p, t)                      -- 2.24.0
            -- passed points of the running path, near the player, before the player itself
            if c and S.moving(c) then
                local path, idx = S.current_path(c), S.path_index(c)
                if type(path) == "table" then
                    walk.path = path
                    if type(idx) == "number" then
                        for i = 1, math.min(idx, #path) do
                            local q = path[i]
                            if type(q) == "table" and type(q.x) == "number" and d2(q, p) <= M.PATH_NEAR then
                                sample(key, q, indoor.v)
                            end
                        end
                    end
                end
            end
            sample(key, p, indoor.v)
        end
    end
    if next(dirty) ~= nil then M.flush(false) end
end

--- Outside a battleground: the next battle starts a fresh walk; changes are written.
function M.leave()
    M.stop_listening()
    walk.token = nil
    chain.last, chain.pending = nil, nil
    if next(dirty) ~= nil then M.flush(true) end
end

--- Memory cleared (files stay): the next tick loads them again.
function M.reset()
    graphs, stucks, loaded, dirty, trails = {}, {}, {}, {}, {}
    cur.map, cur.inst = nil, nil
    chain.key, chain.last, chain.pending = nil, nil, nil
    walk.token, walk.cells, walk.path = nil, {}, nil
    indoor.t, indoor.last, indoor.v = -1e9, nil, 0
    M.stop_listening()
    last_write = -1e9
end

-- ----------------------------------------------------------------------------
-- 2.28.0 (user: "Change auto_bg pathing to use only sentinel navigation, disregard all
-- saved paths or recording new paths"): the path memory is OFF. With M.ENABLED false every
-- entry point below is a no-op answering "nothing known": no saved-path step for an
-- approach or a roam (step -> nil), nothing recorded (tick / observe), no path or stuck file
-- read or written (load / flush / leave), and no stuck-spot detours (in_stuck -> false,
-- path_hits_stuck -> nil, confirm_frozen -> nil). Every walk is Sentinel's own path, and
-- Sentinel's own stuck recovery. The files on disk are left as they are. The module's own
-- tests set M.ENABLED = true.
-- ----------------------------------------------------------------------------
M.ENABLED = false
local OFF = {
    flush = false, load = false, observe = false, on_walk_start = false,
    on_walk_end = false, prune = false, step = false, recorded = false, in_stuck = false,
    path_hits_stuck = false, confirm_frozen = false, detour_points = false,
}
local OFF_ANSWER = { flush = false, recorded = false, in_stuck = false, detour_points = {} }
for name in pairs(OFF) do
    local real = M[name]
    if type(real) == "function" then
        M[name] = function(...)
            if M.ENABLED then return real(...) end
            local a = OFF_ANSWER[name]
            if type(a) == "table" then return {} end
            return a
        end
    end
end

return M
