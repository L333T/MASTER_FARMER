-- ============================================================================
-- Master Farmer - Polestar Questing
-- movement/locks.lua - rest, cast, channel and loot holds; backpedal
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================
-- HOLDS go through movement/nav N.pause(reason) / N.resume(reason) (1.10.0:
-- AXIOM has no pause / resume, so a hold is stop() + the destination
-- remembered and walked again when the last hold lifts). Reasons are counted
-- separately, so a cast hold and a loot hold do not undo each other. AXIOM
-- defers a walk asked for while casting by itself (navigating.deferred); the
-- hold here covers the moment before the cast starts, when moving would
-- cancel it. Each hold has an end time and is lifted by the pulse even if
-- nobody calls release().
--
-- REST halts everything and refuses travel and combat movement until lifted.
--
-- BACKPEDAL (Frost Nova, hunter dead zone, unstacking) walks backwards with
-- the core movement keys for a set time, with an optional jump. While it
-- runs nothing else moves the player (nav refuses).
-- ============================================================================

local R = require("movement/core")
local N = require("movement/nav")
local SW = require("movement/swim")    -- 1.23.0
local FA = require("movement/facing")

local Lk = {}

local HOLD_MAX = 12.0
local holds = {}               -- reason -> end time

local function hold(reason, seconds)
    seconds = tonumber(seconds) or 1.0
    if seconds > HOLD_MAX then seconds = HOLD_MAX end
    if seconds <= 0 then return end
    if not holds[reason] then N.pause("mf_" .. reason) end
    holds[reason] = R.now() + seconds
end

local function lift(reason)
    if holds[reason] then
        holds[reason] = nil
        N.resume("mf_" .. reason)
    end
end

local function face_pos(pos)
    if R.shaman_casting() then return end
    -- The hold already requested the AXIOM handoff. Do not stop it again
    -- or send a raw turn while that request is still pending.
    if N.busy() then return end
    FA.for_position(R.me(), pos, 0.5)
end

--- Hold the walk for a cast of `seconds` and face `unit` (nil = no facing).
function Lk.prepare_cast(unit, seconds)
    hold("cast", seconds)
    -- smart.cast performs validated target facing once, after the handoff.
end

function Lk.prepare_channel(unit, seconds)
    Lk.prepare_cast(unit, seconds)
end

--- Hold for a ground-targeted spell at `pos`.
function Lk.prepare_ground(pos, seconds)
    hold("cast", seconds)
    face_pos(pos)
end

function Lk.pause_for_loot(seconds)
    hold("loot", seconds or 2)
end

--- 1.7.8: a cast / channel / loot hold is on (the walk is paused on purpose).
function Lk.holding() return next(holds) ~= nil end

--- Lift the cast / channel / loot holds (not rest).
function Lk.release()
    lift("cast")
    lift("loot")
end

--- The cast ended early (callbacks.lua): only the cast hold goes.
function Lk.cast_cancelled()
    lift("cast")
end

-- ----------------------------------------------------------------------------
-- rest
-- ----------------------------------------------------------------------------
function Lk.set_resting(on)
    on = on == true
    if on and not R.resting then
        N.stop("rest")
        Lk.backpedal_stop()
    end
    R.resting = on
end

function Lk.is_resting() return R.resting == true end

-- ----------------------------------------------------------------------------
-- backpedal
-- ----------------------------------------------------------------------------
local bp = { jump_at = nil, jumped = false, mode = nil, wait = nil }
local look                     -- 0.1.46: defined with Blink Away below; the backpedal turns with it too
local BACKPEDAL_JUMP_AT = 0.75 -- s in: the default jump (Frost Nova backpedal)
-- 1.19.1: N.stop defers the stop of a walk still awaiting its path or under
-- 1 s old (the crash rule), so AXIOM may still steer for a moment. The
-- keys then wait (bp.wait) until the walk is idle - at most START_WAIT s, else
-- the move is dropped - and R.backpedal_until holds every other walk meanwhile.
local START_WAIT = 1.5

local function key(name)
    local f = core.input and core.input[name]
    if type(f) == "function" then pcall(f) end
end

--- Start `go(t)` now, or once the stopped AXIOM walk is idle.
local function when_idle(t, extra, go, what)
    if not N.busy() then
        go(t)
        return
    end
    bp.wait = { t0 = t, go = go, what = what }
    R.backpedal_until = t + START_WAIT + extra
    R.trail("move", "%s waits for the walk's deferred stop", what)
end

--- Walk backwards for `seconds`, jumping `jump_at` s in (default 0.75 s; a
--- value past `seconds` means no jump). 0.1.46: `face` {x, y, z} - the player turns to it first, so the walk backward
--- goes the other way (escape.lua picks a place checked for cliffs, slopes, other mobs and casting range).
--- True when started, false when one is already running.
function Lk.backpedal(seconds, jump_at, face)
    if R.backpedal_until or R.resting then return false end
    -- 1.26.0 (user: "if swimming just attack, kill and loot"): no back-off in the
    -- water - the Frost Nova back-off, the Hunter back-jump, the unstack step
    if SW.swimming() then return false end
    seconds = tonumber(seconds) or 1.5
    N.stop("backpedal")
    when_idle(R.now(), seconds, function(t)
        R.backpedal_until = t + seconds
        bp.jump_at = t + (tonumber(jump_at) or BACKPEDAL_JUMP_AT)
        bp.jumped = false
        if type(face) == "table" and look then look(face) end
        key("move_backward_start")
        R.trail("move", "backpedal %.1f s", seconds)
    end, "backpedal")
    return true
end

function Lk.backpedal_stop()
    if not R.backpedal_until then return end
    R.backpedal_until = nil
    if bp.wait then                     -- 1.19.1: no key was pressed yet
        bp.wait, bp.mode = nil, nil
        return
    end
    if bp.mode == "blink" then
        bp.mode = nil
        key("move_forward_stop")
        return
    end
    key("move_backward_stop")
end

-- ----------------------------------------------------------------------------
-- 1.7.15 BLINK AWAY (user: Mage, an enemy within 5 yd - turn 180 degrees away,
-- move forward, Blink after 0.25 s, stop after 1.5 s, face the enemy again and
-- go on with the rotation). It runs as a mode of the backpedal hold
-- (R.backpedal_until), so nav, combat walks, facing, the pivot and the indoor
-- jump all leave the keys alone while it runs. Core API: look_at, the forward
-- keys, spellcheck.core_cast (core.spell_book checks + cast_target_spell).
-- ----------------------------------------------------------------------------
Lk.BLINK_ID = 1953
local BLINK_AT, BLINK_END = 0.25, 1.5
local blink = { t0 = 0, cast = false, enemy = nil, away = nil }

function look(pos)
    if R.shaman_casting() then return end
    if not pos then return end
    -- 0.1.33 (audit INT-06): the turn goes through the declared movement_handler:look_at_position (movement/facing);
    -- 0.1.61 (R6): the raw look_at fallback is gone - without the handler the player is not turned
    local okf, fa = pcall(require, "movement/facing")
    if okf and type(fa) == "table" and type(fa.available) == "function" and fa.available() then
        pcall(fa.for_position, R.me(), pos, 0.5)
    end
end

--- Start Blink Away from `enemy` (a unit). True when started. 0.1.46: `landing` {x, y} - the checked Blink landing
--- (escape.lua); the player faces it instead of straight away from the enemy.
function Lk.blink_away(enemy, landing)
    if R.backpedal_until or R.resting or not enemy then return false end
    if SW.swimming() then return false end              -- 1.26.0: no Blink Away in the water
    local me = R.me()
    local okp, pp = pcall(function() return me:get_position() end)
    local oke, ep = pcall(function() return enemy:get_position() end)
    if not (okp and pp and oke and ep) then return false end
    local dx, dy = pp.x - ep.x, pp.y - ep.y
    local l = math.sqrt(dx * dx + dy * dy)
    if l < 0.05 then dx, dy, l = 1, 0, 1 end             -- standing on it: any direction
    N.stop("blink away")
    bp.mode, bp.jump_at, bp.jumped = "blink", nil, true
    blink.cast, blink.enemy = false, enemy
    blink.away = { x = pp.x + dx / l * 15, y = pp.y + dy / l * 15, z = pp.z }
    if type(landing) == "table" and type(landing.x) == "number" and type(landing.y) == "number" then
        blink.away = { x = landing.x, y = landing.y, z = landing.z or pp.z }
    end
    when_idle(R.now(), BLINK_END, function(t)              -- 1.19.1
        R.backpedal_until = t + BLINK_END
        blink.t0 = t
        look(blink.away)                                   -- 180 degrees: facing away from the enemy
        key("move_forward_start")
        R.trail("move", "blink away: enemy %.1f yd - turned away, running", l)
    end, "blink away")
    return true
end

-- Polestar 0.1.73 / Party 0.2.51 (logs 2026-12-11 14:28:53 / 14:35:49: "You are facing the wrong way!" in the same second
-- as "done - facing the enemy"): the turn back to the enemy needs FACE_SETTLE s before the rotation casts again
Lk.FACE_SETTLE = 0.3
Lk.face_until = 0
-- Polestar Questing 0.1.80 / Party 0.2.60 (user 2026-12-11: "When the player blinks away from a enemy target DO NOT run back
-- toward the enemy target, immediately resume DPS"; log 2026-12-11 19:16:47 "blink away: done" then 0.09 s later
-- "move_to (combat) ... 31 yd"): for AFTER_BLINK_S s after the sequence ends, movement/combat.lua does not walk toward any
-- target - the walk is stopped and the rotation casts from where the Mage stands (spells out of range simply wait).
Lk.AFTER_BLINK_S = 6.0
Lk.after_blink_until = 0
-- Polestar Party 0.2.81 / Questing 0.1.98 (user 2026-12-13: "after its cast never run back toward the enemy target once the
-- player blinks away and faces target begin casting the rotation again using a spell that is in range"; logs 2026-12-12:
-- "nothing cast for 4-5 s" after "blink away: done" - Frostbolt refused for facing while the 180 degree turn was still
-- stepping, 0.3 s FACE_SETTLE was too short):
--   * the hold no longer ends after 6 s: it lasts while the enemy the Mage blinked from is alive and the player is in combat
--     (at most AFTER_BLINK_MAX s); movement/combat.lua walks toward a target only once it is out of every spell's range
--   * the rotation waits until the player really faces that enemy (within FACE_OK_DEG; the turn is asked again every
--     FACE_RETRY s), at most FACE_MAX s - then it casts the first spell in range
Lk.AFTER_BLINK_MAX = 30.0
Lk.AFTER_BLINK_RANGE = 30       -- yd: a target within this (Frostbolt / Fireball range) is cast at, never walked to
Lk.FACE_OK_DEG = 25
Lk.FACE_MAX = 1.5
Lk.FACE_RETRY = 0.3
Lk.blink_from = nil             -- { unit, until_t (hold end), face_end, face_t }

local function blink_enemy_alive()
    local b = Lk.blink_from
    if not b or not b.unit then return false end
    local ok, v = pcall(function() return b.unit:is_valid() == true and b.unit:is_dead() ~= true end)
    return ok and v == true
end

local function player_in_combat()
    local me = R.me()
    local ok, v = pcall(function() return me:is_in_combat() end)
    return ok and v == true
end

--- In the after-Blink window (no combat walk toward the enemy)?
function Lk.after_blink(t)
    t = t or R.now()
    if t < (Lk.after_blink_until or 0) then return true end
    local b = Lk.blink_from
    if not b then return false end
    if t < b.until_t and blink_enemy_alive() and player_in_combat() then return true end
    Lk.blink_from = nil
    return false
end

--- Still inside the fixed AFTER_BLINK_S part of the window?
function Lk.after_blink_fixed(t) return (t or R.now()) < (Lk.after_blink_until or 0) end

--- After the Blink: is the player still turning toward the enemy it blinked from (FACE_MAX at most)?
local function still_turning(t)
    local b = Lk.blink_from
    if not b or not b.face_end or t >= b.face_end then return false end
    if not blink_enemy_alive() then return false end
    local okf, fa = pcall(require, "movement/facing")
    local off = okf and type(fa) == "table" and type(fa.off) == "function" and fa.off(R.me(), b.unit) or nil
    if type(off) == "number" and off <= Lk.FACE_OK_DEG then
        b.face_end = nil
        return false
    end
    if t - (b.face_t or 0) >= Lk.FACE_RETRY then
        b.face_t = t
        local ok, ep = pcall(function() return b.unit:get_position() end)
        if ok and ep then look(ep) end
    end
    return true
end

function Lk.blinking()
    local t = R.now()
    return bp.mode == "blink" or t < (Lk.face_until or 0) or still_turning(t)
end

local function blink_tick(t)
    if bp.mode ~= "blink" then return end
    if not blink.cast and t - blink.t0 >= BLINK_AT then
        blink.cast = true
        look(blink.away)                                   -- still facing away for the Blink
        local ok_s, spellcheck = pcall(require, "spellcheck")
        local sent = false
        if ok_s and type(spellcheck) == "table" and type(spellcheck.core_cast) == "function" then
            sent = spellcheck.core_cast(Lk.BLINK_ID, nil, { skip_casting = true }) == true
        end
        R.trail("move", "blink away: Blink %s", sent and "cast" or "refused")
    end
    if t >= (R.backpedal_until or 0) then
        local e = blink.enemy
        Lk.backpedal_stop()                                -- move_forward_stop
        local ok, ep = pcall(function() return e:get_position() end)
        if ok and ep then look(ep) end                     -- face the enemy: the rotation goes on
        Lk.face_until = t + Lk.FACE_SETTLE
        Lk.after_blink_until = t + Lk.AFTER_BLINK_S          -- 0.1.80: no run back toward the enemy
        -- 0.2.81: the hold lasts while this enemy lives (Lk.after_blink); the rotation waits for the turn (Lk.blinking)
        Lk.blink_from = e and { unit = e, until_t = t + Lk.AFTER_BLINK_MAX, face_end = t + Lk.FACE_MAX, face_t = t } or nil
        blink.enemy, blink.away = nil, nil
        R.trail("move", "blink away: done - facing the enemy, no walk back for %.0f s", Lk.AFTER_BLINK_S)
    end
end

function Lk.backpedaling() return R.backpedal_until ~= nil end

--- Per frame: end holds and the backpedal on time.
function Lk.tick(t)
    t = t or R.now()
    for reason, ends in pairs(holds) do
        if t >= ends then lift(reason) end
    end
    if bp.wait then                                        -- 1.19.1: keys wait for the stopped walk
        local w = bp.wait
        if not N.busy() then
            bp.wait = nil
            w.go(t)
        elseif t - w.t0 >= START_WAIT then
            R.trail("move", "%s dropped: the walk did not stop within %.1f s", w.what, START_WAIT)
            bp.wait, bp.mode, R.backpedal_until = nil, nil, nil
        end
        return
    end
    if R.backpedal_until and bp.mode == "blink" then
        blink_tick(t)                                      -- 1.7.15
    elseif R.backpedal_until then
        if bp.jump_at and not bp.jumped and t >= bp.jump_at then
            bp.jumped = true
            if not SW.no_jump() then key("jump") end         -- 1.23.0: no hop in the water
        end
        if t >= R.backpedal_until then Lk.backpedal_stop() end
    end
end

--- Everything off (bot stop, unload).
function Lk.clear()
    for reason in pairs(holds) do lift(reason) end
    Lk.backpedal_stop()
    Lk.after_blink_until = 0
    Lk.blink_from = nil
    R.resting = false
    R.npc_until, R.npc_ev_t = nil, nil
end

return Lk
