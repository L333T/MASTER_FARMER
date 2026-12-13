-- Underwater travel for Polestar Questing: 3D dive approach and breath recovery.
--
-- AXIOM (docs.axiombot.net, walking / questions / underwater):
--   client:get_water()            -> { swimming, submerged, breath_ms, max_ms, depth, up_ms, swimming_up_down, ... }
--   client:swim_up(done?, opts?)  -> opts.z (target height; none = the surface), opts.timeout_ms;
--                                    ok: "surfaced" / "reached"; not ok: "blocked" "timeout" "not_swimming" "cancelled"
--   client:swim_down(z?, done?)   -> z (none = the floor); ok: "reached" / "floor";
--                                    not ok: "timeout" "not_swimming" "left_water" "cancelled"
--   move_to(place{x,y,z}, done, { swim = "bottom" })  swims the straight slant down to a submerged place.
-- Core (live stub core.lua):
--   core.character.is_swimming()  -> boolean
--   core.character.get_breath()   -> { active, value, max, scale, paused }  (value / max in ms).
--     active == false is a successful answer: no breath timer runs (the meter is gone).
--     A call that raises, or a table without a boolean `active`, is a FAILED read.
--
-- BREATH: at or below LOW_FRACTION (25 %) of the bar the approach is suspended and the player is
-- sent up with one swim_up. Recovery ends only when a successful read says the meter is gone.
-- The step / goal / target the player was working on are compared before and after (SW.set_context).
--
-- 0.1.45 (2026-12-08, "watch the breath meter ... without dying"; core and AXIOM declarations re-read):
--   * SWIMMING: core.character.is_swimming() (local player, normalized boolean); when it cannot answer, the unit's own
--     game_object:is_swimming() (core 2.135+), then AXIOM get_water().swimming (nil = the game cannot tell).
--   * BREATH: core.character.get_breath() first; a failed read falls back to AXIOM get_water() breath_ms / max_ms /
--     running ("the bar now" / "the full bar").
--   * FATIGUE: core.character.get_fatigue() (core 2.217+, checked as a function first): the open sea's EXHAUSTION timer
--     kills when it runs out. While it runs the walk is stopped and the player swims ON THE SURFACE
--     (move_to swim = "surface") back to the last place it was not running; it ends when the timer is gone.
--   * BLOCKED: a swim_up that ends "blocked" (under a dock or a hull) or "timeout" is not repeated straight up: the next
--     request is move_to (swim = "surface") to the last place the player had air.
local SW = {}

local Axiom = require("movement/axiom")
local okR, R = pcall(require, "movement/core")
if not okR then R = nil end

SW.LOW_FRACTION = 0.25
SW.RETRY_GAP = 2.0           -- s between two surfacing requests
SW.REQUEST_TTL = 25          -- s: a request without an answer is dead (AXIOM's own timeout is 20 s)
SW.CAP_S = 90                -- s: safety stop when no successful read ever says the meter is gone
SW.DIVE_GAP = 1.0            -- s between two dive requests that ended
SW.DIVE_REFRESH_Z = 2.0      -- yd: a target that moved this far vertically gets a new request
SW.MARGIN_MS = 6000          -- AXIOM's underwater example: surface at breath < up_ms * 1.5 + 6000
SW.UP_FACTOR = 1.5
SW.MAX_FRACTION = 0.9        -- the surfacing threshold never exceeds this share of the bar
SW.WORK_MS = 4000            -- time allowed at a dive target (interact / loot / cast)
SW.SWIM_YPS = 4.7            -- yd/s when AXIOM gives no swim_speed
SW.SAMPLE_GAP = 1.0          -- s between two samples of the last place with air / without fatigue
SW.FATIGUE_RETRY = 3.0       -- s between two fatigue retreat requests that ended
SW.FATIGUE_CAP_S = 120       -- s: safety stop of a fatigue retreat

local fat = nil              -- the fatigue retreat under way
local last_air = nil         -- { x, y, z, t }: the last place the player was not under water
local last_safe = nil        -- { x, y, z, t }: the last place no fatigue timer ran
local last_dry = nil         -- 0.1.66: { x, y, z, t }: the last place the player stood out of the water (not swimming)

local rec = nil              -- the breath recovery under way
local dive = nil             -- the vertical move under way
local dive_block_until = 0
local dive_warned = nil
local nav_ref = nil
local context_fn = nil
local resume_hooks = {}
SW.last_resume = nil

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function now_s()
    if R and R.now then return R.now() end
    return core and core.time and core.time() or 0
end

local function trail(fmt, ...)
    if R and R.trail then R.trail("swim", fmt, ...) end
end

--- The player is in the water (swim physics). core.character.is_swimming first; the unit's own is_swimming, then
--- AXIOM get_water().swimming only when it cannot answer.
function SW.swimming()
    local ch = core and core.character
    if type(ch) == "table" and type(ch.is_swimming) == "function" then
        local ok, v = pcall(ch.is_swimming)
        if ok and type(v) == "boolean" then return v end
    end
    local me = R and R.me and R.me()
    if me then
        local v = call(function() return me:is_swimming() end)
        if type(v) == "boolean" then return v end
    end
    local client = Axiom.client()
    local water = client and Axiom.water(client)
    return type(water) == "table" and water.swimming == true
end

--- Fully under the water: AXIOM get_water().submerged, else the unit's own is_submerged.
function SW.submerged()
    local client = Axiom.client()
    local water = client and Axiom.water(client)
    if type(water) == "table" and type(water.submerged) == "boolean" then return water.submerged end
    local me = R and R.me and R.me()
    if me then
        local v = call(function() return me:is_submerged() end)
        if v == true then return true end
    end
    return false
end

--- Underwater travel rules apply (the player is deep in the water).
function SW.underwater() return SW.swimming() and SW.submerged() end

--- No product jump now (in the water a jump is a swim up).
function SW.no_jump() return SW.swimming() end

function SW.breathing_buff() return false end
function SW.surface_z() return nil end
function SW.request_land() return false end
function SW.land_wanted() return false end
function SW.water_breathing_combat() return false end
function SW.water_targets() return false end

--- Surfacing for air (or swimming out of the open sea's fatigue) owns movement.
function SW.rising() return rec ~= nil or fat ~= nil end

-- ----------------------------------------------------------------------------
-- breath
-- ----------------------------------------------------------------------------
--- "active", info | "inactive" | "unknown". inactive = a SUCCESSFUL read says no breath timer runs.
local function read_timer(fn)
    local ok, b = pcall(fn)
    if not ok or type(b) ~= "table" or type(b.active) ~= "boolean" then return "unknown" end
    if b.active == false then return "inactive" end
    local v, m = tonumber(b.value), tonumber(b.max)
    if not v or not m or v ~= v or m ~= m or m <= 0 then return "unknown" end
    return "active", { value = v, max = m, fraction = v / m, paused = b.paused == true, scale = tonumber(b.scale) }
end

--- 0.1.45: AXIOM's own breath answer (get_water: breath_ms "the bar now", max_ms "the full bar", running), used only
--- when the core read fails. "unknown" when AXIOM does not say either.
local function axiom_breath()
    local client = Axiom.client()
    local w = client and Axiom.water(client)
    if type(w) ~= "table" then return "unknown" end
    if w.running == false then return "inactive" end
    local v, m = tonumber(w.breath_ms), tonumber(w.max_ms)
    if w.running ~= true or not v or not m or v ~= v or m ~= m or m <= 0 then return "unknown" end
    return "active", { value = v, max = m, fraction = v / m, paused = false, source = "axiom" }
end

function SW.read_breath()
    local ch = core and core.character
    if type(ch) ~= "table" or type(ch.get_breath) ~= "function" then return axiom_breath() end
    local state, info = read_timer(ch.get_breath)
    if state == "unknown" then return axiom_breath() end
    return state, info
end

--- 0.1.45: the open sea's EXHAUSTION timer (core.character.get_fatigue, core 2.217+). Same answers as read_breath;
--- "unknown" on a core without it.
function SW.read_fatigue()
    local ch = core and core.character
    if type(ch) ~= "table" or type(ch.get_fatigue) ~= "function" then return "unknown" end
    return read_timer(ch.get_fatigue)
end

local function here_point(now)
    if not R or not R.here then return nil end
    local x, y, z = R.here()
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    return { x = x, y = y, z = z or 0, t = now }
end

--- 0.1.94 (log 2026-12-12 20:49-04:20, 43 deaths in Bluegill Marsh): a dead player or a ghost is not "standing on dry
--- ground" - the ghost walks ON the water on its corpse run, and that spot became last_dry ("swimming back to dry ground 0 yd
--- away" after every resurrect, then the rest was dropped). unit:is_dead() / unit:is_ghost() (game_object stub).
local function dead_or_ghost()
    local me = R and R.me and R.me()
    if not me then return false end
    return call(function() return me:is_dead() end) == true or call(function() return me:is_ghost() end) == true
end

--- The last place with air / without fatigue, sampled every SAMPLE_GAP s.
local function sample(now)
    if not last_air or now - last_air.t >= SW.SAMPLE_GAP then
        if not SW.swimming() or not SW.submerged() then last_air = here_point(now) or last_air end
    end
    if not fat and (not last_safe or now - last_safe.t >= SW.SAMPLE_GAP) then
        if SW.read_fatigue() ~= "active" then last_safe = here_point(now) or last_safe end
    end
    if (not last_dry or now - last_dry.t >= SW.SAMPLE_GAP) and not dead_or_ghost() and not SW.swimming() then
        last_dry = here_point(now) or last_dry
    end
end
function SW.last_air() return last_air end
--- 0.1.66 (log 2026-12-09 19:57: 19% health, 1% mana, in the water - "cannot sit down" - and the next murloc pulled): the last
--- place the player stood on dry ground, sampled every SAMPLE_GAP s while not swimming. resting.lua swims back to it.
function SW.last_dry() return last_dry end
function SW.last_safe() return last_safe end

--- The breath (ms) at or below which the player must surface: the larger of 25 % of the bar and AXIOM's rule
--- up_ms * 1.5 + 6 s (up_ms = the straight swim to the surface from here), never above 90 % of the bar.
-- 0.1.93 / Party 0.2.75 (Phase 4, I22): surface with at least this much breath left (Polestar surfaces at 10 s)
SW.SURFACE_MS = 10000
function SW.threshold(max, up_ms)
    local low = max * SW.LOW_FRACTION
    up_ms = tonumber(up_ms)
    if up_ms and up_ms == up_ms and up_ms > 0 then
        local need = up_ms * SW.UP_FACTOR + SW.MARGIN_MS
        if need > low then low = need end
    end
    if low < SW.SURFACE_MS then low = SW.SURFACE_MS end
    local cap = max * SW.MAX_FRACTION
    if low > cap then low = cap end
    return low
end

function SW.is_low(info, up_ms)
    return info ~= nil and info.value <= SW.threshold(info.max, up_ms) + 1e-9
end

--- fn() -> { step = , goal = , guid = } : what the quest engine is working on right now.
function SW.set_context(fn) context_fn = type(fn) == "function" and fn or nil end
--- fn(same, before, after) runs once when a recovery ends.
function SW.on_resume(fn)
    if type(fn) == "function" then resume_hooks[#resume_hooks + 1] = fn end
end

local function snapshot()
    if not context_fn then return nil end
    local ok, v = pcall(context_fn)
    if ok and type(v) == "table" then return { step = v.step, goal = v.goal, guid = v.guid } end
    return nil
end

local function same_context(a, b)
    if a == nil and b == nil then return true end
    if a == nil or b == nil then return false end
    return a.step == b.step and a.goal == b.goal and a.guid == b.guid
end

local function finish_recovery(now)
    local before, after = rec.snapshot, snapshot()
    local same = same_context(before, after)
    SW.last_resume = { same = same, before = before, after = after, at = now }
    trail("breath meter gone after %.1f s - %s", now - rec.started,
        same and "resuming the same step, goal and target" or "the step / goal / target changed - not resuming the old one")
    rec = nil
    dive = nil
    for i = 1, #resume_hooks do pcall(resume_hooks[i], same, before, after) end
end

local function send_surface(client, now)
    local prev = rec.request
    local req = { sent = now }
    rec.request = req
    rec.sends = rec.sends + 1
    local function finished(success, reason)
        if rec == nil or rec.request ~= req then return end
        req.done, req.ok, req.reason = true, success == true, reason
        req.t = now_s()
    end
    -- 0.1.45: straight up was refused (a dock, a hull, a cave roof): swim along the surface route to the last air
    local roofed = prev and prev.done and not prev.ok and not prev.lateral
        and (prev.reason == "blocked" or prev.reason == "timeout")
    if roofed and last_air and type(Axiom.move_to) == "function" then
        req.lateral = true
        trail("swim_up ended %s - swimming to the last place with air (%.0f, %.0f, %.0f)", tostring(prev.reason),
            last_air.x, last_air.y, last_air.z)
        local ok = Axiom.move_to(client, { x = last_air.x, y = last_air.y, z = last_air.z }, finished, { swim = "surface" })
        if ok then return end
        req.lateral = nil
    end
    local ok = Axiom.swim_up(client, finished)
    if not ok then req.done, req.ok, req.t = true, false, now end
end

local function player_gone()
    local me = R and R.me and R.me()
    if not me then return false end
    local dead = call(function() return me:is_dead() end)
    return dead == true
end

--- 0.1.45: fatigue retreat. Returns true while it owns movement.
local function fatigue_tick(client, now, enabled)
    local state, info = SW.read_fatigue()
    if fat then
        if not enabled or player_gone() then
            local f = fat
            fat = nil
            if f and client and Axiom.owns(client) then Axiom.stop(client) end
            return false
        end
        if state == "inactive" then
            trail("fatigue gone after %.1f s - questing resumes", now - fat.started)
            fat = nil
            if client and Axiom.owns(client) then Axiom.stop(client) end
            return false
        end
        if now - fat.started >= SW.FATIGUE_CAP_S then
            pcall(core.log_warning, "Polestar Questing: fatigue retreat gave up after " .. SW.FATIGUE_CAP_S .. " s")
            fat = nil
            return false
        end
        local req = fat.request
        local need = req == nil or (req.done and now - (req.t or req.sent) >= SW.FATIGUE_RETRY)
            or (not req.done and now - req.sent >= SW.REQUEST_TTL)
        if need and client and fat.dest then
            local r = { sent = now }
            fat.request = r
            fat.sends = fat.sends + 1
            local ok = Axiom.move_to(client, { x = fat.dest.x, y = fat.dest.y, z = fat.dest.z }, function(success, reason)
                if fat == nil or fat.request ~= r then return end
                r.done, r.ok, r.reason, r.t = true, success == true, reason, now_s()
            end, { swim = "surface" })
            if not ok then r.done, r.ok, r.t = true, false, now end
        end
        return true
    end
    if not enabled or not client or state ~= "active" or not info then return false end
    if info.paused then return false end
    if info.scale and info.scale > 0 then return false end      -- already refilling: the player is heading back
    if not last_safe then
        if not SW._fatigue_warned then
            SW._fatigue_warned = true
            pcall(core.log_warning, "Polestar Questing: fatigue timer running and no safe place known")
        end
        return false
    end
    fat = { started = now, sends = 0, dest = last_safe }
    trail("fatigue at %.0f%% (%.0f ms) - swimming back on the surface to (%.0f, %.0f)", info.fraction * 100, info.value,
        last_safe.x, last_safe.y)
    if nav_ref then nav_ref.stop("open sea fatigue", true) end
    return fatigue_tick(client, now, enabled)
end

function SW.fatigue_state()
    if not fat then return nil end
    return { started = fat.started, sends = fat.sends, dest = fat.dest }
end

function SW.tick(now, nav, enabled)
    nav_ref = nav or nav_ref
    local client = Axiom.client()
    sample(now)
    if rec then
        if not enabled or player_gone() then
            SW.reset()
            return false
        end
        if rec.client ~= client then rec.client, rec.request = client, nil end
        local state = SW.read_breath()
        if state == "inactive" then
            finish_recovery(now)
            return false
        end
        if state == "unknown" then
            rec.failed_reads = rec.failed_reads + 1
            if not rec.warned then
                rec.warned = true
                pcall(core.log_warning, "Polestar Questing: breath read failed while surfacing; staying in recovery")
            end
        end
        if now - rec.started >= SW.CAP_S then
            pcall(core.log_warning, "Polestar Questing: breath recovery gave up after " .. SW.CAP_S .. " s without a breath read")
            SW.reset()
            return false
        end
        if client and SW.submerged() then
            local req = rec.request
            local dead_request = req and not req.done and now - req.sent >= SW.REQUEST_TTL
            local can_retry = req == nil or dead_request
                or (req.done and now - (req.t or req.sent) >= SW.RETRY_GAP)
            if can_retry then
                -- our own walk is stopped first; if AXIOM has not released it after RETRY_GAP, swim_up replaces it
                if req == nil and Axiom.owns(client) and now - rec.started < SW.RETRY_GAP then
                    if nav_ref then nav_ref.stop("low underwater breath", true) end
                else
                    send_surface(client, now)
                end
            end
        end
        return true
    end

    if not enabled or not client then return false end
    local state, info = SW.read_breath()
    -- low breath comes first (it kills sooner under water); the open sea's fatigue next
    if state ~= "active" or not SW.is_low(info, (Axiom.water(client) or {}).up_ms) then
        if fatigue_tick(client, now, enabled) then return true end
    end
    if state ~= "active" then return false end
    local water = Axiom.water(client)
    local up_ms = type(water) == "table" and water.up_ms or nil
    if not SW.is_low(info, up_ms) then return false end
    SW.start_recovery(client, now, info, up_ms)
    return true
end

--- Begin surfacing for air (also used by the dive gate).
function SW.start_recovery(client, now, info, up_ms)
    rec = { client = client, started = now, sends = 0, failed_reads = 0, snapshot = snapshot() }
    if fat then fat.request = nil end              -- the fatigue walk is stopped for air; it is sent again after
    trail("breath at %.0f%% (%.0f of %.0f ms, surface at %.0f ms, up_ms %s) - surfacing", info.fraction * 100, info.value, info.max,
        SW.threshold(info.max, up_ms), tostring(up_ms))
    if dive then dive = nil end
    if nav_ref then nav_ref.stop("low underwater breath", true) end
    if not Axiom.owns(client) then send_surface(client, now) end
end

function SW.reset()
    local attempt = rec
    rec = nil
    fat = nil
    dive = nil
    dive_block_until = 0
    if attempt and Axiom.client() == attempt.client and Axiom.owns(attempt.client) then
        Axiom.stop(attempt.client)
    end
end

--- Surfacing state for tests and the debug view.
function SW.recovery_state()
    if not rec then return nil end
    return { started = rec.started, sends = rec.sends, failed_reads = rec.failed_reads, snapshot = rec.snapshot }
end

-- ----------------------------------------------------------------------------
-- 3D approach
-- ----------------------------------------------------------------------------
local function xyz(p)
    if type(p) ~= "table" then return nil end
    local x, y, z = tonumber(p.x), tonumber(p.y), tonumber(p.z)
    if x and y and z and x == x and y == y and z == z then return x, y, z end
end

--- Distance in yards, depth included.
function SW.distance3(hx, hy, hz, x, y, z)
    return math.sqrt((x - hx) ^ 2 + (y - hy) ^ 2 + (z - hz) ^ 2)
end

--- Vertical phase of an underwater approach. `dest` {x, y, z} is where the object / enemy IS;
--- `range` is the distance (3D) at which the player may act on it.
--- Returns true when this module handles movement this tick (the player is within range, or a
--- swim_down / swim_up toward the target's depth runs), false when the caller should walk
--- (move_to keeps the depth: swim = "bottom").
function SW.dive_step(dest, range)
    if rec then return true end                       -- surfacing for air has priority
    if not SW.swimming() then dive = nil return false end
    local x, y, z = xyz(dest)
    if not x or not R or not R.here then return false end
    local hx, hy, hz = R.here()
    if not hx or not hz then return false end
    range = tonumber(range) or 4
    if range < 2 then range = 2 end
    local flat = R.dist2(hx, hy, x, y)
    local d3 = SW.distance3(hx, hy, hz, x, y, z)
    local client = Axiom.client()
    if d3 <= range then                               -- there: nothing to walk
        if dive and client and Axiom.owns(client) then Axiom.stop(client) end
        dive = nil
        return true
    end
    if flat > range or not client then dive = nil return false end
    -- horizontally above / below the target but out of reach vertically
    local now = now_s()
    if now < dive_block_until then return false end
    local dir = (z < hz) and "down" or "up"
    -- a swimmer ON the surface only dives; going up to a ledge is the walk's business
    if dir == "up" and not SW.submerged() then return false end
    if dir == "down" and SW.dive_gate(client, now, hz, z) then return true end
    local margin = math.min(range * 0.5, 2.5)
    local goal_z = (dir == "down") and (z + margin) or (z - margin)
    local need = not dive or dive.dir ~= dir or math.abs(dive.z - goal_z) >= SW.DIVE_REFRESH_Z
        or (dive.done and now - (dive.t or dive.sent) >= SW.DIVE_GAP)
        or (not dive.done and now - dive.sent >= SW.REQUEST_TTL)
    if not need then return true end
    if nav_ref then nav_ref.stop("diving to the target", true) end
    local req = { dir = dir, z = goal_z, sent = now }
    dive = req
    local function finished(success, reason)
        if dive ~= req then return end
        req.done, req.ok, req.reason, req.t = true, success == true, reason, now_s()
        if not success and (reason == "not_swimming" or reason == "left_water" or reason == "blocked") then
            dive_block_until = now_s() + 3
        end
    end
    local sent
    if dir == "down" then
        sent = Axiom.swim_down(client, goal_z, finished)
    else
        sent = Axiom.swim_up(client, finished, { z = goal_z })
    end
    if not sent then dive = nil dive_block_until = now + 3 return false end
    return true
end

--- Is there air for the trip to height z and back? true = the dive waits: a surfacing for air has been started.
--- A target too deep for one whole bar is dived at anyway (the low-breath rule brings the player up again).
function SW.dive_gate(client, now, hz, z)
    local state, info = SW.read_breath()
    if state ~= "active" or not info then return false end          -- the meter is gone / unreadable: dive
    local water = Axiom.water(client)
    local speed = type(water) == "table" and tonumber(water.swim_speed) or nil
    if not speed or speed ~= speed or speed <= 0 then speed = SW.SWIM_YPS end
    local up_ms = type(water) == "table" and tonumber(water.up_ms) or 0
    local extra_ms = math.max(0, hz - z) / speed * 1000
    local need = extra_ms + SW.WORK_MS + (up_ms + extra_ms) * SW.UP_FACTOR + SW.MARGIN_MS
    if info.value >= need then return false end
    if info.max < need then
        if not dive_warned or now - dive_warned > 60 then
            dive_warned = now
            trail("target at z %.0f needs %.0f ms of air, the bar holds %.0f - diving anyway", z, need, info.max)
        end
        return false
    end
    trail("not enough air for z %.0f (%.0f of %.0f ms needed) - surfacing first", z, info.value, need)
    SW.start_recovery(client, now, info, up_ms)
    return true
end

function SW.diving() return dive ~= nil and not dive.done end

return SW
