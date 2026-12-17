-- Axiom Navigation adapter for Polestar Questing.
-- https://docs.axiombot.net/axiom-nav/developers/reference
-- find_path requires AXIOM NAV 1.29 or later.

local S = {}
-- audit M2 (2026-11-28). AXIOM docs, completion code "banned": "Stop automatic movement
-- retries; questions may still work." Movement stays off for the client that answered
-- banned until that client is replaced (a reload of the plugin) or the user presses Start
-- again (S.clear_ban); queries (check_spots, find_path, has_line_of_sight) still run.
local banned_client = nil
local banned_message = "AXIOM NAV refused movement for this account (banned). Press Start to try again."

local function blocked()
    if banned_client == nil then return false end
    if S.client() ~= banned_client then banned_client = nil return false end
    return true
end

local function walk_done(cb, ok, reason, detail, c)
    local code = reason or (type(detail) == "table" and detail.code)
    if code == false then code = nil end
    if code == "banned" then
        if not blocked() then pcall(core.log_warning, banned_message) end
        banned_client = c or S.client()
    end
    if cb then pcall(cb, ok == true, code, detail) end
end

--- True while AXIOM's "banned" holds movement off (see above).
function S.banned() return blocked() end
--- Start pressed: the user asks for movement again.
function S.clear_ban() banned_client = nil end

-- ----------------------------------------------------------------------------
-- the library and the launcher's word on it
-- ----------------------------------------------------------------------------
--- The installed AXIOM NAV plugin table.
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
---environment, not in the real _G: read as a plain global.
function S.master_farmer()
    local mf = MASTER_FARMER
    return type(mf) == "table" and mf or nil
end

-- 0.1.61 (R5, API audit 2026-12-09): the minimum stays 1.29 (find_path: walks and plans), but trips (travel_to /
-- get_travel, 1.35), the mount handshake (get_mount_here) and sight walks (move_to_sight) are each used only when the client
-- has them. A client without one of them is named once per client, with the version it says it is, so "why does it walk to
-- the boat" has an answer in the console.
S.FEATURES = {
    { "travel_to", "trips by ship, zeppelin, tram and lift (AXIOM NAV 1.35+)" },
    { "get_mount_here", "mounting where AXIOM's route can be ridden from" },
    { "move_to_sight", "walking to a spot that sees the target" },
}
local features_said = setmetatable({}, { __mode = "k" })
function S.missing_features(c)
    local out = {}
    for i = 1, #S.FEATURES do
        local name = S.FEATURES[i][1]
        local ok, f = pcall(function() return c and c[name] end)
        if not ok or type(f) ~= "function" then out[#out + 1] = S.FEATURES[i][2] end
    end
    return out
end
local function report_features(c)
    if not c or features_said[c] then return end
    features_said[c] = true
    local miss = S.missing_features(c)
    if #miss == 0 then return end
    pcall(core.log_warning, "[Master Farmer - Polestar Questing] AXIOM NAV " .. (S.version() ~= "" and S.version() or "(version unknown)")
        .. " has no " .. table.concat(miss, "; no ") .. " - those are off until AXIOM NAV is updated.")
end

function S.unavailable()
    if blocked() then return banned_message end
    local c = S.client()
    if not c then return "Enable the AXIOM NAV plugin to use Polestar Questing travel" end
    if type(c.find_path) ~= "function" then return "Polestar Questing requires AXIOM NAV 1.29 or later" end
    report_features(c)
    if not S.server_up(c) then return "The AXIOM NAV route server is not answering" end
end

-- Replies from a replaced library or another world cannot affect this walk.
local reply_generation, motion_generation = 0, 0
-- 1.2.89: replies the guard dropped (a reply that never reaches the bot looks like "no reply"), and when the last plan reply came.
S.drops = { generation = 0, client = 0, world = 0 }
S.last_reply_t = nil
S.plan_sent = 0
S.plan_replied = 0
function S.invalidate() reply_generation = reply_generation + 1 end
-- `same_motion`: the reply belongs to the walk already under way (a documented repeat that sends nothing).
local function reply_guard(c, lifetime, movement, same_motion)
    local motion = motion_generation + ((movement and not same_motion) and 1 or 0)
    local sent_at = core.time()
    local issued_generation = reply_generation
    local map_ok, map = pcall(core.get_map_id)
    local instance_ok, instance = pcall(core.get_instance_id)
    local answered = false
    return function()
        if answered then return false end
        if movement and motion ~= motion_generation then return false end
        if lifetime and (core.time() < sent_at or core.time() - sent_at > lifetime) then return false end
        if issued_generation ~= reply_generation then S.drops.generation = S.drops.generation + 1 return false end
        if S.client() ~= c then S.drops.client = S.drops.client + 1 return false end
        local km, current_map = pcall(core.get_map_id)
        local ki, current_instance = pcall(core.get_instance_id)
        if (map_ok and (not km or current_map ~= map))
            or (instance_ok and (not ki or current_instance ~= instance)) then
            S.drops.world = S.drops.world + 1
            return false
        end
        answered = true
        return true
    end
end

-- AXIOM has one shared client and no walk id or owner (docs: a new walk command
-- from anyone replaces the walk under way). stop() is sent only while a walk this
-- adapter started has not reported done. That is not proof: if another plugin
-- replaced our walk without our callback running, a stop here would end theirs.
-- audit M1 (2026-11-28): AXIOM documents no immediate return for any command or
-- query ("do not branch on the immediate return"). A call counts as sent when it
-- ran without an error; what happened comes only from its done callback (or from
-- the walk never starting - movement/nav LOST_WALK). The value it returns is not read.
local query_paused_for            -- set below (query_paused); a server retry/disconnect pause also holds movement
local WALKS = { move_to = true, move_direct = true, follow_path = true, travel_to = true, swim_up = true, swim_down = true,
    leave_patch = true, move_to_sight = true }   -- 0.1.56; 0.1.61 move_to_sight (R2)
local owned, listener
local zoned_walk = nil          -- the last zoned move_to of ours (S.soft_replan re-routes it)

-- 0.1.32 (audit INT-01): a ticket proves only that WE asked. Before stop(), the walk under way must still be ours:
-- get_destination() ("vec3, or nil", AXIOM reference "Questions") is compared with the place our move_to / move_direct
-- asked for. Farther than FOREIGN_YD (room for AXIOM's own snapping) means another walker replaced ours: nothing of
-- ours is left to stop, so stop() is not sent. Trips and path walks keep the old rule (their destination field is
-- not documented per leg - docs/polestar_audit/UNVERIFIED_API_REQUIREMENTS.md U-05).
S.FOREIGN_YD = 8
local foreign_reported = false
local function dest_of(name, place)
    if name ~= "move_to" and name ~= "move_direct" then return nil end
    if type(place) ~= "table" and type(place) ~= "userdata" then return nil end
    local ok, x, y, z = pcall(function() return place.x, place.y, place.z end)
    if not ok or type(x) ~= "number" or type(y) ~= "number" then return nil end
    return { x = x, y = y, z = tonumber(z) or 0 }
end
local function replaced_by_other(c, ticket)
    local want = ticket and ticket.dest
    if not want then return false end
    local got, f = pcall(function() return c.get_destination end)
    if not got or type(f) ~= "function" then return false end
    local ok, d = pcall(f, c)
    if not ok or d == nil then return false end
    local rok, x, y, z = pcall(function() return d.x, d.y, d.z end)
    if not rok or type(x) ~= "number" or type(y) ~= "number" then return false end
    local dz = (tonumber(z) or want.z) - want.z
    return (x - want.x) ^ 2 + (y - want.y) ^ 2 + dz * dz > S.FOREIGN_YD * S.FOREIGN_YD
end

-- 0.1.32 (audit NAV-01, AGENTS.md section 5): check client:is_server_available() before every movement command; when it
-- answers false the command is not sent and the outage is reported once (again after the server came back and left).
local server_reported = false
local function server_refuses(c)
    local got, f = pcall(function() return c.is_server_available end)
    if not got or type(f) ~= "function" then return false end      -- a client without the getter: not ours to judge
    local ok, up = pcall(f, c)
    if ok and up == true and not query_paused_for(c) then
        server_reported = false
        return false
    end
    if not server_reported then
        server_reported = true
        pcall(core.log_warning, "[Master Farmer - Polestar Questing] AXIOM NAV route server is not available: movement waits for it.")
    end
    return true
end

local function m(c, name, ...)
    local got, f = pcall(function() return c and c[name] end)
    if not got or type(f) ~= "function" then return false end
    if name == "stop" then
        local previous = owned
        if not previous or previous.client ~= c then return true, true end
        if S.client() ~= c then return false end
        if not previous.done and replaced_by_other(c, previous) then
            owned = nil
            if not foreign_reported then
                foreign_reported = true
                pcall(core.log_warning, "[Master Farmer - Polestar Questing] the AXIOM walk under way is not ours any more: not stopping it.")
            end
            return true, true
        end
        previous.stopping = true
        local ok = pcall(f, c)
        previous.stopping = nil
        if ok and owned == previous then owned = nil end
        return ok
    end
    if not WALKS[name] then return pcall(f, c, ...) end
    if S.client() ~= c then return false end
    if server_refuses(c) then return false end
    S._fresh_req = nil                  -- a fresh-route request applies to the next walk command only
    local args, n = { ... }, select("#", ...)
    local ticket, previous = { client = c, dest = dest_of(name, (...)) }, owned
    -- 0.1.61 (R1): a move_to sent with { mount = true } (AXIOM mount handshake) - S.mount_walk / S.mount_here read it
    if name == "move_to" then
        local o = select(3, ...)
        ticket.mount = type(o) == "table" and o.mount == true
    end
    local previous_generation = motion_generation
    motion_generation = motion_generation + 1
    for i = 1, n do
        local done = args[i]
        if type(done) == "function" then
            args[i] = function(...)
                ticket.done = true
                if owned == ticket then owned = nil end
                if not ticket.stopping and not ticket.refused then return done(...) end
            end
            break
        end
    end
    owned = ticket
    local ok = pcall(f, c, unpack(args, 1, n))
    if not ok then
        -- the call raised an error: it was never sent
        ticket.refused = true
        if owned == ticket then
            owned = previous and not previous.done and previous or nil
            motion_generation = previous_generation
        end
    end
    return ok, ticket                   -- 0.1.33 (audit NAV-03): the caller records ITS ticket, not whatever owned is now
end

function S.stop_listening()
    local previous = listener
    listener = nil
    if previous then m(previous.client, "off", previous.owner) end
end

-- 0.1.34 (audit NAV-02): a failed registration is retried after LISTEN_RETRY_S (was: never,
-- because `listener` already pointed at the failed entry); reported once.
S.LISTEN_RETRY_S = 5
local listen_retry_at, listen_reported = 0, false
function S.poll_events(c)
    if listener and listener.client == c then return end
    S.stop_listening()
    if not c then return end
    local now_t = core.time()
    if now_t < listen_retry_at then return end
    local entry = {client = c, owner = {}, pause_until = 0}
    local function register(name, action)
        local ok, id = m(c, "on", name, function()
            if listener == entry and S.client() == c then action() end
        end, entry.owner)
        return ok and id ~= nil and id ~= false
    end
    local function pause(seconds)
        entry.pause_until = math.max(entry.pause_until, core.time() + seconds)
    end
    local function motion(enabled)
        if owned and owned.client == c then
            owned.repath_until = enabled and (core.time() + 4) or nil
        end
    end
    if not (register("repath_started", function() motion(true) end)
        and register("repath_completed", function() motion(false) end)
        and register("server_retry", function() pause(2) end)
        and register("server_disconnected", function() pause(4) end)
        and register("server_connected", function() entry.pause_until = 0 end)) then
        m(c, "off", entry.owner)
        listen_retry_at = now_t + S.LISTEN_RETRY_S
        if not listen_reported then
            listen_reported = true
            pcall(core.log_warning, "[Master Farmer - Polestar Questing] AXIOM NAV event listeners could not be registered: retrying every "
                .. S.LISTEN_RETRY_S .. " s.")
        end
        return
    end
    listener = entry
    listen_retry_at = 0
end
function S._reset_listen() listen_retry_at, listen_reported = 0, false end

local function query_paused(c)
    return listener and listener.client == c and core.time() < listener.pause_until
end
query_paused_for = query_paused

local function pt(p)
    return { x = p.x, y = p.y, z = p.z }
end

local function copy_points(points)
    local out = {}
    for i = 1, #points do out[i] = pt(points[i]) end
    return out
end

-- NO AXIOM EQUIVALENT (audit L4, 2026-11-28). movement/nav still has branches written for
-- the old navigator: avoidance zones, soft re-plans, kite / flee routes, path checks,
-- corridor widths, failure counters. AXIOM has no such call, so these answer
-- "nothing" (false / nil / 0) and those branches never act: recover_request, path_info,
-- corridor_widths, kite, flee, route_progress, failures, CHECK_POINTS, check_path,
-- check_path_off. Avoidance zones are AXIOM's avoid_zones walk option (below).
-- Walk settings come from the installed Axiom plugin.
function S.request_blocked(c)
    if S.client() ~= c then return "AXIOM NAV client changed" end
end
function S.recover_request() return false end
function S.path_info() return nil end
function S.corridor_widths() return nil end

-- 2026-11-29 AVOIDANCE ZONES. The old navigator's obstacle:add_zone is gone (1.2.58 switched
-- zones off), but AXIOM documents the walk option `avoid_zones` = { { x, y, z, radius, cost }, ... },
-- cost 1..1000 per yard inside (docs walk-options). The product keeps its own short list and
-- sends it with every move_to that asks for it (S.move_to `zoned`). find_path / follow_path
-- document no such option, so a zone never changes a planned or a followed route.
S.ZONE_LIMIT, S.ZONE_TTL, S.ZONE_COST, S.ZONE_MAX_R = 8, 110, 100, 60
local avoidance, revision = {}, 0
local function live_zones()
    local now, areas = core.time(), {}
    for i = #avoidance, 1, -1 do
        if avoidance[i].expires <= now then
            table.remove(avoidance, i)
            revision = revision + 1
        end
    end
    for i = 1, #avoidance do areas[i] = avoidance[i].area end
    return areas
end

-- 0.1.47: avoidance.lua adds its own zones (flagged enemy players, enemy / hostile towns) through this function.
local extra_zones = nil
function S.set_extra_zones(fn) extra_zones = type(fn) == "function" and fn or nil end
--- The avoidance set changed: our running zoned walk is due a re-route (S.soft_replan).
function S.bump_zones() revision = revision + 1 end

--- The walk options with the live zones added (a copy; `options` is not changed).
function S.zone_options(options)
    local areas = live_zones()
    local extra = nil
    if extra_zones then
        local ok, v = pcall(extra_zones)
        if ok and type(v) == "table" and #v > 0 then extra = v end
    end
    if #areas == 0 and not extra then return options end
    local out = {}
    if type(options) == "table" then for k, v in pairs(options) do out[k] = v end end
    local list = {}
    for i = 1, #areas do
        local a = areas[i]
        list[i] = { x = a.x, y = a.y, z = a.z, radius = a.radius, cost = a.cost }
    end
    for i = 1, #(extra or {}) do
        local a = extra[i]
        if type(a) == "table" and type(a.x) == "number" and type(a.y) == "number" and type(a.radius) == "number" then
            list[#list + 1] = { x = a.x, y = a.y, z = tonumber(a.z) or 0, radius = a.radius,
                cost = math.max(1, math.min(1000, tonumber(a.cost) or S.ZONE_COST)), keep_away = a.keep_away == true or nil }
        end
    end
    out.avoid_zones = list
    return out
end

function S.add_zone(c, p, radius)
    if S.client() ~= c or type(p) ~= "table" or type(radius) ~= "number" or radius <= 0 then return false end
    if type(p.x) ~= "number" or type(p.y) ~= "number" then return false end
    live_zones()
    if #avoidance >= S.ZONE_LIMIT then return false end
    local area = { x = p.x, y = p.y, z = tonumber(p.z) or 0, radius = math.min(radius, S.ZONE_MAX_R), cost = S.ZONE_COST }
    avoidance[#avoidance + 1] = { area = area, expires = core.time() + S.ZONE_TTL }
    revision = revision + 1
    return true
end

function S.clear_zones()
    avoidance, revision = {}, revision + 1
    return true
end

function S.zone_count()
    return #live_zones()
end


function S.owns(c)
    return owned ~= nil and owned.client == c
end

function S.water(c)
    local ok, water = m(c, "get_water")
    if ok and type(water) == "table" then return water end
end

--- Surface (no `opts.z`) or rise to `opts.z`. AXIOM docs: swim_up(done?, opts?), opts z / timeout_ms;
--- ends ok "surfaced" / "reached", not ok "blocked" / "timeout" / "not_swimming" / "cancelled".
function S.swim_up(c, cb, opts)
    if blocked() or S.client() ~= c then return false end
    zoned_walk = nil
    local accept = reply_guard(c, nil, true)
    local sent_opts = { timeout_ms = 20000 }
    if type(opts) == "table" then
        for k, v in pairs(opts) do sent_opts[k] = v end
    end
    local ok = m(c, "swim_up", function(success, reason, detail)
        if accept() then walk_done(cb, success, reason, detail, c) end
    end, sent_opts)
    return ok == true
end

--- Descend to height `z` (nil: the floor). AXIOM docs: swim_down(z?, done?, opts?); ends ok
--- "reached" / "floor", not ok "timeout" / "not_swimming" / "left_water" / "cancelled".
--- The docs list no opts for it, so none are sent.
function S.swim_down(c, z, cb)
    if blocked() or S.client() ~= c then return false end
    zoned_walk = nil
    local accept = reply_guard(c, nil, true)
    local ok = m(c, "swim_down", z, function(success, reason, detail)
        if accept() then walk_done(cb, success, reason, detail, c) end
    end)
    return ok == true
end


-- 2026-12-06 REPEATED move_to. AXIOM docs (walk commands, move_to): "The same place (less than
-- 1.5 yd off) with the same options is ignored." An ignored call installs no callback, so the
-- running walk still ends through the callback it was started with. The adapter used to treat
-- every call as a new walk: the old callback's reply was dropped as stale and the new one never
-- came, so the walk's end was lost. A repeat is now kept on the running walk: nothing is sent
-- and the running walk's end is handed to the latest callback ("The callback is the latest
-- move_to's").
S.REPEAT_YD = 1.5
local last_move = nil           -- { c, p, sig, ticket, holder } of our last sent move_to

local function options_signature(o)
    local t = type(o)
    if t ~= "table" then return t .. ":" .. tostring(o) end
    local keys = {}
    for k in pairs(o) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for i = 1, #keys do parts[i] = tostring(keys[i]) .. "=" .. options_signature(o[keys[i]]) end
    return "{" .. table.concat(parts, ",") .. "}"
end
S._options_signature = options_signature

local function repeat_of(c, place, sig)
    local lm = last_move
    if not lm or lm.c ~= c or S.client() ~= c or not owned or owned ~= lm.ticket or owned.done then return nil end
    if lm.sig ~= sig then return nil end
    local dz = (tonumber(place.z) or 0) - (tonumber(lm.p.z) or 0)
    if (place.x - lm.p.x) ^ 2 + (place.y - lm.p.y) ^ 2 + dz * dz >= S.REPEAT_YD * S.REPEAT_YD then return nil end
    if not S.moving(c) then return nil end
    return lm
end

-- 2026-12-06 FRESH ROUTE. A stuck re-plan (movement/nav replan_fresh) asks the same goal again to get a new route,
-- but AXIOM ignores a same-place, same-options move_to while walking, so that re-plan never did anything. The next
-- move_to after S.fresh_next(c) (within FRESH_S s) that would be such a repeat first ends OUR pending walk with stop()
-- (allowed: a still-pending command this product issued) and then sends the goal: with no walk running it is a new walk.
S.FRESH_S = 2.0
S._fresh_req = nil
function S.fresh_next(c) S._fresh_req = { c = c, t = core.time() } end

--- `zoned`: send the live avoidance zones with this walk (and re-route it when a zone is added).
function S.move_to(c, p, cb, options, zoned)
    if blocked() then return false end
    do local fr = package.loaded["actlog"] if fr then fr.note("axiom_move_to") end end
    local place = pt(p)
    if type(place.x) ~= "number" or type(place.y) ~= "number" then return false end
    local fresh = S._fresh_req
    S._fresh_req = nil
    fresh = fresh ~= nil and fresh.c == c and core.time() - fresh.t <= S.FRESH_S
    local sent_options = zoned and S.zone_options(options) or options
    local sig = options_signature(sent_options)
    local again = repeat_of(c, place, sig)
    if again and fresh then
        if not S.stop(c) then return false end           -- ends our walk (its callback is not called: it was replaced)
        S.fresh_restarts = (S.fresh_restarts or 0) + 1
        again = nil
    end
    local accept = reply_guard(c, nil, true, again ~= nil)
    local record = zoned and { c = c, p = place, cb = cb, options = options, revision = revision } or nil
    local function on_done(success, reason, extra)
        if not accept() then return end
        if zoned_walk == record then zoned_walk = nil end
        walk_done(cb, success, reason, extra, c)
    end
    if again then
        again.holder.fn = on_done
        zoned_walk = record
        return true
    end
    local holder = { fn = on_done }
    local ok, ticket = m(c, "move_to", place, function(...) return holder.fn(...) end, sent_options)
    -- 0.1.33 (audit NAV-03): an inline done() may already have ended this walk and started another inside m(); only a
    -- ticket that is still the running one is recorded (the old code paired our place with the NEXT walk's ticket).
    if ok and type(ticket) == "table" and owned == ticket and not ticket.done then
        zoned_walk = record
        last_move = { c = c, p = place, sig = sig, ticket = ticket, holder = holder }
    end
    return ok == true
end

--- Our running walk is a zoned move_to (the zones shape its route).
function S.zoned_running(c)
    return zoned_walk ~= nil and zoned_walk.c == c and S.owns(c) and S.client() == c
end

--- A zone was added or ran out since our running zoned move_to was sent: the same place is
--- asked again with the new zones (docs: a new move_to while walking takes over without a stop).
function S.soft_replan(c)
    live_zones()
    local w = zoned_walk
    if not w or w.c ~= c or w.revision == revision or not S.owns(c) or S.client() ~= c then return false end
    return S.move_to(c, w.p, w.cb, w.options, true)
end

-- 2026-12-06 SHORT STEPS ONLY. AXIOM docs (walk commands, move_direct): "A straight line, no route, no checks. For the
-- last yard or two, when you know the line is clear." Callers aim at DIRECT_STEP_YD or less (movement/nav step_into
-- walks a longer way with move_to first; movement/astar cuts its legs; gathering steps toward its stand spot); a target
-- more than DIRECT_LIMIT_YD from the character (the step plus a leg's arrival slack) is refused here. `opts.transport`
-- (movement/boat, movement/elevator: the deck / platform is off the walking map) is the one exception - those helpers
-- run only when AXIOM's travel_to, which rides ships and lifts itself, cannot be used.
S.DIRECT_STEP_YD, S.DIRECT_LIMIT_YD = 2.0, 3.5
S.direct_refused = 0

local function here()
    local R = package.loaded["movement/core"]
    if type(R) == "table" and type(R.here) == "function" then
        local ok, x, y, z = pcall(R.here)
        if ok and type(x) == "number" then return x, y, tonumber(z) or 0 end
    end
    local ok, x, y, z = pcall(function()
        local p = core.object_manager.get_local_player():get_position()
        return p.x, p.y, p.z
    end)
    if ok and type(x) == "number" then return x, y, tonumber(z) or 0 end
    return nil
end
S._here = here

--- Distance (3D) from the character to `p`, nil when the character's position is unknown.
function S.direct_distance(p)
    local x, y, z = here()
    if not x or type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return nil end
    local dz = (tonumber(p.z) or z) - z
    return math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2 + dz * dz)
end

-- Short, clear final approach (a portal, a door, an off-map spot a step away).
function S.move_direct(c, p, cb, opts)
    if blocked() then return false end
    local water = S.water(c)
    local character = core and core.character
    local swimming_ok, swimming = pcall(character and character.is_swimming)
    if (water and water.submerged) or (swimming_ok and swimming) then return false end
    if not (type(opts) == "table" and opts.transport == true) then
        local d = S.direct_distance(p)
        if not d or d > S.DIRECT_LIMIT_YD then
            S.direct_refused = S.direct_refused + 1
            return false
        end
    end
    do local fr = package.loaded["actlog"] if fr then fr.note("axiom_move_direct") end end
    zoned_walk = nil
    local accept = reply_guard(c, nil, true)
    local ok = m(c, "move_direct", pt(p), function(success, reason, detail)
        if not accept() then return end
        walk_done(cb, success, reason, detail, c)
    end)
    return ok == true
end

--- 0.1.56 leave_patch (docs Walk commands: "For a character that fell onto a ledge or into a crevice where no walk
--- leads anywhere. It walks straight to the nearest floor it can reach, lower first. Then ask for your route again."):
--- client:leave_patch(place?, done?), done(ok, reason, { spot, why }); failures not_on_a_patch,
--- no_floor_off_the_patch, legs_used, replaced.
function S.leave_patch(c, p, cb)
    if blocked() then return false end
    do local fr = package.loaded["actlog"] if fr then fr.note("axiom_leave_patch") end end
    zoned_walk = nil
    local accept = reply_guard(c, nil, true)
    local ok = m(c, "leave_patch", p and pt(p) or nil, function(success, reason, info)
        if not accept() then return end
        walk_done(cb, success, reason, info, c)
    end)
    return ok == true
end

---follow_path: precomputed waypoints in order; cb(success, reason) (doc).
function S.follow_path(c, points, cb, options)
    if blocked() then return false end
    do local fr = package.loaded["actlog"] if fr then fr.note("axiom_follow_path") end end 
    zoned_walk = nil
    local accept = reply_guard(c, nil, true)
    local list = {}
    for i = 1, #points do list[i] = pt(points[i]) end
    local ok = m(c, "follow_path", list, function(success, reason, detail)
        if not accept() then return end
        walk_done(cb, success, reason, detail, c)
    end, options)
    return ok == true
end

-- Invalidate outstanding replies before stopping the shared walker.
-- Travel replies may arrive on a different map. The trip itself and the
-- issuing client identify its reply across loading screens.
local trip, trip_result

local function same_trip(a, b)
    if not a or not b or a.map_id ~= b.map_id then return false end
    return math.abs((tonumber(a.z) or 0) - (tonumber(b.z) or 0)) < 3
        and (a.x - b.x)^2 + (a.y - b.y)^2 < 9
end

function S.travel_status(c)
    local ok, status = m(c, "get_travel")
    if ok and type(status) == "table" then return status end
end

function S.travel_active()
    if trip and S.client() ~= trip.client then trip = nil end
    return trip ~= nil
end

--- 0.1.89: the place the running trip was asked for ({ x, y, z, map_id }), or nil.
function S.trip_asked()
    if S.travel_active() then return trip.asked end
    return nil
end

--- audit L1 (2026-11-28): travel_to and get_travel are documented since AXIOM NAV 1.35
--- (WoW Forever). VERSION is compared by its number parts; an unknown version is "no".
function S.version_at_least(want)
    local have = S.version()
    if not have:match("^%d+[%.%d]*$") then return false end
    local a, b = {}, {}
    for n in have:gmatch("%d+") do a[#a + 1] = tonumber(n) end
    for n in tostring(want):gmatch("%d+") do b[#b + 1] = tonumber(n) end
    for i = 1, math.max(#a, #b) do
        local x, y = a[i] or 0, b[i] or 0
        if x ~= y then return x > y end
    end
    return true
end
S.TRAVEL_SINCE = "1.35"
local travel_warned = false

--- AXIOM can take trips here (travel_to, 1.35+), whatever the last trip did. It rides ships, zeppelins, the tram
--- and lifts itself; movement/boat and movement/elevator are for clients where this is false.
function S.travel_supported(c)
    if blocked() or not c or S.client() ~= c then return false end
    local ok, command = pcall(function() return c.travel_to end)
    return ok and type(command) == "function" and S.version_at_least(S.TRAVEL_SINCE)
end

function S.travel_ready(c, place)
    if blocked() or not c or S.client() ~= c then return false end
    local ok, command = pcall(function() return c.travel_to end)
    if not ok or type(command) ~= "function" then return false end
    if not S.version_at_least(S.TRAVEL_SINCE) then
        if not travel_warned then
            travel_warned = true
            pcall(core.log_warning, "Cross-map travel needs AXIOM NAV " .. S.TRAVEL_SINCE .. " or newer (installed: "
                .. (S.version() ~= "" and S.version() or "unknown") .. ")")
        end
        return false
    end
    return not trip_result or not same_trip(trip_result.asked, place) or core.time() >= trip_result.until_t
end

-- 2026-12-06 TRAVEL HEIGHT. AXIOM documents z = 0 as "no height" for its questions only (check_spots, get_height,
-- find_distance); a walk arrives "within 5 yd, height included", measured from the ground over a place that lies under
-- it. A trip sent with z = 0 (the Deeprun Tram, a goal on another continent with no guide height) could only arrive
-- where the ground is above 0. A destination with no height now gets the floor AXIOM reports there (check_spots
-- z = 0, the reachable `floor`): before the trip when it is on the player's map (the trip waits up to
-- TRAVEL_Z_WAIT s for the answer, then goes at z = 0), otherwise once the trip has reached that map and is walking
-- (S.travel_tick) - travel_to is then sent again with the height ("calling travel_to again resumes from wherever the
-- character is"). Repeats and the recent-trip guard compare the place as it was ASKED.
S.TRAVEL_Z_WAIT = 8
local function z_known(z)
    z = tonumber(z)
    return z ~= nil and z == z and z ~= 0
end
local function current_map()
    local ok, map = pcall(core.get_map_id)
    if ok then return map end
    return nil
end

local function send_trip(c, request)
    local destination = request.place
    local ok = m(c, "travel_to", { x = destination.x, y = destination.y, z = destination.z, map_id = destination.map_id },
        function(success, reason, detail)
            if trip ~= request or S.client() ~= c then return end
            trip = nil
            trip_result = { asked = request.asked, until_t = core.time() + (success == true and 30 or 60) }
            local latest = request.done
            walk_done(function(ok, code, info)
                if latest then latest(ok, code, info) end
                pcall(core.log, "Axiom trip ended: " .. tostring(code) ..
                    (type(info) == "table" and info.detail and (" (" .. tostring(info.detail) .. ")") or ""))
            end, success, reason, detail, c)
        end, { avoid_mobs = true, filter_water = 4 })
    if not ok then
        if trip == request then trip = nil end
        return false
    end
    request.sent = true
    S.invalidate()
    return true
end

--- The trip's destination height from AXIOM's floor there; `then_send`: the trip waits for it.
local function ask_height(c, request, then_send)
    request.asking = core.time()
    local asked = S.ground(c, request.place, function(floor)
        if trip ~= request or not request.asking then return end
        request.asking = nil
        request.z_unknown = nil                          -- asked once per trip
        if then_send then
            if floor then request.place.z = floor end
            send_trip(c, request)
        elseif floor and math.abs(floor - (tonumber(request.place.z) or 0)) >= 3 then
            -- the same trip with its real height. A travel_to "within 3 yd" of the running one only keeps it (the docs do
            -- not say whether height counts), so our trip is stopped first; a new travel_to resumes from where the
            -- character is. The stopped trip's reply is dropped (trip ~= request).
            local again = { client = c, asked = request.asked, done = request.done, z_unknown = nil,
                place = { x = request.place.x, y = request.place.y, z = floor, map_id = request.place.map_id } }
            if not S.stop(c) then return end
            trip = again
            S.travel_z_fixes = (S.travel_z_fixes or 0) + 1
            send_trip(c, again)
        end
    end)
    if not asked then request.asking = nil end
    return asked
end

-- 2026-12-06: AXIOM docs (travel_to): "The same place asked again during a trip (within 3 yd)
-- keeps the trip going; only the new done is called at its end." The repeat sends nothing, and
-- the trip's end now goes to the latest `done` (it went to the first one).
function S.travel_to(c, place, done)
    if S.travel_active() then
        if same_trip(trip.asked, place) ~= true or trip.client ~= c then return false end
        trip.done = done
        return true
    end
    if not S.travel_ready(c, place) then return false end
    local asked = pt(place)
    asked.map_id = place.map_id
    local destination = { x = asked.x, y = asked.y, z = tonumber(asked.z) or 0, map_id = asked.map_id }
    local request = { client = c, asked = asked, place = destination, done = done, z_unknown = not z_known(asked.z) }
    trip = request
    zoned_walk = nil
    if request.z_unknown and destination.map_id ~= nil and destination.map_id == current_map() then
        if ask_height(c, request, true) then return trip == request end
        request.z_unknown = nil
    end
    return send_trip(c, request)
end

--- Each update while a trip of ours runs: the height wait before the trip, and the height
--- fix once the trip walks on its destination map.
-- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, N5): a trip AXIOM ended without calling done (its own UI stop, a stop by
-- another script) stayed "ours" for good - every walk was refused (nav_holds start_blocked) and movement.pulse returned
-- early. get_travel() answers nil when no trip runs (AXIOM reference, 1.35): nil for TRAVEL_LOST s after the trip was
-- sent ends it here, as a failed trip ("lost").
S.TRAVEL_LOST = 5
function S.travel_tick(c)
    local request = trip
    if not request or request.client ~= c or S.client() ~= c then return end
    local now = core.time()
    local has_status = pcall(function() return type(c.get_travel) == "function" end) and type(c.get_travel) == "function"
    if request.sent and has_status then
        request.sent_t = request.sent_t or now
        if S.travel_status(c) == nil then
            request.none_t = request.none_t or now
            if now - request.sent_t >= S.TRAVEL_LOST and now - request.none_t >= S.TRAVEL_LOST then
                trip = nil
                trip_result = { asked = request.asked, until_t = now + 60 }
                pcall(core.log, "Axiom trip ended without a reply (get_travel shows none) - cleared")
                local latest = request.done
                if latest then pcall(latest, false, "lost", nil) end
                return
            end
        else
            request.none_t = nil
        end
    end
    if request.asking and now - request.asking > S.TRAVEL_Z_WAIT then
        request.asking = nil
        if not request.sent then
            request.z_unknown = nil
            send_trip(c, request)
        end
        return
    end
    if not request.sent or not request.z_unknown or request.asking then return end
    if current_map() ~= request.place.map_id then return end
    local status = S.travel_status(c)
    if not status or status.phase ~= "walk" then return end
    if not ask_height(c, request, false) then return end
end

function S.stop(c)
    local stopped_trip = trip and trip.client == c and trip or nil
    if stopped_trip then trip = nil end
    do local fr = package.loaded["actlog"] if fr then fr.note("axiom_stop") end end 
    local ok = m(c, "stop")
    if ok then
        zoned_walk = nil
        S.invalidate()
        return true
    end
    if stopped_trip and S.client() == c and S.owns(c) then trip = stopped_trip end
    return false
end

---is_moving(): true only while the top-level state is navigating (doc).
function S.moving(c)
    local ok, v = m(c, "is_moving")
    return ok and v == true
end

---0.1.32 (audit INT-02): "moving", "still" or "unknown" (no client answer, an error, or a non-boolean answer).
function S.motion(c)
    if not c then return "unknown" end
    local ok, v = m(c, "is_moving")
    if ok and v == true then return "moving" end
    if ok and v == false then return "still" end
    return "unknown"
end

---0.1.32 (audit INT-02, MOVEMENT_OWNERSHIP "if uncertain, defer"): false only when AXIOM says it is not moving. When
---AXIOM cannot answer, the player's own unit:is_moving() decides, and an unreadable player counts as moving.
function S.maybe_moving(c)
    local state = S.motion(c)
    if state ~= "unknown" then return state == "moving" end
    local okp, me = pcall(function() return core.object_manager.get_local_player() end)
    if not okp or not me then return true end
    local okm, mv = pcall(function() return me:is_moving() end)
    if okm and mv == false then return false end
    return true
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
function S.path_pending(c)
    local f = S.full_state(c) or ""
    return f:find("awaiting_path", 1, true) ~= nil or f:find("repathing", 1, true) ~= nil
        or f:find("deferred", 1, true) ~= nil
end

---Axiom's own stuck recovery runs (navigating.recovering.*, doc).
function S.recovering(c)
    if owned and owned.client == c and owned.repath_until and core.time() < owned.repath_until then return true end
    local f = S.full_state(c) or ""
    return f:find("recovering", 1, true) ~= nil
end

function S.server_up(c)
    if query_paused(c) then return false end
    local ok, v = m(c, "is_server_available")
    return ok and v == true
end

---get_route() -> vec3[] | nil, get_route_step() -> number (doc).
function S.current_path(c)
    local ok, v = m(c, "get_route")
    return (ok and type(v) == "table") and copy_points(v) or nil
end
function S.path_index(c)
    local ok, v = m(c, "get_route_step")
    return (ok and type(v) == "number") and v or nil
end

local function spot(c, p, cb)
    if query_paused(c) then return false end
    local accept = reply_guard(c, 10)
    local ok = m(c, "check_spots", { pt(p) }, function(success, results, err)
        if not accept() then return end
        local row = success == true and type(results) == "table" and results[1] or nil
        cb(type(row) == "table" and row or nil, err)
    end)
    return ok == true
end

--- The reachable ground height AXIOM reports at (x, y) (its `floor`; the nearest of `floors` when
--- none is reachable), asked with z = 0 when the height is unknown. cb(height | nil). True when asked.
function S.ground(c, p, cb)
    return spot(c, { x = p.x, y = p.y, z = tonumber(p.z) or 0 }, function(row)
        local h = nil
        if row and type(row.floor) == "number" and math.abs(row.floor) < 20000 then h = row.floor end
        if not h and row and type(row.floors) == "table" then
            for _, f in ipairs(row.floors) do
                if type(f) == "number" and math.abs(f) < 20000 then h = f break end
            end
        end
        cb(h)
    end)
end

-- 2026-12-06: a place with no height is asked with z = 0 (AXIOM docs, questions: "No height?
-- Send z = 0. The answer's floor is the ground there"); a nil z failed the sort below.
function S.floors(c, p, cb)
    local reference_z = tonumber(p.z) or 0
    return spot(c, { x = p.x, y = p.y, z = reference_z }, function(row)
        local out, seen = {}, {}
        local function add(z)
            if type(z) == "number" and math.abs(z) < 20000 and not seen[z] then
                out[#out + 1], seen[z] = z, true
            end
        end
        if row then
            add(row.floor)
            for _, floor in ipairs(type(row.floors) == "table" and row.floors or {}) do add(floor) end
            for _, floor in ipairs(type(row.floors_cut_off) == "table" and row.floors_cut_off or {}) do add(floor) end
        end
        table.sort(out, function(a, b) return math.abs(a - reference_z) < math.abs(b - reference_z) end)
        cb(out)
    end)
end

function S.check_gather_spots(c, points, rings, origin, done)
    if query_paused(c) then return false end
    local ok = m(c, "check_spots", points, done, {rings = rings, from = origin})
    return ok == true
end

function S.diagnostic()
    local api = _G.AXIOM_NAV
    if api and type(api.report_state) == "function" then
        local ok, data = pcall(api.report_state)
        if ok and type(data) == "table" then
            return tostring(data.state) .. " / " .. tostring(data.doing)
        end
    end
end

function S.validate(c, p, cb)
    return spot(c, p, function(row, err)
        if not row or row.gave_up then return cb(nil, err or "unknown") end
        cb(row.reachable == true, row.reachable ~= true and "unreachable" or nil, row.walk)
    end)
end

--- `a` nil: from where the character stands (AXIOM docs: "Pass nil explicitly for current start").
function S.find_path(c, a, b, cb, opts)
    if type(b) ~= "table" or type(cb) ~= "function" then return false end
    -- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, N8; AGENTS 5: is_server_available before route requests): a retarget during
    -- a walk skips nav_holds' start_blocked, so the query checks the server itself (server_up includes the listener pause)
    if not S.server_up(c) then return false end
    local fr = package.loaded["actlog"]
    if fr then fr.note("axiom_find_path") end
    local accept = reply_guard(c, 35)
    local from = nil
    if a ~= nil then from = pt(a) end
    local ok = m(c, "find_path", from, pt(b), function(success, data, err)
        if not accept() then return end
        local points = success == true and type(data) == "table" and data.points or nil
        if type(points) ~= "table" or #points < 2 then return cb(nil, false, nil, err) end
        cb(copy_points(points), true, data)
    end, opts)
    return ok == true
end

--- 0.1.38: the walking yards from `a` to `b`, without the route (AXIOM reference: client:find_distance(from, to, done,
--- opts?) -> done(ok, { distance, reached, cut, stop, left, ... }); "Travel choices" example: reached = distance, cut =
--- distance + left, neither = no way on foot). cb(yd | nil, how) with how "reached" / "cut" / "none" / "failed".
--- A query: nothing moves. Not sent while the route server is down; false when it was not sent.
function S.find_distance(c, a, b, cb, opts)
    if type(a) ~= "table" or type(b) ~= "table" or type(cb) ~= "function" then return false end
    if not S.server_up(c) then return false end
    local fr = package.loaded["actlog"]
    if fr then fr.note("axiom_find_distance") end
    local accept = reply_guard(c, 30)
    local ok = m(c, "find_distance", pt(a), pt(b), function(success, d)
        if not accept() then return end
        if success ~= true or type(d) ~= "table" then return cb(nil, "failed") end
        local dist = tonumber(d.distance)
        if d.reached == true and dist then return cb(dist, "reached") end
        if d.cut == true and dist then return cb(dist + (tonumber(d.left) or 0), "cut") end
        return cb(nil, "none")
    end, opts)
    return ok == true
end

local note_plan_reply
S.SNAP_YD = 3
S.SNAP_Z = 3
--- 0.1.33 (audit NAV-04): true when a planned route's end (find_path result["end"], AXIOM reference) is not `want`:
--- farther than SNAP_YD across, or SNAP_Z up/down (another floor) where both heights are known (z 0 = unknown).
function S.end_off(data, want)
    if type(data) ~= "table" or type(want) ~= "table" then return false end
    local e = data["end"]
    if type(e) ~= "table" and type(e) ~= "userdata" then return data.snapped == true end
    local ok, ex, ey, ez = pcall(function() return e.x, e.y, e.z end)
    if not ok or type(ex) ~= "number" or type(ey) ~= "number" then return data.snapped == true end
    if (ex - want.x) ^ 2 + (ey - want.y) ^ 2 > S.SNAP_YD * S.SNAP_YD then return true end
    local wz = tonumber(want.z)
    if type(ez) == "number" and wz and wz ~= 0 and math.abs(ez - wz) > S.SNAP_Z then return true end
    return false
end
-- Plan through explicit via points without moving the character.
function S.plan_route(c, nodes, cb, walk_opts)
    if type(nodes) ~= "table" or #nodes < 2 then return false end
    if not S.server_up(c) then return false end           -- PP 0.3.5 / PQ 0.1.110 (N8)
    nodes = copy_points(nodes)
    local accept = reply_guard(c)
    local started = core.time()
    local waypoints, index = {}, 1
    local opts = {allow_partial = false, filter_water = walk_opts and walk_opts.filter_water}
    local function finish(ok, data)
        if not accept() then return end
        S.plan_replied = S.plan_replied + 1
        S.last_reply_t = core.time()
        note_plan_reply(c, nodes, ok, data, S.last_reply_t - started)
        cb(ok, data)
    end
    local function leg(from)
        return S.find_path(c, from, nodes[index + 1], function(points, ok, data, err)
            if core.time() - started >= 35 then return finish(false, "route planning timeout") end
            if not ok or data.partial then return finish(false, err or "unreachable") end
            -- audit L2 (2026-11-28): AXIOM docs "check partial, snapped and r[\"end\"]". A
            -- destination AXIOM moved more than SNAP_YD (2D) off the asked node is not that node.
            -- 0.1.33 (audit NAV-04): the end is checked in 3D (another floor above / below is not the node)
            if S.end_off(data, nodes[index + 1]) then
                return finish(false, "snapped")
            end
            local first = #waypoints == 0 and 1 or 2
            for i = first, #points do waypoints[#waypoints + 1] = points[i] end
            index = index + 1
            if index == #nodes then return finish(true, { waypoints = waypoints }) end
            if not leg(points[#points]) then finish(false, "route query refused") end
        end, opts)
    end
    S.plan_sent = S.plan_sent + 1
    return leg(nodes[1])
end


---1.2.89 (log 18:40-18:45: 8 plan_route calls toward one goal, no callback, the server saw 0 failed requests): one line per
---unanswered plan so the next log says WHY - the server flag, the Axiom state, how long since ANY reply, requests sent vs
---answered, and how many replies this adapter's own guard dropped (generation / client / world change).
local build_warning = {count = 0, last = -math.huge, signature = nil}

local function report_data_build(c, R, now)
    local w = build_warning
    w.count = now - w.last > 60 and 1 or w.count + 1
    w.last = now
    if w.count < 2 then return end
    local ok, data = m(c, "get_data_build")
    if not ok or type(data) ~= "table" then return end
    local signature = table.concat({tostring(data.game), tostring(data.data_build),
        tostring(data.client_build), tostring(data.stale), tostring(data.known)}, "|")
    if w.count > 2 and w.signature == signature then return end
    w.signature = signature
    R.trail("nav", "Axiom navigation data: game=%s data_build=%s client_build=%s stale=%s known=%s",
        tostring(data.game), tostring(data.data_build), tostring(data.client_build),
        tostring(data.stale), tostring(data.known))
end

function S.log_unanswered(c, tag, x, y, sent_t)
    local R = package.loaded["movement/core"]
    if not R or not R.trail then return end
    local up = S.server_up(c)
    local now = R.now()
    local ok, state = pcall(function() return S.full_state(c) end)
    R.trail("nav", "plan not answered [%s] goal (%.0f, %.0f): asked %s ago, server_up=%s, state=%s, last reply of any plan %s ago, plans sent %d / replied %d, replies dropped by guard gen %d client %d world %d",
        tostring(tag), x or 0, y or 0, sent_t and string.format("%.1f s", now - sent_t) or "?", tostring(up),
        tostring(ok and state or "?"), S.last_reply_t and string.format("%.0f s", now - S.last_reply_t) or "never",
        S.plan_sent, S.plan_replied, S.drops.generation, S.drops.client, S.drops.world)
    report_data_build(c, R, now)
end

-- 1.2.94 BAD POINTS (user: "if a plan reply takes 3 s or more, or comes back failed or partial, remember those endpoints for about 10
-- minutes and skip them"). Measured on a fresh server: a 2-node 1190 yd plan 0.14 s, a 25 yd plan between two patrol points that are
-- not on the connected mesh 18 s (the server retries 16 start and 16 end cells, each a full search). A point like that is asked once.
S.BAD_TTL, S.BAD_YD, S.BAD_SLOW_S, S.BAD_NEAR_YD = 600, 6, 3.0, 380
local bad_points = {}
function S.mark_bad(x, y, why)
    local R = package.loaded["movement/core"]
    if not R or not R.now or type(x) ~= "number" or type(y) ~= "number" then return end
    local t = R.now()
    for i = #bad_points, 1, -1 do
        local b = bad_points[i]
        if t - b.t > S.BAD_TTL then table.remove(bad_points, i)
        elseif math.abs(b.x - x) <= S.BAD_YD and math.abs(b.y - y) <= S.BAD_YD then
            b.t, b.why = t, why
            return
        end
    end
    if #bad_points >= 200 then table.remove(bad_points, 1) end
    bad_points[#bad_points + 1] = { x = x, y = y, t = t, why = why }
end
--- The reason ("failed" | "slow" | "partial") when (x, y) is a remembered bad point; `kinds` (a set) narrows the reasons.
function S.is_bad(x, y, kinds)
    local R = package.loaded["movement/core"]
    if not R or not R.now or type(x) ~= "number" or type(y) ~= "number" then return nil end
    local t = R.now()
    for i = #bad_points, 1, -1 do
        local b = bad_points[i]
        if t - b.t > S.BAD_TTL then table.remove(bad_points, i)
        elseif math.abs(b.x - x) <= S.BAD_YD and math.abs(b.y - y) <= S.BAD_YD and (not kinds or kinds[b.why]) then
            return b.why
        end
    end
    return nil
end
function S.clear_bad() for i = #bad_points, 1, -1 do bad_points[i] = nil end end
function S.bad_count() return #bad_points end
---Called with every plan reply: failed, slow or (for a near goal) ended-short replies mark the plan's end points.
note_plan_reply = function(c, nodes, success, data, dt)
    if type(nodes) ~= "table" or #nodes < 2 then return end
    local why
    if success ~= true then why = "failed"
    elseif dt >= S.BAD_SLOW_S then why = "slow"
    else
        local wp = type(data) == "table" and data.waypoints or nil
        local a, g = nodes[1], nodes[#nodes]
        if type(wp) == "table" and #wp >= 2 and a and g then
            local last = wp[#wp]
            local function d2(p, q) return math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2) end
            if type(last) == "table" and last.x and d2(a, g) <= S.BAD_NEAR_YD and d2(last, g) > 15 then why = "partial" end
        end
    end
    -- a dead server fails and delays every plan: that says nothing about the points
    if why == "failed" or why == "slow" then
        if not S.server_up(c) then return end
    end
    if not why then return end
    local R = package.loaded["movement/core"]
    if why == "failed" and R and R.trail then report_data_build(c, R, R.now()) end
    -- 0.1.87 / 0.2.69 (logs 2026-12-11: 84 "bad point (failed, 0.2 s)" right after "plan audit: the path enters the aggro circle
    -- of ... - asking for a route round it"): a request WITH via points (the plan audit's side routes) that fails says the via
    -- is off the mesh, not that the destination is - corpses, quest targets and the leader's place were skipped for 10 minutes.
    -- Such a failure marks the via points only; a direct plan (2 nodes) still marks its goal.
    local last = #nodes
    if #nodes > 2 and why ~= "partial" then last = #nodes - 1 end
    for i = 2, last do S.mark_bad(nodes[i].x, nodes[i].y, why) end
    if R and R.trail then
        local g = nodes[last]
        R.trail("nav", "bad point (%s, %.1f s): (%.0f, %.0f) is skipped for %.0f min%s", why, dt, g.x, g.y, S.BAD_TTL / 60,
            last < #nodes and " (a via point; the destination is kept)" or "")
    end
end


-- 0.1.61 (R2): the ray is cast at the documented eye heights (AXIOM "Questions": has_line_of_sight(from, to, done,
-- { from_height = 2, to_height = 2 }); AxiomLOSOptions). Without them it ran at foot height, where a small rise in the
-- ground blocks it and sent sight.lua to its slower find_path probe.
S.LOS_OPTS = { from_height = 2, to_height = 2 }
function S.raycast(c, a, b, cb)
    local accept = reply_guard(c, 10)
    local ok = m(c, "has_line_of_sight", pt(a), pt(b), function(success, data)
        if not accept() then return end
        if success ~= true or type(data) ~= "table" or type(data.clear) ~= "boolean" then
            return cb(false)
        end
        cb(true, not data.clear, data.hit_distance)
    end, S.LOS_OPTS)
    return ok == true
end

-- 0.1.61 (R2, AXIOM "Cast from sight"): client:move_to_sight(target, done, opts) walks to the nearest reachable spot that
-- sees `target` within opts.range (and outside opts.min_range). done(true, "in_sight") when the line is already clear (no
-- walk), done(true, "arrived") at the spot, done(false, "no_sight_spot") when none. opts are the walk options plus
-- range / min_range (AxiomSightWalkOptions; `eye` is undocumented and never sent). Static collision: no doors.
function S.sight_supported(c)
    local ok, f = pcall(function() return c and c.move_to_sight end)
    return ok and type(f) == "function"
end
function S.move_to_sight(c, p, cb, opts)
    if blocked() then return false end
    local place = pt(p)
    if type(place.x) ~= "number" or type(place.y) ~= "number" then return false end
    zoned_walk = nil
    local accept = reply_guard(c, nil, true)
    local ok = m(c, "move_to_sight", place, function(success, reason, detail)
        if not accept() then return end
        walk_done(cb, success, reason, detail, c)
    end, opts)
    return ok == true
end


-- Axiom provides no kite or flee route query.
function S.kite() return false end
function S.flee() return false end


local function num(v) v = tonumber(v) if v and v == v then return v end return nil end
function S.progress(c)
    local ok, v = m(c, "get_progress")
    if not ok or type(v) ~= "table" then return nil end
    -- AXIOM names `percent` but not its scale (0..1 or 0..100), so it is not
    -- converted or shown. The share is counted from the waypoint numbers.
    local total, left = num(v.total_waypoints), num(v.waypoints_remaining)
    local share = nil
    if total and total > 0 and left then share = math.max(0, math.min(100, 100 * (total - left) / total)) end
    return { index = num(v.current_index), percent = share, percent_raw = num(v.percent),
        total = total, left = left }
end
function S.route_progress(c)
    return nil
end
-- 0.1.61 (R1, AXIOM "Mounted travel"): move_to(place, done, { mount = true }) stops where the mount can be ridden from and
-- waits (mount_wait_ms, default 10 s; then it walks on on foot, never fails). AXIOM NAV never mounts: the plugin casts.
--- True when the client documents the handshake (get_mount_here, AXIOM reference "Questions").
function S.mount_supported(c)
    local ok, f = pcall(function() return c and c.get_mount_here end)
    return ok and type(f) == "function"
end
--- True while OUR walk under way was sent with { mount = true }.
function S.mount_walk(c)
    return owned ~= nil and owned.client == c and owned.mount == true and not owned.done
end
--- The get-on point AXIOM waits at for our mount walk ({ at, index, why_not_before, ride, destination }), or nil.
function S.mount_here(c)
    if not S.mount_walk(c) then return nil end
    local ok, d = m(c, "get_mount_here")
    if ok and type(d) == "table" then return d end
    return nil
end
function S.dismount_needed(c)
    local ok, detail = m(c, "get_dismount_needed")
    return ok and type(detail) == "table"
end

function S.destination(c)
    local ok, v = m(c, "get_destination")
    if ok and v then
        local copied, point = pcall(pt, v)
        if copied and type(point.x) == "number" then return point end
    end
    return nil
end
function S.failures(c)
    return nil
end


S.CHECK_POINTS = 8
function S.check_path() return false end
function S.check_path_off() return true end


-- Local acceptance-test driver. An explicit numeric command file holds the
-- product's decision loop while the shared Axiom client owns a short walk.
-- Removing the file exits the test; remote installations cannot enable it.
local acceptance = { next_read = 0, id = nil, active = false, started = 0 }
S.ACCEPT_LOG_MAX = 262144           -- 0.1.34 (audit API-10): 256 KB per session
function S.acceptance_tick()
    local mf = S.master_farmer()
    if not mf or mf.source ~= "local" then return false end
    local R = package.loaded["movement/core"]
    if not R then return false end
    local now = R.now()
    if now < acceptance.next_read then return acceptance.enabled == true end
    acceptance.next_read = now + 0.25
    local ok, command = pcall(core.read_data_file, "master_farmer/axiom_test.txt")
    local enabled = ok and type(command) == "string" and command:match("%S") ~= nil
    local c = S.client()
    local function record(message)
        -- 0.1.34 (audit API-10): the log is emptied once per session and capped (write appends)
        if not acceptance.log_open then
            acceptance.log_open = true
            acceptance.log_bytes = 0
            pcall(core.create_data_file, "master_farmer/axiom_test.log")
        end
        local line = string.format("%.2f %s %s\n", R.now(), acceptance.id or "-", message)
        if acceptance.log_bytes + #line > S.ACCEPT_LOG_MAX then return end
        acceptance.log_bytes = acceptance.log_bytes + #line
        pcall(core.write_data_file, "master_farmer/axiom_test.log", line)
    end
    if not enabled then
        if acceptance.active and c then S.stop(c) end
        acceptance.enabled, acceptance.active = false, false
        return false
    end
    acceptance.enabled = true
    local id, xs, ys, zs = command:match("^%s*([%w_-]+)%s+([%d.+-]+)%s+([%d.+-]+)%s+([%d.+-]+)%s*$")
    if not id and command:match("^%s*hold%s*$") then id = "hold" end
    if not id then return true end
    local me = R.me()
    local valid, pos, unsafe = pcall(function()
        if not me or me:is_valid() ~= true then return nil, true end
        return me:get_position(), me:is_dead() or me:is_in_combat()
    end)
    local px, py, pz = R.xyz(pos)
    if not valid or not px or unsafe then
        if acceptance.active and c then S.stop(c); record("ABORT invalid/dead/combat") end
        acceptance.active = false
        return true
    end
    if id == "hold" then
        if acceptance.active and c then S.stop(c) end
        acceptance.active, acceptance.id = false, "hold"
        if now - (acceptance.hold_log or -1e9) >= 2 then
            record(string.format("HOLD %.3f %.3f %.3f", px, py, pz))
            acceptance.hold_log = now
        end
        return true
    end
    if id ~= acceptance.id then
        if acceptance.active then return true end
        acceptance.id = id
        local x, y, z = tonumber(xs), tonumber(ys), tonumber(zs)
        if not R.finite(x) or not R.finite(y) or not R.finite(z)
            or R.dist3(px, py, pz, x, y, z) > 150 then record("REFUSED invalid or distant target") return true end
        if S.unavailable() then record("REFUSED " .. S.unavailable()) return true end
        acceptance.active, acceptance.started = true, now
        record(string.format("START %.3f %.3f %.3f TO %.3f %.3f %.3f", px, py, pz, x, y, z))
        local sent = S.move_to(c, {x=x,y=y,z=z}, function(success, reason)
            if acceptance.id ~= id then return end
            acceptance.active = false
            local ex, ey, ez = R.here()
            local remaining = ex and R.dist3(ex, ey, ez, x, y, z) or math.huge
            record(string.format("RESULT %s client=%s distance=%.3f reason=%s",
                tostring(success == true and remaining <= 3), tostring(success), remaining, tostring(reason)))
        end)
        if not sent then acceptance.active = false; record("ERROR walk command refused") end
    end
    if acceptance.active and c then
        local state = S.full_state(c)
        record(string.format("POS %.3f %.3f %.3f STATE %s", px, py, pz, tostring(state or "unknown")))
        local path, index = S.current_path(c), S.path_index(c)
        if path and index and path[index] then
            local wx, wy, wz = R.xyz(path[index])
            if wx then record(string.format("WAYPOINT %d/%d %.3f %.3f %.3f", index, #path, wx, wy, wz)) end
        end
        if now - acceptance.started > 45 then
            S.stop(c); acceptance.active = false; record("TIMEOUT")
        end
    end
    return true
end

return S
