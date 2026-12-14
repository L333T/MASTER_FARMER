-- Axiom is the only movement driver. The adapter validates a planned route
-- against the current dungeon snapshot before it lets Axiom walk it.
local nav = {}
local epoch, request, walk, next_query = 0, nil, nil, 0
local sight, trip_retry, signals = nil, 0, nil
local RETARGET_YD, RETARGET_AFTER = 10, 2
local SIGHT_DRIFT_SQ = 16

local function client()
    local library = _G.AXIOM_NAV
    if type(library) == "table" then return library.client end
end

local function call(c, method, ...)
    local fn = c and c[method]
    if type(fn) ~= "function" then return false end
    return pcall(fn, c, ...)
end

-- AXIOM documents no immediate return for its commands and queries ("do not
-- branch on the immediate return", AxiomAPI/data/axiom_api.json): only whether
-- the call itself ran counts. The outcome comes from done, or a timeout here.
-- 0.12.0 (user: "pause navigation for movement-impairing debuffs"): while the character
-- cannot move (nav.set_impaired) no walk command reaches AXIOM - planning queries still may.
local impaired = false
local WALKS = { move_to = true, follow_path = true, move_direct = true, travel_to = true }
local function send(c, method, ...)
    if impaired and WALKS[method] then return false end
    return (call(c, method, ...)) == true
end

-- A "banned" walk result means stop automatic movement retries (AxiomAPI
-- docs/EVENTS_AND_FAILURES.md). It lasts until the client changes (reload).
local banned = nil
local function log_warning(message)
    if core and core.log_warning then pcall(core.log_warning, message) end
end

-- Goals AXIOM could not reach are not asked for again for a while
-- ("unreachable: cache with expiry", EVENTS_AND_FAILURES.md). 3 yd buckets.
local unreachable = {}
local UNREACHABLE_S, FAILED_S = 10, 2
-- 0.14.0: the key carries the kind of walk and its traversal options (`sig`): a place a
-- path walk (no drops, find_path: questions---axiom-docs.txt:121) or a move_to with drops
-- off could not reach may well be reachable by a move_to that may drop (walk-options:64).
-- Outcomes: "unreachable" / "partial" / "snapped" UNREACHABLE_S; a timeout, a busy server or
-- anything unknown only FAILED_S (unknown is not unreachable). nav.forget clears the cache
-- (a map or instance change, a new client).
local LONG = { unreachable = true, partial = true, snapped = true }
local function unreachable_key(p, sig)
    return math.floor(p.x / 3 + 0.5) .. ":" .. math.floor(p.y / 3 + 0.5) .. ":" .. math.floor(p.z / 3 + 0.5)
        .. ":" .. tostring(sig or "")
end
local function goal_blocked(p, now, sig)
    local key = p and unreachable_key(p, sig)
    local until_t = key and unreachable[key]
    if until_t and now < until_t then return true end
    if until_t then unreachable[key] = nil end
    return false
end
local function remember_failure(p, reason, now, sig)
    if not p then return end
    unreachable[unreachable_key(p, sig)] = now + (LONG[reason] and UNREACHABLE_S or FAILED_S)
end
nav.last_plan = nil          -- the last find_path outcome: { outcome, at } (tests, diagnostics)
local function plan_outcome(success, result, err)
    if success ~= true then
        local e = tostring(err or ""):lower()
        if e:find("408", 1, true) or e:find("timeout", 1, true) or e:find("busy", 1, true) then return "timeout" end
        return e == "" and "unknown" or "unreachable"
    end
    if type(result) ~= "table" then return "unknown" end
    if result.partial then return "partial" end
    return "ok"
end

-- _G.AXIOM_NAV.VERSION, compared by numeric parts ("1.35" > "1.4"); nil when
-- the installed AXIOM does not say.
local function version_at_least(major, minor)
    local library = _G.AXIOM_NAV
    local v = type(library) == "table" and library.VERSION
    if type(v) ~= "string" and type(v) ~= "number" then return nil end
    local a, b = tostring(v):match("^(%d+)%.?(%d*)")
    a, b = tonumber(a), tonumber(b) or 0
    if not a then return nil end
    return a > major or (a == major and b >= minor)
end

local unavailable_reported = false
local function available(c)
    if banned and banned == c then return false end     -- "banned": no automatic movement
    local ok, ready = call(c,"is_server_available")
    if ok and ready == true then unavailable_reported = false return true end
    if not unavailable_reported then
        unavailable_reported = true
        if core and core.log_warning then
            pcall(core.log_warning,"Auto Dungeon: AXIOM server unavailable; movement is waiting.")
        end
    end
    return false
end

function nav.stop_listening()
    local old = signals
    signals = nil
    if old and old.owner then call(old.client, "off", old.owner) end
end

function nav.refresh_client()
    local c = client()
    if signals and signals.client == c then return end
    nav.stop_listening()
    if banned and banned ~= c then banned = nil end
    unreachable = {}
    if not c then return end
    local state = {client = c, owner = {}, query_after = 0}
    signals = state
    local function watch(name, update)
        local ok, id = call(c, "on", name, function()
            if signals == state and state.owner and client() == c then update() end
        end, state.owner)
        return ok and id ~= nil and id ~= false
    end
    local function recover(value)
        if walk and walk.client == c then walk.repath_until = value and core.time() + 4 or nil end
    end
    local function delay(seconds)
        state.query_after = math.max(state.query_after, core.time() + seconds)
    end
    -- 0.6.6: AXIOM never mounts or dismounts (docs: Mounted travel). With mount = true a walk
    -- waits at the get-on point (mount_here) and stops 2 yd before a door / no-mount area
    -- (dismount_needed); the walk goes on by itself once we have.
    -- 0.6.7: only while a walk of ours runs (the client is shared: another plugin's walk
    -- raises the same events). Only a trip asks mount = true, so only a trip is mounted.
    local function mount_here()
        if walk and walk.client == c and walk.trip and nav.on_mount_here then pcall(nav.on_mount_here) end
    end
    local function dismount()
        if walk and walk.client == c then pcall(function() core.input.dismount() end) end
    end
    if not (watch("repath_started", function() recover(true) end)
        and watch("mount_here", mount_here)
        and watch("dismount_needed", dismount)
        and watch("repath_completed", function() recover(false) end)
        and watch("server_retry", function() delay(2) end)
        and watch("server_disconnected", function() delay(4) end)
        and watch("server_connected", function() state.query_after = 0 end)) then
        call(c, "off", state.owner)
        state.owner = nil
    end
    -- 0.83.0 (follow audit M9): AXIOM's own walk trouble, reported to nav.on_event while a walk of OURS runs (the client
    -- is shared). Registered apart from the events above: one name this AXIOM does not know never drops the others.
    if state.owner then
        for _, name in ipairs(nav.WALK_EVENTS) do
            call(c, "on", name, function(data)
                if signals == state and client() == c and walk and walk.client == c then nav.note_event(name, walk, data) end
            end, state.owner)
        end
    end
end

-- 0.83.0 (follow audit M9): events (AxiomAPI sources/events: stuck_detected, stuck_recovered, deviation_detected,
-- path_failed, failed; payloads undocumented) handed to nav.on_event(name, info) at most once per EVENT_GAP_S per name.
-- info = { kind = "follow" | "chase" | "catch_up" | "trip" | "path", goal = {x, y, z} | nil, retarget = data.retarget }.
nav.WALK_EVENTS = { "stuck_detected", "stuck_recovered", "deviation_detected", "path_failed", "failed" }
nav.EVENT_GAP_S = 2
nav.on_event = nil
local event_at = {}
function nav.note_event(name, active, data)
    local t = type(core) == "table" and type(core.time) == "function" and core.time() or 0
    if event_at[name] and t - event_at[name] < nav.EVENT_GAP_S then return false end
    event_at[name] = t
    local kind = active.trip and "trip" or active.chase and "chase" or active.follow and "follow"
        or active.catch_up and "catch_up" or "path"
    local info = { kind = kind, goal = active.goal,
        retarget = type(data) == "table" and data.retarget == true or nil }
    if type(nav.on_event) == "function" then pcall(nav.on_event, name, info) end
    return true
end

local function query_blocked(c, now)
    return signals and signals.client == c and now < signals.query_after
end

local function route_failed(c, now)
    local state = signals
    if not state or state.client ~= c then return end
    state.failures = state.last_failure and now - state.last_failure <= 60 and state.failures + 1 or 1
    state.last_failure = now
    if state.failures < 2 then return end
    local ok, data = call(c, "get_data_build")
    if not ok or type(data) ~= "table" then return end
    local summary = string.format("map data %s, client %s, stale=%s, known=%s",
        tostring(data.data_build), tostring(data.client_build), tostring(data.stale), tostring(data.known))
    if state.failures == 2 or state.build ~= summary then
        state.build = summary
        pcall(core.log_warning, "Auto Dungeon: repeated Axiom route failures. " .. summary)
    end
end

--- A walk command's done(ok, reason): our own stop or replacement
--- ("cancelled") is not a failure; "banned" ends automatic movement.
-- 0.67.0 (audit N6): AXIOM documents "cancelled" for travel_to only; an ordinary walk we stopped ourselves may end
-- with another reason. A done within STOPPED_GRACE_S of our own stop (`stop_at`) is that stop, never a failure
-- (it blocked the goal for 2 s and counted toward the "repeated route failures" warning).
local STOPPED_GRACE_S = 2
local function walk_failed(c, reason, goal, now, sig, stop_at)
    if reason == "cancelled" then return end
    if type(stop_at) == "number" and now - stop_at < STOPPED_GRACE_S then return end
    if reason == "banned" then
        if banned ~= c then
            banned = c
            log_warning("Auto Dungeon: AXIOM refused movement (banned) - automatic movement stopped until reload.")
        end
        return
    end
    remember_failure(goal, reason, now, sig)
    route_failed(c, now)
end

-- 0.10.17 (user: smarter movement, jumps and drops inside a dungeon): per-walk AXIOM
-- options, never the player's settings (AxiomAPI docs/OPTIONS_AND_RESULTS.md
-- AxiomWalkOptions / AxiomFollowOptions; sources/walk-options). Only inside a dungeon.
--   avoid_mobs + avoid_ring: bend round idle red mobs, ring at least UNPULLED ring (10 yd,
--     field.lua) - a preference, not a barrier: nav.audit still checks the route.
--   jump_fences: hop low obstacles. jump_heights: a drop may cost at most this share of
--     health (AXIOM keeps 10%): DROP_SAFE out of combat at DROP_SAFE_HP, DROP_LOW above
--     DROP_LOW_HP, else no drops; unknown health = no drops. drop_pick least_hp.
--   mount = false: plan on foot indoors (planning only; it never dismounts).
local AVOID_RING_MIN = 10
local DROP_SAFE, DROP_SAFE_HP, DROP_LOW, DROP_LOW_HP = 25, 0.8, 10, 0.5
local policy = nil
local function avoid_ring(_, info)
    local rule = type(info) == "table" and tonumber(info.rule) or nil
    if rule and rule > AVOID_RING_MIN then return rule end
    return AVOID_RING_MIN
end
nav.avoid_ring = avoid_ring

-- 0.87.0 (follow audit Phase 4, M8): a walk along the tank's trail goes where the tank already walked without a pull,
-- at its level, so AXIOM's ring (20 yd +- level difference, + 2; walk-options) is capped at TRAIL_RING_YD there.
-- Elsewhere (chases, trips, area-spell walks) the full ring stays.
nav.TRAIL_RING_YD = 12
local function trail_ring(u, info)
    local full = avoid_ring(u, info)
    return math.max(AVOID_RING_MIN, math.min(full, nav.TRAIL_RING_YD))
end
nav.trail_ring = trail_ring

-- 0.87.0 (M7): enemies not yet fighting (field.observe_enemies `danger`) go to AXIOM as avoid_zones (walk-options:
-- AxiomAvoidZone { x, y, z, radius, cost 1-1000, keep_away }; a cost, not a wall), so a move_to routes round them
-- instead of nav.audit stopping a walk that crosses the danger map (kept as the last check). Nearest ZONE_MAX within
-- ZONE_SCAN_YD of us; radius = field's 10 yd unpulled ring. follow_path documents no avoid_zones: move_to only.
nav.ZONE_MAX, nav.ZONE_SCAN_YD, nav.ZONE_RADIUS, nav.ZONE_COST = 16, 60, 10, 25
local zones = nil
local spots, spot_count, gap_q = {}, 0, nil       -- 0.87.0: nav.spot_ok / nav.route_gap answers (declared before nav.forget)
function nav.set_zones(danger, origin)
    zones = nil
    if not policy or type(danger) ~= "table" or type(origin) ~= "table" then return end
    local rows = {}
    for _, p in ipairs(danger) do
        if type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" and type(p.z) == "number" then
            local d2 = (p.x - origin.x) ^ 2 + (p.y - origin.y) ^ 2 + (p.z - origin.z) ^ 2
            if d2 <= nav.ZONE_SCAN_YD ^ 2 then rows[#rows + 1] = { d2 = d2, p = p } end
        end
    end
    table.sort(rows, function(a, b) return a.d2 < b.d2 end)
    for i = 1, math.min(#rows, nav.ZONE_MAX) do
        local p = rows[i].p
        zones = zones or {}
        zones[i] = { x = p.x, y = p.y, z = p.z, radius = nav.ZONE_RADIUS, cost = nav.ZONE_COST, keep_away = true }
    end
end
function nav.zones() return zones end

--- Set once per update: in a dungeon, health fraction (nil = unknown), in combat.
function nav.set_policy(in_instance, health, in_combat)
    if not in_instance then policy = nil return end
    policy = { health = type(health) == "number" and health or nil, combat = in_combat == true }
end

function nav.drop_limit()
    local p = policy
    if not p or not p.health then return false end
    if not p.combat and p.health >= DROP_SAFE_HP then return DROP_SAFE end
    if p.health >= DROP_LOW_HP then return DROP_LOW end
    return false
end

--- move_to options for a walk inside a dungeon; nil outside one (player settings).
--- 0.64.0 (user: "find doorways inside dungeons and avoid running into walls"): no_direct = true - AXIOM's
--- close-range direct steering walks a move_to within 10 yd straight; walk-options: "Pass no_direct = true when
--- your own data says the straight line is wrong (it crosses a door ...)". Indoors every walk takes its route.
function nav.walk_options(trail)
    if not policy then return nil end
    return { avoid_mobs = true, avoid_ring = trail and trail_ring or avoid_ring, jump_fences = true,
        jump_heights = nav.drop_limit(), drop_pick = "least_hp", mount = false, no_direct = true,
        avoid_zones = zones }                                                     -- 0.87.0: M8 ring, M7 zones
end

--- 0.14.0: what a failure cache entry for a move_to depends on - in a dungeon, its drop budget.
function nav.walk_sig()
    if not policy then return "walk" end
    return "walk:" .. tostring(nav.drop_limit())
end

--- 0.14.0: forget every cached failure (a map or instance change).
function nav.forget()
    unreachable = {}
    spots, spot_count, gap_q, zones = {}, 0, nil, nil      -- 0.87.0: another map's answers
end

--- follow_path documents only avoid_mobs / avoid_ring.
local function path_options()
    if not policy then return nil end
    return { avoid_mobs = true, avoid_ring = trail_ring }      -- 0.87.0 (M8): follow_path walks only the tank's trail
end

-- AXIOM's own recovery (navigating.recovering.*, repathing, awaiting_path;
-- get_state_detail, sources/events) can leave get_route empty for a moment: the
-- audit waits RECOVER_GRACE s for it instead of stopping the walk.
local RECOVER_GRACE = 4
local function axiom_recovering(c)
    local ok, s = call(c, "get_state_detail")
    if not ok or type(s) ~= "string" then return false end
    return s:find("^navigating%.recovering") ~= nil or s:find("^navigating%.repathing") ~= nil
        or s:find("^navigating%.awaiting_path") ~= nil
end

local function near(a, b)
    return a and b and (a.x-b.x)^2 + (a.y-b.y)^2 + (a.z-b.z)^2 <= SIGHT_DRIFT_SQ
end

local function safe_segment(previous, point, safe_point, budget)
    if not point then return nil end
    local x, y, z = point.x, point.y, point.z
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number"
        or x ~= x or y ~= y or z ~= z then return nil end
    local dx, dy, dz = x - previous.x, y - previous.y, z - previous.z
    local count = math.max(1, math.ceil(math.sqrt(dx*dx + dy*dy + dz*dz) / 2))
    if count > budget then return nil end
    for i = 1, count do
        local fraction = i / count
        if not safe_point(previous.x + dx*fraction, previous.y + dy*fraction,
            previous.z + dz*fraction) then return nil end
    end
    return budget - count
end

local function idle(c)
    -- a trip under way (ship, zeppelin, tram, lift; get_travel, AXIOM 1.35) is never idle,
    -- also while it waits at a dock (AxiomAPI GAPS: "never treat wait/ride as idle")
    local tok, trip = call(c, "get_travel")
    if tok and type(trip) == "table" then return false end
    local ok, moving = call(c, "is_moving")
    local state_ok, state = call(c, "get_state_detail")
    return ok and moving == false and state_ok and type(state) == "string"
        and not state:find("^navigating")
end

--- 0.12.0: the character cannot move (stunned, rooted, feared...). Our walk is stopped
--- once, when it starts; while it lasts nothing new is sent, and no stop is sent again.
--- Afterwards the callers plan their walk afresh on the next update. True when it changed.
function nav.set_impaired(value)
    value = value == true
    if value == impaired then return false end
    if value then nav.release() end
    impaired = value
    return true
end

function nav.impaired()
    return impaired
end

-- 0.59.0 (user: "Mage engine causing disconnection"): the client's stop went out on EVERY call until the walk read
-- idle - the Mage engine releases every tick while it holds for a cast. Each walk's first stop goes at once; a repeat
-- for the same walk waits STOP_GAP_S. `force` (unload) never waits. Sends are counted for the session log.
nav.STOP_GAP_S = 0.25
local rate_ok, send_rate = pcall(require, "send_rate")
if not rate_ok or type(send_rate) ~= "table" then send_rate = nil end
local function clock() return type(core) == "table" and type(core.time) == "function" and core.time() or 0 end
nav.SENT_GRACE_S = 1
-- 0.67.0 (audit N7): AXIOM keeps one walk; a move_to from another plugin replaces ours and its done may never come.
-- Our move_to walk is foreign once client:get_destination() (instant, AxiomPosition|nil, reference docs) names a
-- goal more than FOREIGN_YD from ours. Path walks and trips end on other points and are not judged.
nav.FOREIGN_YD = 8
function nav.foreign(c, active)
    if not active or active.trip or active.points or type(active.goal) ~= "table" then return false end
    local ok, there = call(c, "get_destination")
    if not ok or type(there) ~= "table" or type(there.x) ~= "number" then return false end
    local dx, dy, dz = there.x - active.goal.x, there.y - active.goal.y, (there.z or active.goal.z) - active.goal.z
    return dx * dx + dy * dy + dz * dz > nav.FOREIGN_YD * nav.FOREIGN_YD
end
--- 0.88.0: "<file>:<line>" of the code that called nav.release (two levels up: stop_site <- release <- caller)
function nav.stop_site()
    if type(debug) ~= "table" or type(debug.getinfo) ~= "function" then return nil end
    local ok, info = pcall(debug.getinfo, 4, "Sl")
    if not ok or type(info) ~= "table" or type(info.currentline) ~= "number" then return nil end
    local file = tostring(info.short_src or "?"):match("([^/\\]+)$") or "?"
    return file:gsub("%.lua$", "") .. ":" .. info.currentline
end
function nav.release(force)
    epoch = epoch + 1
    request, sight = nil, nil
    local c = client()
    if not c then walk = nil return true end
    if walk and walk.client ~= c then walk = nil end
    -- 0.67.0 (audit N7): another driver retargeted the shared walk - it is not ours to stop
    if walk and nav.foreign(c, walk) then walk = nil return true end
    -- 0.67.0 (audit N8): a walk sent under SENT_GRACE_S ago may not read "navigating" yet; it is still ours and is
    -- stopped (forgetting it left AXIOM walking a goal we no longer tracked)
    local just_sent = walk and type(walk.sent) == "number" and clock() - walk.sent < nav.SENT_GRACE_S
    if idle(c) and not just_sent then
        if walk and walk.trip then trip_retry = 0 end
        walk = nil
        return true
    end
    if walk then
        local active = walk
        local t = clock()
        if not force and active.stop_at and t >= active.stop_at and t - active.stop_at < nav.STOP_GAP_S then return false end
        active.stop_at = t
        if send_rate and send_rate.note then
            send_rate.note("nav_stop")
            -- 0.88.0 (log 2026-12-14: nav_stop=45 per 5 s around Nova Packs approaches, caller unknown): the calling
            -- line goes to the rate line too (nav_stop_by_<file>:<line>), when the debug library is available
            local site = nav.stop_site()
            if site then send_rate.note("nav_stop_by_" .. site) end
        end
        if active.trip then active.stopping = true end
        call(c, "stop")
        if idle(c) then
            if active.trip then trip_retry = 0 end
            walk = nil
            return true
        end
        active.stopping = nil
    end
    return false
end

function nav.audit(safe_point, origin)
    if request then
        if request.valid and not request.valid() then request = nil
        else request.safe_point = safe_point end
    end
    if not walk or not (walk.points or walk.follow) then return true end
    local c = client()
    if walk.client ~= c then walk = nil return true end
    -- 2026-12-01 audit (item 4): re-checked every tick for ANY active walk that was given
    -- a `valid` closure, not only chase/follow ones - an ordinary move() (e.g. the AoE
    -- reposition, or encounter.ranged_attack's positioning walk) can lose its eligibility
    -- while a delayed find_path/follow_path round trip is in flight, and nothing else
    -- re-checks it until the walk itself reports done.
    if walk.valid and not walk.valid() then return nav.release() end
    local ok, index = call(c, "get_route_step")
    local route_ok, route = call(c, "get_route")
    if not ok or type(index) ~= "number" or not route_ok or type(route) ~= "table" or #route == 0 then
        local t = core.time()
        if walk.repath_until and t < walk.repath_until then return true end
        -- a re-aimed follow walk has no route until AXIOM answers
        if walk.follow and t < (walk.route_grace or 0) then return true end
        if axiom_recovering(c) then
            walk.recover_since = walk.recover_since or t
            if t - walk.recover_since < RECOVER_GRACE then return true end
        end
        return nav.release()
    end
    walk.recover_since = nil
    local first = math.max(1, math.min(#route, math.floor(index)))
    local previous, budget = origin or route[first], 200
    for i = first, math.min(#route, first + 6) do
        local point = route[i]
        budget = safe_segment(previous, point, safe_point, budget)
        if not budget then return nav.release() end
        previous = point
    end
    return true
end

-- 0.59.0 (user: "Mage swaying back and forth"): nav.steady = {allow(origin, goal, now) -> ok, note(origin, goal, now)}
-- while a caller starts a positioning walk (0.64.0: no caller sets it since the Mage engine was removed). Only a NEW walk is
-- asked; a re-aim of a running walk, escape, kite, loot and travel walks never are (nav.steady is nil for them).
nav.steady = nil
local function steady_allows(origin, goal, now)
    local g = nav.steady
    if type(g) ~= "table" or type(g.allow) ~= "function" then return true end
    local ok, v = pcall(g.allow, origin, goal, now)
    return not ok or v ~= false
end
local function steady_note(origin, goal, now)
    local g = nav.steady
    if type(g) == "table" and type(g.note) == "function" then pcall(g.note, origin, goal, now) end
end

function nav.move(origin, goal, safe_point, now, world, clock, get_world, sight_key, land_route, valid, arrived, chase, catch_up)
    if impaired then return false end                 -- 0.12.0: cannot move now
    local c = client()
    if not c then request, walk = nil, nil return false end
    if request and (request.client ~= c or now - request.sent > 3
        or (request.catch_up and request.valid and not request.valid())) then
        if request.client == c and now - request.sent > 3 then route_failed(c, now) end
        request = nil
    end
    if walk and walk.client ~= c then walk = nil end
    -- 0.49.0: a catch-up walk to the party is never a nudge under MIN_MOVE_YD
    if catch_up and not walk and not request and nav.short_move(origin, goal) then return false end
    -- Our own follow walk gives way to a chase / positioning / loot walk.
    -- 0.61.0 (user: "falling behind the tank"; log 18:14 nav_stop=60 in 5 s with "sway refused (leash)" x29): the
    -- follow walk was stopped BEFORE the new walk's own checks, which then refused it - nothing walked, and the
    -- combat catch-up started the follow walk again the next tick. Now a walk that would be refused stops nothing.
    local steadied = false
    if walk and walk.follow then
        if request or now < next_query or query_blocked(c, now) or goal_blocked(goal, now, "path")
            or not available(c) or not steady_allows(origin, goal, now) then return false end
        steadied = true
        if not nav.release() then return false end
    end
    -- A leader who moved on: drop the old route instead of walking it out.
    local retarget_after, retarget_yards = RETARGET_AFTER, RETARGET_YD
    if chase then retarget_after, retarget_yards = 0.75, 3 end
    if catch_up and walk and walk.catch_up then
        retarget_after, retarget_yards = 1.0, 8
        local remaining = walk.goal
        if remaining and (remaining.x-origin.x)^2 + (remaining.y-origin.y)^2 + (remaining.z-origin.z)^2 <= 6^2 then
            retarget_after, retarget_yards = 0.65, 5
        end
    end
    if walk and walk.goal and now >= (walk.repath_until or 0) and now - walk.sent > retarget_after then
        local dx, dy, dz = goal.x - walk.goal.x, goal.y - walk.goal.y, goal.z - walk.goal.z
        if dx*dx + dy*dy + dz*dz > retarget_yards * retarget_yards then nav.release() end
    end
    if request then request.safe_point = safe_point end
    if walk or request or now < next_query or query_blocked(c, now) then return false end
    if goal_blocked(goal, now, "path") then return false end
    if not available(c) then return false end
    if not idle(c) then return false end
    if not steadied and not steady_allows(origin, goal, now) then return false end       -- 0.59.0

    next_query = now + (catch_up and 0.65 or chase and 0.75 or 1.25)
    local pending = { client = c, generation = epoch, sent = now, safe_point = safe_point, sight_key = sight_key,
        chase = chase, catch_up = catch_up, valid = valid,
        goal = { x = goal.x, y = goal.y, z = goal.z } }
    request = pending
    local opts = {allow_partial = false, filter_water = land_route and 3 or nil}
    if sight_key then opts.snap = false end
    local sent = send(c, "find_path", origin, goal, function(success, result, err)
        if request ~= pending then return end
        request = nil
        if epoch ~= pending.generation or client() ~= c or clock() - now > 3 or get_world() ~= world or (valid and not valid()) then return end
        local outcome = plan_outcome(success, result, err)
        local points = outcome == "ok" and result.points or nil
        -- a destination AXIOM moved onto the floor is only walked when the
        -- route still ends at the goal (r["end"], 3 yd)
        local finish = type(result) == "table" and result["end"]
        if points and result.snapped and (type(finish) ~= "table" or type(finish.x) ~= "number"
            or (finish.x - goal.x)^2 + (finish.y - goal.y)^2 + ((finish.z or goal.z) - goal.z)^2 > 9) then
            points, outcome = nil, "snapped"
        end
        if outcome == "ok" and (type(points) ~= "table" or #points < 2 or #points > 200) then
            points, outcome = nil, "unreachable"
        end
        nav.last_plan = { outcome = outcome, at = clock() }
        if not points then
            remember_failure(goal, outcome, clock(), "path")
            route_failed(c, clock())
            return
        end
        local previous, budget = origin, 200
        for _, point in ipairs(points) do
            budget = safe_segment(previous, point, pending.safe_point, budget)
            if not budget then return end
            previous = point
        end
        if not idle(c) then return end
        pending.points = points
        walk = pending
        if not send(c, "follow_path", points, function(success, reason)
            if walk ~= pending then return end
            walk = nil
            if success ~= true then walk_failed(c, reason, pending.goal, clock(), "path", pending.stop_at) end
            if arrived then arrived(success) end
        end, path_options()) then
            if walk == pending then walk = nil end
        end
    end, opts)
    if not sent then
        if request == pending then request = nil end
        return false
    end
    steady_note(origin, goal, now)
    return true
end

-- 0.49.0 (user 2026-12-06: "Fix player movement nudging towards party members when moving short
-- distances, use 4 yard minimum movements"): a walk toward the party (follow, catch-up) starts only
-- when its goal is at least MIN_MOVE_YD away (flat); shorter ones were 1-3 yd nudges every few ticks.
-- Chases, positioning and loot walks are not limited (melee needs its last few yards).
nav.MIN_MOVE_YD = 4
function nav.short_move(origin, goal)
    if type(origin) ~= "table" or type(goal) ~= "table" or type(origin.x) ~= "number" or type(goal.x) ~= "number" then
        return false
    end
    return (goal.x - origin.x)^2 + (goal.y - origin.y)^2 < nav.MIN_MOVE_YD^2
end

-- FOLLOWING (2026-11-27, user: stop-start following): the leader is followed
-- by re-aiming one move_to walk - AXIOM's documented way to follow a moving
-- unit ("A re-aimed move_to never stops the walk"; examples/follow-a-unit).
-- Planning a fresh find_path route and stopping whenever the leader moved
-- 8 yd made the character stop and start. Re-aimed at most every RE_AIM_S,
-- only when the goal moved FOLLOW_MOVE yd. nav.audit still checks the route
-- AXIOM walks against the danger map every tick and stops it when unsafe.
local RE_AIM_S, FOLLOW_MOVE, ROUTE_GRACE = 0.3, 1.5, 3   -- 0.46.0: RE_AIM_S was 0.5
-- 0.11.0 (user: smoother, less choppy following): a follow walk (not a chase) is re-aimed only
-- when its goal moved FOLLOW_REAIM yd - the tank's small steps no longer turn the walk
local FOLLOW_REAIM = 2      -- 0.46.0: was 3

-- 0.60.0 (user: "redesign a more intelligent player navigation logic" from the AXIOM API): only move_to is
-- re-aimed in flight ("move_to retargeting retains only the latest callback"; follow_path "checks at start and
-- every 5 s": each call is a new walk). 0.43.0 re-sent follow_path every RE_AIM_S / FOLLOW_REAIM yd while the
-- tank walked - a fresh walk ~3 times a second. Now:
--   * the tank's trail is walked with follow_path only while it BENDS (a sample strays BEND_YD or more from the
--     straight line to the goal: a corner, a doorway); a straight trail is one re-aimed move_to, the same line;
--   * a follow_path walk is replaced only after PATH_REAIM_S once its goal moved PATH_REAIM_YD, or as soon as
--     AXIOM's own route has PATH_LEFT_YD or less left (the corner is walked; nav.route_left);
--   * a re-aim is sent only while the route server answers (the walk under way goes on meanwhile).
-- 0.61.0: 0.6 s / 3 yd (was 1.0 / 4): a trail walk's goal stale by a second ended the walk ("arrived" is within
-- ARRIVE_YD of the goal) while the tank ran on.
nav.BEND_YD, nav.PATH_REAIM_S, nav.PATH_REAIM_YD, nav.PATH_LEFT_YD = 2, 0.6, 3, 6
-- 0.61.0: AXIOM ends a walk "arrived" within 5 yd of its goal (walk-commands "When a walk ends"). A follow goal
-- is aimed this much nearer the tank, so the walk stops in the follow band and not 5 yd short of it.
nav.ARRIVE_YD = 5

--- true when a trail sample lies BEND_YD or more (flat) off the straight line origin -> goal.
function nav.bends(origin, route, goal)
    if type(route) ~= "table" or #route < 2 or type(origin) ~= "table" or type(goal) ~= "table" then return false end
    local ax, ay = origin.x, origin.y
    local dx, dy = goal.x - ax, goal.y - ay
    local length2 = dx * dx + dy * dy
    local limit2 = nav.BEND_YD * nav.BEND_YD
    for _, p in ipairs(route) do
        local px, py = p.x - ax, p.y - ay
        local t = length2 > 0 and math.max(0, math.min(1, (px * dx + py * dy) / length2)) or 0
        local ox, oy = px - t * dx, py - t * dy
        if ox * ox + oy * oy >= limit2 then return true end
    end
    return false
end

-- 0.85.0 (follow audit Phase 3, M3 "carrot"): every follow_path call is a NEW walk (walk-commands), so a bending
-- trail used to restart the walk every 0.6 s / 3 yd, and follow_path takes no drop / jump options. A trail of
-- CARROT_MAX_YD or less is walked instead by ONE move_to, re-aimed (no stop) at the farthest trail sample that the
-- straight line from us reaches without leaving the trail by BEND_YD (the tank walked it: no wall between), or the
-- sample after it once we are within CARROT_NEAR_YD of it (AXIOM routes that corner itself, no_direct inside).
-- A longer catch-up keeps the one follow_path over the whole trail.
-- M4: a landing sample (the tank dropped or jumped, field.lua) ends the carrot: the takeoff -> landing leg is a
-- move_to to the landing with drop_mode "shortcut" (AxiomAPI OPTIONS_AND_RESULTS: "shortcut if >=3 yd saved"),
-- inside the health drop allowance (nav.drop_limit; false = no drops, AXIOM walks round).
nav.CARROT_MAX_YD, nav.CARROT_NEAR_YD = 30, 7
local function flat_yd(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end

--- yards along `route` from `origin` (flat)
function nav.trail_yd(origin, route)
    if type(route) ~= "table" or not origin then return 0 end
    local total, from = 0, origin
    for _, p in ipairs(route) do total, from = total + flat_yd(from, p), p end
    return total
end

--- The carrot: route index and point. landing_at caps it (the drop leg is walked on its own).
function nav.carrot(origin, route, landing_at)
    if type(route) ~= "table" or #route == 0 or not origin then return nil end
    local limit = math.min(#route, landing_at or #route)
    local best, limit2 = 1, nav.BEND_YD * nav.BEND_YD
    for i = 2, limit do
        -- every sample before route[i] within BEND_YD (flat) of the line origin -> route[i]
        local goal, ax, ay = route[i], origin.x, origin.y
        local dx, dy = goal.x - ax, goal.y - ay
        local length2 = dx * dx + dy * dy
        local off = false
        for k = 1, i - 1 do
            local px, py = route[k].x - ax, route[k].y - ay
            local t = length2 > 0 and math.max(0, math.min(1, (px * dx + py * dy) / length2)) or 0
            local ox, oy = px - t * dx, py - t * dy
            if ox * ox + oy * oy >= limit2 then off = true break end
        end
        if off then break end
        best = i
    end
    if best < limit and flat_yd(origin, route[best]) < nav.CARROT_NEAR_YD then best = best + 1 end
    return best, route[best]
end

--- move_to options for the drop leg: the dungeon walk options with drop_mode "shortcut" while drops are allowed.
function nav.drop_options()
    local o = nav.walk_options(true)
    if not o or o.jump_heights == false then return o end
    local copy = {}
    for k, v in pairs(o) do copy[k] = v end
    copy.drop_mode = "shortcut"
    return copy
end

-- chase: the same one re-aimed walk, used to get behind an enemy (0.10.3); it counts as a
-- chase, so a fight does not drop it the way it drops a follow walk.
-- 0.43.0 (user: "follow the tank's exact path, do not run into enemy aggro range"): with `route` (the
-- tank's trail samples in order, field.follow_point) the walk is AXIOM follow_path over those points
-- (avoid_mobs + avoid_ring), not a move_to that may cut across the corner.
function nav.follow(origin, goal, safe_point, now, valid, chase, route, landing_at)
    if impaired then return false end                 -- 0.12.0: cannot move now
    local c = client()
    if not c or not goal or not safe_point(goal.x, goal.y, goal.z) then return false end
    if walk and walk.client ~= c then walk = nil end
    -- 0.49.0: no new follow walk to a spot under MIN_MOVE_YD away (a chase still takes short steps)
    if not walk and chase ~= true and nav.short_move(origin, goal) then return false end
    if request and request.client == c then return false end         -- a path walk is being planned
    local point = { x = goal.x, y = goal.y, z = goal.z }
    local by_route = chase ~= true and nav.bends(origin, route, point)      -- 0.60.0
    -- 0.85.0 (M3 / M4): a short trail or one with a drop is walked by the re-aimed carrot move_to
    local drop_leg = false
    if chase ~= true and type(route) == "table" and #route >= 1
        and ((by_route and nav.trail_yd(origin, route) <= nav.CARROT_MAX_YD) or landing_at) then
        local at, carrot = nav.carrot(origin, route, landing_at)
        if carrot then
            point = { x = carrot.x, y = carrot.y, z = carrot.z }
            drop_leg = landing_at ~= nil and at == landing_at
            by_route = false
        end
    end
    if walk and nav.foreign(c, walk) then walk = nil return false end   -- 0.67.0: never re-aim another's walk
    if walk then
        if not walk.follow then return false end                       -- a chase / path walk keeps going
        walk.valid = valid
        local dx, dy, dz = point.x - walk.goal.x, point.y - walk.goal.y, point.z - walk.goal.z   -- 0.85.0: the carrot
        local moved2 = dx*dx + dy*dy + dz*dz
        local move = (chase == true) and FOLLOW_MOVE or FOLLOW_REAIM
        if now - walk.sent < RE_AIM_S or moved2 < move * move then return true end
        -- 0.60.0: a trail walk under way is not replaced on every step of the tank
        if walk.points and by_route then
            local left = nav.route_left(origin)
            local nearly_done = left ~= nil and left <= nav.PATH_LEFT_YD
            if not nearly_done and (now - walk.sent < nav.PATH_REAIM_S or moved2 < nav.PATH_REAIM_YD ^ 2) then
                return true
            end
        end
        if not available(c) then return true end                      -- the walk goes on; no re-aim now
    else
        if goal_blocked(point, now, nav.walk_sig()) then return false end   -- failed here a moment ago
        if not available(c) or not idle(c) then return false end      -- never take over another walk
        if not steady_allows(origin, point, now) then return false end    -- 0.59.0
    end
    local fresh = walk == nil
    local active = walk or { client = c, follow = true }
    active.sig = nav.walk_sig()
    active.chase, active.catch_up = chase == true, chase ~= true
    -- recorded BEFORE move_to: its done can run inside the call (AxiomAPI START_HERE 7)
    active.goal, active.sent, active.valid, active.route_grace = point, now, valid, now + ROUTE_GRACE
    walk = active
    -- 0.14.0: AXIOM keeps only the latest move_to's done (walk-commands---axiom-docs.txt:81);
    -- each re-aim gets its own number, so an earlier done can never end the re-aimed walk
    active.aim = (active.aim or 0) + 1
    local aim = active.aim
    active.points = by_route and route or nil
    active.drop_leg = drop_leg
    local function ended(ok, reason)
        -- the callback is the latest walk command's: this walk has ended
        if walk ~= active or active.aim ~= aim then return end
        walk = nil
        if ok ~= true then walk_failed(c, reason, active.goal, core.time(), active.sig, active.stop_at) end
    end
    local sent_ok
    if by_route then sent_ok = send(c, "follow_path", route, ended, path_options())
    else sent_ok = send(c, "move_to", point, ended, drop_leg and nav.drop_options() or nav.walk_options(chase ~= true)) end
    if not sent_ok then
        if fresh and walk == active then walk = nil end
        return false
    end
    if fresh then steady_note(origin, point, now) end
    return true
end

function nav.following()
    return walk ~= nil and walk.follow == true and walk.chase ~= true
end

function nav.chasing()
    return (walk and walk.chase) or (request and request.chase) or false
end

function nav.catching_up()
    return (walk and walk.catch_up) or (request and request.catch_up) or false
end

function nav.owns_movement()
    return walk ~= nil and walk.client == client() and not idle(walk.client)
end

-- A path request can start walking before the next update, even if the
-- player's movement flag is still false. Also respect another driver's walk.
function nav.movement_pending()
    local c = client()
    return (request ~= nil and request.client == c)
        or (c ~= nil and not idle(c))
end

function nav.end_chase()
    if nav.chasing() then return nav.release() end
    return true
end

-- 0.60.0: has_line_of_sight is given eye heights. AXIOM states no default for from_height / to_height
-- (AxiomLOSOptions; its own example passes 2 and 2, as move_to_sight's target_height default 2); both ends
-- here are foot positions, and a spell's sight is taken eye to eye - a bump in the floor between two feet
-- answered "blocked" and sent us on a sight walk we did not need.
nav.LOS_OPTS = { from_height = 2, to_height = 2 }

--- range / min_range: the casting window of the spell in use (AxiomSightOptions); a spot found
--- outside it would only be walked away from again by the range positioning.
function nav.sight(origin, target, key, now, world, safe_point, clock, get_world, get_target, get_origin, range, min_range)
    if impaired then return false end                 -- 0.12.0: cannot move now
    local c = client()
    if not available(c) then return false end
    local cached = sight
    if cached and (cached.key ~= key or cached.world ~= world or not near(cached.target, target)) then
        if (walk and walk.sight_key) or (request and request.sight_key) then
            if not nav.release() then return true end
        end
        sight, cached = nil, nil
    elseif cached and (cached.range ~= range or cached.min_range ~= min_range) and not cached.pending
        and not cached.spot and not (walk and walk.sight_key == key) and not (request and request.sight_key == key) then
        -- 0.62.0 (log 18:32:17-18:32:28, 11 s of "Moving for line of sight" / "Moving for wand line of sight" every
        -- 0.3 s, no attack): the wand and the spell positioning ask about the SAME target with different range
        -- windows, and a different window threw the other's search and walk away. Now the search or walk under
        -- way is kept for the same target; another window asks afresh only when nothing is under way.
        sight, cached = nil, nil
    end
    if cached and ((walk and walk.sight_key == key) or now - cached.sent < 3) then
        if cached.spot then
            if walk and walk.sight_key ~= key then
                if now < (walk.repath_until or 0) then return true end
                if not nav.release() then return true end
                sight = cached
            end
            local function valid()
                return sight == cached and get_world() == world and client() == c
                    and near(cached.target, get_target())
            end
            local function arrived(success)
                if not valid() then return end
                cached.spot, cached.pending = nil, false
                cached.sent = clock()
                local from, to = get_origin(), get_target()
                if success ~= true or not from or not to then return end
                cached.pending = true
                if not send(c, "has_line_of_sight", from, to, function(ok, result)
                    if not valid() then return end
                    cached.pending = false
                    if not ok or not result or result.clear ~= true then cached.sent = -math.huge end
                end, nav.LOS_OPTS) then cached.pending = false end
            end
            local sent = nav.move(origin, cached.spot, safe_point, now, world, clock, get_world,
                key, nil, valid, arrived)
            return sent or (request and request.sight_key == key) or (walk and walk.sight_key == key)
        end
        return cached.pending == true
    end
    if query_blocked(c, now) or (walk and walk.trip) or request or (not walk and not idle(c)) then return false end
    local query = {key = key, world = world, sent = now, pending = true, range = range, min_range = min_range,
        target = {x = target.x, y = target.y, z = target.z}}
    sight = query
    local function valid()
        if sight ~= query or get_world() ~= world or client() ~= c then return false end
        if near(query.target, get_target()) then return true end
        sight = nil
        return false
    end
    if not send(c, "has_line_of_sight", origin, target, function(ok, result)
        if not valid() then return end
        if not ok or not result or result.clear ~= false then query.pending = false return end
        if not send(c, "find_sight_spot", target, function(found, row)
            if not valid() then return end
            query.pending = false
            if found and row and row.found and not row.already and row.spot
                and type(row.walk) == "number" and row.walk <= 35
                -- 0.67.0 (audit N9): the caller's safe_point (in a fight: also inside the tank's leash) judges the spot
                and safe_point(row.spot.x, row.spot.y, row.spot.z) then query.spot = row.spot end
        end, {range = tonumber(range) or 30, min_range = tonumber(min_range) or 8}) then query.pending = false end
    end, nav.LOS_OPTS) then query.pending = false end
    return query.pending
end

-- 0.10.17 hazard escape: one check_spots query (query only, up to 64 points, results in
-- input order; AxiomAPI check_spots / AxiomSpotResult) over a ring at ESCAPE_RADII.
-- Only spots AXIOM says are reachable on foot, within ESCAPE_MAX_WALK walked yards and
-- safe (the caller's safe_point at the returned floor height) count; the shortest walk
-- wins. gave_up rows are unknown, never picked. Returns spot, or nil plus "pending",
-- "none" (answered, nothing usable) or "unavailable" (no query could be sent).
local ESCAPE_RADII, ESCAPE_DIRS, ESCAPE_MAX_WALK, ESCAPE_TTL, ESCAPE_MOVED_SQ = {5, 8}, 8, 20, 1.5, 9
local escape_query = nil
function nav.escape_spot(origin, safe_point, now, world)
    local c = client()
    local q = escape_query
    if q and (q.client ~= c or q.world ~= world or now - q.sent > ESCAPE_TTL
        or (q.origin.x - origin.x)^2 + (q.origin.y - origin.y)^2 > ESCAPE_MOVED_SQ) then
        q, escape_query = nil, nil
    end
    if q then
        if q.pending then return nil, "pending" end
        local s = q.spot
        if s and safe_point(s.x, s.y, s.z) then return s end
        return nil, "none"
    end
    if not c or type(c.check_spots) ~= "function" or not available(c) or query_blocked(c, now) then
        return nil, "unavailable"
    end
    local points = {}
    for _, radius in ipairs(ESCAPE_RADII) do
        for step = 0, ESCAPE_DIRS - 1 do
            local theta = step * 2 * math.pi / ESCAPE_DIRS
            points[#points + 1] = { x = origin.x + radius * math.cos(theta),
                y = origin.y + radius * math.sin(theta), z = origin.z }
        end
    end
    q = { client = c, world = world, sent = now, pending = true,
        origin = { x = origin.x, y = origin.y, z = origin.z } }
    escape_query = q
    if not send(c, "check_spots", points, function(ok, rows)
        if escape_query ~= q then return end
        q.pending = false
        if not ok or type(rows) ~= "table" then return end
        local best, best_walk
        for i, row in ipairs(rows) do
            local p = points[i]
            if p and type(row) == "table" and row.reachable == true and row.gave_up ~= true
                and type(row.walk) == "number" and row.walk <= ESCAPE_MAX_WALK
                and (not best_walk or row.walk < best_walk) then
                local z = type(row.floor) == "number" and row.floor or p.z
                if safe_point(p.x, p.y, z) then best, best_walk = { x = p.x, y = p.y, z = z }, row.walk end
            end
        end
        q.spot = best
    end) then
        if escape_query == q then escape_query = nil end
        return nil, "unavailable"
    end
    if q.pending then return nil, "pending" end
    if q.spot then return q.spot end
    return nil, "none"
end

-- A dispatched trip AXIOM never started (no movement, no done) is given up
-- after TRIP_START_S - the dispatch itself proves nothing.
local TRIP_START_S = 5
local version_warned = nil
function nav.trip_active()
    local trip = walk
    if not (trip and trip.trip and trip.client == client()) then return false end
    local now = core.time()
    if not idle(trip.client) then trip.started = true
    elseif not trip.started and now - (trip.sent or now) > TRIP_START_S then
        walk = nil
        return false
    end
    return true
end

--- Cross-map trips need travel_to: AXIOM 1.35+ on WoW Forever
--- (AxiomAPI data/axiom_api.json "travel_to", since 1.35). Unknown version: no.
function nav.can_travel_maps()
    return version_at_least(1, 35) == true
end

function nav.destination_height(goal, now, done)
    local c = client()
    if not available(c) or query_blocked(c, now) then return false end
    return send(c, "get_height", goal, function(ok, result)
        if client() == c then done(ok and type(result) == "table" and result.height or nil) end
    end)
end

--- True while our AXIOM walk waits at a get-off point for us to dismount (get_dismount_needed):
--- the poll behind the dismount_needed event.
function nav.dismount_needed()
    local c = client()
    if not (walk and c and walk.client == c) then return false end
    local ok, d = call(c, "get_dismount_needed")
    return ok and type(d) == "table"
end

-- 0.64.0 (user: "find doorways inside dungeons and avoid running into walls"): is the straight line to `goal` the
-- real walk? AXIOM check_spots (query only, from where the character stands) answers `walk` (the real walk in
-- yards) and `straight`; a wall, a door frame or a pillar between makes the walk longer than the line. A line is
-- clear when the spot is reachable and walk <= straight * LINE_RATIO + LINE_SLACK. Verdicts are kept LINE_TTL s
-- per 1 yd goal cell; returns true / false, or nil while the answer is pending (or no query could be sent).
nav.LINE_RATIO, nav.LINE_SLACK, nav.LINE_TTL = 1.15, 0.75, 2
local lines, line_count = {}, 0
local function line_key(c, goal)
    return tostring(c) .. ":" .. math.floor(goal.x + 0.5) .. "," .. math.floor(goal.y + 0.5) .. "," .. math.floor(goal.z + 0.5)
end
function nav.line_clear(goal)
    local c = client()
    if not goal or not c or type(c.check_spots) ~= "function" or not available(c) then return nil end
    local t, k = clock(), line_key(c, goal)
    local e = lines[k]
    if e and t - e.at < nav.LINE_TTL then return e.clear end
    if line_count > 64 then lines, line_count = {}, 0 end
    e = { at = t }
    lines[k], line_count = e, line_count + 1
    if not send(c, "check_spots", { { x = goal.x, y = goal.y, z = goal.z } }, function(ok, rows)
        if lines[k] ~= e then return end
        local r = ok and type(rows) == "table" and rows[1] or nil
        local clear = false
        if type(r) == "table" and r.reachable == true and r.gave_up ~= true
            and type(r.walk) == "number" and type(r.straight) == "number" then
            clear = r.walk <= r.straight * nav.LINE_RATIO + nav.LINE_SLACK
        end
        e.clear, e.at = clear, clock()
    end) then
        lines[k] = nil
        return nil
    end
    return e.clear
end
function nav.forget_lines() lines, line_count = {}, 0 end

--- A straight step with no routing (AXIOM move_direct: "only a known-clear final yard
--- or two") - the death run's step through a dungeon portal.
--- 0.64.0: inside a dungeon the step goes only when nav.line_clear says the straight line is the walk (no wall,
--- door frame or pillar between); otherwise false, "blocked" (the caller routes with nav.move / move_to, through
--- the doorway) or false, "pending" (asked; try again next tick). `trusted`: the caller knows the line (the death
--- run's portal step, outside the dungeon's walking map).
function nav.direct(goal, done, trusted)
    if impaired then return false end                 -- 0.12.0: cannot move now
    local c = client()
    if not available(c) or walk or request or not idle(c) then return false end
    if policy and not trusted then
        local clear = nav.line_clear(goal)
        if clear == nil then return false, "pending" end
        if clear == false then return false, "blocked" end
    end
    local step = {client = c}
    walk = step
    if not send(c, "move_direct", goal, function(success)
        if walk ~= step then return end
        walk = nil
        if done then done(success == true) end
    end) then
        if walk == step then walk = nil end
        return false
    end
    return true
end

--- `side` ("alliance" / "horde", AXIOM walk option): whose towns and roads the route prefers;
--- nil leaves AXIOM's own inference. `mount`: the player can mount (AXIOM option mount = true:
--- the walk stops where riding can start and raises mount_here).
-- `roads` (AXIOM walk option, live docs "Walk options"): true keeps to roads, trails and the character's own
-- side's towns (an off-road yard costs 4 road yards); a number above 1 keeps to them harder.
nav.ENTRANCE_ROADS = 8
-- `zones` (0.29.0): AXIOM avoid_zones - towns whose guards attack this character (rep_zones.lua)
function nav.travel(goal, now, done, local_walk, side, mount, roads, zones)
    if impaired then return false end                 -- 0.12.0: cannot move now
    local c = client()
    if not available(c) or walk or request or now < trip_retry or query_blocked(c, now) or not idle(c) then return false end
    if not local_walk and not nav.can_travel_maps() then
        local installed = tostring(type(_G.AXIOM_NAV) == "table" and _G.AXIOM_NAV.VERSION or "unknown")
        if version_warned ~= installed then
            version_warned = installed
            log_warning("Auto Dungeon: cross-map travel needs AXIOM 1.35 or newer (travel_to); installed: " .. installed)
        end
        return false
    end
    local trip = {client = c, trip = true, sent = now}
    walk = trip
    trip_retry = now + 1
    if not send(c, local_walk and "move_to" or "travel_to", goal, function(success, reason)
        if walk ~= trip then return end
        walk = nil
        if trip.stopping then trip_retry = 0 return end
        if success then trip_retry = 0 else walk_failed(c, reason, goal, core.time(), "trip") end
        if done then done(success == true, reason) end
    end, {roads = (type(roads) == "number" and roads > 1) and roads or true, avoid_mobs = true, side = (side == "alliance" or side == "horde") and side or nil,
        mount = mount == true or nil, avoid_zones = type(zones) == "table" and #zones > 0 and zones or nil}) then
        if walk == trip then walk = nil end
        return false
    end
    if walk == trip then trip_retry = 0 end
    return true
end

-- ============================================================================
-- 0.13.0 NAVIGATION TAB (destinations.lua): queries and trip progress for the
-- user's own trips to a capital or the class trainer. AxiomAPI data/axiom_api.json:
-- find_path done(ok, AxiomPathResult{points, distance, partial}), check_spots
-- done(ok, {AxiomSpotResult{floor, floors, floors_cut_off}}), get_route /
-- get_route_step (one-based), get_travel -> AxiomTravel{phase, leg, legs, eta_s} (1.35).
-- ============================================================================

--- The AXIOM server answers and we may move.
function nav.ready()
    return not impaired and available(client())
end

--- done(yards or nil): walking length of a complete route (no partial route).
function nav.path_length(origin, goal, done)
    local c = client()
    if not available(c) then return false end
    return send(c, "find_path", origin, goal, function(ok, result)
        if client() ~= c then return end
        local length = ok == true and type(result) == "table" and not result.partial and tonumber(result.distance) or nil
        -- a route AXIOM snapped to other ground is not a route to this goal (r["end"], 10 yd)
        local finish = type(result) == "table" and result["end"]
        if length and type(finish) == "table" and type(finish.x) == "number" and type(finish.y) == "number" then
            local gz = tonumber(goal.z) or tonumber(finish.z) or 0
            if (finish.x - goal.x)^2 + (finish.y - goal.y)^2 + ((tonumber(finish.z) or gz) - gz)^2 > 100 then
                length = nil
            end
        elseif length and result.snapped then
            length = nil       -- snapped, and no usable end to check
        end
        done(length)
    end, { allow_partial = false })
end

-- 0.87.0 (follow audit Phase 4, M5): is a stand spot walkable and on the tank's floor? One check_spots query per
-- 3 yd bucket of the spot (questions: check_spots; AxiomSpotResult reachable / floor / gave_up), kept SPOT_TTL s.
-- true: reachable with its floor within SPOT_FLOOR_DZ of `floor_z`; false: unreachable or another floor; nil while
-- unknown (asked, pending, inconclusive "gave_up", or no client) - the caller then keeps its old choice.
nav.SPOT_TTL, nav.SPOT_FLOOR_DZ = 10, 2.5
function nav.spot_ok(point, floor_z)
    local c = client()
    if not point or not c or type(c.check_spots) ~= "function" or not available(c) then return nil end
    local k = tostring(c) .. ":" .. math.floor(point.x / 3) .. "," .. math.floor(point.y / 3) .. "," .. math.floor(point.z / 3)
    local t = clock()
    local e = spots[k]
    if e and t - e.at < nav.SPOT_TTL then
        if e.floor == nil then return e.ok end
        return e.ok and math.abs(e.floor - (tonumber(floor_z) or e.floor)) <= nav.SPOT_FLOOR_DZ
    end
    if spot_count > 128 then spots, spot_count = {}, 0 end
    e = { at = t }
    spots[k], spot_count = e, spot_count + 1
    if not send(c, "check_spots", { { x = point.x, y = point.y, z = point.z } }, function(ok, rows)
        if spots[k] ~= e then return end
        local r = ok == true and type(rows) == "table" and rows[1] or nil
        if type(r) ~= "table" or r.gave_up == true then e.ok = nil
        else e.ok, e.floor = r.reachable == true, tonumber(r.floor) end
        e.at = clock()
    end) then
        spots[k] = nil
        return nil
    end
    return nil
end
function nav.forget_spots() spots, spot_count = {}, 0 end

-- 0.87.0 (M6): the walking distance to a goal (find_distance, questions: find_distance; AxiomDistanceResult distance /
-- reached), asked at most once per ROUTE_GAP_S and only while the goal stays within ROUTE_GAP_DRIFT of the asked one.
-- nil while unknown. A tank 12 yd away through a wall but 60 yd round a hairpin answers 60.
nav.ROUTE_GAP_S, nav.ROUTE_GAP_DRIFT = 1, 3
function nav.route_gap(origin, goal)
    local c = client()
    if not origin or not goal or not c or type(c.find_distance) ~= "function" or not available(c) then return nil end
    local t = clock()
    local q = gap_q
    local fresh = q and q.client == c and (q.goal.x - goal.x) ^ 2 + (q.goal.y - goal.y) ^ 2 + (q.goal.z - goal.z) ^ 2
        <= nav.ROUTE_GAP_DRIFT ^ 2
    if fresh and t - q.at < nav.ROUTE_GAP_S then return q.yd end
    local entry = { client = c, at = t, goal = { x = goal.x, y = goal.y, z = goal.z }, yd = fresh and q.yd or nil }
    gap_q = entry
    send(c, "find_distance", { x = origin.x, y = origin.y, z = origin.z }, entry.goal, function(ok, r)
        if gap_q ~= entry then return end
        entry.yd = (ok == true and type(r) == "table" and r.reached == true) and tonumber(r.distance) or nil
    end)
    return entry.yd
end

--- done(heights): the ground heights AXIOM knows at point, nearest to point.z first.
function nav.floors(point, done)
    local c = client()
    if not available(c) then return false end
    return send(c, "check_spots", { { x = point.x, y = point.y, z = point.z } }, function(ok, rows)
        if client() ~= c then return end
        local row = ok == true and type(rows) == "table" and rows[1] or nil
        local out, seen = {}, {}
        local function add(z)
            if type(z) == "number" and math.abs(z) < 20000 and not seen[z] then out[#out + 1], seen[z] = z, true end
        end
        if type(row) == "table" then
            add(row.floor)
            for _, z in ipairs(type(row.floors) == "table" and row.floors or {}) do add(z) end
            for _, z in ipairs(type(row.floors_cut_off) == "table" and row.floors_cut_off or {}) do add(z) end
        end
        table.sort(out, function(a, b) return math.abs(a - point.z) < math.abs(b - point.z) end)
        done(out)
    end)
end

--- Yards left along the route AXIOM walks, from origin; nil without a route.
function nav.route_left(origin)
    local c = client()
    local ok_r, route = call(c, "get_route")
    local ok_s, step = call(c, "get_route_step")
    if not ok_r or not ok_s or type(route) ~= "table" or #route == 0 or type(step) ~= "number" or not origin then
        return nil
    end
    local previous, total = origin, 0
    for i = math.max(1, math.min(math.floor(step), #route)), #route do
        local p = route[i]
        total = total + math.sqrt((p.x - previous.x)^2 + (p.y - previous.y)^2 + (p.z - previous.z)^2)
        previous = p
    end
    return total
end

--- AXIOM's estimate of the seconds a travel_to trip has left; nil when it gives none.
function nav.travel_eta()
    local ok, status = call(client(), "get_travel")
    local eta = ok and type(status) == "table" and tonumber(status.eta_s) or nil
    if eta and eta >= 0 and eta < math.huge then return eta end
end

return nav
