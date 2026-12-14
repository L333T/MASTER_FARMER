-- Auto BG: leader lookup and follow state. Travel is owned by navsm and its Sentinel adapter.
local follow = {}
local ilog = require("ialog")

local STAND_YD    = 3.0    -- stand still this close
local SCAN_GAP    = 2.0    -- name scans

local SHARED_JITTER   = 0.25   -- max per-character offset added to every gap
local BACKOFF_MAX     = 8.0
follow.SHARED_CONFIG  = { request_timeout = 8.0, down_after_failures = 6, avoid_ask_every = 0.4 }
follow.DEFAULT_CONFIG = { request_timeout = 3.0, down_after_failures = 3, avoid_ask_every = 0.2 }


follow.MODE_TARGET, follow.MODE_FOCUS, follow.MODE_NAME = 1, 2, 3

follow.state = "idle"      -- idle | searching | following | paused

local unit = nil            -- the unit being followed (cached object)
local last_goal = nil       -- { x, y, z } of the last path asked for
local last_issue = -1e9
local walking = false       -- a follow move_to of ours is running
local walk_token = 0
local driver_input = false
local standing = false      -- stopped inside STAND_YD (stop() sent once)
local scan_t = -1e9
local logged = {}
local backoff_until, backoff_step = -1e9, 0
-- BREADCRUMBS (1.4.0): the leader's own positions, recorded while it moves
local crumbs = {}           -- { {x,y,z}, ... } oldest first
local crumbs_sent = 0
local CRUMB_STEP = 3.0      -- yd the leader moves before a new crumb
local CRUMB_MAX = 200
local CRUMB_JUMP = 40.0     -- yd in one sample: a teleport / hearth - start again
local CRUMB_REACH = 2.5     -- yd: a crumb this close is behind us
local TRAIL_REISSUE = 0.75  -- s between two trail updates while walking
local jitter = nil              -- per-character offset, from the player name
local shared_applied = false

local opts_fn = {
    mode = function() return follow.MODE_TARGET end,
    name = function() return "" end,
    distance = function() return STAND_YD end,
    shared = function() return true end,
}
local BEHIND_STAND = 2.5   -- yards: standing on the "behind" point

local function log(msg) core.log("[Auto BG] " .. msg) end

local function log_once(key, msg)
    if logged[key] then return end
    logged[key] = true
    log(msg)
end

---Hook for the menu: mode() 1..3, name() string, distance() yards.
function follow.bind(mode_fn, name_fn, distance_fn, shared_fn)
    opts_fn.mode, opts_fn.name = mode_fn, name_fn
    if distance_fn then opts_fn.distance = distance_fn end
    if shared_fn then opts_fn.shared = shared_fn end
end

---Where to stand. Up to STAND_YD: the leader itself (stand inside STAND_YD).
---Further: a point `yd` behind the leader by its facing (get_rotation), or,
---when that cannot be read, `yd` from the leader on the line towards us.
---@return table goal, number stand_radius
function follow.goal_for(leader_pos, my_pos, facing)
    local yd = tonumber(opts_fn.distance()) or STAND_YD
    if yd <= STAND_YD then return leader_pos, STAND_YD end
    if type(facing) == "number" then
        return { x = leader_pos.x - math.cos(facing) * yd, y = leader_pos.y - math.sin(facing) * yd,
            z = leader_pos.z }, BEHIND_STAND
    end
    local dx, dy = my_pos.x - leader_pos.x, my_pos.y - leader_pos.y
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 0.1 then return leader_pos, yd end
    return { x = leader_pos.x + dx / len * yd, y = leader_pos.y + dy / len * yd, z = leader_pos.z }, BEHIND_STAND
end

-- ---------------------------------------------------------------- player ---
local me_cache_t, me_cache = -1, nil

---The local player. On WoW Forever get_local_player() can be nil in the
---world, so the "player" token is tried next. Cached per core.time().
function follow.me()
    local ok_t, t = pcall(core.time)
    t = ok_t and t or 0
    if t == me_cache_t and me_cache then
        local ok, valid = pcall(function() return me_cache:is_valid() end)
        if ok and valid == true then return me_cache end
    end
    me_cache_t, me_cache = t, nil
    local ok1, p1 = pcall(function() return core.object_manager.get_local_player() end)
    if ok1 and p1 then
        me_cache = p1
        return p1
    end
    local ok2, p2 = pcall(function() return core.object_manager.get_object_from_guid("player") end)
    if ok2 and p2 then
        me_cache = p2
        return p2
    end
    return nil
end

local function m(obj, name, ...)
    if obj == nil then return nil end
    local ok_get, fn = pcall(function()
        -- Unit methods, item helpers and plain test doubles share this helper.
        -- Native units declare is_valid; expired lookups are protected too.
        local valid = obj.is_valid
        if name ~= "is_valid" and type(valid) == "function" and valid(obj) ~= true then return nil end
        return obj[name]
    end)
    if not ok_get or type(fn) ~= "function" then return nil end
    local ok, value = pcall(fn, obj, ...)
    if not ok then return nil end
    if name == "get_position" and value then
        local copied, pos = pcall(function() return { x = value.x, y = value.y, z = value.z or 0 } end)
        return copied and pos or nil
    end
    return value
end
follow.m = m

--- 3.11.1 (API audit): a vec3 (common/geometry/vector_3) for helpers that declare
--- `point: vec3` (unit_helper:get_enemy_list_around, evade_helper:is_point_safe);
--- get_position above hands back a plain { x, y, z } copy. The table itself when
--- vector_3 cannot be loaded.
local v3mod = nil
function follow.vec3(p)
    if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return p end
    if v3mod == nil then
        local ok, v3 = pcall(require, "common/geometry/vector_3")
        v3mod = (ok and type(v3) == "table" and type(v3.new) == "function") and v3 or false
    end
    if not v3mod then return p end
    local ok, v = pcall(v3mod.new, p.x, p.y, tonumber(p.z) or 0)
    return (ok and type(v) == "table") and v or p
end

function follow.alive(u)
    return u ~= nil and m(u, "is_valid") == true and m(u, "is_dead") ~= true
end

function follow.player_dead(p)
    return m(p, "is_dead") == true or m(p, "is_ghost") == true
end

function follow.dist(a, b)
    local pa, pb = m(a, "get_position"), m(b, "get_position")
    if not pa or not pb then return nil end
    local dx, dy, dz = pa.x - pb.x, pa.y - pb.y, pa.z - pb.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function d2(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

---Same unit? Object identity, then GUID equality, then name + position
---(GUIDs are userdata on some clients and a fresh read need not be ==).
function follow.same(a, b)
    if a == nil or b == nil then return false end
    local ga, gb = m(a, "get_guid"), m(b, "get_guid")
    return ga ~= nil and gb ~= nil and ga == gb
end

-- -------------------------------------------------------------- Sentinel ---
-- 2.22.0 (Sentinel port): the navigation client comes from sentinel.lua, the one
-- module that touches _G.SentinelNavClient. Nil when the library is missing or
-- this game has no maps there (MASTER_FARMER.nav). Auto BG writes no navigation
-- Sentinel's UI owns its tuning and the launcher its server and map set.
-- claim_driver / release_driver stay as no-ops for their callers (bgnav.lua).
local S = require("axiom")

function follow.nav()
    local c = S.usable()
    return c
end

follow.EXACT_CONFIG = {}
function follow.claim_driver() end
function follow.release_driver() end

---Seconds added to every re-path gap for this character (0..SHARED_JITTER),
---the same every session, so two accounts do not ask the server in lockstep.
function follow.jitter()
    if jitter then return jitter end
    local me = follow.me()
    local nm = me and follow.m(me, "get_name") or nil
    if type(nm) ~= "string" or nm == "" then return 0 end
    local h = 0
    for i = 1, #nm do h = (h * 31 + nm:byte(i)) % 1000003 end
    jitter = (h % 1000) / 1000 * SHARED_JITTER
    return jitter
end

---A server answer for one of our paths: back off on server trouble.
function follow.note_server(code, now)
    if code == "server_timeout" or code == "server_down" then
        backoff_step = math.min(backoff_step + 1, 4)
        backoff_until = now + math.min(BACKOFF_MAX, 2 ^ (backoff_step - 1))
    elseif code ~= "cancelled" then
        backoff_step, backoff_until = 0, -1e9
    end
end

function follow.backing_off(now) return now < backoff_until end

function follow.server_ok()
    local c = follow.nav()
    return c ~= nil and S.server_up(c)
end

-- 2.22.0: navsm.lua owns every Sentinel walk and stop (stops deferred on a fresh
-- leg there); this module stops nothing itself.
local function stop_client() end

-- ---------------------------------------------------------------- roster ---
--- 2.14.0 (review: get_party_members is not in the Core API stub): our party /
--- battleground raid as { name, object } records. get_party_members stays first - it
--- answers on the live TBC client (10-21 log: the frozen ladder switched members by
--- it). Without it: core.object_manager.get_party_frames() (game objects, us left
--- out) and every visible player reading is_party_member (the battleground raid).
--- `object` is nil for a member out of object range.
function follow.party_records()
    local out, seen = {}, {}
    local function add(name, obj)
        if type(name) ~= "string" or name == "" or seen[name:lower()] then return end
        seen[name:lower()] = true
        out[#out + 1] = { name = name, object = obj }
    end
    local ok_p, party = pcall(function() return core.object_manager.get_party_members() end)
    if ok_p and type(party) == "table" then
        for i = 1, #party do
            local r = party[i]
            if type(r) == "table" then add(r.name, r.object) end
        end
    end
    if #out > 0 then return out end
    local me = follow.me()
    local ok_f, frames = pcall(function() return core.object_manager.get_party_frames() end)
    if ok_f and type(frames) == "table" then
        for i = 1, #frames do
            local u = frames[i]
            if u ~= nil and not follow.same(u, me) then add(m(u, "get_name"), u) end
        end
    end
    local ok_v, list = pcall(function() return core.object_manager.get_visible_objects() end)
    if ok_v and type(list) == "table" then
        for i = 1, #list do
            local u = list[i]
            if u ~= nil and m(u, "is_player") == true and m(u, "is_party_member") == true and not follow.same(u, me) then
                add(m(u, "get_name"), u)
            end
        end
    end
    return out
end

-- ---------------------------------------------------------------- target ---
---1.5.1: a living player named `want` (party members first, then every
---visible object), nearest first. Throttled by SCAN_GAP.
local function find_player(me, want)
    if type(want) ~= "string" or want == "" then return nil end
    local lw = want:lower()
    local function named(u)
        local n = m(u, "get_name")
        return type(n) == "string" and n:lower() == lw
    end
    -- 1.5.5: get_party_members returns ROSTER RECORDS (core.lua stub:
    -- party_member { name, object, ... }, object nil when out of object
    -- range), not game objects - the old code asked each record for
    -- get_name / is_valid and never matched anyone.
    local party = follow.party_records()                 -- 2.14.0
    do
        for i = 1, #party do
            local r = party[i]
            local rn = type(r) == "table" and r.name or nil
            if type(rn) == "string" and rn:lower() == lw then
                local u = r.object
                if u ~= nil and follow.alive(u) and not follow.same(u, me) then return u, "party" end
                -- In the party but out of object range: a scan cannot find them either.
                return nil
            end
        end
    end
    local ok, list = pcall(function() return core.object_manager.get_visible_objects() end)
    if not ok or type(list) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if follow.alive(u) and m(u, "is_player") == true and named(u) and not follow.same(u, me) then
            local d = follow.dist(me, u)
            if d and (not best_d or d < best_d) then best, best_d = u, d end
        end
    end
    return best, best and "visible" or nil
end

---1.5.1: the sender of the last accepted order (commands.lua) - followed when
---the Follow mode itself finds nobody (no target, no focus, no name).
follow.leader_hint = nil
function follow.set_leader_hint(name)
    if type(name) ~= "string" or name == "" then return end
    name = name:match("^([^%-]+)") or name                -- "Name-Realm" -> "Name"
    if follow.leader_hint ~= name then
        follow.leader_hint = name
        ilog.info("leader hint: %s (sender of an accepted order)", name)
    end
end

local by_mode_raw
local function by_mode(me)
    local u, how = by_mode_raw(me)
    if u then return u, how end
    -- nobody by the mode: the master who gave us orders
    local ok_t, now = pcall(core.time)
    now = ok_t and now or 0
    if follow.leader_hint and now - scan_t >= SCAN_GAP then
        scan_t = now
        local h, where = find_player(me, follow.leader_hint)
        if h then return h, "order sender (" .. tostring(where) .. ")" end
    end
    return nil
end

by_mode_raw = function(me)
    local mode = opts_fn.mode() or follow.MODE_TARGET
    if mode == follow.MODE_TARGET then
        local t = m(me, "get_target")
        -- 1.5.1: a PLAYER target only - a targeted mob is not the leader
        if follow.alive(t) and not follow.same(t, me) and m(t, "is_player") == true then return t, "target" end
        return nil
    end
    if mode == follow.MODE_FOCUS then
        -- Focus is nil on some Forever builds; that is expected.
        local ok, f = pcall(function() return core.input.get_focus() end)
        if ok and follow.alive(f) then return f end
        local ok2, f2 = pcall(function() return core.object_manager.get_object_from_guid("focus") end)
        if ok2 and follow.alive(f2) then return f2, "focus" end
        return nil
    end
    -- Name: exact get_name() match, living units, at most every SCAN_GAP s.
    local want = opts_fn.name() or ""
    if want == "" then return nil end
    local ok_t, now = pcall(core.time)
    now = ok_t and now or 0
    if now - scan_t < SCAN_GAP then return nil end
    scan_t = now
    local ok, list = pcall(function() return core.object_manager.get_visible_objects() end)
    if not ok or type(list) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if follow.alive(u) and m(u, "get_name") == want and not follow.same(u, me) then
            local d = follow.dist(me, u)
            if d and (not best_d or d < best_d) then best, best_d = u, d end
        end
    end
    return best, best and "name" or nil
end

---The unit being followed (the leader), or nil.
function follow.target() return unit end

---Names that may give orders while NOT following yet (bot idle): the last
---leader followed, the Custom Name box, and our current target when it is a
---player. Lower-case.
function follow.trusted_names()
    local out = {}
    local function add(n)
        if type(n) == "string" and n ~= "" then out[#out + 1] = n:lower() end
    end
    add(follow.last_leader_name)
    add(opts_fn.name())
    add(follow.leader_hint)
    -- 1.5.1: anyone in our party (party chat already is; whispers too)
    -- 1.5.5: roster records carry .name (core.lua stub party_member)
    for _, r in ipairs(follow.party_records()) do add(r.name) end      -- 2.14.0
    local me = follow.me()
    local t = me and m(me, "get_target") or nil
    if t and m(t, "is_player") == true and not follow.same(t, me) then add(m(t, "get_name")) end
    return out
end

-- ---------------------------------------------------------------- control --
function follow.active() return follow.state ~= "idle" end
---Inside the set range and stopped (rotation: eat / drink only then).
function follow.standing_now() return follow.state == "following" and standing == true end
---The recorded trail (draw.lua, tests).
function follow.crumbs() return crumbs end
function follow.paused() return follow.state == "paused" end

function follow.start()
    ilog.info("follow start (state %s)", tostring(follow.state))
    if follow.state == "paused" then
        follow.state = unit and "following" or "searching"
    elseif follow.state == "idle" then
        follow.state = "searching"
        unit, last_goal, walking = nil, nil, false
        scan_t = -1e9
        crumbs, crumbs_sent = {}, 0
    end
    last_issue, standing = -1e9, false
    follow.claim_driver()
    log("follow started")
end

function follow.stop()
    if follow.state ~= "idle" then ilog.info("follow stop") end
    if walking or follow.state ~= "idle" then stop_client() end
    walking, last_goal, unit = false, nil, nil
    crumbs, crumbs_sent = {}, 0
    walk_token = walk_token + 1
    follow.state = "idle"
    follow.release_driver()
    log("follow stopped")
end

function follow.toggle_pause()
    if follow.state == "idle" then return end
    if follow.state == "paused" then
        follow.state = unit and "following" or "searching"
        last_issue = -1e9
        log("follow resumed")
    else
        follow.state = "paused"
        if walking then stop_client() end
        walking, last_goal = false, nil
        walk_token = walk_token + 1
        log("follow paused")
    end
end

---A command took movement: forget our walk so a fresh path is asked for
---once the order ends.
function follow.reset_path()
    walking, last_goal, last_issue = false, nil, -1e9
    walk_token = walk_token + 1
end

-- ------------------------------------------------------------------ tick ---
---@param now number core.time()
---@param busy boolean a command owns movement: no move_to this tick
function follow.tick(now, busy)
    if follow.state == "idle" or follow.state == "paused" then return end
    local me = follow.me()
    if not me or follow.player_dead(me) then return end

    -- Keep the cached unit while it is valid and alive; drop it otherwise.
    if unit and not follow.alive(unit) then
        if walking then stop_client() end
        walking, last_goal, unit = false, nil, nil
        walk_token = walk_token + 1
    end
    if not unit then
        local how
        unit, how = by_mode(me)
        if not unit then
            follow.state = "searching"
            local mode = opts_fn.mode() or follow.MODE_TARGET
            local t = m(me, "get_target")
            ilog.write("searching", 5, "searching: mode %s, target %s (%s), name box '%s', order sender %s",
                mode == 1 and "Target" or (mode == 2 and "Focus" or "Name"),
                tostring(t and m(t, "get_name") or "none"), t and (m(t, "is_player") == true and "player" or "not a player") or "-",
                tostring(opts_fn.name() or ""), tostring(follow.leader_hint or "none"))
            return            -- a one-tick miss never stops a good walk
        end
        local nm = m(unit, "get_name")
        if type(nm) == "string" and nm ~= "" then follow.last_leader_name = nm end
        log("following " .. tostring(nm or "?"))
        ilog.info("following %s (found by %s)", tostring(nm or "?"), tostring(how or "?"))
    end
    follow.state = "following"
    if busy then return end

    -- Auto BG navsm.follow walks after allies (Sentinel move_to, retargeted at most
    -- once a second); this tick only finds and reports the leader.
    if not follow.nav() then
        log_once("no_nav", "AXIOM navigation is not available - cannot walk")
    end
end

---Status for the menu / HUD.
function follow.status()
    local me = follow.me()
    local name = unit and m(unit, "get_name") or nil
    local d = (me and unit) and follow.dist(me, unit) or nil
    return follow.state, name, d
end

return follow
