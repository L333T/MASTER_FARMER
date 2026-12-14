-- AXIOM NAV adapter. See https://docs.axiombot.net/axiom-nav/developers/reference.

local S = {}
local banned_until = -math.huge
local banned_message = "AXIOM NAV refused movement for this account. Travel will retry after 60 seconds."

local function blocked()
    return core.time() < banned_until
end

local function walk_done(cb, ok, reason, detail)
    local code = reason or (type(detail) == "table" and detail.code)
    if code == false then code = nil end
    if code == "banned" then
        if not blocked() then pcall(core.log_warning, banned_message) end
        banned_until = core.time() + 60
    end
    if cb then pcall(cb, ok == true, code, detail) end
end

-- ----------------------------------------------------------------------------
-- the library and the launcher's word on it
-- ----------------------------------------------------------------------------
---_G.AXIOM_NAV (or nil).
function S.library()
    local g = _G.AXIOM_NAV
    return type(g) == "table" and g or nil
end

---The shared client (or nil): looked up every time - the library may reload.
function S.client()
    local g = S.library()
    if not g then return nil end
    local ok, c = pcall(function() return g.client end)
    if ok and type(c) == "table" then return c end
    return nil
end

---The library's VERSION string ("" when unknown).
function S.version()
    local g = S.library()
    local ok, v = pcall(function() return g and g.VERSION end)
    return (ok and v ~= nil) and tostring(v) or ""
end

---The launcher's MASTER_FARMER table, or nil. It lives in this product's
---environment (mfcore/loader.lua env.MASTER_FARMER), NOT in the real _G -
---read as a plain global, never rawget(_G, ...).
function S.master_farmer()
    local mf = MASTER_FARMER
    return type(mf) == "table" and mf or nil
end

---MASTER_FARMER.nav from the launcher, or a table saying it is missing.
function S.info()
    local mf = S.master_farmer()
    local version = mf and mf.version_id
    local supported = version == "tbc" or version == "forever"
    if not version then
        local ok, game = pcall(core.get_game_version)
        supported = ok and (game == "Tbc" or game == "Forever")
    end
    return { kind = "axiom", supported = supported }
end

---The client this product may walk with, or nil and why (the server state
---is not part of it: the movement gate backs off from a server that is down).
function S.usable()
    if blocked() then return nil, banned_message end
    local n = S.info()
    if n.kind ~= "axiom" then return nil, "not loaded through Master Farmer" end
    if not n.supported then
        return nil, "AXIOM navigation has no maps for this game version" .. (n.game and (" (" .. tostring(n.game) .. ")") or "")
    end
    local c = S.client()
    if not c then return nil, "Enable AXIOM NAV - enable it and reload" end
    return c, nil
end

---Why Sentinel navigation cannot be used now, or nil when it can.
function S.unavailable()
    if blocked() then return banned_message end
    local c, why = S.usable()
    if not c then return why end
    local ok, up = pcall(function() return c:is_server_available() end)
    if not ok or up ~= true then return "the navigation server is not answering" end
    return nil
end

-- ----------------------------------------------------------------------------
-- 2.30.0 QUIET (crash 2026-10-25 12:28, 2.29.0: the game closed right after
-- leave_battlefield, with a Sentinel path query refused 4 s before - v0.24
-- retries a refused request for ~6 s, so its answer can land while the world
-- unloads). navsm.set_render_ok(false) - a port call, the loading screen, the
-- player not readable - sets S.quiet: every answer from the library is DROPPED
-- here, before any product code (or a player read) runs. A walk whose answer
-- was dropped is closed later by navsm's lost-walk pulse; a dropped query
-- leaves navsm's in-flight count by its TTL.
-- ----------------------------------------------------------------------------
local quiet, epoch = false, 0
function S.invalidate() epoch = epoch + 1 end
function S.set_quiet(v)
    v = v == true
    if v ~= quiet then S.invalidate() end
    quiet = v
end
function S.quiet() return quiet end
S.stats = { dropped = 0 }
local function live()
    if quiet then S.stats.dropped = S.stats.dropped + 1 return false end
    return true
end

-- One-shot replies belong to the issuing world and product generation.
local function reply_guard(c)
    local generation = epoch
    local okm, map = pcall(core.get_map_id)
    local oki, inst = pcall(core.get_instance_id)
    local done = false
    return function()
        local km, cm = pcall(core.get_map_id)
        local ki, ci = pcall(core.get_instance_id)
        if not live() then return false end
        if done or generation ~= epoch or c ~= S.client()
            or (okm and (not km or cm ~= map)) or (oki and (not ki or ci ~= inst)) then
            return false
        end
        done = true
        return true
    end
end

-- ----------------------------------------------------------------------------
-- runtime calls
-- ----------------------------------------------------------------------------
-- AXIOM has one shared client and no walk id or owner (docs: a new walk command
-- from anyone replaces the walk under way). stop() is sent only while a walk this
-- adapter started has not reported done. That is not proof: if another plugin
-- replaced our walk without our callback running, a stop here would end theirs.
local WALKS = { move_to = true, move_direct = true, follow_path = true, travel_to = true }
local owned_client, owned_seq = nil, 0

local function m(c, name, ...)
    local got, f = pcall(function() return c and c[name] end)
    if not got or type(f) ~= "function" then return false end
    if name == "stop" then
        if owned_client ~= c then return true, true end      -- nothing of ours to stop
        local ok, result = pcall(f, c)
        if ok and result ~= false then owned_client = nil end
        return ok, result
    end
    if not WALKS[name] then return pcall(f, c, ...) end
    local args, n = { ... }, select("#", ...)
    owned_seq = owned_seq + 1
    local seq, previous = owned_seq, owned_client
    for i = 1, n do
        local done = args[i]
        if type(done) == "function" then
            args[i] = function(...)
                if seq == owned_seq then owned_client = nil end
                return done(...)
            end
            break
        end
    end
    owned_client = c
    local ok, result = pcall(f, c, unpack(args, 1, n))
    if (not ok or result == false) and seq == owned_seq then owned_client = previous end
    return ok, result
end

local function pt(p)
    return { x = p.x, y = p.y, z = p.z or 0 }
end

local function num_or_nil(v)
    v = tonumber(v)
    if v and v == v then return v end
    return nil
end

---move_to: cb(success, reason) - reason "unreachable" | "server_timeout" |
---"max_stuck_exceeded" | "max_repath_exceeded" (doc). A walk replaced by a
---newer move_to, or stopped, gets NO callback (recorded on v0.24). A second
---move_to while walking re-plans without stopping (0.12 s, recorded).
local avoidance, revision, walk = {}, 0, nil
local events
local function avoidance_options()
    local now, areas = core.time(), {}
    for i = #avoidance, 1, -1 do
        local entry = avoidance[i]
        if entry.expires <= now then
            table.remove(avoidance, i)
            revision = revision + 1
        else
            areas[#areas + 1] = entry.area
        end
    end
    return #areas > 0 and { avoid_zones = areas } or nil
end

local function server_wait(c)
    return events and events.client == c and core.time() < events.resume_at
end

local function release_afk_tap()
    local afk = package.loaded["afk"]
    if afk then afk.reset() end
end

local walk_generation = 0

-- 3.16.0 (user 2026-12-13: "pathing to party members, or Enemy targets Mounted and Un-mounted
-- always use the closest path, allowing fence and obstacle jumping"; "Edit the using mount Axiom
-- navigation to use the API"). Walk options (docs walk-options: a given option beats the
-- player's AXIOM_NAV menu setting for that one walk):
--   roads = false        straight there, never the road detour
--   jump_fences = true   low fences / ore rocks jumped, and (v1.35+) jump shortcuts over rails
--                        and gaps, mounted or on foot
--   jump_heights = 10, drop_mode = "shortcut"   a drop off a ledge whenever it saves 3 yd and
--                        costs at most 10 % health (and leaves 10 %)
--   mount = true         only when `ride` (mount.want_ride): the walk stops at the first spot a
--                        mount can be ridden from (outdoors, 40 yd+), fires mount_here and rides
--                        on once mounted. Mounted, AXIOM plans for the mount by itself and stops
--                        2 yd before a door / low roof / no-mount area with dismount_needed.
--   mount_wait_ms        how long it waits at the get-on point (then walks on on foot)
S.WALK_OPTS = { roads = false, jump_fences = true, jump_heights = 10, drop_mode = "shortcut" }
S.MOUNT_WAIT_MS = 8000

--- The options of one walk: the shortest-path set, plus mount when `ride`.
function S.walk_options(ride, extra)
    local o = {}
    for k, v in pairs(S.WALK_OPTS) do o[k] = v end
    if ride then o.mount, o.mount_wait_ms = true, S.MOUNT_WAIT_MS end
    for k, v in pairs(extra or {}) do o[k] = v end
    return o
end

function S.move_to(c, p, cb, land_route, ride)
    if blocked() or server_wait(c) then return false end
    release_afk_tap()
    local opts = S.walk_options(ride, avoidance_options())
    if opts.avoid_zones then opts.no_direct = true end
    if land_route then opts.filter_water = 3 end
    local active = { c = c, target = pt(p), cb = cb, revision = revision, land = land_route }
    walk_generation = walk_generation + 1
    local generation = walk_generation
    local accept = reply_guard(c)
    walk = active
    local ok, sent = m(c, "move_to", active.target, function(success, reason, detail)
        if generation ~= walk_generation or not accept() or walk ~= active then return end
        walk = nil
        walk_done(cb, success, reason, detail)
    end, opts)
    if not ok or sent == false then
        if walk == active then walk = nil end
        return false
    end
    return true
end

---move_direct: a single waypoint, no pathfinding (doc v0.0.8). Used by the local
---approach A* (astar.lua) to walk one off-mesh leg toward an enemy the navmesh
---cannot reach, where move_to would snap the target back onto the mesh.
---cb(success, reason). False when the client has no move_direct.
function S.move_direct(c, p, cb)
    if blocked() then return false end
    release_afk_tap()
    walk = nil
    walk_generation = walk_generation + 1
    local generation = walk_generation
    local accept = reply_guard(c)
    local ok, result = m(c, "move_direct", pt(p), function(success, reason, detail)
        if generation ~= walk_generation or not accept() then return end
        walk_done(cb, success, reason, detail)
    end)
    return ok and result ~= false
end

---follow_path: precomputed waypoints in order; cb(success, reason) (doc).
function S.follow_path(c, points, cb)
    if blocked() then return false end
    release_afk_tap()
    walk = nil
    walk_generation = walk_generation + 1
    local generation = walk_generation
    local accept = reply_guard(c)
    local list = {}
    for i = 1, #points do list[i] = pt(points[i]) end
    local ok, result = m(c, "follow_path", list, function(success, reason, detail)
        if generation ~= walk_generation or not accept() then return end
        walk_done(cb, success, reason, detail)
    end)
    return ok and result ~= false
end

-- 3.11.0 NAVIGATION TAB (bmtravel.lua): one AXIOM travel_to trip to a battlemaster.
-- Docs (walk-commands, travel-anywhere): client:travel_to(place, done?, opts?), place
-- { x, y, z, map_id }, WoW Forever, since 1.35; ships, zeppelins, tram and lifts on
-- the way; done(ok, reason, detail), "cancelled" on stop / replacement; every land
-- walk takes move_to's options. client:get_travel() -> { phase, leg, legs, path,
-- eta_s } or nil (1.35). A trip may cross a loading screen, so its answer is NOT
-- held to the issuing map (reply_guard would drop it): only to this client, this
-- walk generation and a live (not quiet) adapter.
function S.version_at_least(major, minor)
    local a, b = S.version():match("^(%d+)%.?(%d*)")
    a, b = tonumber(a), tonumber(b) or 0
    if not a then return false end
    return a > major or (a == major and b >= minor)
end

---The client can take a travel_to trip (AXIOM 1.35+ and the command present).
function S.can_travel(c)
    if not c or not S.version_at_least(1, 35) then return false end
    local ok, f = pcall(function() return c.travel_to end)
    return ok and type(f) == "function"
end

function S.travel_to(c, place, cb, opts)
    if blocked() or server_wait(c) or not S.can_travel(c) then return false end
    release_afk_tap()
    walk = nil
    walk_generation = walk_generation + 1
    local generation = walk_generation
    local target = { x = place.x, y = place.y, z = place.z or 0, map_id = place.map_id }
    -- 3.16.0: a trip's land walks take move_to's options - the caller's (roads, side) win
    local o = S.walk_options(false)
    for k, v in pairs(opts or {}) do o[k] = v end
    opts = o
    local ok, result = m(c, "travel_to", target, function(success, reason, detail)
        if generation ~= walk_generation or not live() or S.client() ~= c then return end
        walk_done(cb, success, reason, detail)
    end, opts)
    return ok and result ~= false
end

---get_travel(): the trip under way { phase, leg, legs, eta_s } or nil.
function S.travel(c)
    local ok, v = m(c, "get_travel")
    if not ok or type(v) ~= "table" then return nil end
    return { phase = v.phase and tostring(v.phase) or nil, leg = num_or_nil(v.leg), legs = num_or_nil(v.legs),
        eta_s = num_or_nil(v.eta_s) }
end

---True while the last walk command sent through this adapter is ours and unfinished.
function S.owns_walk(c) return c ~= nil and owned_client == c end

---stop(): stops all movement (doc); no callback for the stopped walk (v0.24).
function S.stop(c)
    walk_generation = walk_generation + 1
    walk = nil
    local ok, result = m(c, "stop")
    return ok and result ~= false
end

-- 2.33.0 (from Zygor Questing movement/sentinel.lua): an avoidance zone and a soft re-plan
-- (the ray walk assistant, trace.lua, zones a wall ahead that the navmesh misses)
function S.add_zone(c, p, radius, soft_edge)
    if S.client() ~= c or type(radius) ~= "number" or radius <= 0 then return false end
    avoidance_options()
    if #avoidance >= (S.ZONE_LIMIT or 16) then return false end
    local area = pt(p)
    area.radius, area.cost = radius, 100
    if soft_edge then area.keep_away = true end
    avoidance[#avoidance + 1] = { area = area, expires = core.time() + 110 }
    revision = revision + 1
    return true
end

-- 2.67.0: every avoidance zone this product laid, dropped (client.obstacle:clear -
-- "present" on v0.24 in the MF API Dump, SENTINEL_API.md). Called at the end of a
-- match: the zones are battleground positions, and nothing else ever removed them,
-- so they stayed registered in Sentinel's obstacle service while the battleground's
-- world unloaded - and were still there in the next city / match.
function S.clear_zones()
    avoidance, revision = {}, revision + 1
    return true
end

function S.soft_replan(c)
    if not walk or walk.c ~= c or walk.revision == revision or S.recovering(c)
        or S.path_pending(c) or server_wait(c) then return false end
    local now = core.time()
    if now < (walk.next_replan or 0) then return false end
    walk.next_replan = now + 1
    return S.move_to(c, walk.target, walk.cb, walk.land)
end

---is_moving(): true only while the top-level state is navigating (doc).
function S.moving(c)
    local ok, v = m(c, "is_moving")
    return ok and v == true
end

---get_state(): "idle" | "navigating" | "arrived" | "failed" (doc), or nil.
function S.state(c)
    local ok, v = m(c, "get_state")
    return ok and type(v) == "string" and v or nil
end

---get_state_detail(): dotted ("navigating.awaiting_path", ...) or nil.
function S.full_state(c)
    local ok, v = m(c, "get_state_detail")
    return ok and type(v) == "string" and v or nil
end

---The walk is still waiting for (or re-requesting) its path.
--- 3.16.0: AXIOM is waiting at a get-on point (client:get_mount_here(), "only while waiting
--- to mount"): the table; false = the client answered "not waiting"; nil = it cannot say.
function S.mount_here(c)
    local ok, v = m(c, "get_mount_here")
    if not ok then return nil end
    return type(v) == "table" and v or false
end

--- 3.16.0: AXIOM is waiting at a get-off point (client:get_dismount_needed()): as S.mount_here.
function S.dismount_needed(c)
    local ok, v = m(c, "get_dismount_needed")
    if not ok then return nil end
    return type(v) == "table" and v or false
end

function S.path_pending(c)
    local f = S.full_state(c) or ""
    return f:find("awaiting_path", 1, true) ~= nil or f:find("repathing", 1, true) ~= nil
        or f:find("deferred", 1, true) ~= nil
        or f:find("deferred", 1, true) ~= nil
end

---Sentinel's own stuck recovery runs (navigating.recovering.*).
function S.recovering(c)
    if walk and walk.c == c and walk.repath_until and core.time() < walk.repath_until then return true end
    local f = S.full_state(c) or ""
    return f:find("recovering", 1, true) ~= nil
end

function S.server_up(c)
    if server_wait(c) then return false end
    local ok, v = m(c, "is_server_available")
    return ok and v == true
end

---get_route() -> vec3[] | nil, get_route_step() -> number (doc).
function S.current_path(c)
    local ok, v = m(c, "get_route")
    return (ok and type(v) == "table") and v or nil
end
function S.path_index(c)
    local ok, v = m(c, "get_route_step")
    return (ok and type(v) == "number") and v or nil
end

---The navmesh height at (x, y): cb(z or nil). v0.24 answers
---(true, { height = N }, nil) - a table, not a number (recorded).
---False when the query could not be sent (cb is not called then).
function S.height(c, p, cb)
    local accept = reply_guard(c)
    local done = false
    local ok = m(c, "get_height", pt(p), function(okh, data)
        if done or not accept() then return end
        done = true
        local z = nil
        if okh == true then
            if type(data) == "table" then z = tonumber(data.height) else z = tonumber(data) end
        end
        if z and (z ~= z or math.abs(z) >= 20000) then z = nil end
        pcall(cb, z)
    end)
    return ok == true
end

---Every navmesh floor at (x, y): cb(list of heights, nearest `p.z` first).
---v0.24 answers (true, { count, heights = { { height, flags }, ... } }, nil).
function S.floors(c, p, cb)
    if server_wait(c) then return false end
    local sent_client, z = c, p.z
    local accept = reply_guard(c)
    local ok, accepted = m(c, "check_spots", { pt(p) }, function(success, rows)
        if not accept() or S.client() ~= sent_client then return end
        local row = success == true and type(rows) == "table" and rows[1] or nil
        local floors, seen = {}, {}
        local function add(h)
            if type(h) == "number" and math.abs(h) < 20000 and not seen[h] then
                floors[#floors + 1], seen[h] = h, true
            end
        end
        if type(row) == "table" then
            add(row.floor)
            for _, field in ipairs({ "floors", "floors_cut_off" }) do
                for _, h in ipairs(type(row[field]) == "table" and row[field] or {}) do add(h) end
            end
        end
        table.sort(floors, function(a, b) return math.abs(a - z) < math.abs(b - z) end)
        pcall(cb, floors)
    end)
    return ok and accepted ~= false
end

---validate_destination: cb(reachable, reason, distance) (doc, recorded).
function S.validate(c, p, cb)
    if server_wait(c) then return false end
    local accept = reply_guard(c)
    local ok, accepted = m(c, "check_spots", { pt(p) }, function(success, rows, err)
        if not accept() then return end
        local row = success == true and type(rows) == "table" and rows[1] or nil
        if type(row) ~= "table" or row.gave_up then return pcall(cb, nil, err or "unknown") end
        pcall(cb, row.reachable == true, row.reachable ~= true and "unreachable" or nil, row.walk)
    end)
    return ok and accepted ~= false
end

---One path query, no movement (advanced: client.nav_client:find_path).
---v0.24 answers (true, { waypoints, distance, partial, computation_time_ms }, nil).
---cb(points or nil, ok, info): info.partial says the path stops short; on a
---refusal info.error is the server's text, when it gave one (used to tell "no
---navmesh for this map" from "no path to this point").
function S.walk_distance(c, a, b, done)
    if server_wait(c) then return false end
    local ok, accepted = m(c, "find_distance", pt(a), pt(b), done)
    return ok and accepted ~= false
end

function S.find_path(c, a, b, cb)
    if server_wait(c) then return false end
    local accept = reply_guard(c)
    local ok, accepted = m(c, "find_path", pt(a), pt(b), function(success, data)
        if not accept() then return end
        local points
        if success == true and type(data) == "table" and type(data.points) == "table" and #data.points >= 2 then
            points = {}
            for i, point in ipairs(data.points) do points[i] = pt(point) end
        end
        pcall(cb, points, success == true, data)
    end)
    return ok and accepted ~= false
end

-- Axiom passes (data, event_name) to the listener.
function S.on(c, name, fn, owner)
    local ok, id = m(c, "on", name, function(data, event_name)
        if live() and S.client() == c then return fn(data, event_name) end
    end, owner)
    if ok and id ~= false then return id end
end

function S.off(c, owner)
    return m(c, "off", owner) == true
end

function S.stop_event_watch()
    local entry = events
    events = nil
    if entry and entry.owner then S.off(entry.client, entry.owner) end
end

function S.watch_events(c)
    if events and events.client == c then return end
    S.stop_event_watch()
    if not c then return end
    local entry = {client = c, owner = {}, resume_at = 0}
    events = entry
    local function pause(seconds)
        entry.resume_at = math.max(entry.resume_at, core.time() + seconds)
    end
    local function repath(started)
        if walk and walk.c == c then walk.repath_until = started and core.time() + 4 or nil end
    end
    local callbacks = {
        repath_started = function() repath(true) end,
        repath_completed = function() repath(false) end,
        server_retry = function() pause(2) end,
        server_disconnected = function() pause(4) end,
        server_connected = function() entry.resume_at = 0 end,
        -- 3.16.0 MOUNTED TRAVEL (docs events / mounted-travel): AXIOM never mounts or dismounts.
        -- mount_here { at, index, why_not_before, ride, destination }: on foot at the get-on
        -- point; dismount_needed { at, why, first_misfit, get_off, destination }: mounted before
        -- a spot the mount cannot pass. mount.lua acts on them on the next update (no cast from
        -- inside AXIOM's callback).
        mount_here = function(d)
            local mt = package.loaded["mount"]
            if mt and type(mt.on_mount_here) == "function" then pcall(mt.on_mount_here, d) end
        end,
        dismount_needed = function(d)
            local mt = package.loaded["mount"]
            if mt and type(mt.on_dismount_needed) == "function" then pcall(mt.on_dismount_needed, d) end
        end,
    }
    for name, callback in pairs(callbacks) do
        local action = callback
        if not S.on(c, name, function(data)
            if events == entry and entry.owner then action(data) end
        end, entry.owner) then
            S.off(c, entry.owner)
            entry.owner = nil
            return
        end
    end
end

function S.note_route_result(c, success)
    local entry = events
    if not entry or entry.client ~= c then return end
    local now = core.time()
    if success then entry.failures = 0 return end
    entry.failures = entry.last_failure and now - entry.last_failure <= 60 and (entry.failures or 0) + 1 or 1
    entry.last_failure = now
    if entry.failures < 2 then return end
    local ok, data = m(c, "get_data_build")
    if not ok or type(data) ~= "table" then return end
    local build = string.format("map data %s, client %s, stale=%s, known=%s",
        tostring(data.data_build), tostring(data.client_build), tostring(data.stale), tostring(data.known))
    if entry.failures == 2 or entry.build ~= build then
        entry.build = build
        pcall(core.log_warning, "Automated Battlegrounds: repeated Axiom route failures. " .. build)
    end
end

-- ----------------------------------------------------------------------------
-- 2.23.0 (restedXP_questing 4.14.0 port, improvements 3 and 11 of the API-dump
-- review)
-- ----------------------------------------------------------------------------
-- FLEE (nav_client:flee, present on v0.24 - MF API Dump 2026-10-24; argument
-- order from the official page: flee(player_pos, threats, cb, opts)):
--   flee(player_pos, { threat_pos, ... }, cb(ok, { waypoints, ... }, err), { flee_distance })
-- The answer is expected in find_path's shape and checked live:
-- cb(points | nil, ok, info) - info.shape_bad = another shape (the caller
-- switches fleeing off), info.error = the library's error text.
function S.flee() return false end

-- LIVE STATUS for the window (declared in the Sentinel stub, shapes recorded
-- on v0.24 by the MF Start Dump):
--   get_progress()     { current_index, percent, total_waypoints, waypoints_remaining }
--   get_destination()  vec3 | nothing
-- Read on the update tick only (navsm.nav_status from main.lua refresh), never
-- on the render path.
local function num(v) v = tonumber(v) if v and v == v then return v end return nil end
function S.progress(c)
    local ok, v = m(c, "get_progress")
    if not ok or type(v) ~= "table" then return nil end
    -- 2.30.0 (restedXP audit 4.29.0 #22): percent is 0..1 (doc / stub) - shown as 0..100
    -- AXIOM names `percent` but not its scale (0..1 or 0..100), so it is not
    -- converted or shown. The share is counted from the waypoint numbers.
    local total, left = num(v.total_waypoints), num(v.waypoints_remaining)
    local share = nil
    if total and total > 0 and left then share = math.max(0, math.min(100, 100 * (total - left) / total)) end
    return { index = num(v.current_index), percent = share, percent_raw = num(v.percent),
        total = total, left = left }
end
function S.destination(c)
    local ok, v = m(c, "get_destination")
    if not ok or v == nil then return nil end
    local okx, x, y, z = pcall(function() return v.x, v.y, v.z end)
    if okx and type(x) == "number" and type(y) == "number" then return { x = x, y = y, z = tonumber(z) or 0 } end
    return nil
end


-- 2026-10-27 CHECK_PATH (advanced; user: "check_path (running-path validation)").
-- PRESENT on v0.24 - docs/SENTINEL_V024.md enumerates nav_client:check_path - but its
-- CALLBACK SHAPE IS NOT RECORDED there (only find_path's is), so this is deliberately
-- careful. The shape of every answer is handed back for the caller to log once, and
-- ONLY an unambiguous "this path is bad" (valid == false / blocked == true /
-- reachable == false) asks for a re-plan. A bare `false` is NOT treated as bad: on
-- this client that is also what a server error looks like, and a spurious re-plan is
-- worse than a late one. Anything else is "no opinion" and the walk is left alone.
-- CHECK_ERRORS failed calls, or a library without check_path, switch it off for the
-- session and it is never asked again.
S.CHECK_ERRORS = 3
local check_off, check_errs = false, 0

local function check_verdict(a, b)
    local d = (type(b) == "table" and b) or (type(a) == "table" and a) or nil
    if type(d) == "table" then
        if d.valid == false or d.blocked == true or d.reachable == false then return false, "table" end
        if d.valid == true or d.ok == true or d.reachable == true then return true, "table" end
        return nil, "table with no verdict field"
    end
    if a == true and b == nil then return true, "bare true" end
    return nil, "unreadable (" .. type(a) .. ", " .. type(b) .. ")"
end

---check_path: is the path the player is walking still good? cb(verdict, shape):
---verdict true (good) / false (re-plan) / nil (no opinion); shape = a short text
---for the log. Returns false when it could not be asked.
function S.check_path() return false end

---True once check_path has been switched off for this session.
function S.check_path_off() return true end

return S
