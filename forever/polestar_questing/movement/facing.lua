-- ============================================================================
-- Master Farmer - Polestar Questing
-- movement/facing.lua - combat enemy facing with the Movement Handler (1.2.81)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: 1.2.81
-- ============================================================================
-- Combat facing uses the declared Movement Handler position API. Native targets
-- are checked only during the update pass; the handler retains an owned vec3.
-- Position snapshots refresh during the original lock lifetime, then release.
-- The existing render callback pumps on_render once; travel is AXIOM Navigation.
-- audit M3 (2026-11-28): never turn the character while an AXIOM walk runs (AGENTS 5;
-- AXIOM stop: "confirm is_moving()==false before another driver acts"). A stop that
-- movement/nav deferred leaves the walk running: the turn waits for a later tick.

local R = require("movement/core")

local FA = {}

FA.TURN_DEG = 40             -- off the facing by more than this: face
FA.FACE_RANGE = 45           -- yd
FA.GAP = 0.25                -- s between two lock requests
FA.REFRESH = 0.15            -- a lock with this much left is renewed (same target, still off)
FA.LOCK_MIN, FA.LOCK_MAX = 0.5, 1.2
FA.STEP_DEG = 60             -- 1.2.83: a turn larger than this is made in steps of this size (never a single snap)
FA.STEP_LOCK = 0.3           -- s each step's look-at position is held
FA.ERR_S = 4                 -- s a client facing refusal keeps the "face at once" mode
FA.stats = { locks = 0, refused_fast = 0, casts = 0, releases = 0 }

local lock = nil             -- { guid, until_t, t }
local last_req = -1e9
local said_t = -1e9
local handler, handler_tried = nil, false

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function valid(unit)
    if unit == nil then return false end
    local ok, yes = pcall(function() return unit:is_valid() end)
    return ok and yes == true
end

-- The framework pumps its handler independently too. Never give that handler a
-- native unit to retain: it may despawn before the framework's next callback.
local function face_snapshot(h, unit, duration)
    if not valid(unit) then return false end
    local ok, position = pcall(function()
        local p = unit:get_position()
        local x, y, z = R.xyz(p)
        if not x then return nil end
        local vec3 = require("common/geometry/vector_3")
        return vec3.new(x, y, z)
    end)
    if not ok or not position then return false end
    return pcall(h.look_at_position, h, duration, 0, position)
end

--- The Movement Handler, or nil when it cannot be loaded here.
local function mh()
    if handler_tried then return handler end
    handler_tried = true
    local ok, m = pcall(require, "common/utility/movement_handler")
    if ok and type(m) == "table" then handler = m end
    return handler
end

function FA.available() return mh() ~= nil end

--- True while a walk of ours has not reported done, or the shared client still moves.
function FA.walk_running()
    local ok, ax = pcall(require, "movement/axiom")
    if not ok or type(ax) ~= "table" or type(ax.client) ~= "function" then return false end
    local c = ax.client()
    if not c then return false end
    -- 0.1.32 (audit INT-02): an unknown motion state counts as a walk (defer the turn)
    if type(ax.maybe_moving) == "function" then return ax.owns(c) == true or ax.maybe_moving(c) == true end
    return ax.owns(c) == true or ax.moving(c) == true
end

--- Once per render frame (main's render callback): the handler processes its delays and auto-resume.
function FA.pump()
    local h = mh()
    if not h or type(h.on_render) ~= "function" then return false end
    return pcall(h.on_render, h) == true
end

local function casting(player)
    return safe(player.is_casting_spell, player) == true or safe(player.is_channelling_spell, player) == true
end

local function off_angle(player, x, y)
    local pp = safe(player.get_position, player)
    local rot = safe(player.get_rotation, player)
    local px, py = R.xyz(pp)
    if not px or type(rot) ~= "number" then return nil end
    local diff = math.abs(((math.atan2(y - py, x - px) - rot + math.pi) % (2 * math.pi)) - math.pi)
    return math.deg(diff)
end

--- Degrees between the player's facing and `unit` (0 = straight ahead), nil when unreadable.
function FA.off(player, unit)
    if not valid(player) or not valid(unit) then return nil end
    local x, y = R.xyz(safe(unit.get_position, unit))
    if not x then return nil end
    return off_angle(player, x, y)
end

--- Did the client refuse a swing / cast for facing in the last ERR_S seconds?
local function face_refused()
    local EV = package.loaded["events"]
    if type(EV) ~= "table" or type(EV.face_error_since) ~= "function" then return false end
    local ok, izi = pcall(require, "common/izi_sdk")
    local now = (ok and type(izi) == "table" and type(izi.now) == "function") and safe(izi.now) or R.now()
    return safe(EV.face_error_since, now - FA.ERR_S) == true
end

--- Who to face: the fight's target when valid, else the nearest hostile attacking the player (or nil).
function FA.pick(player, target)
    if not valid(player) then return nil end
    if target and R.alive(target) and safe(player.can_attack, player, target) ~= false then return target end
    local tg = package.loaded["targeting"]
    if type(tg) == "table" and type(tg.threats) == "function" then
        local list = safe(tg.threats, player, 25)
        if type(list) == "table" then
            for i = 1, #list do
                if R.alive(list[i]) then return list[i] end
            end
        end
    end
    return nil
end

local function trail(fmt, ...)
    local t = R.now()
    if t - said_t < 1.0 then return end
    said_t = t
    R.trail("front", fmt, ...)
end

local function lock_for(angle)
    local f = math.min(1, math.max(0, (angle or 0) / 180))
    return FA.LOCK_MIN + (FA.LOCK_MAX - FA.LOCK_MIN) * f
end

--- Face the fight's target (or the nearest attacker when it is gone). True when a lock was asked or is running; false when nothing
--- was needed (already facing it) or it is not possible. `seconds` forces the lock length.
function FA.face(player, target, seconds)
    local h = mh()
    if not h or not valid(player) then FA.release("invalid player") return false end
    if R.resting or R.backpedal_until then return false end
    if FA.walk_running() then
        FA.stats.walk_waits = (FA.stats.walk_waits or 0) + 1
        return false
    end
    local unit = FA.pick(player, target)
    if not unit then FA.release("invalid target") return false end
    local t = R.now()
    local tp = safe(unit.get_position, unit)
    local tx, ty = R.xyz(tp)
    local pp = safe(player.get_position, player)
    local px, py = R.xyz(pp)
    if not tx or not px then return false end
    local d = R.dist2(px, py, tx, ty)
    if d > FA.FACE_RANGE then return false end
    local ang = off_angle(player, tx, ty)
    local refused = face_refused()
    if not ang then return false end
    if ang <= FA.TURN_DEG and not refused then
        return lock ~= nil and t < lock.until_t                      -- already facing it: nothing to ask
    end
    -- 2026-12-06 (log 20:43-20:44, Polestar Questing 0.1.22, mage at 4 yd): a refused swing kept the "face at once" mode
    -- for 4 s, so a look-at at 0-1 degrees off was asked every 0.25 s through the whole Frostbolt. Another look-at at the
    -- angle already held changes nothing; while a cast or channel runs it waits until the cast ends.
    if ang <= FA.TURN_DEG and casting(player) then return lock ~= nil and t < lock.until_t end
    local guid = safe(unit.get_guid, unit)
    -- a lock for this target that still has time left is not asked again
    if lock and lock.guid == guid and (lock.until_t - t) > FA.REFRESH and not refused then return true end
    if (t - last_req) < FA.GAP then return lock ~= nil and t < lock.until_t end
    local len = tonumber(seconds) or lock_for(ang)
    -- 1.2.83 STEPPED TURNS (log 17:37:50: a 118 degree look-at snap + a cast in the same frame, the last thing before the connection
    -- dropped - the 8th disconnect of the day, three of them within a second of a large turn + a cast): a turn over STEP_DEG is not
    -- one instant rotation but a look-at toward a point STEP_DEG round from the player's CURRENT heading, held STEP_LOCK s; the
    -- next request (GAP s later) sees the new heading and steps again, so a half turn takes about three steps (0.75 s)
    if ang > FA.STEP_DEG and not refused then
        local rot = safe(player.get_rotation, player)
        if type(rot) == "number" then
            local want = math.atan2(ty - py, tx - px)
            local diff = ((want - rot + math.pi) % (2 * math.pi)) - math.pi
            local lim = math.rad(FA.STEP_DEG)
            local stepd = math.max(-lim, math.min(lim, diff))
            local hd = rot + stepd
            local okv, vec3 = pcall(require, "common/geometry/vector_3")
            local pt = { x = px + math.cos(hd) * 10, y = py + math.sin(hd) * 10, z = (pp and pp.z) or 0 }
            if okv and type(vec3) == "table" and type(vec3.new) == "function" then pt = vec3.new(pt.x, pt.y, pt.z) end
            local oks = pcall(h.look_at_position, h, FA.STEP_LOCK, 0, pt)
            if oks then
                last_req = t
                lock = { guid = guid, until_t = t + FA.STEP_LOCK, t = t, stepped = true }
                FA.stats.steps = (FA.stats.steps or 0) + 1
                trail("facing %s: turning %.0f degrees in steps of %d (%.0f yd)", tostring(safe(unit.get_name, unit) or "the target"), ang,
                    FA.STEP_DEG, d)
                local fr = package.loaded["actlog"]
                if fr and type(fr.note) == "function" then fr.note("face_step", string.format("%.0f", ang)) end
                return true
            end
        end
    end
    local ok = face_snapshot(h, unit, len)
    if not ok then return false end
    last_req = t
    lock = { guid = guid, unit = unit, until_t = t + len, t = t, refresh_t = t }
    FA.stats.locks = FA.stats.locks + 1
    if refused then FA.stats.refused_fast = FA.stats.refused_fast + 1 end
    trail("facing %s (%.0f degrees off, %.0f yd) - look-at lock %.1f s%s", tostring(safe(unit.get_name, unit) or "the target"), ang, d, len,
        refused and ", the client refused a swing / cast for facing" or "")
    local fr = package.loaded["actlog"]
    if fr and type(fr.note) == "function" then fr.note("face_lock", string.format("%.0f", ang)) end
    return true
end

--- Face an owned position snapshot through the existing Movement Handler.
function FA.for_position(player, position, duration)
    local h = mh()
    if not h or not valid(player) then return false end
    local ok, snapshot = pcall(function()
        local x, y, z = R.xyz(position)
        for _, v in ipairs({x, y, z}) do
            if type(v) ~= "number" or v ~= v or math.abs(v) == math.huge then return nil end
        end
        if x == nil or y == nil or z == nil then return nil end
        return require("common/geometry/vector_3").new(x, y, z)
    end)
    if not ok or not snapshot then return false end
    if FA.walk_running() then return false end
    duration = math.max(0.1, math.min(tonumber(duration) or 0.5, 12))
    if not pcall(h.look_at_position, h, duration, 0, snapshot) then return false end
    last_req = R.now()
    lock = { until_t = last_req + duration, t = last_req }
    return true
end

--- Face the target for the cast and request a light movement pause when needed.
function FA.for_cast(player, target, cast_time)
    local h = mh()
    if not h or not valid(player) or not valid(target) or not R.alive(target) then
        FA.release("invalid cast target")
        return false
    end
    cast_time = tonumber(cast_time) or 0
    if cast_time <= 0 then return FA.face(player, target) end
    if FA.walk_running() then return false end
    local len = cast_time + 0.2
    local ok = face_snapshot(h, target, len)
    if not ok then return false end
    last_req = R.now()
    lock = { guid = safe(target.get_guid, target), unit = target, until_t = last_req + len, t = last_req, refresh_t = last_req }
    FA.stats.casts = FA.stats.casts + 1
    if safe(player.is_moving, player) == true and type(h.pause_movement_light) == "function" then
        pcall(h.pause_movement_light, h, len)
    end
    return true
end

--- The fight is over / a combat release / a halt / a rest: the camera is the player's again.
function FA.release(why)
    if not lock then return false end
    lock = nil
    local h = mh()
    if h and type(h.unlock_look_at) == "function" then pcall(h.unlock_look_at, h) end
    FA.stats.releases = FA.stats.releases + 1
    return true
end

function FA.locked() return lock ~= nil and R.now() < lock.until_t end

--- Called from the existing update pass, before the render pump can use a stale target.
function FA.tick()
    if not lock then return end
    local now = R.now()
    if now >= lock.until_t or (lock.unit and not valid(lock.unit)) then
        FA.release("expired or invalid target")
    elseif FA.walk_running() then
        FA.release("a walk started")
    elseif lock.unit and now - (lock.refresh_t or now) >= 0.1 then
        if not face_snapshot(mh(), lock.unit, lock.until_t - now) then
            FA.release("position unavailable")
        else
            lock.refresh_t = now
        end
    end
end

function FA.state()
    local h = mh()
    if h and type(h.get_state) == "function" then return safe(h.get_state, h) end
    return nil
end

function FA.reset()
    FA.release("reset")
    lock, last_req, said_t = nil, -1e9, -1e9
    FA.stats = { locks = 0, refused_fast = 0, casts = 0, releases = 0 }
end

return FA
