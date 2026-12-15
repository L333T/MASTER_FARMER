-- ============================================================================
-- Master Farmer - Polestar Party
-- follow: the leash and the follow request of a follower (required as "party/follow")
-- ============================================================================
-- It decides WHERE a follower walks and WHEN a new request is due. It sends nothing: Task 12 gives `move` to the AXIOM adapter
-- (movement.approach_to(point, false, "party")). The module calls no core function. Its only outside inputs are the members it is
-- handed (a Member's `unit` is read with is_valid() / get_position(), pcall-guarded), the injected world_from_map and the `now`
-- argument (seconds on the product clock; there is no other clock).
--
--   follow.new(opts) -> F
--     opts.world_from_map(map_id, map_x, map_y) -> world_x, world_y, continent|nil
--         Task 12 binds core.game_ui.get_world_pos_from_map_pos(map_id, vec2(map_x, map_y)), which returns `vec2 world_xy`
--         (no z) and `continent_id` (0 = unknown; core.lua.txt:1641). The binding unpacks the vec2 into two numbers.
--     opts.same_continent(map_id, continent) -> boolean|nil     optional
--         true/false: is that map (and the continent world_from_map reported for it) on MY continent; nil = cannot tell.
--   F:step(decision, me, leader, now, leash) -> { move = {x,y,z}|nil, stop = boolean, opts = { avoid_mobs = true }|nil, note = string }
--     leash  the leash's outer edge L (10..20 yd, settings.party_leash; nil = 15): every distance is C.ranges(L) (0.2.39: the
--            follower keeps between ranges.inner = 8 yd and L, at ranges.goal behind the leader)
--     move   (0.2.46: behind a WALKING leader, the leader's own position - THE PURSUIT below) the goal point, ranges(L).goal yd from the leader at the leader's height (the follower's own height for a map-only
--            leader): BEHIND a walking leader on its line of travel (follow-up C: the follower walks the leader's way and arrives
--            facing its direction of travel), else on the line leader -> follower. It is given only when a request is due; Task 12
--            passes it to client:move_to(move, done, r.opts).
--     opts   present exactly when move is: the AXIOM option table of the "Follow a unit" recipe (avoid_mobs keeps off other mobs).
--     stop   true ONCE when a request this module issued is still pending and the follower no longer has to walk (it is within
--            ranges(L).stop of the goal and ranges(L).rest of the leader, or the decision left "follow", or this client became
--            the leader). Task 12 turns it into
--            stopping a walk THIS product started; it never stops a walk it did not start.
--   THE PURSUIT (0.2.46): behind a WALKING leader the move aims at the leader itself; a follower starts beyond ranges.goal +
--   C.TRAIL_START and its walk is stopped within ranges.goal of the leader (it trails without stop-and-go).
--   THE LEASH HYSTERESIS (0.2.39 band): a follower that is not walking starts beyond L or nearer than ranges.inner (8 yd: it steps
--   back out) of a standing leader; a walk of ours goes
--   on (re-aimed under the cadence / shift rules) until the follower is within ranges(L).stop of the goal AND between ranges.inner
--   and ranges(L).rest (halfway between the goal and L) from the leader. Stopping short of L means the leader's next step does not start a walk at once
--   (the follow-up C stop-and-go on one ring).
--   THE DIRECTION OF TRAVEL: the leader's position is sampled on every step; a move of at least TRAVEL_MIN yd (and at most
--   TRAVEL_MAX: a jump is no direction) within HEADING_KEEP s gives its direction. A follower AHEAD of the leader (the leader walks
--   towards it) keeps the goal on its own side, never walking through the leader to its back. Nothing here turns the player.
--     note   why there is no move (diagnostics, one fixed word): "issued" "no_decision" "not_following" "no_leader" "leader_unknown"
--            "no_self_position" "near" "cadence" "unchanged" "other_continent" "continent_unknown" "issued_approx_z" "map_position_unknown"
--            "map_position_stale" "leader_starting" (0.2.46).
--   F:approach(me, place, now, within, goal) -> the same result shape as step (0.2.45): walk to `goal` yd from a place (a member,
--                      a corpse) until within `within` yd of it, at ANY distance (corpse / rest gathers, a fighting member)
--   F:finished(ok)     the walk of the last request is over (done() fired with any outcome) or the caller never dispatched it
--                      (AXIOM unavailable): nothing is pending and the goal is forgotten, so the next step may ask again even if
--                      the leader did not move. The cadence clock is kept, so retries stay MOVE_CADENCE apart. `ok` is not used.
--   F:reset()          forget the pending request, the last goal and the cadence clock (product start, unload, party change).
--   F:locate(member)   -> { x, y, z|nil, source = "unit"|"map", continent|nil, map_id } or nil.
--                         "unit": the member's game object is in range, so x,y,z are exact.
--                         "map":  out of object range: x,y from world_from_map, NO z (the map has no height). Only for a plausible
--                                 map position (0 < x <= 1, 0 < y <= 1).
--
-- Which decisions move: action "follow" of a follower. Every other action (advance, wait, assist, do, turnin, recover) and the
-- roles "leader" and "solo" never move.
--
-- The recipe is the AXIOM "Follow a unit" page: move_to at most every MOVE_CADENCE s, a goal that shifted less than MOVE_MIN_SHIFT
-- yd from the last ISSUED one is not asked again (AXIOM ignores it anyway), a re-aimed move_to does not stop the walk, so no
-- stop is requested while the goal is still being followed.
--
-- AXIOM place format (getting-started---axiom-docs.txt:86): "Places are the game's world coordinates in yards: a table
-- { x = ..., y = ..., z = ... } or a vec3." Every move_to example carries z, "arrived" is measured "height included"
-- (walk-commands---axiom-docs.txt:65), and nowhere is z optional. A z-less place is therefore NOT sent.
--
-- A leader out of object range is known only by its map position (no z). Ruling: when it is fresh (member.seen_at within
-- FOLLOW_MAP_FRESH s), plausible (0 < map_x <= 1, 0 < map_y <= 1; (0,0) is "no data") and on my continent, the same cadence /
-- shift / pending rules apply and the move uses the FOLLOWER'S OWN z (note "issued_approx_z"). Once the leader is in object range
-- the normal branch re-aims at the exact z by itself.
-- 0.2.49 (user 2026-12-11: "recode any Follower logic remove any minimum distance settings"): THE BAND, THE PURSUIT and THE
-- DIRECTION OF TRAVEL above are replaced by one rule with fixed distances (party/constants ranges(), no leash slider):
--   a follower that is not walking starts a walk when it is farther than ranges().leash (15 yd) from the leader; the walk aims
--   ranges().goal (4 yd) short of the leader on the follower's side (re-aimed under the cadence / shift rules - a re-aimed
--   move_to does not stop the walk, so a walking leader is trailed without stop-and-go) and is stopped once the follower is within
--   goal + stop (6.5 yd) of the leader. There is no inner edge: a follower near the leader is never sent back out.
--   Behind a WALKING leader (sampled at most every 0.3 s, >= C.LEADER_MOVING yd/s, kept C.MOTION_KEEP s) it starts beyond
--   C.FOLLOW_TRAIL (8 yd) and aims at the leader itself, stopped only within ranges().goal: at one run speed a follower that
--   waited for 15 yd would trail at 15 + its start lag and hold the leader's 15 yd wait (tests/test_polestar_party_pursuit_0246).
--   The leash argument of step() is ignored (kept so callers need not change).
-- ============================================================================

local C = require("party/constants")

local follow = {}
follow.__index = follow

local reported = {}

--- Report an error once per place (AGENTS.md section 4: not every frame).
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] follow " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        local ok = pcall(errorlog.error, "follow." .. where, tostring(err))
        if ok then return end
    end
    if type(core) == "table" then
        pcall(function() if type(core.log_error) == "function" then core.log_error(msg) end end)
    end
end

local function finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

--- Game objects and positions come from the client as userdata, tests use tables: both can be indexed.
local function indexable(v)
    local t = type(v)
    return t == "table" or t == "userdata"
end

--- A call on a unit, guarded: the value or nil.
-- PP 0.2.99 (speed): the method is read without a closure per call
local function index_of(t, k) return t[k] end
local function unit_call(unit, method)
    if not indexable(unit) then return nil end
    local okf, fn = pcall(index_of, unit, method)
    if not okf then report("unit." .. method, fn) return nil end
    if type(fn) ~= "function" then return nil end
    local ok, value = pcall(fn, unit)
    if ok then return value end
    report("unit." .. method, value)
    return nil
end

--- x, y, z of a valid game object, or nil.
local function unit_position(unit)
    if unit_call(unit, "is_valid") ~= true then return nil end
    local p = unit_call(unit, "get_position")
    if not indexable(p) then return nil end
    local okp, x, y, z = pcall(function() return p.x, p.y, p.z end)
    if not okp then report("position", x) return nil end
    if not (finite(x) and finite(y) and finite(z)) then return nil end
    return x, y, z
end

function follow.new(opts)
    opts = type(opts) == "table" and opts or {}
    local self = setmetatable({}, follow)
    self.world_from_map = type(opts.world_from_map) == "function" and opts.world_from_map or nil
    self.same_continent = type(opts.same_continent) == "function" and opts.same_continent or nil
    self.pending = false         -- a request issued by this module has not been reported finished or stopped
    self.last_goal = nil         -- { x, y } of the last ISSUED request
    self.last_at = nil           -- `now` of the last ISSUED request
    self.cache = nil             -- the last world_from_map answer, for the same map position
    self.sample = nil            -- 0.2.49: { key, x, y, t } the leader's last position sample (its motion)
    self.moving_at = nil         -- 0.2.49: `now` the leader was last seen walking
    return self
end

function follow:reset()
    self.pending, self.last_goal, self.last_at, self.cache = false, nil, nil, nil
    self.sample, self.moving_at = nil, nil
end

--- 0.2.49: is the leader walking? Its position is sampled at most every MOTION_SAMPLE s; a leader that covered LEADER_MOVING
--- yd/s or more (and no more than MOTION_JUMP yd: a teleport / flight is no walk) is walking for MOTION_KEEP s after that.
local MOTION_SAMPLE, MOTION_JUMP = 0.3, 40
function follow:leader_moving(key, x, y, now)
    local s = self.sample
    if not s or s.key ~= key or now < s.t then
        self.sample, self.moving_at = { key = key, x = x, y = y, t = now }, nil
        return false
    end
    if now - s.t >= MOTION_SAMPLE then
        local dx, dy = x - s.x, y - s.y
        local moved = math.sqrt(dx * dx + dy * dy)
        if moved <= MOTION_JUMP and moved / (now - s.t) >= C.LEADER_MOVING then self.moving_at = now end
        if moved > MOTION_JUMP then self.moving_at = nil end
        self.sample = { key = key, x = x, y = y, t = now }
    end
    return self.moving_at ~= nil and now - self.moving_at <= C.MOTION_KEEP
end

--- The walk of the last request is over (any outcome, or the caller never dispatched it). Nothing is pending any more and the
--- goal is forgotten, so the next step may ask again even when the leader did not move. `last_at` is kept on purpose: the cadence
--- still spaces the retries of a walk that failed, ended short of the goal or was skipped.
function follow:finished(ok)
    self.pending = false
    self.last_goal = nil
end

--- World x, y (and the continent) of a map position through the injected function; nil when it answers nothing usable.
function follow:world_xy(map_id, mx, my)
    local c = self.cache
    if c and c.map_id == map_id and c.mx == mx and c.my == my then return c.x, c.y, c.continent end
    if not self.world_from_map then return nil end
    local ok, x, y, continent = pcall(self.world_from_map, map_id, mx, my)
    if not ok then report("world_from_map", x) return nil end
    if not (finite(x) and finite(y)) then return nil end
    if not finite(continent) then continent = nil end
    self.cache = { map_id = map_id, mx = mx, my = my, x = x, y = y, continent = continent }
    return x, y, continent
end

--- A usable map position: both 0 < v <= 1. (0,0) is "no data" in the roster, not a place.
local function plausible_map(mx, my)
    return finite(mx) and finite(my) and mx > 0 and mx <= 1 and my > 0 and my <= 1
end

function follow:locate(member)
    if type(member) ~= "table" then return nil end
    local x, y, z = unit_position(member.unit)
    if x then return { x = x, y = y, z = z, source = "unit", map_id = member.map_id } end
    if finite(member.map_id) and member.map_id > 0 and plausible_map(member.x, member.y) then
        local wx, wy, continent = self:world_xy(member.map_id, member.x, member.y)
        if wx then return { x = wx, y = wy, z = nil, source = "map", continent = continent, map_id = member.map_id } end
    end
    return nil
end

--- true / false / nil (unknown): is a map-only leader on my continent?
function follow:on_my_continent(me, leader, loc)
    if finite(me.map_id) and me.map_id == leader.map_id then return true end
    if self.same_continent then
        local ok, answer = pcall(self.same_continent, leader.map_id, loc.continent)
        if not ok then report("same_continent", answer) return nil end
        if answer == true or answer == false then return answer end
    end
    return nil
end

local function result(note, move, stop)
    local r = { move = move, stop = stop == true, note = note }
    if move then r.opts = { avoid_mobs = true } end
    return r
end

--- A follower that has to stop what it started: the stop is emitted once.
function follow:release(note)
    if self.pending then
        self.pending = false
        self.last_goal = nil                                                 -- last_at stays: a flapping decision keeps the cadence
        return result(note, nil, true)
    end
    return result(note, nil, false)
end

function follow:step(decision, me, leader, now, leash)
    if type(decision) ~= "table" then return result("no_decision") end
    if not finite(now) then now = 0 end
    if decision.action ~= "follow" or decision.role == "leader" or decision.role == "solo" then
        return self:release("not_following")
    end
    if type(me) ~= "table" or type(leader) ~= "table" or me.key == leader.key then return result("no_leader") end

    local loc = self:locate(leader)
    if not loc then
        if finite(leader.x) or finite(leader.y) then return result("map_position_unknown") end
        return result("leader_unknown")
    end
    local approx = loc.source == "map"
    if approx then
        -- Out of object range: the map position has no height, so the move uses the follower's own z (see the header).
        if not (finite(leader.seen_at) and now - leader.seen_at <= C.FOLLOW_MAP_FRESH) then return result("map_position_stale") end
        local same = self:on_my_continent(me, leader, loc)
        if same == false then return result("other_continent") end
        if same == nil then return result("continent_unknown") end
    end

    local mx, my, mz = unit_position(me.unit)
    if not mx then return result("no_self_position") end

    local R = C.ranges()
    local dx, dy = mx - loc.x, my - loc.y
    local d = math.sqrt(dx * dx + dy * dy)
    -- 0.2.49: a STANDING leader: start beyond R.leash (15), aim R.goal (4) short of it, stop within R.goal + R.stop (6.5).
    -- A WALKING leader (both run at one speed, so a follower that waits for 15 yd trails at 15 + its start lag for the whole walk
    -- and keeps the leader's 15 yd wait flapping): start beyond FOLLOW_TRAIL (8) and aim AT the leader (AXIOM's arrival never
    -- ends the walk early); it is stopped only within R.goal of it, and by the standing rule once the leader stands.
    local moving = self:leader_moving(leader.key, loc.x, loc.y, now)
    if moving then
        if self.pending then
            if d <= R.goal then return self:release("near") end
        elseif d <= C.FOLLOW_TRAIL then
            return self:release("near")
        end
        -- 0.2.51 (log 2026-12-11: 1,273 walk requests in 27 min, one every 0.5 s behind a walking leader): a running walk is
        -- re-aimed only once the leader has moved C.MOVING_SHIFT yd (AXIOM keeps walking to the last goal meanwhile)
        return self:issue(loc.x, loc.y, approx and mz or loc.z, now, approx, self.pending and C.MOVING_SHIFT or nil)
    end
    if self.pending then
        if d <= R.goal + R.stop then return self:release("near") end
    elseif d <= R.leash then
        return self:release("near")
    end
    if d <= 0 then return self:release("near") end
    local gx, gy = loc.x + dx / d * R.goal, loc.y + dy / d * R.goal  -- R.goal short of the leader, on my side
    return self:issue(gx, gy, approx and mz or loc.z, now, approx)
end

--- The cadence / shift rules of the "Follow a unit" recipe, then the request (shared by step and approach).
function follow:issue(gx, gy, gz, now, approx, min_shift)
    local last, at = self.last_goal, self.last_at
    if at and now >= at and now - at < C.MOVE_CADENCE then return result("cadence") end
    if last then
        local sx, sy = gx - last.x, gy - last.y
        if math.sqrt(sx * sx + sy * sy) < (min_shift or C.MOVE_MIN_SHIFT) then return result("unchanged") end
    end
    self.pending = true
    self.last_goal = { x = gx, y = gy }
    self.last_at = now
    return result(approx and "issued_approx_z" or "issued", { x = gx, y = gy, z = gz })
end

--- 0.2.45 (user 2026-12-10: "allow a party member to path to another party member even if the party member is further away
--- than the setting"; corpse and rest gathers): walk to `goal` yd from a place - a member's locate() answer or a corpse
--- { x, y, z|nil } - and stand within `within` yd of it. NO distance cap. A walk starts beyond `within`; a walk of ours goes on
--- until the follower is within `within` (then the stop is emitted once). A place with no height uses my own z ("issued_approx_z").
--- The same cadence / shift / pending rules as step(); it never turns the player.
function follow:approach(me, place, now, within, goal)
    if not finite(now) then now = 0 end
    if type(me) ~= "table" or type(place) ~= "table" or not finite(place.x) or not finite(place.y) then
        return result("no_place")
    end
    within = finite(within) and within or C.GATHER_WITHIN
    goal = finite(goal) and goal or math.min(C.GATHER_GOAL, within)
    local mx, my, mz = unit_position(me.unit)
    if not mx then return result("no_self_position") end
    local dx, dy = mx - place.x, my - place.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d <= within then return self:release("near") end
    local gx, gy = place.x + dx / d * goal, place.y + dy / d * goal       -- on my side of the place
    local approx = not finite(place.z)
    return self:issue(gx, gy, approx and mz or place.z, now, approx)
end

return follow
