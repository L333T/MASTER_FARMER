-- ============================================================================
-- Master Farmer - Polestar Questing
-- Quest engine - driven entirely by the guide addon. Never runs grind.
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- guide is the single source of quest information:
--
--   which quest, and what to do with it   the current step's first open goal
--   where to go                           the goal's own step waypoints, then
--                                         the arrow
--   who to talk to                        the waypoint title, an NPC learned
--                                         on an earlier visit, or the nearest
--                                         friendly unit at the waypoint
--   what to kill / collect / click        the quest's guide objectives:
--                                         their text names the target and
--                                         their type says which of the three
--   when it is done                       the guide's own completion flags
--
-- This file does the doing, with the dialog helpers in quest/npc and the same
-- fight / walk primitives grind mode uses. quest/guide only reads the addon.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")
local gamever = require("gamever")

local gossip = require("gossip")

local gui = require("gui")
local state = require("state")
local npc = require("quest/npc")
local rotation = require("rotation")
local targeting = require("targeting")
local movement = require("movement")
local healing = require("healing")
local geometry = require("geometry")
local guide = require("quest/guide")
local loot = nil
do
    local ok, mod = pcall(require, "loot")
    if ok and type(mod) == "table" then
        loot = mod
    end
end
local events = nil
do
    local ok, mod = pcall(require, "events")
    if ok and type(mod) == "table" then
        events = mod
    end
end

local quest = {}

local SCAN_GAP = 0.8          -- seconds between target scans
local KILL_TIMEOUT = 60.0     -- give up on one mob after this
local ARRIVE = 3.0            -- yards: standing on a waypoint
local TALK_REACH = 2.0        -- yards: close enough to interact (2.297.0: 2 yd, was 4)
local TALK_SEARCH = 12.0      -- yards around the waypoint to look for a giver
local TALK_SEARCH_FAR = 40.0  -- yards: search from the door of a building
local TALK_ARRIVE = 8.0       -- yards: at the door is close enough to stop walking
local STEP_INSIDE = 6.0       -- yards toward the waypoint, at the player's height
local ACT_GAP = 1.5           -- seconds between interacts / item uses
local OBJECT_RANGE = 300      -- 1.5.0 (user): quest objects to 300 yd (was 40)
local CAMP_RADIUS = 45        -- yards around a waypoint for unnamed drop sources

-- Walk state for the current goal. guide owns WHICH goal; these only track
-- where the bot is in walking to it, and reset when the goal changes.
-- 0.1.62 (R10): engine state the quest/engine_* parts read and write too (was six file locals)
local ES = {}
ES.g_key = nil
ES.g_move = 1
ES.g_scan_until = 0
ES.g_act_until = 0
ES.g_cur_kind = nil         -- 2.125.0: kind of the goal being worked
local g_kill_until = 0
-- Collect goals: when the search for a mob named like the item began coming
-- up empty. 0 while one is in sight.
local g_nosource_since = 0
local SOURCE_PATIENCE = 30.0  -- seconds of walking before any camp mob will do
local g_armed_engage = false
local g_loot_wait = false
local g_label = "fighting"
-- Talk goals: when the NPC's frame first showed open. 0 while it is not.
local g_talk_opened = 0
-- 2.204.0: a ".vendor" step's gossip -> vendor option tries on the current NPC.
-- 2.206.0 gsel: the guide file's gossip choice, made once per opened frame;
-- GOSSIP_AFTER: the guide's own gossip automation acts on GOSSIP_SHOW first.
-- (One table, 2.210.0: the chunk's 200-local limit.)
-- 2.215.0 gid: the goal's IDENTIFIED NPC (guide id / learned id / raid marker /
-- waypoint title / guide giver name, standing at the goal's waypoint) - tried =
-- its name once a dialog with one began, refused = { name, npc } once one of
-- them said the quest is not on offer. Cleared with the goal (reset_gid).
local TK = { vend = { guid = nil, tries = 0, next_t = 0 }, VEND_TRIES = 3, NPC_VENDOR = 0x80,
    gsel = { key = nil }, GOSSIP_AFTER = 1.0, gid = { tried = nil, refused = nil },
    dz = { key = nil, t0 = 0 }, DZ_EDGE = 25, DZ_WAIT_S = 120 }
local g_in_dialog = false      -- the last tick was spent on an NPC dialog goal
local g_in_travel = false      -- the last tick was spent walking to a waypoint
-- Every candidate NPC ruled out: when, so the list can be retried later.
local g_bad_since = 0
local BAD_GIVER_RETRY = 20.0
-- Where the bot was last sent to reach the giver, to re-route when it moves.
local g_giver_walk = nil

-- ARRIVAL IS FLAT (2.134.0). A guide waypoint's height is the terrain
-- under it, and indoors that is the ground outside, not the floor the NPC
-- stands on: a 3D "within 3 yards" never came true inside a building, so the
-- bot circled the spot forever. Within ARRIVE_DZ of the guessed height is
-- arrival outdoors; indoor and observed interaction targets require the same floor.
local ARRIVE_DZ = 12

-- NO-PROGRESS CHECK (2.134.0). An accept / turn-in / talk goal that makes no
-- progress for STALL_AFTER seconds - no yard gained on the NPC, no dialog
-- stage advanced, no quest-log change - is recovered: frames closed, the
-- guide re-read, the giver searched for again and a fresh path requested.
-- STALL_MAX recoveries in a row skip the goal. The 5-minute watchdog stays
-- as the last line behind it.
local STALL_AFTER = 30.0
local STALL_MAX = 3
local STALL_GAIN = 2.0        -- yards closer that count as progress
local g_stall = { t = 0, seen = 0, best = nil, reach = false, npc_seq = nil, log = nil, recoveries = 0 }
local g_unreach = { key = nil, t0 = 0, seen = 0 }      -- 1.2.48: how long the same target has been unreachable
local g_force_path = false    -- next walk drops the old path and asks for a new one

-- The NPC refused an interact (a UI error): close in before the next one.
local CLOSE_REACH = 1.5         -- 2.297.0: inside TALK_REACH (was 2.5)
local g_close_in = false

-- The NPC lists the quest as not complete: wait, then ask once more.
local NOT_READY = { HOLD = 20.0, MAX = 2 }   -- audit H1: one upvalue, not two

local g_not_ready = 0
local g_hold_until = 0
local g_hold_qid = nil            -- the quest a not-complete hold is waiting on (released when it completes)

-- An innkeeper for a ".home" goal: the bind option was selected.
local g_bind_asked = false
-- Talk goals: when the last interact went out.
local g_talk_interact_t = 0

-- The NPC the bot opened a dialog with, remembered until the goal changes so
-- it can be recorded as that quest's giver once the accept or turnin lands.
local g_pending = nil

local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    -- 0.1.34 (audit API-03): reported once per site (errsite.lua), no longer swallowed
    local okr, es = pcall(require, "errsite")
    if okr and type(es) == "table" then es.report("quest/engine", result) end
    return nil
end

-- Breadcrumbs for scripts_log/MASTER_FARMER_ERRORS. errorlog.trail writes a
-- line only when it differs from the previous one with the same tag, so these
-- can sit on per-frame paths.
local errorlog = nil
do
    local ok, mod = pcall(require, "errorlog")
    if ok and type(mod) == "table" then
        errorlog = mod
    end
end

local last_walk_x, last_walk_y = nil, nil
local last_aim_x, last_aim_y = nil, nil
local last_note = nil

local function trail(tag, fmt, ...)
    if errorlog then
        errorlog.trail(tag, fmt, ...)
    end
end

local function probe(tag)
    if errorlog then
        errorlog.probe(tag)
    end
end

local dbg_last, dbg_at = nil, 0

local function debug(fmt, ...)
    -- Quest detail is part of "Detailed session log" (2.188.0).
    if not gui.is_on("session_detail") then
        return
    end
    local text = string.format(fmt, ...)
    -- The same line every tick flooded the console (2.108.0): once per 5 s.
    local t = izi.now()
    if text == dbg_last and (t - dbg_at) < 5 then
        return
    end
    dbg_last, dbg_at = text, t
    local ok, dbg = pcall(require, "debuglog")
    if ok and dbg and type(dbg.line) == "function" then
        dbg.line("guide", "%s", text)
    end
end

local function release_combat()
    if movement and type(movement.nav_stop) == "function" then
        movement.nav_stop()
    end
    if movement and type(movement.combat_release) == "function" then
        movement.combat_release()
    end
    state.reset_target()
end

local function combat_yards(player)
    local yards = 30
    if type(rotation.combat_range) == "function" then
        yards = rotation.combat_range(player)
    end
    if type(yards) ~= "number" or yards < 1 then
        yards = 30
    end
    return yards
end

--- Fight the current kill target. Returns false once there is nothing left to
--- fight - dead, gone, unreachable or timed out.
local APPROACH_BAND = 15       -- hand over to combat movement this far outside the engage distance
local APPROACH_WAIT = 3.0      -- 2.155.0: seconds an approach waits for its path leg
local g_appr = { guid = nil, since = 0, off = false, released = false }

local function fight_unit(player, unit, note)
    local now = izi.now()
    -- VALID FIRST, ALWAYS (2.32.0). The unit is held across ticks; once the
    -- game frees the object behind it, any other method is a native read of
    -- freed memory - pcall cannot catch that, the game dies. 2.31.0 asked
    -- is_dead before is_valid. An engaged target that has gone invalid most
    -- likely died and was cleaned up, so it is recorded as a kill from the
    -- saved GUID, never by touching the object.
    if not unit or safe(function() return unit:is_valid() end) ~= true then
        if state.target.kind == "kill" and state.target.guid then
            state.mark_killed(state.target.guid)
            -- No handle left to read: queue the corpse from what was saved.
            local ok_l, lt = pcall(require, "loot")
            if ok_l and type(lt) == "table" and type(lt.note_kill_guid) == "function" then
                lt.note_kill_guid(state.target.guid,
                    state.target.x and { x = state.target.x, y = state.target.y, z = state.target.z } or nil)
            end
        end
        release_combat()
        return false
    end
    if safe(function() return unit:is_dead() end) == true
        or safe(function() return unit:is_dead_or_ghost() end) == true then
        state.mark_killed(state.target.guid or safe(function() return unit:get_guid() end))
        require("run_stats").note_kill(state.target.guid or safe(function() return unit:get_guid() end), now)
        trail("act", "killed %s", tostring(safe(function() return unit:get_name() end)))
        -- Queue the corpse now, in this tick, so loot.has_work is already
        -- true when the engine next looks for something to pull.
        if loot and type(loot.note_kill) == "function" then
            loot.note_kill(unit)
        end
        release_combat()
        return false
    end
    -- Surrendered quest NPCs remain alive: release the combat lock without
    -- recording a kill or queuing loot, then defend against remaining enemies.
    if safe(function() return player:can_attack(unit) end) == false then
        release_combat()
        return false
    end
    if g_kill_until > 0 and now > g_kill_until and state.target.kind == "kill" then
        state.mark_killed(state.target.guid)
        release_combat()
        return false
    end
    if safe(function() return unit:is_dead_or_ghost() end) == true or safe(function() return unit:is_dead() end) == true then
        state.mark_killed(state.target.guid or safe(function() return unit:get_guid() end))
        release_combat()
        return false
    end
    local dist = safe(function() return player:distance_to(unit) end) or 99
    if dist > targeting.MAX_RANGE then
        release_combat()
        return false
    end
    probe("f:set_target")
    targeting.ensure_target(player, unit)
    probe("f:combat_range")
    local yards = combat_yards(player)
    -- No way closer (behind a mountain): blacklisted, the guide goes on (2.230.0).
    if type(targeting.approach_stuck) == "function" and targeting.approach_stuck(player, unit, yards) then
        release_combat()
        state.set_note("Quest", "Skip unreachable")
        return false
    end
    -- FAR TARGET: WALK IN ON A PATH (2.139.0). Combat hops stall from 35 yd
    -- (00:52 log: no progress at 32 yd). Stay on the Axiom Navigation walk until
    -- inside the GUI engage distance + APPROACH_BAND, then combat movement
    -- finishes the close.
    --
    -- NO RELEASE / RE-TAKE LOOP (2.155.0). This released combat movement
    -- (a stop), asked navigation for the leg - refused, the move gap after a
    -- stop had not passed - then fell through to combat_engage, which took
    -- COMBAT back and could not move for the same gap; next tick, release
    -- again. The 00:49 session stood 70 s at "engage Ragged Young Wolf", and
    -- the 01:00 one dropped three boars at 30-37 yd as "unreachable" with no
    -- "approaching" line. Now combat movement is released once per target,
    -- the approach waits APPROACH_WAIT for its leg instead of falling
    -- through, and only then is the target closed on by combat movement.
    -- 0.1.15 (aggro_ahead.lua): AN ADD ON THE APPROACH IS PULLED FIRST. While the target is still out of casting range and
    -- nothing fights the player, an idle enemy whose aggro circle lies on the walk to the cast spot (or covers the spot)
    -- and that is nearer than the target becomes the kill target - pulled at range instead of joining mid-cast. One level
    -- deep (TK.add_depth); the guide picks the first target again once the add is dead.
    if dist > yards and not TK.add_depth and safe(function() return player:is_in_combat() end) ~= true then
        local okA, AA = pcall(require, "aggro_ahead")
        local add = okA and type(AA) == "table" and type(AA.approach_add) == "function" and AA.approach_add(player, unit, yards) or nil
        if add then
            trail("act", "%s (level %s) would join the pull of %s: pulled first",
                tostring(safe(function() return add:get_name() end)), tostring(safe(function() return add:get_level() end)),
                tostring(safe(function() return unit:get_name() end)))
            targeting.set_current(add, "kill")
            TK.target_step = { guid = state.target.guid, key = guide.context_key and guide.context_key() }
            g_kill_until = now + KILL_TIMEOUT
            TK.add_depth = true
            local okF, r = pcall(fight_unit, player, add, "Guide: clearing the approach")
            TK.add_depth = nil
            if not okF then error(r, 0) end
            return r
        end
    end
    local guid_a = safe(function() return unit:get_guid() end)
    if g_appr.guid ~= guid_a then
        g_appr.guid, g_appr.since, g_appr.off, g_appr.released = guid_a, now, false, false
    end
    -- 2.240.0: a gap since the last approach tick (a rest held the cascade)
    -- restarts the wait. Without it APPROACH_WAIT had run out during the rest
    -- and the first tick after it gave up the path - "no path leg ... closing
    -- directly" at a mob 64 yd away. Same target, so `off` is cleared too.
    if (now - (g_appr.seen or now)) > 1.0 then
        g_appr.since, g_appr.off = now, false
    end
    g_appr.seen = now
    if not g_appr.off and dist > (yards + APPROACH_BAND)
        and safe(function() return player:is_in_combat() end) ~= true then
        local up = safe(function() return unit:get_position() end)
        if up then
            if not g_appr.released and type(movement.in_combat_movement) == "function"
                and movement.in_combat_movement() and type(movement.combat_release) == "function" then
                movement.combat_release()
            end
            g_appr.released = true
            if type(movement.set_approach_target) == "function" then
                movement.set_approach_target(guid_a)
            end
            -- 2.316.0: only a walk headed at the target counts as approaching.
            -- 19:37 log: a route leg to the guide point (started 0.4 s before
            -- the engage) counted, and the character walked AWAY from a
            -- Young Nightsaber - 50 -> 110 yd - until that leg ended.
            local walking = movement.is_moving()
                and not (type(movement.in_combat_movement) == "function" and movement.in_combat_movement())
                and (type(movement.headed_to) ~= "function" or movement.headed_to(up, 15))
            -- 1.25.0: in the water a straight swim at the enemy (movement.approach_to)
            local go = type(movement.approach_to) == "function" and movement.approach_to or movement.nav_to
            if walking or go(up, nil, nil, yards) then
                if not walking then
                    trail("act", "approach %s on a path (%.0f yd)",
                        tostring(safe(function() return unit:get_name() end)), dist)
                end
                g_appr.since = now
                state.set_note("Quest", string.format("%s (approaching %d yd)", note or "Closing", math.floor(dist / 5) * 5))
                return true
            end
            if (now - g_appr.since) < APPROACH_WAIT then
                state.set_note("Quest", string.format("%s (approaching %d yd)", note or "Closing", math.floor(dist / 5) * 5))
                return true
            end
            g_appr.off = true
            local why = type(movement.last_fail_reason) == "function" and movement.last_fail_reason() or nil
            -- 1.2.45: the route gave this spot up as steep ground ("blacklisted"): closing "directly" walks into the
            -- cliff. Log 09:19-09:28: ONE Mountain Buzzard ridge, 11 give-ups in 9 minutes at 4/6. The unit is marked
            -- unreachable (state, 45 s - find_mob skips it) and the next scan picks another.
            if why == "blacklisted" or tostring(why or ""):find("steep", 1, true) then
                if guid_a and type(state.mark_unreachable) == "function" then state.mark_unreachable(guid_a) end
                trail("act", "%s is on ground the route cannot climb (%s) - skipped for a while, picking another",
                    tostring(safe(function() return unit:get_name() end)), tostring(why))
                release_combat()
                state.set_note("Quest", "Skip: target on steep ground")
                return false
            end
            trail("act", "no path leg to %s in %.0fs (%s%s) - closing directly",
                tostring(safe(function() return unit:get_name() end)), APPROACH_WAIT,
                tostring(why or "no reason given"),
                (type(movement.in_combat_movement) == "function" and movement.in_combat_movement())
                    and ", combat movement owns" or "")
        end
    end
    -- Inside the approach band: combat movement owns it, the tag is done.
    if type(movement.set_approach_target) == "function" then
        movement.set_approach_target(nil)
    end
    probe("f:combat_engage")
    -- 0.2.87 (log 2026-12-14 20:23:13-20:23:24): a target already marked unreachable started a walk in combat_engage and was
    -- released right after it on every tick (the party handed it back each time) - ask first, start nothing.
    if state.is_unreachable and state.is_unreachable(state.target.guid) then
        release_combat()
        state.set_note("Quest", "Skip unreachable")
        return false
    end
    if not movement.combat_engage(player, unit, yards) then
        if state.is_unreachable and state.is_unreachable(state.target.guid) then
            release_combat()
            state.set_note("Quest", "Skip unreachable")
            return false
        end
        -- 3.0.3: closing - walk into melee / casting range first; no cast
        -- or swing until there (a cast pauses the walk short of range)
        probe("f:face (closing)")
        movement.face(unit)
        state.set_note("Quest", note or "Closing")
        return true
    end
    -- in range: swing / auto shot, then the rotation casts
    probe("f:start_auto_attack")
    targeting.start_auto_attack(player, unit)
    probe("f:face")
    movement.face(unit)
    state.set_note("Quest", note or "Killing")
    probe("f:combat_scan")
    local pack = targeting.combat_scan(player, yards)
    probe("f:rotation.tick")
    rotation.tick(player, unit, { enemies = pack, no_move = true })
    probe("f:rotation.tick done")
    return true
end

local function engage(player, unit, note)
    -- The first fight after Start is where every crash happened; one burst
    -- there is enough. Arming on every engage wrote 15,000 lines in five
    -- minutes of normal play.
    trail("act", "engage %s (%s)", tostring(safe(function() return unit:get_name() end)), tostring(note))
    pcall(function()
        require("actlog").event("combat", "engage", tostring(note), {
            name = safe(function() return unit:get_name() end), level = safe(function() return unit:get_level() end),
            hp_pct = safe(function() return unit:get_health_percentage() end) })
    end)
    targeting.set_current(unit, "kill")
    -- the step this target was picked for (TK.drop_old_step_target)
    TK.target_step = { guid = state.target.guid, key = guide.context_key and guide.context_key() }
    g_kill_until = izi.now() + KILL_TIMEOUT
    fight_unit(player, unit, note)
end

--- A TARGET OF A FINISHED STEP IS DROPPED (action log 2026-11-30 18:38: guide
--- went from step 250 to 251 and the bot kept hunting step 250's Tunnel Rats,
--- through Stop and Start, because fight_back keeps any live kill target before
--- the step is read). A fight under way, a wounded or fighting target and a
--- dead one (its corpse is still to be queued) are left to fight_back.
function TK.drop_old_step_target(player)
    local tag = TK.target_step
    if not tag or tag.key == nil or state.target.kind ~= "kill" or state.target.guid ~= tag.guid then return end
    if not (guide.ready and guide.ready()) then return end
    local key = guide.context_key and guide.context_key()
    if key == nil or key == tag.key then return end
    local u = state.target.unit
    if not u or safe(function() return u:is_valid() end) ~= true
        or safe(function() return u:is_dead() end) == true
        or safe(function() return u:is_dead_or_ghost() end) == true then return end
    if safe(function() return player:is_in_combat() end) == true
        or (type(targeting.attackers) == "function" and (targeting.attackers(player) or 0) > 0)
        or (type(targeting.engaged) == "function" and targeting.engaged(u) == true) then return end
    trail("quest", "step changed: %s was picked for the old step - dropped",
        tostring(safe(function() return u:get_name() end)))
    TK.target_step = nil
    release_combat()
end

--- Anything already fighting us comes first, whatever the goal is: walking on
--- to a quest giver with three mobs on your back is how a character dies.
--- THE COMBAT LOCK (2.39.0). Returns true while the fight owns the tick; the
--- quest goal and its waypoint only get the tick back once nothing is left.
---
---   1. a mob attacking the player or the pet that is not the current target
---      -> switch to the nearest one
---   2. the current kill target, while it lives -> keep fighting it
---   3. any attacker at all (the current one proved unreachable, say)
---      -> engage the nearest
---   4. still in combat but nothing in view -> hold position, up to 8 s
---
--- Attackers are looked for out to THREAT_RANGE (40 yd), not combat range
--- + 10, so a caster hitting a melee character from range counts.
-- ON THE WAY TO AN NPC (2.216.0). In combat or being attacked while a
-- turn-in / accept / talk goal is being walked, the walk always waits and the
-- fight comes first:
--   * "being attacked" counts as combat - a mob targeting the player or the
--     pet (targeting.attackers) is fought even while the player's own combat
--     flag has dropped for a moment (a fled or evading mob coming back); the
--     flag alone used to hand the tick back to the walk then.
--   * in combat with nothing in view, the hold before walking on is
--     NPC_GOAL_HOLD s instead of targeting's 8 s.
-- (A field of the existing TK table: the chunk's 200-local limit.)
TK.NPC_GOAL = { turnin = true, accept = true, talk = true }
TK.NPC_GOAL_HOLD = 30.0

local function fight_back(player, label)
    local range = targeting.THREAT_RANGE or 40
    local cur_guid = (state.target.kind == "kill") and state.target.guid or nil
    local in_combat = safe(function() return player:is_in_combat() end) == true
    local attacked = type(targeting.attackers) == "function" and targeting.attackers(player) > 0
    local attacker = targeting.attacker_to_switch(player, cur_guid, range)
    if not attacker and attacked and not in_combat
        and not (state.target.kind == "kill" and type(targeting.engaged) == "function"
            and targeting.engaged(state.target.unit)) then
        -- attacker_to_switch reads the combat flag; the attack itself is the
        -- evidence here. Never while the current kill is being fought (2.226.0).
        local th = targeting.threats(player, range)       -- 0.1.84: the Target Selector's pick of them first
        attacker = (type(targeting.ts_pick) == "function" and targeting.ts_pick(th)) or targeting.nearest(player, th)
        if attacker and cur_guid ~= nil
            and safe(function() return attacker:get_guid() end) == cur_guid then
            attacker = nil                   -- already on it: step 2 keeps fighting it
        end
    end
    if attacker then
        targeting.combat_active()
        trail("act", "switch to attacker %s", tostring(safe(function() return attacker:get_name() end)))
        engage(player, attacker, "Guide: defending")
        return true
    end
    local unit = state.target.unit
    -- 0.1.65 (user: "ALWAYS avoid targets being attacked by other players not in party"): a kill another player took
    -- while we walked to it (tagged it, or fights it and we have not hit it) is dropped; one attacking us is kept
    if unit and state.target.kind == "kill" and type(targeting.claimed_by_other) == "function" then
        local why = targeting.claimed_by_other(player, unit)
        if why then
            trail("act", "drop %s: %s", tostring(safe(function() return unit:get_name() end)), why)
            release_combat()
            unit = nil
        end
    end
    if unit and state.target.kind == "kill" then
        if fight_unit(player, unit, "Guide: " .. label) then
            targeting.combat_active()
            return true
        end
    end
    if not in_combat and not attacked then
        targeting.combat_hold(player)        -- resets the hold window
        return false
    end
    local threats = targeting.threats(player, range)    -- 0.1.84: the Target Selector's pick of them first, else nearest
    local nearest = (type(targeting.ts_pick) == "function" and targeting.ts_pick(threats)) or targeting.nearest(player, threats)
    if nearest then
        targeting.combat_active()
        engage(player, nearest, "Guide: defending")
        return true
    end
    local npc_goal = TK.NPC_GOAL[ES.g_cur_kind or ""] == true
    if targeting.combat_hold(player, npc_goal and TK.NPC_GOAL_HOLD or nil) then
        movement.nav_stop()
        state.set_note("Quest", npc_goal and ("Guide: in combat - " .. tostring(ES.g_cur_kind) .. " waits")
            or "Guide: holding - combat not over")
        return true
    end
    return false
end

-- POLESTAR PARTY: the old "follow a human" party mode (its party tick and helpers, and the party dialog check) is dropped in
-- this product (plan decision 3; Polestar Questing keeps it). party.lua decides the party tick; a follower's fight is
-- this engine's own fight_back, reached through quest.party_fight. engage / fight_unit stay file-local.
-- The kill timeout (KILL_TIMEOUT, armed by engage) is armed here for every new kill target the party hands over with
-- targeting.set_current(unit, "kill"), so an old timeout never drops a fresh party target at once.
TK.party_kill_guid = nil
function quest.party_fight(player, label, focus)
    if state.target.kind == "kill" and state.target.guid ~= nil and state.target.guid ~= TK.party_kill_guid then
        TK.party_kill_guid = state.target.guid
        g_kill_until = izi.now() + KILL_TIMEOUT
    end
    -- FOCUS FIRE (2026-12-05, user: "Party members should attack the same target"): while the party's focus target (the leader's,
    -- or the fighting member's) is the live kill target, fight it - fight_back would switch to any mob attacking us.
    if focus ~= nil and state.target.kind == "kill" and state.target.guid ~= nil
        and safe(function() return focus:get_guid() end) == state.target.guid
        and safe(function() return focus:is_valid() end) == true
        and safe(function() return focus:is_dead_or_ghost() end) ~= true then
        if fight_unit(player, focus, "Guide: " .. (label or "Party")) then
            targeting.combat_active()
            return true
        end
    end
    return fight_back(player, label or "Party")
end

-- KILL MOBS ON THE WAY was removed in 2.188.0 with its Questing-tab box.
-- Mobs that attack are still fought (fight_back), and "Grind to XP" steps
-- still pull the nearest XP-worthy enemy (xp_goal, nearest_xp_enemy below).

local XP_GREY_GAP = 5
local CRITTER_TYPE = nil
local function xp_critter(u)
    if CRITTER_TYPE == nil then
        local ok, enums = pcall(require, "common/enums")
        CRITTER_TYPE = (ok and type(enums) == "table" and type(enums.creature_type) == "table"
            and enums.creature_type.CRITTER) or false
    end
    if not CRITTER_TYPE then return false end
    return safe(function() return u:get_creature_type() end) == CRITTER_TYPE
end

--- The nearest enemy within `range` worth XP (2.158.0): no critters, no greys.
local function nearest_xp_enemy(player, range)
    local list = targeting.find_mobs(player, nil, range, true)
    local keep = {}
    local my_level = safe(function() return player:get_level() end) or 1
    for i = 1, #(list or {}) do
        local u = list[i]
        local lvl = safe(function() return u:get_level() end) or my_level
        if not xp_critter(u) and lvl >= my_level - XP_GREY_GAP then
            keep[#keep + 1] = u
        end
    end
    local class = type(rotation.active) == "function" and rotation.active(player)
    if #keep >= 2 and class and class.pull_score then
        local best, best_distance, best_score
        local esp = package.loaded["esp"]
        for _, unit in ipairs(keep) do
            local distance = safe(function() return player:distance_to(unit) end)
            if type(distance) == "number" then
                local penalty = esp and safe(function() return esp.penalty(unit) end) or 0
                local bonus = safe(function() return class.pull_score(player, unit, distance) end) or 0
                local score = distance + penalty - bonus
                if not best_score or score < best_score then
                    best, best_distance, best_score = unit, distance, score
                end
            end
        end
        if best then return best, best_distance end
    end
    local unit = targeting.nearest(player, keep)
    local d = unit and safe(function() return player:distance_to(unit) end) or nil
    return unit, d
end

local CHAIN_WP = 12

local function approach_kind()
    local kind = ES.g_cur_kind
    if kind == "accept" or kind == "turnin" or kind == "talk" or kind == "fly" then
        return "npc"
    end
    if kind == "kill" or kind == "collect" or kind == "xp" then
        return "enemy"
    end
    return nil
end

--- Standing within `yards` of `pos`, measured flat (see ARRIVE_DZ).
-- INDOORS (2.263.0): an NPC or object position has a REAL height. Flat
-- distance with ARRIVE_DZ (12 yd, for guide waypoints whose height is a
-- terrain estimate) let the bot "arrive" under an upstairs quest giver
-- (Mountaineer Stormpike, Thelsamar, 10:11 log: three refused interacts).
-- `exact` targets need the same floor: within EXACT_DZ.
local EXACT_DZ = 2.5

local function indoors()
    local p = safe(function() return izi.me() end)
    return p and safe(function() return p:is_valid() and p:is_indoors() end) == true
end

local function near(pos, yards, exact, allow_snap)
    exact = exact or indoors()
    local me = safe(function() local me = izi.me() return me and me:get_position() end)
    if not me or not pos then
        return false
    end
    -- 2026-12-02: deep in the water the depth counts - directly above a submerged object is not near it
    if type(movement.swimming) == "function" and type(me.z) == "number" and type(pos.z) == "number"
        and movement.swimming() == true then
        local d3 = geometry.distance_flat(me, pos)
        if type(d3) ~= "number" then return false end
        return math.sqrt(d3 * d3 + (me.z - pos.z) ^ 2) <= yards
    end
    if type(me.z) ~= "number" or type(pos.z) ~= "number" or me.z ~= me.z or pos.z ~= pos.z
        or math.abs(me.z-pos.z) > (exact and EXACT_DZ or ARRIVE_DZ) then return false end
    local d = geometry.distance_flat(me, pos)
    -- 1.20.1: AXIOM ended its walk "arrived" a few yards short (the navmesh ends
    -- there): as near as it gets - not asked again every tick (a loop of instant walks)
    if type(d) == "number" and d > yards and not exact and allow_snap == true and type(movement.reached_short) == "function"
        and movement.reached_short(pos) then
        return true
    end
    if type(d) ~= "number" or d > yards then
        return false
    end
    if exact then
        return type(me.z) == "number" and type(pos.z) == "number"
            and math.abs(me.z - pos.z) <= EXACT_DZ
    end
    if type(me.z) ~= "number" or type(pos.z) ~= "number" or math.abs(me.z - pos.z) <= ARRIVE_DZ then
        return true
    end
    return false
end

--- The entity (NPC or object) LibForeverData names as giver / taker of quest qid, or nil.
function TK.lfd_entity(qid, kind)
    local ok_l, lfd = pcall(require, "lfd")
    if not ok_l or type(lfd) ~= "table" or type(lfd.quest_entity) ~= "function" then return nil end
    return lfd.quest_entity(qid, kind)
end

--- 0.1.8 (swimming): a goal point from the guide has x and y but the height of the floor / water level there; a target that
--- really sits at depth (a sunken NPC or chest) keeps the height of its spawn in LibForeverData. Only while the player swims,
--- only for the current goal's NPC ids, and only when the spawn is within 12 yd of the point and 2+ yd off its height.
function TK.depth_hint(pos)
    if type(movement.swimming) ~= "function" or movement.swimming() ~= true then return pos end
    if type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.y) ~= "number" then return pos end
    local ok_l, lfd = pcall(require, "lfd")
    if not ok_l or type(lfd) ~= "table" or type(lfd.depth_at) ~= "function" then return pos end
    local g = guide.goal()
    if type(g) ~= "table" then return pos end
    local ids = { g.npc_id }
    for i = 1, math.min(6, type(g.src_ids) == "table" and #g.src_ids or 0) do ids[#ids + 1] = g.src_ids[i] end
    for i = 1, #ids do
        local z = type(ids[i]) == "number" and lfd.depth_at(ids[i], pos.x, pos.y, 12) or nil
        if z and (type(pos.z) ~= "number" or math.abs(z - pos.z) >= 2) then
            if TK.depth_said ~= ids[i] then
                TK.depth_said = ids[i]
                trail("swim", "swimming: npc %d spawns at height %.1f here (the guide point had %s) - the walk keeps that depth",
                    ids[i], z, tostring(pos.z))
            end
            return { x = pos.x, y = pos.y, z = z }
        end
    end
    return pos
end

local function walk_to(pos, note, arrive, exact)
    pos = TK.depth_hint(pos)
    -- 0.1.86: a destination without a height (a flight point record with no z, log 2026-12-11 21:36) gets the player's own
    -- height - the floor nearest it is picked below - instead of going out with z nil (the trail line failed on it too).
    if type(pos) == "table" and type(pos.x) == "number" and type(pos.y) == "number" and type(pos.z) ~= "number" then
        local me = safe(function() local m = izi.me() return m and m:get_position() end)
        pos = { x = pos.x, y = pos.y, z = me and tonumber(me.z) or 0 }
    end
    local indoor = indoors()
    local floor_required = true
    arrive = arrive or ARRIVE
    if near(pos, arrive, exact) then
        return false
    end
    -- 1.20.0: no "one move_to per guide waypoint" branch (1.4.0) any more -
    -- guide travel is the guide's walk: the same destination while moving is a
    -- no-op, a new one one retarget (nudge / nav_to), never a stop first.
    -- Movement treats 5 yards as arrived and stops. Asking it for another
    -- 2 yards at a building door is the stall both Kharanos sessions showed:
    -- "no progress toward the nav for 4s (7 yd) - steering".
    if arrive >= TALK_ARRIVE then
        local me = safe(function() local me = izi.me() return me and me:get_position() end)
        local d = me and geometry.distance_flat(me, pos)
        if type(d) == "number" and d <= TALK_ARRIVE
            and not (floor_required and type(me.z) == "number" and type(pos.z) == "number"
                and math.abs(me.z - pos.z) > EXACT_DZ) then
            return false
        end
    end
    if g_force_path then
        -- A stall recovery: whatever path is running got the bot nowhere.
        g_force_path = false
        last_walk_x, last_walk_y, last_aim_x, last_aim_y = nil, nil, nil, nil
    end
    -- Only when the destination moves to a new yard: formatting the line
    -- every frame just to have errorlog throw it away is what this avoids.
    local wx, wy = math.floor(pos.x), math.floor(pos.y)
    local moved = wx ~= last_walk_x or wy ~= last_walk_y
    if moved then
        last_walk_x, last_walk_y = wx, wy
        local me = safe(function() local me = izi.me() return me and me:get_position() end)
        trail("walk", "to (%.0f, %.0f, %.0f) %.0fy away for %s", pos.x, pos.y, pos.z,
            me and geometry.distance(me, pos) or -1, tostring(note))
    end
    local blocked_area = movement.is_blocked(pos)
    if blocked_area or movement.last_fail_offmesh() then
        movement.clear_fail()
        local me = safe(function() local me = izi.me() return me and me:get_position() end)
        local d = me and geometry.distance_flat(me, pos)
        -- Close enough to search for the NPC instead of walking forever.
        if not floor_required and type(d) == "number" and d <= TALK_SEARCH_FAR then
            return false
        end
        -- 2.281.0: told to the guide-mismatch check (quest/mismatch.lua)
        local mm = package.loaded["quest/mismatch"]
        if type(mm) == "table" then pcall(mm.note_unreachable) end
        state.set_note("Quest", "Guide: cannot reach " .. note)
        -- 1.2.48 NOT FOR EVER: the same unreachable target for UNREACH_HOLD_S (log: "cannot reach Moonwell Water Tube",
        -- 108 stale statuses) holds its goal as blocked; the 2-minute blocked-goal rule then asks for a step skip.
        local nowu = izi.now()
        local ukey = tostring(note)
        if g_unreach.key ~= ukey or nowu < g_unreach.t0 or nowu - g_unreach.seen > 20 then
            g_unreach.key, g_unreach.t0 = ukey, nowu
        end
        g_unreach.seen = nowu
        -- Physical area blocks and off-mesh destinations have separate hold times.
        -- A planning timeout never creates a physical area block.
        if nowu - g_unreach.t0 >= (blocked_area and 25 or 180) then
            local cg = guide.goal()
            if cg and not cg.held then
                trail("quest", "%s: unreachable for %d s - holding this goal", ukey, math.floor(nowu - g_unreach.t0))
                guide.hold_goal(guide.step_num(), cg.index, "blocked: cannot reach " .. ukey)
            end
            g_unreach.t0 = nowu
        end
        return true
    end
    if movement.is_quiet() or movement.in_combat_movement() then
        state.set_note("Quest", "Nav settle")
        return true
    end
    state.set_note("Quest", "Guide: " .. note)
    g_in_travel = true
    -- 2.266.0: the recorded inn / flight-path roads are gone - the
    -- destination itself is navigated (AXIOM windows).
    local target = pos
    local tx = math.floor(target.x or 0)
    local ty = math.floor(target.y or 0)
    local aim_moved = tx ~= last_aim_x or ty ~= last_aim_y
    if aim_moved then
        last_aim_x, last_aim_y = tx, ty
    end
    if type(movement.keep_path) == "function" then
        movement.keep_path(true)
    end
    if type(movement.set_approach) == "function" then
        -- A short road hop is not "closing on the NPC". Wall checks still run.
        -- The last yards use the real destination, so the NPC approach returns.
        local approach = approach_kind()
        movement.set_approach(approach)
    end
    -- Arrival always checks the floor; only observed indoor/exact approaches
    -- need a fixed-height route. Distant outdoor waypoint heights are hints.
    local deep = type(movement.underwater) == "function" and movement.underwater() == true
    if not deep and type(movement.swimming) == "function" and movement.swimming() == true and type(target.z) == "number" then
        -- 0.1.9: a swimmer on the surface whose target lies 3+ yd lower (a chest on the sea floor) dives to it
        local mep = safe(function() local me = izi.me() return me and me:get_position() end)
        deep = mep ~= nil and type(mep.z) == "number" and target.z < mep.z - 3
    end
    if deep and type(movement.approach_to) == "function" then
        -- 2026-12-02: a submerged object / waypoint keeps its depth (swim down / up to it)
        movement.approach_to(target, true, "swim", arrive)
        return true
    end
    if (exact or indoor) and type(movement.approach_to) == "function" then
        movement.approach_to(target, true, exact and "interaction" or "indoor")
        return true
    end
    if movement.is_moving() then
        -- The arrow moved, the next waypoint is up, or the road point advanced.
        -- One retarget, no stop.
        if (moved or aim_moved) and type(movement.nudge) == "function" then
            movement.nudge(target)
        end
    elseif type(movement.guide_to) == "function" then
        movement.guide_to(target)        -- 3.7.0: the exact server path, 5 yd waypoints, checked 15 yd ahead
    else
        movement.nav_to(target, true)
    end
    return true
end

--- The quest title the NPC's frames will list, for selecting it.
---
--- The quest log has it for a turnin. An accept is not in the log yet, so the
--- guide line is used with its verb stripped; quest/npc also takes a lone
--- entry without any title match, which covers most givers.
local function quest_title(goal, kind, qid)
    qid = qid or goal.quest_id
    local title = qid and guide.log_title(qid) or nil
    if title then
        return title
    end
    -- A multi-quest goal's line names several quests: no single title.
    if qid ~= goal.quest_id then
        return nil
    end
    local vm = guide.version_module()
    if vm and type(vm.quest_title) == "function" then
        local known = vm.quest_title(qid)
        if known then return known end
    end
    local text = goal.text
    if type(text) ~= "string" then
        return nil
    end
    if kind == "accept" then
        text = text:gsub("^[Aa]ccept%s+", "")
    elseif kind == "turnin" then
        text = text:gsub("^[Tt]urn%s*[Ii]n%s+", "")
    end
    return text
end

-- One file-level table for the quest step handlers (2.210.0); 0.1.62 (R10): declared here, ahead of the parts
local IS = { step = { key = nil, t = 0, tries = 0 }, GAP = 1.0, TRIES = 5, NEVER_DESTROY = { [6948] = true } }

-- ----------------------------------------------------------------------------
-- 0.1.62 (R10): quest/engine_buy - buy, destroy and equip steps
local P_engine_buy = require("quest/engine_buy").install({
    ES = ES, IS = IS, TALK_ARRIVE = TALK_ARRIVE, gamever = gamever, gossip = gossip, guide = guide,
    izi = izi, movement = movement, safe = safe, state = state, targeting = targeting, trail = trail,
    walk_to = walk_to,
})
local BUY_GAP, buy_goal, strip_codes = P_engine_buy.BUY_GAP, P_engine_buy.buy_goal, P_engine_buy.strip_codes

-- 0.1.62 (R10): quest/engine_trainer - quest, profession and class trainer steps
local P_engine_trainer = require("quest/engine_trainer").install({
    BUY_GAP = BUY_GAP, ES = ES, IS = IS, TALK_ARRIVE = TALK_ARRIVE, TALK_REACH = TALK_REACH, gossip = gossip,
    gui = gui, guide = guide, izi = izi, movement = movement, near = near, safe = safe,
    state = state, strip_codes = strip_codes, targeting = targeting, trail = trail, walk_to = walk_to,
})
local STEP_RETRY, prof_goal, train_goal = P_engine_trainer.STEP_RETRY, P_engine_trainer.prof_goal, P_engine_trainer.train_goal

--- Find the NPC for an accept, a turnin or a talk goal.
---
--- In order of how certain the answer is:
---   1. an NPC learned for this exact quest on an earlier visit
---   2. the waypoint's title, which guide sets to the NPC it points at
---   3. the player's own target, when it is a friendly creature
---   4. the nearest friendly unit standing at the waypoint
-- NPCs that did not offer this goal's quest, or ran out of tries (2.50.0).
-- GUID -> true; cleared when the goal changes. find_giver skips them, so a
-- guard picked as "nearest at the waypoint" is not retried until the
-- watchdog steps in.
local g_bad_givers = {}

local function npc_id_of_unit(u)
    local id = u and safe(function() return u:get_npc_id() end) or nil
    if type(id) == "number" and id > 0 then return id end
    return nil
end
local g_giver_learned = nil   -- 2.185.0: { kind, qid, npc, text } when the giver came from a learned id

-- 2.297.0: NPC BLACKLIST. An NPC whose interaction still failed after a
-- retry and a UI reload is left alone for BLACK_FOR seconds (by guid and npc
-- id). Kept in TK (engine.lua is at Lua's 200-local limit).
TK.black = {}                  -- "g:<guid>" / "id:<npc id>" -> until
TK.RELOAD_WAIT = 30
TK.GOSSIP_WAIT = 6             -- 1.6.0: s a gossip frame stays open for the guide's auto-gossip
TK.CLICK_DONE = 2.0            -- 1.6.0: s after a clicknpc interact (no window) it counts as clicked
TK.PASSIVE_WAIT = 20           -- 1.6.0: s at a passive goal's waypoint with nothing of it in sight
function TK.talk_can_finish(gossip_open, elapsed)
    if gossip_open and elapsed < TK.GOSSIP_WAIT then
        for _, goal in ipairs(guide.goals() or {}) do
            if goal.action == "gossip" and goal.is_complete ~= true then return false end
        end
    end
    return true
end
TK.BLACK_FOR = 1800
local function blacklisted(unit)
    if not unit then return false end
    local now = izi.now()
    local g = safe(function() return unit:get_guid() end)
    local id = npc_id_of_unit(unit)
    -- audit 1.19.0: ipairs stopped at a nil guid key, so the npc-id entry was
    -- never checked for a unit whose guid could not be read
    local keys = { g and ("g:" .. g) or false, id and ("id:" .. id) or false }
    for i = 1, 2 do
        local k = keys[i]
        if k and TK.black[k] then
            if TK.black[k] > now then return true end
            TK.black[k] = nil
        end
    end
    return false
end

--- g_bad_givers plus the blacklisted guids, for the guide's searches.
function TK.excl()
    local now, set = izi.now(), {}
    for g, v in pairs(g_bad_givers) do set[g] = v end
    for k, t in pairs(TK.black) do
        if t > now and k:sub(1, 2) == "g:" then set[k:sub(3)] = true end
    end
    return set
end

local function bad(unit)
    local g = unit and safe(function() return unit:get_guid() end)
    return (g ~= nil and g_bad_givers[g] == true) or blacklisted(unit)
end

-- AT THE GOAL (2.215.0). A name, a learned id or the player's target only
-- identifies the NPC when it stands at the goal's waypoint - the guide's
-- .goto for a dialog step is the NPC's own spot. Searched around the PLAYER,
-- a turn-in picked Grelin Whitebeard 6 yd away while the guide pointed
-- 200 yd off. No waypoint: anywhere in range, as before.
local function at_goal(unit, wps)
    if #wps == 0 then return true end
    local up = safe(function() return unit:get_position() end)
    if not up then return false end
    for i = 1, #wps do
        local p = wps[i].pos
        local d = p and geometry.distance_flat(up, p)
        if type(d) == "number" and d <= TALK_SEARCH_FAR then return true end
    end
    return false
end

--- 1.5.2: the nearest valid, living unit with this NPC id that is not "bad"
--- (talked to already on this goal / blacklisted), within `range`.
-- duplicate (audit D6): NPC by id -> targeting.find_npc is the copy to keep
local function nearest_npc_by_id(player, npc_id, range)
    local list = targeting.visible_objects and targeting.visible_objects() or nil
    if type(list) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true and safe(function() return u:is_unit() end) == true
            and safe(function() return u:get_npc_id() end) == npc_id
            and safe(function() return u:is_dead() end) ~= true and not bad(u) then
            local d = safe(function() return player:distance_to(u) end)
            if type(d) == "number" and d <= range and (best_d == nil or d < best_d) then best, best_d = u, d end
        end
    end
    return best
end

--- 0.1.9 (log 2026-12-04 17:59-18:08, two restarts): every point of the goal lay inside a loaded death zone (8 deaths, 20 min left) and
--- the bot stood where it started, 895 yd away, for 9 minutes (status_stale 24 s ... 118 s). Now it walks to the zone's edge on its own
--- side and waits there; after DZ_WAIT_S in all the goal is held (the step watchdog skips it).
function TK.dz_hold(zn, goal, now, label)
    local dzs = TK.dz
    local dkey = tostring(guide.step_num()) .. "|" .. tostring(goal.index)
    if dzs.key ~= dkey then dzs.key, dzs.t0, dzs.said = dkey, now, nil end
    local me = safe(function() local me = izi.me() return me and me:get_position() end)
    if zn and me and type(zn.x) == "number" and type(zn.r) == "number" then
        local dx, dy = me.x - zn.x, me.y - zn.y
        local dist = math.sqrt(dx * dx + dy * dy)
        local want = zn.r + TK.DZ_EDGE
        if dist > want + 15 and dist > 0 then
            local k = want / dist
            local edge = { x = zn.x + dx * k, y = zn.y + dy * k, z = me.z }
            if not dzs.said then
                dzs.said = true
                trail("quest", "every point of goal %d lies in the %s death zone - walking to its edge (%.0f yd from the centre) to wait",
                    goal.index or 0, tostring(zn.name), want)
            end
            if walk_to(edge, "the edge of the " .. tostring(zn.name) .. " area", 10) then return true end
        end
    end
    if (now - dzs.t0) >= TK.DZ_WAIT_S then
        trail("quest", "goal %d waited %d s for the %s death zone - holding it", goal.index or 0, TK.DZ_WAIT_S, tostring(zn and zn.name))
        guide.hold_goal(guide.step_num(), goal.index, "blocked: death zone " .. tostring(zn and zn.name))
        dzs.key = nil
    end
    return false
end

--- Every NPC / object LibForeverData names as giver / taker of quest qid ({} when unknown or unreadable).
function TK.lfd_entities(qid, kind)
    local ok_l, lfd = pcall(require, "lfd")
    if not ok_l or type(lfd) ~= "table" then return {} end
    if type(lfd.quest_entities) == "function" then
        local okq, list = pcall(lfd.quest_entities, qid, kind)
        return okq and type(list) == "table" and list or {}
    end
    local e = TK.lfd_entity(qid, kind)
    return e and { e } or {}
end

--- 2026-12-05: the live quest giver for a dialog goal the guide names no NPC for: a living, non-player unit with the
--- quest-giver npc flag (0x2, unit:get_npc_flags) within TK.LIVE_GIVER_YD of a goal waypoint (of the player when the goal
--- has none), not ruled out (bad). One related to an active quest (unit:is_quest_unit) first, then the nearest.
TK.LIVE_GIVER_YD = 40
TK.QUEST_GIVER_FLAG = 0x2
function TK.quest_giver_at(player, wps)
    local list = targeting.visible_objects and targeting.visible_objects() or nil
    if type(list) ~= "table" then return nil end
    local me = safe(function() return player:get_position() end)
    local best, best_key = nil, nil
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true and safe(function() return u:is_unit() end) == true
            and safe(function() return u:is_player() end) ~= true and safe(function() return u:is_dead() end) ~= true and not bad(u) then
            local f = safe(function() return u:get_npc_flags() end)
            if type(f) == "number" and math.floor(f / TK.QUEST_GIVER_FLAG) % 2 == 1 then
                local up = safe(function() return u:get_position() end)
                local d
                if up and #wps > 0 then
                    for j = 1, #wps do
                        local dj = wps[j].pos and geometry.distance_flat(up, wps[j].pos)
                        if type(dj) == "number" and (d == nil or dj < d) then d = dj end
                    end
                elseif up and me then
                    d = geometry.distance_flat(up, me)
                end
                if type(d) == "number" and d <= TK.LIVE_GIVER_YD then
                    local k = d - ((safe(function() return u:is_quest_unit() end) == true) and 1000 or 0)
                    if best_key == nil or k < best_key then best, best_key = u, k end
                end
            end
        end
    end
    return best
end

local function find_giver(player, goal, kind, wps, qid)
    qid = qid or goal.quest_id
    -- 1.4.0 (guide spec): the NPC is found ONLY by get_npc_id == goal.npc_id (a
    -- gossip / home / buy goal borrows the step's talk NPC id). Not visible:
    -- the caller walks to the goal's waypoint and waits - no name, learned id,
    -- raid marker, waypoint title, player target or nearest-NPC guess.
    if goal.npc_id then
        -- 1.5.0: 300 yd; 1.5.2: the nearest one not talked to yet (a goal with
        -- several NPCs of the id - six Scared Civilians - takes them in turn)
        local unit = nearest_npc_by_id(player, goal.npc_id, 300)
        if unit then
            return unit, "guide npc id " .. tostring(goal.npc_id)
        end
        return nil, nil
    end
    -- 1.17.0 (user: "Player not interacting with objects to turn in quests"):
    -- no talk NPC - the step's click goal names the OBJECT that gives / takes
    -- the quest ("click Scourge Cauldron" / turnin Target: Dalson's Tears##5219,
    -- "click Mrs. Dalson's Diary" / accept ##5058). Found by name, nearest the
    -- click goal's waypoint (guide.find_object), opened with use_object
    -- (movement.interact).
    if kind == "accept" or kind == "turnin" then
        local shaped = guide.goals() or {}
        for i = 1, #shaped do
            local sg = shaped[i]
            if type(sg) == "table" and sg.action == "click" and not sg.quest_id then
                local o = guide.find_object(player, 300, sg)
                if o and not bad(o) then
                    return o, "guide click object '" .. tostring(safe(function() return o:get_name() end)) .. "'"
                end
            end
        end
        -- 0.1.9 (log 2026-12-04 17:53, "waiting at turn in Lifting the Curse", 3 recoveries, 2 minutes): a Polestar turn-in without NPC or
        -- click goal. LibForeverData knows who takes the quest: here object 112948 "Intrepid's Locked Strongbox" on the sea floor (z -13).
        -- Found in sight by id (NPC) or name (object), then walked to like any other giver.
        -- 2026-12-05 (log 05:39-05:50 "turn in Nek'rosh's Gambit", 5 minutes at the waypoint, step skipped with the goal open):
        -- every entity the addon names is tried, not only the first (quest 465: objects 1609 and 630696, "Dragonmaw Catapult").
        local ents = qid and TK.lfd_entities(qid, kind) or {}
        for i = 1, #ents do
            local ent = ents[i]
            local found
            if ent.kind == "npc" then
                found = nearest_npc_by_id(player, ent.id, 300)
            elseif ent.name then
                found = guide.find_object(player, 300, { npc = ent.name, target = ent.name }, nil, true)
                if found and bad(found) then found = nil end
            end
            if found then return found, "libforeverdata " .. ent.kind .. " " .. tostring(ent.id) .. " '" .. tostring(ent.name) .. "'" end
        end
        -- 2026-12-05: without the addon data (its files unreadable in game), the NPC that took this exact quest on an
        -- earlier visit (guide.learn_quest_npc), standing at the goal ...
        local learned = qid and type(guide.known_quest_npc) == "function" and safe(function() return guide.known_quest_npc(kind, qid, goal.text) end)
        if type(learned) == "number" then
            local u = nearest_npc_by_id(player, learned, 300)
            if u and at_goal(u, wps) then return u, "learned id " .. tostring(learned) end
        end
        -- ... then the live game: a quest giver (npc flag 0x2) standing within TK.LIVE_GIVER_YD of the waypoint. Asked in
        -- turn (one that does not list the quest is ruled out: g_bad_givers), never a stranger elsewhere.
        local live = TK.quest_giver_at(player, wps)
        if live then return live, "quest giver at the waypoint '" .. tostring(safe(function() return live:get_name() end)) .. "'" end
    end
    return nil, nil
end

--- 2026-12-05: a dialog goal (accept / turn-in) whose giver was found by none of find_giver's ways while the player stands at
--- its waypoint: after TK.NO_GIVER_WAIT s there it is held as blocked, said once on the console, and the step's other goals go
--- on - not 5 minutes of "waiting at" and a whole-step skip with the goal still open. True when it held the goal.
TK.NO_GIVER_WAIT = 45
TK.no_giver_at = {}
function TK.no_giver(goal, kind, qid, wps, label)
    local at = false
    for i = 1, #wps do
        if wps[i].pos and near(wps[i].pos, TALK_SEARCH_FAR) then at = true break end
    end
    if not at then return false end
    local now = izi.now()
    local w = TK.no_giver_at
    local key = tostring(guide.step_num()) .. "|" .. tostring(goal.index) .. "|" .. tostring(qid)
    if w.key ~= key or (now - (w.seen or now)) > 5 then w.key, w.t0 = key, now end
    w.seen = now
    if (now - w.t0) < TK.NO_GIVER_WAIT then
        state.set_note("Quest", string.format("Guide: looking for who %s %s (%.0f s)", kind == "accept" and "gives" or "takes",
            tostring(label), TK.NO_GIVER_WAIT - (now - w.t0)))
        return false
    end
    w.key = nil
    trail("quest", "%s: no NPC or object for quest %d found at its waypoint in %d s (LibForeverData, learned NPC, quest givers within %d yd) - held as blocked",
        tostring(label), qid, TK.NO_GIVER_WAIT, TK.LIVE_GIVER_YD)
    require("actlog").console_warn(string.format(
        "[Master Farmer - Polestar Party] Quest goal '%s': nobody at its waypoint %s quest %d - holding this goal as blocked.",
        tostring(label), kind == "accept" and "gives" or "takes", qid))
    guide.hold_goal(guide.step_num(), goal.index, "blocked: no NPC or object for quest " .. tostring(qid) .. " at its waypoint")
    return true
end

--- A goal changed: if the previous one was a dialog the bot drove and it
--- landed, record the NPC as that quest's giver or taker.
local function commit_pending()
    -- The goal's identified-NPC state goes with the goal (2.215.0). Reset here,
    -- not in tick_inner's goal-change block that calls this (2.218.0): one more
    -- upvalue there (TK) made tick_inner 61 upvalues, past the client Lua's
    -- limit of 60, and quest/engine.lua stopped compiling in game.
    TK.gid.tried, TK.gid.refused, TK.gid.asks = nil, nil, nil
    local p = g_pending
    g_pending = nil
    if not p or not p.npc_id or not p.quest_id then
        return
    end
    local on = safe(function() return core.quests.is_on_quest(p.quest_id) end) == true
    -- A turn-in is proven by the hand-in, not by the quest being gone
    -- (2.215.0): a timed quest that expired is gone too, and Grelin
    -- Whitebeard was learned as the taker of Scalding Mornbrew that way.
    local turned = npc.was_turned_in(p.quest_id)
        or safe(function() return core.quests.is_quest_flagged_completed(p.quest_id) end) == true
    local landed = (p.kind == "accept" and on) or (p.kind == "turnin" and not on and turned)
    if landed then
        guide.learn_quest_npc(p.kind, p.quest_id, p.npc_id)
        debug("learned %s npc %d for quest %d", p.kind, p.npc_id, p.quest_id)
    end
end

-- ----------------------------------------------------------------------------
-- GOAL HANDLERS
-- ----------------------------------------------------------------------------

--- The quest this accept / turn-in goal is about right now (2.134.0).
---
--- guide names it in quest_id, or in ids for a multi-quest goal
--- (acceptmultiple / turninmultiple), which used to fall through to the
--- generic talk path: the bot opened a frame, called the goal done after two
--- seconds and never handed anything in. The first id still to do wins:
--- an accept not yet in the log and never completed, a turn-in in the log and
--- not handed in this session.
---
--- Returns (quest_id) to work on, or (nil, why) when every id the goal names
--- is already satisfied - the guide's snapshot can lag a tick, or the player
--- did it by hand (2.63.0) - or the goal names none.
local function resolve_quest(goal, kind)
    local ids = guide.goal_quest_ids(goal)
    if #ids == 0 then
        return nil, "names no quest"
    end
    local skipped = type(state.quest.skipped) == "table" and state.quest.skipped or {}
    for i = 1, #ids do
        local id = ids[i]
        -- 2.286.0: the quest log by id list and title too (npc.in_log)
        local on = npc.in_log(id, quest_title(goal, kind, id))
        local done = IS.DONE.done(id)                 -- 1.13.0: the completed-quest set
        if kind == "accept" then
            if on ~= true and not done and not skipped[id] then
                return id
            end
        elseif on == true and not npc.was_turned_in(id) then
            return id
        elseif on == nil and not done and not npc.was_turned_in(id) then
            -- The build cannot say: try it, the NPC's list decides.
            return id
        end
    end
    if kind == "accept" then
        return nil, "already accepted or completed"
    end
    return nil, "no quest of this goal is in the log (handed in, or never taken)"
end

--- Anything the quest log says about the goal's quests, as one string, so
--- a change between ticks counts as progress.
local function log_signature(goal)
    local ids = guide.goal_quest_ids(goal)
    local parts = {}
    for i = 1, #ids do
        local id = ids[i]
        local on = safe(function() return core.quests.is_on_quest(id) end) == true
        local done = safe(function() return core.quests.is_quest_flagged_completed(id) end) == true
        parts[#parts + 1] = (on and "1" or "0") .. (done and "1" or "0")
    end
    return table.concat(parts, ",")
end

local function stall_reset(now)
    g_stall.t, g_stall.seen, g_stall.best, g_stall.reach = now, now, nil, false
    g_stall.npc_seq, g_stall.log, g_stall.recoveries, g_stall.pos, g_stall.talked = nil, nil, 0, nil, nil
    g_stall.giver = nil
end

-- 0.1.18 (log 2026-12-06 13:53-14:47): every 10 km walk from Auberdine to the Barrens turn-in "stalled" 20 s in
-- (recovery 1, 2, 3 of 3, then the goal held and the step's other goal sent the bot back to the flight master):
-- the path leaves the town AWAY from the goal (10076 -> 10131 yd straight-line), so the straight-line distance
-- never improved. Far from the goal (TK.FAR_WALK yd), walking TK.FAR_STEP yd from where progress was last
-- counted is progress too; a bot stuck in one place is still caught.
TK.FAR_WALK, TK.FAR_STEP = 150, 15

--- Record this tick's progress. `d` is the distance to what the bot is
--- walking to (the NPC, or the waypoint while no NPC is found), `me` the
--- player's position. Returns true when STALL_AFTER seconds have passed without any.
local function stalled(now, goal, d, me)
    -- A transport error is not a failed NPC interaction or an impossible goal.
    if movement.transport_blocked and movement.transport_blocked() then
        g_stall.t, g_stall.seen = now, now
        return false
    end
    -- 1.2.51: a walk still waiting for AXIOM's path is the server being slow
    -- (Stormwind waited 36 s; the 30 s rule restarted it and reset the wait).
    -- Wait up to 90 s for it; after that it counts as no progress again.
    if movement.awaiting_path and movement.awaiting_path() then
        g_stall.await0 = g_stall.await0 or now
        if (now - g_stall.await0) < 90 then
            g_stall.t, g_stall.seen = now, now
            return false
        end
    else
        g_stall.await0 = nil
    end
    -- 2.281.0: a held guide mismatch is not a stall (recoveries would skip
    -- one guide goal after another).
    local mm = package.loaded["quest/mismatch"]
    if type(mm) == "table" and mm.held() then
        g_stall.t, g_stall.seen = now, now
        return false
    end
    -- Ticks spent fighting, resting or looting are not this goal's time.
    if (now - g_stall.seen) > 1.0 then
        g_stall.t = now
    end
    g_stall.seen = now
    local moved = false
    if type(d) == "number" then
        -- Circling a door at 5-8 yards looks like 2-yard gains. Once we are
        -- that close, only reaching the NPC (or a dialog / log change) counts.
        local was_far = g_stall.best == nil or g_stall.best > TALK_ARRIVE
        if g_stall.best == nil or d < g_stall.best - STALL_GAIN then
            if was_far or d <= TALK_REACH then
                g_stall.best = d
                moved = true
            elseif d < g_stall.best then
                g_stall.best = d
            end
        end
        local in_reach = d <= TALK_REACH
        if in_reach and not g_stall.reach then
            moved = true
        end
        g_stall.reach = in_reach
    end
    local ns = npc.progress_seq()
    if ns ~= g_stall.npc_seq then
        g_stall.npc_seq = ns
        moved = true
    end
    local sig = log_signature(goal)
    if sig ~= g_stall.log then
        g_stall.log = sig
        moved = true
    end
    if g_talk_opened ~= 0 and g_stall.talked ~= true then
        g_stall.talked = true
        moved = true
    end
    -- 0.1.18: a far walk is judged by distance walked, not only by straight-line gain
    if type(me) == "table" and type(me.x) == "number" and type(me.y) == "number" then
        local p = g_stall.pos
        if moved or p == nil then
            g_stall.pos = { x = me.x, y = me.y }
        elseif type(d) == "number" and d > TK.FAR_WALK
            and (me.x - p.x) ^ 2 + (me.y - p.y) ^ 2 >= TK.FAR_STEP * TK.FAR_STEP then
            g_stall.pos = { x = me.x, y = me.y }
            moved = true
        end
    end
    if moved then
        g_stall.t = now
        return false
    end
    return (now - g_stall.t) >= STALL_AFTER
end

--- The recovery sequence for a stalled NPC goal. Returns true when the goal
--- was given up on.
local function recover_stall(now, goal, label)
    -- A stall at a learned NPC (2.185.0): the pairing is suspect - forget it.
    if g_giver_learned and g_giver_learned.npc then
        trail("act", "%s: stalled at learned npc %d - forgotten", tostring(label), g_giver_learned.npc)
        guide.forget_quest_npc(g_giver_learned.kind, g_giver_learned.qid, g_giver_learned.npc, g_giver_learned.text)
        g_giver_learned = nil
    end
    g_stall.recoveries = g_stall.recoveries + 1
    -- 2.297.0: THE LADDER for an NPC that was found: 1st stall - retry the
    -- interaction; 2nd - retry; 3rd -
    -- blacklist the NPC for 30 minutes and move on.
    local gv = g_stall.giver
    local step_txt = ({ "retrying the interaction", "retrying again", "blacklisting the NPC" })[g_stall.recoveries]
    trail("act", "%s: no progress for %.0f s - recovery %d of %d%s", tostring(label),
        STALL_AFTER, g_stall.recoveries, STALL_MAX,
        (gv and step_txt) and (" (" .. tostring(gv.name) .. ": " .. step_txt .. ")") or "")
    npc.close()
    movement.nav_stop()
    guide.invalidate()
    g_giver_walk = nil
    g_talk_opened = 0
    ES.g_act_until = 0
    g_hold_until = 0
    g_close_in = false
    g_bind_asked = false
    g_bad_givers = {}
    g_bad_since = 0
    TK.gid.tried, TK.gid.refused, TK.gid.asks = nil, nil, nil
    g_force_path = true
    g_stall.t, g_stall.best, g_stall.reach = now, nil, false
    -- 1.6.0 (audit: after the ladder's UI reload guide read "no active step" and the
    -- continent broke): no UI reload - the 2nd rung is a plain retry
    if gv and g_stall.recoveries >= STALL_MAX then
        local until_t = now + TK.BLACK_FOR
        if gv.guid then TK.black["g:" .. gv.guid] = until_t end
        if gv.id then TK.black["id:" .. gv.id] = until_t end
        require("actlog").console_warn(string.format(
            "[Master Farmer - Polestar Party] %s: %s did not respond after two retries - blacklisted for 30 minutes.",
            tostring(label), tostring(gv.name)))
        g_stall.giver = nil
        g_stall.recoveries = 0
        guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. tostring(gv.name) .. " did not respond")
        return true
    end
    if g_stall.recoveries >= STALL_MAX then
        -- Hold only this goal. The step watchdog owns the final extended-stall skip.
        local key = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
        TK.gave_up = key
        g_stall.recoveries = 0
        require("actlog").console_warn(string.format(
            "[Master Farmer - Polestar Party] Quest goal '%s': no progress after %d recoveries - holding this goal.",
            tostring(label), STALL_MAX))
        guide.hold_goal(guide.step_num(), goal.index, "blocked: no progress after interaction retries")
        return true
    end
    return false
end

-- FAILED QUESTS (2.162.0). A timed quest (Scalding Mornbrew Delivery: a hot
-- drink to deliver in minutes) that runs out cannot be handed in - the NPC
-- simply does not list it, and the 12:24 session "tried another NPC" at
-- every unit near the trainer. The quest log says so (is_complete == -1):
-- the quest is abandoned, the bot walks back to where it was accepted,
-- takes it again, and the turn-in goal carries on. Where each quest was
-- accepted is remembered (npc id + position), saved with the settings.
local g_accept_at = {}       -- quest id -> { npc = id, x, y, z }
local g_redo = nil           -- { qid, title, npc, pos, since }
local REDO_TIMEOUT = 180

do
    local ok_s, settings = pcall(require, "settings")
    if ok_s and type(settings) == "table" and type(settings.register) == "function" then
        settings.register("accept_at", function()
            local parts = {}
            for qid, a in pairs(g_accept_at) do
                parts[#parts + 1] = string.format("%d:%d:%.1f:%.1f:%.1f", qid, a.npc, a.x, a.y, a.z)
            end
            return #parts > 0 and table.concat(parts, ";") or nil
        end, function(v)
            if type(v) ~= "string" then return end
            for qid, id, x, y, z in v:gmatch("(%d+):(%d+):([%-%d%.]+):([%-%d%.]+):([%-%d%.]+)") do
                g_accept_at[tonumber(qid)] = { npc = tonumber(id), x = tonumber(x), y = tonumber(y), z = tonumber(z) }
            end
        end)
    end
end

local function remember_accept(qid, npc_id, unit)
    local p = unit and safe(function() return unit:get_position() end)
    if type(qid) ~= "number" or type(npc_id) ~= "number" or not p then return end
    g_accept_at[qid] = { npc = npc_id, x = p.x, y = p.y, z = p.z }
    local ok_s, settings = pcall(require, "settings")
    if ok_s and type(settings) == "table" and type(settings.mark_dirty) == "function" then
        settings.mark_dirty()
    end
end

--- Walk back to the giver of a failed quest and take it again. True while
--- it holds the tick.
local function redo_accept(player, goal, label)
    local r = g_redo
    if not r then return false end
    local now = izi.now()
    if safe(function() return core.quests.is_on_quest(r.qid) end) == true then
        trail("act", "quest %d taken again - back to the turn-in", r.qid)
        g_redo = nil
        return false
    end
    if (now - r.since) > REDO_TIMEOUT then
        trail("act", "could not take quest %d again in %ds - skipping the turn-in", r.qid, REDO_TIMEOUT)
        g_redo = nil
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    local unit = targeting.find_npc(player, r.npc, 40)
    local up = unit and safe(function() return unit:get_position() end)
    local d = up and geometry.distance_flat(safe(function() return player:get_position() end) or up, up)
    if not unit or (type(d) == "number" and d > TALK_ARRIVE) then
        local dest = up or r.pos
        if walk_to(dest, "take " .. tostring(r.title) .. " again", TALK_ARRIVE) then
            state.set_note("Quest", "Guide: going back to take " .. tostring(r.title) .. " again")
            return true
        end
        if not unit then
            state.set_note("Quest", "Guide: looking for the giver of " .. tostring(r.title))
            return true
        end
    end
    movement.nav_stop()
    local result = npc.accept(player, r.qid, r.title, r.npc, unit)
    if result == "done" or result == "skipped" then
        npc.close_frames()
        trail("act", "quest %d taken again - back to the turn-in", r.qid)
        g_redo = nil
        return true                    -- audit Q7: the close is this tick's action
    end
    if result == "not_offered" or result == "gave_up" or result == "bags_full" then
        npc.close()
        trail("act", "the giver would not offer quest %d again (%s) - skipping the turn-in", r.qid, tostring(result))
        g_redo = nil
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    state.set_note("Quest", "Guide: taking " .. tostring(r.title) .. " again")
    return true
end

-- 1.29.4: a quest started by a bag item (data/quest_items S: guide ".use id
-- >> to start the quest", guide "use X / accept X"): the item is used, the
-- quest panel it opens accepted - no NPC to find. TK.START_TRIES uses.
TK.START_TRIES, TK.START_GAP = 3, 3.0
function TK.item_accept(player, qid, label, goal)
    local ok_qi, qi = pcall(require, "questitems")
    local item = ok_qi and type(qi) == "table" and qi.starter_for(qid) or nil
    if not item then return TK.bag_start(qid, label, goal) end
    if safe(function() return core.quests.is_on_quest(qid) end) == true then return false end
    local okb, bags = pcall(require, "bags")
    if not (okb and type(bags) == "table" and (tonumber(bags.count(item)) or 0) > 0) then return false end
    local now = izi.now()
    TK.start = (TK.start and TK.start.qid == qid) and TK.start or { qid = qid, tries = 0, t = -1e9 }
    local panel = npc.open_panel()
    if panel and (panel.quest_id == qid or panel.quest_id == 0) then
        pcall(core.quests.accept_quest)
        pcall(core.quests.confirm_accept_quest)
        trail("act", "quest %d accepted from item %d", qid, item)
        TK.start.t = now
        return true
    end
    if TK.start.tries >= TK.START_TRIES then return false end
    if now - TK.start.t < TK.START_GAP then
        state.set_note("Quest", "Guide: " .. tostring(label) .. " - starting it from the item")
        return true
    end
    TK.start.tries, TK.start.t = TK.start.tries + 1, now
    movement.nav_stop()
    local used = guide.use_bag_item({ item_id = item }, nil)
    trail("act", "quest %d starts from item %d - used (try %d)%s", qid, item, TK.start.tries, used and "" or " - refused")
    state.set_note("Quest", "Guide: " .. tostring(label) .. " - starting it from the item")
    return true
end

-- 1.35.0 (log 14:17, step 93 "use "Count" Ungula's Mandible / accept 9911"):
-- no data names the item - an accept goal with no NPC whose step uses an item
-- (or holds a quest-starter loot item) is started from the bags (quest/bagstart:
-- the step's own items first, then every quest item with no use spell), the
-- panel it opens accepted. nil from bagstart: nothing left to try - the NPC
-- lookup carries on.
function TK.bag_start(qid, label, goal)
    local gl = guide.goals()
    local cur = type(goal) == "table" and goal or nil
    if cur and (cur.npc_id or cur.npc) then return false end
    local uses = false
    for i = 1, #gl do
        if gl[i].action == "use" or gl[i].action == "useany" then uses = true break end
    end
    local okb, bs = pcall(require, "quest/bagstart")
    if not okb then return false end
    local prefer = guide.step_item_ids(cur)
    local own = false
    for i = 1, #prefer do if bs.has(prefer[i]) then own = true break end end
    if not uses and not own then return false end
    local r = bs.start(qid, prefer)
    if r == "accepted" then
        guide.invalidate()
        state.set_note("Quest", "Guide: " .. tostring(label) .. " - accepted from the item")
        return true
    end
    if r == "using" then
        movement.nav_stop()
        state.set_note("Quest", "Guide: " .. tostring(label) .. " - starting it from the item")
        return true
    end
    return false
end

-- A turn-in whose quest is in the log but NOT complete (game: is_quest_complete false) used to stop the bot
-- for ever: "not ready to hand in yet (quest log), waiting" (log 2026-11-15: step 116 "turn in Beer Basted
-- Boar Ribs", 300 yd from the NPC, the player stood still until it was stopped). Nothing the bot does while
-- it waits can finish the quest. Ladder, once per goal: say WHAT is missing (the quest's objectives) in the
-- action log; after NOT_READY_WAIT s hold this goal so the step's other goals are worked. Returns true when it handled this tick.
TK.notready = nil
function TK.turnin_not_ready(goal, qid, label, st, ready)
    local now = izi.now()
    local NOT_READY_WAIT = NOT_READY.HOLD
    local key = (guide.goal_key and guide.goal_key(goal)) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index))
    local w = TK.notready
    if not w or w.key ~= key then
        w = { key = key, t = now, done = false }
        TK.notready = w
        local objs = {}
        if type(guide.objectives) == "function" then
            local list = safe(function() return guide.objectives(qid) end)
            if type(list) == "table" then
                for i = 1, math.min(#list, 8) do
                    local o = list[i]
                    objs[#objs + 1] = { text = o.text, done = o.finished, have = o.num_fulfilled, need = o.num_required }
                end
            end
        end
        pcall(function()
            require("actlog").event("quest", "turnin_not_ready", string.format("%s: quest %s is in the log but not complete", tostring(label), tostring(qid)),
                { quest = qid, log_state = st, is_complete = ready, objectives = objs, waits_s = NOT_READY_WAIT })
        end)
    end
    local left = NOT_READY_WAIT - (now - w.t)
    if left > 0 then
        state.set_note("Quest", string.format("Guide: %s - quest not complete yet, checking again (%.0f s)", tostring(label), left))
        return true
    end
    if w.done then return false end
    w.done = true
    local why = "quest " .. tostring(qid) .. " is not complete and the bot cannot finish it from here"
    guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. why)
    trail("quest", "%s: held locally; remaining goals stay available (%s)", tostring(label), why)
    return true
end

-- 0.1.86 (log 2026-12-11 20:57-20:58: Commander Althea Ebonlocke asked for Plague Spreader (58) three times, three interacts
-- each, 100 s, while The Night Watch (57) - its prerequisite - was still in the log, not complete): an accept whose earlier
-- quest (Polestar_Codex pre: all needed / preAny: one needed, psdata.quest_pre) is still IN THE LOG and not done, with no
-- alternative done, is held at once. Only a prerequisite seen in the log counts: missing or unreadable data never holds.
function IS.prereq_block(qid)
    local okp, psdata = pcall(require, "psdata")
    if not okp or type(psdata) ~= "table" or type(psdata.quest_pre) ~= "function" then return nil end
    local okr, r = pcall(psdata.quest_pre, qid)
    if not okr or type(r) ~= "table" then return nil end
    -- 0.1.89: the game's own completed flag answers at once, the cached set only every quest/done GAP s
    local function done(id)
        return IS.DONE.done(id) == true or safe(function() return core.quests.is_quest_flagged_completed(id) end) == true
    end
    local function pending(id)
        return not done(id) and safe(function() return core.quests.is_on_quest(id) end) == true
    end
    for _, p in ipairs(r.pre or {}) do
        if pending(p) then return p end
    end
    local any = r.any or {}
    if #any > 0 then
        local waiting = nil
        for _, p in ipairs(any) do
            if done(p) then return nil end
            if not waiting and pending(p) then waiting = p end
        end
        return waiting
    end
    return nil
end
-- 0.1.89 / Party 0.2.71 (log 2026-12-12 10:42:25, 10:43:21, 11:15:51, 11:29:23: the follow-up accept was held in the same
-- second as the prerequisite's hand-in, the step skipped at 0 s and quest 1243 lost): a prerequisite this client handed in
-- within IS.PRE_GRACE s is waited for (the log lags the hand-in) - the goal is not held and the step is not skipped.
IS.PRE_GRACE = 15
function IS.prereq_hold(goal, qid)
    if goal.held then return false end
    local p = IS.prereq_block(qid)
    if not p then return false end
    if type(npc) == "table" and type(npc.handed_recently) == "function" and npc.handed_recently(p, IS.PRE_GRACE) then
        state.set_note("Quest", "Guide: waiting for quest " .. tostring(p) .. " to leave the quest log")
        return true
    end
    local why = "quest " .. tostring(qid) .. " needs quest " .. tostring(p) .. " turned in first"
    trail("act", "accept %d: %s (in the log, not complete) - holding the goal, no NPC asked", qid, why)
    guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. why)
    return true
end

-- Phase 1 (I8, docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md): taking quest q closes for good the quests of its QuestDB
-- exclusive set and every quest whose Codex closedBy names q. An accept that would close a quest the guide itself accepts in
-- its next ACCEPT_AHEAD steps (quest/polestar accepts_ahead, core.addons.polestar get_step) is refused: the goal is held as
-- final, the guide's own branch goes on.
function IS.excl_hold(goal, qid)
    if goal.held then return false end
    local okq, pq = pcall(require, "quest/psquests")
    local okp, ps = pcall(require, "quest/polestar")
    if not okq or not okp or type(pq) ~= "table" or type(ps) ~= "table" or type(ps.accepts_ahead) ~= "function" then return false end
    local ahead = ps.accepts_ahead() or {}
    for _, x in ipairs(pq.closes(qid)) do
        if ahead[x] and x ~= qid and safe(function() return core.quests.is_quest_flagged_completed(x) end) ~= true then
            local why = string.format("quest %d closes quest %d, which the guide accepts at step %d - cannot finish it from here",
                qid, x, ahead[x])
            trail("act", "accept %d: %s - holding the goal", qid, why)
            guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. why)
            return true
        end
    end
    return false
end

local function dialog_goal(player, goal, kind, wps, label)
    local now = izi.now()
    local qid = nil
    if kind == "accept" or kind == "turnin" then
        local why
        qid, why = resolve_quest(goal, kind)
        if not qid then
            trail("act", "%s goal %d: %s - next goal", kind, goal.index or 0, tostring(why))
            if why ~= "names no quest" then
                guide.mark_goal_done(guide.step_num(), goal.index)
                return true
            end
            -- No quest id at all: an NPC to speak to is all that is known.
        end
    end
    if kind == "accept" and qid and IS.prereq_hold(goal, qid) then return true end     -- 0.1.86
    if kind == "accept" and qid and IS.excl_hold(goal, qid) then return true end       -- Phase 1 (I8)
    if kind == "accept" and qid and TK.ground_accept(player, goal, label, qid) then return true end
    if kind == "accept" and qid and TK.item_accept(player, qid, label, goal) then return true end   -- 1.29.4
    if kind == "turnin" and qid then
        if g_redo and g_redo.qid == qid then
            if redo_accept(player, goal, label) then return true end
        elseif npc.quest_log_state(qid) == "failed" then
            local title = quest_title(goal, kind, qid)
            local a = g_accept_at[qid] or nil
            require("actlog").console_warn(string.format("[Master Farmer - Polestar Party] Quest %s has FAILED (its timer ran out)%s.",
                tostring(title or qid), a and " - abandoning it and taking it again" or " - abandoning it"))
            npc.close()
            if not npc.abandon(qid) then
                g_hold_until = now + 2           -- audit Q4: a refused abandon is not sent again next tick
                return true
            end
            if a then
                trail("act", "quest %d failed - abandoned, back to npc %d to take it again", qid, a.npc)
                g_redo = { qid = qid, title = title or tostring(qid), npc = a.npc,
                    pos = { x = a.x, y = a.y, z = a.z }, since = now }
                return true
            end
            trail("act", "quest %d failed - abandoned; its giver is not known, skipping the turn-in", qid)
            guide.mark_goal_done(guide.step_num(), goal.index)
            return true
        end
    end
    -- 1.4.0 (guide spec): hand in only when the log says ready - get_quest_log_title
    -- is_complete == 1 or core.quests.is_quest_complete(quest_id)
    if kind == "turnin" and qid then
        local st = npc.quest_log_state(qid)
        local ready = npc.quest_ready(qid)
        if ready ~= true and st ~= "complete" and not (st == nil and ready == nil) then
            movement.nav_stop()
            if TK.turnin_not_ready(goal, qid, label, st, ready) then return true end
            state.set_note("Quest", "Guide: " .. tostring(label) .. " - not ready to hand in yet (quest log), waiting")
            return true
        end
    end
    if now < g_hold_until and g_hold_qid and kind == "turnin" and qid == g_hold_qid then
        -- the task finished while we waited: carry on at once
        if npc.quest_ready(qid) == true or npc.quest_log_state(qid) == "complete" then
            trail("act", "turn in %d: complete now - not waiting out the hold", qid)
            g_hold_until, g_hold_qid = 0, nil
        end
    end
    if now < g_hold_until then
        state.set_note("Quest", string.format("Guide: waiting - %s not complete at the NPC (%.0f s)", tostring(label), g_hold_until - now))
        return true
    end

    -- 2.297.0: after the ladder's UI reload, wait before the retry
    if TK.reload_hold then
        if now < TK.reload_hold then
            g_stall.t, g_stall.seen = now, now
            state.set_note("Quest", string.format("Guide: UI reloaded - retrying %s in %.0f s", tostring(label), TK.reload_hold - now))
            return true
        end
        TK.reload_hold = nil
        trail("act", "%s: UI reload wait over - retrying the interaction", tostring(label))
    end

    local unit, how = find_giver(player, goal, kind, wps, qid)
    if unit and safe(function() return unit:is_valid() end) ~= true then unit = nil end
    if unit then
        g_stall.giver = { guid = safe(function() return unit:get_guid() end), id = npc_id_of_unit(unit),
            name = safe(function() return unit:get_name() end) or "the NPC" }
    end
    g_giver_learned = nil
    if unit and type(how) == "string" and how:find("^learned id") then
        g_giver_learned = { kind = kind, qid = goal.quest_id, npc = tonumber(how:match("(%d+)$")), text = goal.text }
    end

    -- Distance to what the bot is working toward, for the stall check.
    -- Live targets use 3D reach; guessed guide waypoints still use flat progress.
    local me = safe(function() return player:get_position() end)
    local track_d
    local wp_t = (#wps > 0) and wps[math.min(ES.g_move, #wps)].pos or nil
    if unit then
        local up = safe(function() return unit:get_position() end)
        track_d = me and up and geometry.distance(me, up) or nil
        -- An NPC picked away from the waypoint (2.158.0): the 11:28 turn-in
        -- chose Balir by the previous step's waypoint, then walked 354 yd to
        -- the real one - away from Balir - and the stall check fired at 30 s
        -- on a walk that was going fine. Track the waypoint then.
        local off = up and wp_t and geometry.distance_flat(up, wp_t)
        if type(off) == "number" and off > TALK_SEARCH_FAR then
            track_d = me and geometry.distance_flat(me, wp_t) or track_d
        end
    elseif wp_t then
        track_d = me and geometry.distance_flat(me, wp_t) or nil
    end
    if stalled(now, goal, track_d, me) then
        if unit and type(track_d) == "number" and track_d > TALK_REACH then
            guide.hold_goal(guide.step_num(), goal.index, "blocked: cannot reach the target's interaction range or floor")
            trail("quest", "%s: target remains %.1f yd away in 3D; holding goal without blacklisting the target", tostring(label), track_d)
            movement.nav_stop()
            return true
        end
        -- PP 0.2.95 / PQ 0.1.105 (audit docs/POLESTAR_PARTY_TWO_CLIENT_AUDIT_2026-12-15.md L2: the Nijel's Point turn-in at z 164,
        -- given up as too steep, was walked again by each recovery - 115 counted starts in 12 s, 3 times): a waypoint movement/nav
        -- holds as too steep is not walked again; the goal is held at once (the step watchdog still owns the skip)
        local okn, NV = pcall(require, "movement/nav")
        local okh, steep = false, false
        if okn and type(NV) == "table" and type(NV.steep_held) == "function" and wp_t and wp_t.x and wp_t.y then
            okh, steep = pcall(NV.steep_held, wp_t.x, wp_t.y)
        end
        if okh and steep == true then
            trail("quest", "%s: its waypoint is held as too steep to walk - holding the goal, no walk again", tostring(label))
            movement.nav_stop()
            guide.hold_goal(guide.step_num(), goal.index, "blocked: the way there is too steep")
            return true
        end
        recover_stall(now, goal, label)
        return true
    end

    if not unit and TK.gid.refused and qid then
        -- The goal's own NPC listed no such quest (2.215.0). Nothing else in
        -- reach is evidence of a better one, so the goal is set aside here and
        -- the guide's own state decides what comes next - the guide steps back
        -- for a failed timed quest (Scalding Mornbrew Delivery, 5 min), the
        -- set-aside goal is asked again on "step complete" (30 s).
        local r = TK.gid.refused
        trail("act", "%s %d: %s (npc %s), the guide's NPC for it at the waypoint, does not offer it - "
            .. "on quest %s, completed %s - setting the goal aside, no other NPC tried",
            kind, qid, tostring(r.name), tostring(r.npc),
            tostring(safe(function() return core.quests.is_on_quest(qid) end)),
            tostring(safe(function() return core.quests.is_quest_flagged_completed(qid) end)))
        -- TK.gid stays until the goal changes (its reset), so a tick that
        -- still lands on this goal cannot fall through to the nearest NPC.
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    if not unit and TK.gid.tried then
        -- The identified NPC timed out (gave_up): it gets the BAD_GIVER_RETRY
        -- second chance below, not a walk through every other NPC here.
        if next(g_bad_givers) ~= nil then
            if g_bad_since == 0 then
                g_bad_since = now
            elseif (now - g_bad_since) >= BAD_GIVER_RETRY then
                -- 0.1.66 (log 2026-12-09 20:15-20:20: Chef Grual asked for quest 240 ten times, each "no quest detail panel" -
                -- 5 minutes until the NPC watchdog): after GIVER_ASKS rounds the goal is held as blocked (the 2-minute rule
                -- then skips the step) instead of asking for ever
                TK.gid.asks = (TK.gid.asks or 0) + 1
                if TK.gid.asks >= 3 and not goal.held then
                    trail("act", "%s: %s gave nothing %d times - holding the goal as blocked", kind, tostring(TK.gid.tried),
                        TK.gid.asks)
                    guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. tostring(TK.gid.tried) .. " never offered quest "
                        .. tostring(qid))
                    return true
                end
                trail("act", "%s: asking %s again", kind, tostring(TK.gid.tried))
                g_bad_givers = {}
                g_bad_since = 0
            end
        end
        state.set_note("Quest", "Guide: waiting to ask " .. tostring(TK.gid.tried) .. " again")
        return true
    end
    if not unit then
        -- Every NPC here was ruled out. Give them another chance after a
        -- while (2.63.0): a giver that timed out once - lag, a frame that
        -- opened late - is usually fine the second time, and until now the
        -- list was only cleared when the goal changed, i.e. by the watchdog.
        if next(g_bad_givers) ~= nil then
            if g_bad_since == 0 then
                g_bad_since = now
            elseif (now - g_bad_since) >= BAD_GIVER_RETRY then
                trail("act", "%s: retrying every NPC at the waypoint", kind)
                g_bad_givers = {}
                g_bad_since = 0
            end
        end
        -- At the door of a building the 12-yard search misses the NPC inside,
        -- and walking to the outdoor-terrain z never enters. Search farther,
        -- then walk a few yards in at the player's own height.
        local at_door = false
        for i = 1, #wps do
            if near(wps[i].pos, TALK_ARRIVE, true) then
                at_door = true
                break
            end
        end
        -- 1.5.2 (log 00:16: "talk with Rescued Civilian ... via inside the building"
        -- for a Scared Civilian goal): no nearest-NPC guess - the goal's NPC id only
        at_door = false
        if at_door then
            for i = 1, #wps do
                unit = guide.nearest_talkable(player, TALK_SEARCH_FAR, wps[i].pos, TK.excl(), kind == "accept" or kind == "turnin")
                if unit then
                    how = "inside the building"
                    break
                end
            end
            if not unit then
                unit = guide.nearest_talkable(player, TALK_SEARCH_FAR, nil, TK.excl(), kind == "accept" or kind == "turnin")
                if unit then
                    how = "nearest nearby"
                end
            end
        end
        if not unit then
            if at_door and me and #wps > 0 then
                local dest = wps[1].pos
                local dx = dest.x - me.x
                local dy = dest.y - me.y
                local len = math.sqrt(dx * dx + dy * dy)
                if len > 1 then
                    local step = math.min(STEP_INSIDE, len)
                    local inside = {
                        x = me.x + dx / len * step,
                        y = me.y + dy / len * step,
                        z = me.z,
                    }
                    trail("act", "%s: at the door, no giver - stepping inside", kind)
                    walk_to(inside, label, 2)
                    return true
                end
            end
            if at_door then
                trail("act", "%s: at the door, no giver within %.0f yd", kind, TALK_SEARCH_FAR)
            end
            if (kind == "accept" or kind == "turnin") and qid and TK.no_giver(goal, kind, qid, wps, label) then return true end
            return false
        end
    end
    g_bad_since = 0
    local d = track_d or 99
    -- An interact the NPC refused (out of range, a UI error): the next one
    -- is made from closer.
    if npc.take_refused() and not g_close_in then
        g_close_in = true
        trail("act", "%s: the NPC refused the interaction - closing in", tostring(label))
    end
    local reach = g_close_in and CLOSE_REACH or TALK_REACH
    local same_floor = false
    -- 2.263.0: the reach is 3D - flat, an NPC one floor up was "in reach"
    do
        local mp = safe(function() return player:get_position() end)
        local np = safe(function() return unit:get_position() end)
        same_floor = mp and np and type(mp.z) == "number" and type(np.z) == "number" and math.abs(mp.z - np.z) <= EXACT_DZ
        local d3 = mp and np and geometry.distance(mp, np)
        if type(d3) == "number" then d = d3 end
        -- 1.6.0 (audit, step 20: walk / talk flip-flopped 5 times in 1 s): the same
        -- measure movement.interact uses (distance_to) - the larger of the two
        local dt = safe(function() return player:distance_to(unit) end)
        if type(dt) == "number" and type(d) == "number" and dt > d then d = dt end
    end
    -- 2.296.0: AN NPC BEHIND A COUNTER. Tannok Frosthammer (Supplies to
    -- Tannok, 01:57 session) stands behind the bar: the character cannot get
    -- within the 4 yd 3D reach, kept walking at the counter and never spoke
    -- to him (23 minutes). No yard gained for GIVER_STALL s within
    -- GIVER_COUNTER yd (inside the game's own interact range): interact from
    -- where the character stands. A refusal closes in as before.
    local GIVER_STALL, GIVER_COUNTER = 3.0, 6.0
    if same_floor and d > reach and g_giver_walk and not g_close_in and d <= GIVER_COUNTER
        and g_giver_walk.t and (now - g_giver_walk.t) >= GIVER_STALL then
        if not g_giver_walk.forced then
            g_giver_walk.forced = true
            trail("act", "%s: %s %.1f yd away, no closer in %.0f s (a counter?) - interacting from here",
                kind, tostring(safe(function() return unit:get_name() end)), d, GIVER_STALL)
        end
        d = 0
    end
    if d > reach then
        local p = safe(function() return unit:get_position() end)
        if p then
            -- Re-route when the giver is not where the bot is already
            -- heading (2.63.0): walk_to does not re-issue while moving, so a
            -- walk begun toward the waypoint carried on to it before turning
            -- to an NPC standing somewhere else - or one walking a patrol.
            if g_giver_walk == nil or geometry.distance(g_giver_walk, p) > 5 then
                g_giver_walk = { x = p.x, y = p.y, z = p.z, best = d, t = now }
                -- Retarget through AXIOM without stopping the active path.
                -- 2.296.0: logged - the 01:57 Tannok stall left no trace of it
                local mp = safe(function() return player:get_position() end)
                trail("act", "%s: walking to %s (%.1f yd flat, %.1f yd 3D, its z %.1f, ours %.1f, via %s)",
                    kind, tostring(safe(function() return unit:get_name() end)),
                    mp and geometry.distance_flat(mp, p) or -1, d, p.z or -1, mp and mp.z or -1, tostring(how))
            end
            if d < (g_giver_walk.best or 1e9) - 0.3 then
                g_giver_walk.best, g_giver_walk.t = d, now
            end
            walk_to(p, label, math.max(reach - 1.0, 1.5), true)
            return true
        end
        return false
    end
    g_giver_walk = nil
    movement.nav_stop()

    local npc_id = geometry.object_id(unit)
    local uname = safe(function() return unit:get_name() end)
    trail("act", "%s with %s npc %s via %s", kind, tostring(uname), tostring(npc_id), tostring(how))
    -- Identified, not guessed (2.215.0): see TK.gid and find_giver.
    local identified = type(how) == "string" and (how:find("^guide") or how:find("^learned id")
        or how:find("^guide npc id")                    -- 1.6.0: the goal's own NPC id
        or how == "raid marker" or how:find("^waypoint title")) ~= nil
    if identified and qid then
        TK.gid.tried = tostring(uname or npc_id)
    end
    if qid then
        g_pending = { kind = kind, quest_id = qid, npc_id = npc_id }
        state.quest.id = qid
        local title = quest_title(goal, kind, qid)
        local result
        if kind == "accept" then
            state.set_note("Quest", "Guide: accept " .. tostring(title or qid))
            result = npc.accept(player, qid, title, npc_id, unit)
        else
            state.set_note("Quest", "Guide: turn in " .. tostring(title or qid))
            result = npc.turn_in(player, qid, title, npc_id, unit, goal.reward)   -- 2.258.0: guide reward choice
        end
        if result == "done" and kind == "accept" then
            remember_accept(qid, npc_id, unit)
        end
        if result == "done" or result == "skipped" then
            -- Landed and proven by quest/npc. Close the windows once and move
            -- on: the dialog keeps answering "done" for this quest, so nothing
            -- re-interacts while guide catches up. A multi-quest goal comes
            -- back here for its next id rather than being counted done.
            trail("act", "%s quest %d: %s", kind, qid, result)
            npc.close_frames()
            guide.invalidate()
            g_not_ready, g_hold_until, ES.g_act_until = 0, 0, 0
            g_hold_qid = nil
            g_close_in = false
            if resolve_quest(goal, kind) == nil then
                guide.mark_goal_done(guide.step_num(), goal.index)
            end
            return true
        end
        if result == "not_ready" then
            -- The NPC has the quest but will not take it yet. Re-reading the
            -- guide once more covers an objective that finished a moment ago;
            -- a second refusal means guide is ahead of the server.
            g_not_ready = g_not_ready + 1
            npc.close()
            guide.invalidate()
            if g_not_ready >= NOT_READY.MAX then
                require("actlog").console_warn(string.format(
                    "[Master Farmer - Polestar Party] Quest %s: Polestar says turn it in, the NPC says it is not complete - skipping the goal.",
                    tostring(title or qid)))
                guide.mark_goal_done(guide.step_num(), goal.index)
                g_not_ready = 0
            else
                local hold = NOT_READY.HOLD
                trail("act", "turn in %d: not complete at the NPC - holding up to %.0f s (ends the moment it is complete)", qid, hold)
                g_hold_until = now + hold
                g_hold_qid = qid
            end
            return true
        end
        if result == "bags_full" then
            -- Quest accept and turn-in can both be refused by full bags.
            -- Pause this goal and retry it after the vendor trip; do not
            -- blacklist the NPC or give up the quest.
            npc.close()
            g_pending = nil
            g_close_in = false
            local ok_vd, vnd = pcall(require, "vendor")
            local going = ok_vd and type(vnd) == "table" and type(vnd.request_bag_trip) == "function"
                and vnd.request_bag_trip(kind .. " " .. tostring(title or qid) .. " blocked by full bags", player)
            if going then
                trail("act", "%s %d: bags full - selling first, then retrying this quest", kind, qid)
                g_hold_until = now + 2
                return true
            end
            result = "gave_up"
        end
        if kind == "turnin" and (result == "not_offered" or result == "gave_up")
            and npc.quest_log_state(qid) == "failed" then
            -- Not the NPC's fault: the quest failed. The check at the top of
            -- dialog_goal abandons it and takes it again next tick.
            npc.close()
            g_pending = nil
            return true
        end
        if (result == "not_offered" or result == "gave_up") and type(how) == "string" and how:find("^learned id") then
            guide.forget_quest_npc(kind, qid, npc_id, goal.text)
            trail("act", "%s: learned npc %s refused quest %d - forgotten", kind, tostring(npc_id), qid)
        end
        if result == "not_offered" and identified then
            TK.gid.refused = { name = tostring(uname), npc = npc_id }
        end
        if result == "not_offered" or result == "gave_up" then
            -- Not this NPC: rule it out and let find_giver pick the next.
            local g = safe(function() return unit:get_guid() end)
            if g then
                g_bad_givers[g] = true
            end
            trail("act", "%s: %s does not have quest %d (%s) - trying another NPC", kind,
                tostring(safe(function() return unit:get_name() end)), qid, result)
            npc.close()
            g_pending = nil
            g_close_in = false
        end
        debug("%s quest %d at %s (npc %s)", kind, qid, tostring(how), tostring(npc_id))
        return true
    end

    -- Talk / trainer / vendor / flight master: open the frame, and let the
    -- trainer, vendor and dialog modules act on it. Rate limited, because
    -- re-interacting tears down the frame that just opened.
    --
    -- DONE ONCE THE FRAME HAS OPENED (2.42.0). This interacted every ACT_GAP
    -- unless a GOSSIP frame was open - a merchant window is not one - and
    -- guide does not tick every vendor / trainer / flight step off by
    -- itself, so the bot stood at the NPC re-interacting after the vendor had
    -- long finished. Now: once any NPC frame is open (gossip, merchant,
    -- trainer) and the vendor trip is over, the goal counts as done after
    -- then the bot moves on once the interaction is settled.
    local gossip_open = safe(function() return core.quests.is_gossip_frame_shown() end) == true
    -- ".home" (2.134.0): the innkeeper's bind option, picked by its icon from
    -- this frame's own options. The confirmation popup is answered by
    -- events.lua (CONFIRM_BINDER).
    if gossip_open and not g_bind_asked and string.lower(goal.action or "") == "home" then
        -- 0.1.3: by gossip type / icon first, then by the option's own wording ("Make this inn your
        -- home."): a client that reports an icon file id with an empty type found no option here, the
        -- frame was closed as "talked" and the hearthstone stayed bound to the old inn
        local bind = gossip.find({ icon = "BINDER", type = "binder",
            words = { "make this inn your home", "this inn your home", "your home" } })
        if not bind and TK.bind_missing ~= ES.g_key then
            TK.bind_missing = ES.g_key              -- once per goal (TK: no new upvalue)
            trail("act", "home goal: %s has no 'make this inn your home' option in its gossip",
                tostring(safe(function() return unit:get_name() end)))
        end
        if bind then
            g_bind_asked = true
            pcall(bind)
            g_talk_opened = now
            trail("act", "asked %s to bind the hearthstone", tostring(safe(function() return unit:get_name() end)))
            pcall(function() require("bindhearth").learn(player, safe(function() return player:get_position() end), "innkeeper bind") end)
            state.set_note("Quest", "Guide: binding the hearthstone")
            return true
        end
    end
    local ok_v, vendor = pcall(require, "vendor")
    local merchant = ok_v and type(vendor) == "table" and type(vendor.merchant_open) == "function"
        and vendor.merchant_open() == true

    -- VENDOR STEPS NEED THE MERCHANT WINDOW (2.204.0). guide ticks a
    -- ".vendor" step off on MERCHANT_SHOW. The bot talked to the nearest NPC
    -- at the waypoint (npc 1694, a quest giver), counted the open GOSSIP as
    -- done, and the step retried every 30 s for two hours (17:46-19:53 log).
    -- Now: an NPC the game does not flag as a vendor (0x80) is skipped; a
    -- gossip gets its vendor option selected; an NPC that will not open a
    -- merchant after TK.VEND_TRIES tries is ruled out and the next one is tried.
    if string.lower(goal.action or "") == "vendor" and not merchant then
        local g = safe(function() return unit:get_guid() end)
        if g ~= TK.vend.guid then TK.vend = { guid = g, tries = 0, next_t = 0 } end
        local flags = safe(function() return unit:get_npc_flags() end)
        local not_vendor = type(flags) == "number" and flags > 0 and math.floor(flags / TK.NPC_VENDOR) % 2 == 0
        if not_vendor or TK.vend.tries >= TK.VEND_TRIES then
            if g then g_bad_givers[g] = true end
            trail("act", "vendor step: npc %s %s - trying another NPC", tostring(npc_id_of_unit(unit)),
                not_vendor and "is not a vendor" or "opened no merchant window")
            pcall(function() core.quests.close_gossip() end)
            g_talk_opened = 0
            TK.vend = { guid = nil, tries = 0, next_t = 0 }
            return true
        end
        if gossip_open then
            if now >= TK.vend.next_t then
                TK.vend.next_t = now + 1.5
                TK.vend.tries = TK.vend.tries + 1
                -- duplicate (audit D4): vendor gossip -> vendor.select_vendor_gossip is the copy to keep
                local picked = gossip.select({ icon = "VENDOR", icon_num = 1, type = "vendor",
                    words = { "browse your goods", "let me browse", "your wares", "buy from you", "buy something" } })
                trail("act", "vendor step: gossip - %s (try %d)", picked and "vendor option selected"
                    or "no vendor option", TK.vend.tries)
                if not picked then TK.vend.tries = TK.VEND_TRIES end
            end
            state.set_note("Quest", "Guide: opening the merchant - " .. label)
            return true
        end
    end
    if gossip_open and kind == "talk" and type(guide.gossip_option)=="function" then
        local rows = safe(function() return core.quests.get_gossip_options() end)
        local choice = guide.gossip_option(unit, rows)
        if choice then
            if now-g_talk_opened >= 1 then
                pcall(function() core.quests.select_gossip_option(choice) end)
                g_talk_opened=now
                trail("act", "guide interrogation: selected offered option %d", choice)
            end
            return true
        end
    end
    local trainer_n = safe(function() return core.quests.get_num_trainer_services() end)
    local trainer = type(trainer_n) == "number" and trainer_n > 0
    -- A flight master's map counts as its frame (2.95.0): talking to it is
    -- what learns the flight path (".fp"), and the map is what opens.
    local taxi_n = safe(function() return core.taxi.num_nodes() end)
    local taxi = type(taxi_n) == "number" and taxi_n > 0
    -- audit Q8: the closing finished (no frame open) - the hold decided on the
    -- tick the goal was done runs now, on a later tick than any close
    if TK.closing == ES.g_key and not (gossip_open or merchant or trainer or taxi) then
        TK.closing = nil
        g_talk_opened = 0
        local h = TK.hold_next
        TK.hold_next = nil
        if h and (not guide.context_key or h.context == guide.context_key()) then guide.hold_goal(h.s, h.i, h.why) end
        return true
    end
    if gossip_open or merchant or trainer or taxi then
        if g_talk_opened == 0 then
            g_talk_opened = now
        end
        local busy = ok_v and type(vendor) == "table" and type(vendor.is_busy) == "function" and vendor.is_busy()
        -- A trainer still buying ranks keeps the goal open (2.75.0): it used to
        -- count as done 2 s after the frame opened and the gossip was closed
        -- mid-training.
        if not busy then
            local ok_tr, tr = pcall(require, "trainer")
            busy = ok_tr and type(tr) == "table" and type(tr.busy) == "function" and tr.busy() == true
        end
        -- 1.6.0 (guide Goal.lua: gossip goals are picked by guide itself on
        -- GOSSIP_SHOW, by gossip option id - not exposed to us): with a gossip goal
        -- on the step the frame stays open GOSSIP_WAIT s for guide to choose
        if not busy and TK.talk_can_finish(gossip_open, now - g_talk_opened) then
            -- 1.4.0 (guide spec): not marked done - the window is closed and the goal
            -- waits for the guide's own is_complete
            -- 1.5.2: this NPC is done for the goal; another of the same id in sight
            -- is talked to next - only with none left the goal waits for guide
            if TK.closing ~= ES.g_key then
                local tg = safe(function() return unit:get_guid() end)
                if tg then g_bad_givers[tg] = true end
                local nxt = goal.npc_id and nearest_npc_by_id(player, goal.npc_id, 300) or nil
                if nxt then
                    trail("act", "talked to %s - next %s of this goal", tostring(safe(function() return unit:get_name() end)),
                        tostring(safe(function() return nxt:get_name() end)))
                else
                    -- 1.6.0: a talk goal is passive in guide (never ticked): done here, the
                    -- step's next goal is worked (passed over, not a wait) - audit Q8: on
                    -- a later tick, once every frame is closed
                    trail("act", "talked to %s - the step's next goal", tostring(safe(function() return unit:get_name() end)))
                    TK.hold_next = { context = guide.context_key and guide.context_key(), s = guide.step_num(), i = goal.index, why = "talked to every NPC of the goal in sight" }
                end
                TK.closing = ES.g_key
            end
            -- audit Q8: ONE frame closed per tick, in this order: gossip, merchant,
            -- trainer, taxi. guide completes a ".vendor" step on MERCHANT_CLOSED
            -- and ".trainer" on TRAINER_CLOSED (2.205.0); a flight master's map is
            -- closed too (2.280.0).
            if gossip_open then
                pcall(function() core.quests.close_gossip() end)
            elseif merchant then
                pcall(function() core.input.close_merchant() end)
            elseif trainer then
                pcall(function() core.quests.close_trainer() end)
            elseif taxi then
                pcall(function() core.taxi.close() end)
            end
            return true
        end
        state.set_note("Quest", "Guide: at " .. label)
        return true
    end
    -- 1.6.0 (audit: "clicknpc" Injured Citizens / Empowered Dragonhawk open no
    -- window - the bot clicked the same unit until the stall ladder gave up): a
    -- clicknpc unit counts as clicked TK.CLICK_DONE s after its interact; the
    -- next unit of the id is clicked, with none left the step's next goal
    if string.lower(goal.action or "") == "clicknpc" and g_talk_interact_t > 0
        and (now - g_talk_interact_t) >= TK.CLICK_DONE and TK.click_guid == safe(function() return unit:get_guid() end) then
        local tg = TK.click_guid
        if tg then g_bad_givers[tg] = true end
        g_talk_interact_t, TK.click_guid = 0, nil
        local nxt = goal.npc_id and nearest_npc_by_id(player, goal.npc_id, 300) or nil
        if nxt then
            trail("act", "clicked %s - next %s", tostring(safe(function() return unit:get_name() end)),
                tostring(safe(function() return nxt:get_name() end)))
        else
            trail("act", "clicked %s - the step's next goal", tostring(safe(function() return unit:get_name() end)))
            guide.hold_goal(guide.step_num(), goal.index, "clicked every NPC of the goal in sight")
        end
        return true
    end
    if now >= ES.g_act_until then
        -- The last interact drew a UI error instead of a window: the next is
        -- made from closer, not repeated from the same spot.
        if g_talk_interact_t > 0 and not g_close_in and events
            and type(events.since) == "function" and events.since("UI_ERROR_MESSAGE", g_talk_interact_t) then
            g_close_in = true
            trail("act", "%s: the NPC refused the interaction - closing in", tostring(label))
            return true
        end
        if safe(function() return movement.interact(unit) end) == true then
            ES.g_act_until = now + math.max(ACT_GAP, TK.CLICK_DONE)
            g_talk_interact_t = now
            TK.click_guid = safe(function() return unit:get_guid() end)
            debug("talk to %s", tostring(how))
        end
    end
    state.set_note("Quest", "Guide: talk to " .. label)
    return true
end

-- FLIGHT / FAR TRAVEL - quest/travel.lua (2.307.0: moved out, audit LUA-5)
-- ============================================================================
local TR = require("quest/travel")
TR.init({
    walk_to = walk_to,
    find_giver = find_giver,
    ACT_GAP = ACT_GAP,
    TALK_REACH = TALK_REACH,
    act_until = function() return ES.g_act_until end,
    set_act_until = function(v) ES.g_act_until = v end,
})
quest.in_flight = TR.in_flight

--- Party 0.2.16 (user 2026-12-08, "Party travel"): a follower whose leader is out of walking reach (party.lua leader_far) takes
--- its own Polestar route legs toward the shared step: a teleport or hearth leg, an NPC teleport, the walk to the route's flight
--- master, a flight path nearby it has not learned (quest/ps_travel.lua), then the route's flight (TR.route_flight). A flight
--- in progress holds the tick. true while one of them owns the tick; false = walk after the leader as before.
function quest.party_travel(player)
    if not player then return false end
    if TR.in_flight(player) then
        state.set_note("Travel", "Party: in flight")
        return true
    end
    local label = "the leader's travel"
    if TR.ps_travel(player, nil, "goto", {}, label) then return true end
    if TR.route_flight(player, nil, "goto", label) then return true end
    return false
end


-- GUIDE "use": the item is used where the goal's waypoint is (the walk
-- comes first, ITEM_AT yd). Only the item's named target or an objective
-- from the same quest can receive a targeted use.
local ITEM_AT = 30
-- 1.2.27 (log 21:05-03:12 step 298 "no actionable goals", 03:35-08:40 step 12 "no
-- verified item": 11 h standing still): a step the bot can do nothing on for 30 s is
-- skipped with the guide's own skip_current_step (last rung), retried every 60 s; when
-- guide refuses (end of the guide) the note says to load the next guide.
IS.stuck_skip = function(why, at_once)
    local now = izi.now()
    local num = guide.step_num()
    local w = IS.stuck_w
    if not w or w.num ~= num or now - w.seen > 5 or now < w.seen then
        w = { num = num, t0 = now, seen = now, next = now + (at_once and 0 or 30) }   -- 0.1.66: at_once - no 30 s wait
        IS.stuck_w = w
    end
    w.seen = now
    if now < w.next then return false end
    w.next = now + 60
    w.tries = (w.tries or 0) + 1
    trail("quest", "step %s: %s for %d s - requesting step skip (try %d)", tostring(num), why, math.floor(now - w.t0), w.tries)
    if guide.skip_current(why) then
        IS.stuck_w = nil
        movement.nav_stop()
        state.set_note("Quest", "Guide: skipped step " .. tostring(num) .. " (" .. why .. ")")
        return true
    end
    state.set_note("Quest", "WAITING for Polestar: step " .. tostring(num) .. " - " .. why
        .. "; Polestar would not skip it (end of the guide?) - load the next guide in Polestar")
    return false
end
local function item_target(player, goal, item_id)
    -- 1.29.4: the mobs / objects the guides use this item on (data/quest_items)
    local ok_qi, qi = pcall(require, "questitems")
    local names = (item_id and ok_qi and type(qi) == "table") and qi.targets(item_id) or {}
    for i = 1, #names do
        local u = targeting.find_named(player, names[i], nil, 40)
        if u and safe(function() return u:is_dead_or_ghost() end) ~= true then return u end
    end
    -- Phase 2 (I3): the creatures Polestar uses the item on - the goal's npc, the guides' fromNpcs, Codex a / g - nearest
    -- living one (itemsrc.use_on, targeting.find_npc by get_npc_id)
    local oki, isrc = pcall(require, "itemsrc")
    if item_id and oki and type(isrc) == "table" then
        local ids, best, best_d = {}, nil, nil
        if tonumber(goal.npc_id) then ids[#ids + 1] = tonumber(goal.npc_id) end
        for _, n in ipairs(isrc.use_on(item_id)) do ids[#ids + 1] = n end
        for _, n in ipairs(ids) do
            local u = targeting.find_npc(player, n, 40)
            if u and safe(function() return u:is_dead_or_ghost() end) == false then
                local d = safe(function() return player:distance_to(u) end) or 1e9
                if not best_d or d < best_d then best, best_d = u, d end
            end
        end
        if best then return best end
    end
    local step = guide.step()
    local goals = step and step.goals or {}
    local quest_id = tonumber(goal.quest_id)
    for i = 1, #goals do
        local g = goals[i]
        if i ~= goal.index and type(g) == "table" and g.is_complete ~= true and g.action == "click" then
            local sg = guide.goals()[i]
            local o = sg and guide.find_object(player, ITEM_AT, sg) or nil
            if o and (not quest_id or not sg.quest_id or tonumber(sg.quest_id) == quest_id) then return o end
        end
    end
    for i = 1, #goals do
        local g = goals[i]
        if i ~= goal.index and type(g) == "table" and g.is_complete ~= true
            and (g.action == "kill" or g.action == "from") then
            local sg = guide.goals()[i]
            local u = sg and guide.find_mob(player, ITEM_AT, sg, true) or nil
            if u and (not quest_id or not sg.quest_id or tonumber(sg.quest_id) == quest_id)
                and safe(function() return u:is_dead_or_ghost() end) == false then return u end
        end
    end
    return nil
end

function TK.prepare_item_use(player)
    movement.nav_stop()
    local mounted = safe(function() return player:is_mounted() end)
    if mounted == true then require("movement/mount").dismount(player, "quest item") end
    return mounted == false and safe(function() return player:is_moving() end) == false
end

function TK.tick_bag_starters(player)
    local bs = require("quest/bagstart")
    local working, result = bs.tick_starters(player,
        movement.npc_holding() or movement.transport_blocked() or gossip.is_open(),
        function() return TK.prepare_item_use(player) end)
    if not working then return false end
    if result == "accepted" then guide.invalidate() end
    state.set_note("Quest", result == "accepted" and "Quest accepted from a bag item" or "Opening quest from a bag item")
    return true
end

function TK.item_waypoints(goal, wps)
    if #wps > 0 then return wps end
    local wanted = tonumber(goal.quest_id)
    local candidate, quest_id
    for _, other in ipairs(guide.goals()) do
        local q = tonumber(other.quest_id)
        if other.index ~= goal.index and other.is_complete ~= true and q and (not wanted or wanted == q) then
            local points = guide.goal_waypoints(other)
            if #points > 0 then
                if candidate and quest_id ~= q then return wps end
                if not candidate then candidate, quest_id = points, q end
            end
        end
    end
    return candidate or wps
end

function TK.item_location(player, goal, wps, id, qi, label)
    wps = TK.item_waypoints(goal, wps)
    local zone = qi.required_zone(id)
    local subzone = zone and safe(core.get_subzone_name)
    local in_zone = not zone or subzone == zone
        or ((subzone == nil or subzone == "") and safe(function() return core.character.is_swimming() end) == true)
    if #wps == 0 then
        if type(guide.step_has_waypoint) == "function" and guide.step_has_waypoint() then return false, false end
        if not in_zone then
            state.set_note("Quest", "Guide: enter " .. tostring(zone) .. " before using the item")
            return false, true
        end
        return true, false
    end
    local origin = safe(function() return player:get_position() end)
    if not origin then return false, false end
    local key = tostring(guide.context_key and guide.context_key() or "") .. "|" .. tostring(guide.step_num()) .. "|" .. tostring(id)
    local last = TK.use_location
    if last and last.key == key and last.sent then
        local events = package.loaded["events"]
        local err, at
        if events and events.last_ui_error then err, at = events.last_ui_error() end
        if type(at) == "number" and at >= last.sent and at - last.sent <= 2
            and type(err) == "string" and err:lower():match("^requires ") then
            last.rejected = true
        end
    end
    local point, nearest
    for _, row in ipairs(wps) do
        if row.pos then
            local d = geometry.distance(origin, row.pos)
            if type(d) == "number" and (not nearest or d < nearest) then point, nearest = row.pos, d end
        end
    end
    if not point then return false, false end
    if in_zone and nearest <= 6 and (not last or last.key ~= key or not last.rejected
        or geometry.distance(origin, last.pos) >= 3) then return true, false, key, origin end
    if not in_zone and nearest <= 3 then
        state.set_note("Quest", "Guide: enter " .. tostring(zone) .. " before using the item")
        return false, true
    end
    if last and last.key == key and last.rejected and geometry.distance(origin, last.pos) < 3 and nearest <= 3 then
        state.set_note("Quest", "Guide: move to a valid spot before using " .. label)
        return false, true
    end
    return false, walk_to(point, label, 2, true) == true
end

-- 0.1.62 (R10): quest/engine_use - item use and quest object steps (item cooldown and range, object clicks, campfires)
local P_engine_use = require("quest/engine_use").install({
    ACT_GAP = ACT_GAP, CAMP_RADIUS = CAMP_RADIUS, ES = ES, IS = IS, OBJECT_RANGE = OBJECT_RANGE, TK = TK,
    events = events, geometry = geometry, guide = guide, item_target = item_target, izi = izi, movement = movement,
    quest_title = quest_title, safe = safe, state = state, targeting = targeting, trail = trail, walk_to = walk_to,
})
local OX, g_obj, g_obj_skip, item_goal = P_engine_use.OX, P_engine_use.g_obj, P_engine_use.g_obj_skip, P_engine_use.item_goal
local loot_window_open, object_goal, object_skip_set = P_engine_use.loot_window_open, P_engine_use.object_goal, P_engine_use.object_skip_set

-- CLOSEST OF THE QUEST'S MOB (2.139.0). The raid-marked unit used to win
-- outright however far away it was: every log of 2026-09-29 engaged a marked
-- Ragged Young Wolf 43-67 yd off ("no progress toward the combat", "target
-- unreachable") with others of the same wolf much closer. The mark, a name
-- match or a drop-source match now only says WHICH mob the step wants (its
-- npc id); the closest fightable unit with that id is the one attacked, and
-- the id is kept for the rest of the goal. The camp fallback (a guess) never
-- sets it.
local g_goal_npc = {}            -- "step|goal" -> npc id the goal is killing

local function npc_id_of(unit)
    local id = unit and safe(function() return unit:get_npc_id() end) or nil
    if type(id) == "number" and id > 0 then return id end
    return nil
end

local function kill_goal(player, goal, kind, wps, label)
    -- PP 0.2.93 (docs/FOREVER_QUEST_ITEM_USE_CLAUDE_PROMPT.txt, quest 6661 "Catch Deeprun Rat"): a kill goal whose objective the
    -- guide gives to an item used on that npc (the step's use goal, same quest and objective) is that use, not a fight
    do
        local up = package.loaded["party/useplan"]
        if type(up) == "table" and type(up.use_goal_for) == "function" then
            local ug = safe(function() return up.use_goal_for(guide.goals(), goal) end)
            if ug and guide.find_bag_item(ug) then
                return item_goal(player, ug, label, guide.goal_waypoints(ug))
            end
        end
    end
    local now = izi.now()
    if now < ES.g_scan_until then
        return false
    end
    ES.g_scan_until = now + SCAN_GAP
    -- 1.4.0 (guide spec, kill / get): progress is core.quests.get_quest_objectives -
    -- every objective finished: stop and wait for guide to tick the goal off
    local q = tonumber(goal.quest_id)
    if q and q > 0 and type(guide.objectives) == "function" then
        local objs = guide.objectives(q)
        if type(objs) == "table" and #objs > 0 then
            local all = true
            for i = 1, #objs do if not objs[i].finished then all = false break end end
            if all then
                state.set_note("Quest", "Guide: " .. tostring(label) .. " - objectives finished, waiting for Polestar")
                return true
            end
        end
    end
    -- the closest LIVING unit whose get_npc_id is the goal's target_id or a number
    -- of get_objectives() (never an avoid id) - read fresh every tick, no memory
    -- 1.6.0 (audit): a "q" goal with no target of its own names no mob - the
    -- step's objective ids then include its talk / clicknpc NPCs: own targets only
    local own_only = goal.target_id == nil and (goal.target == nil or goal.target == "")
    local unit, d = guide.find_mob(player, tonumber(targeting.ENEMY_SCAN) or 50, goal, own_only,
        TK.area("target", goal, player))
    TK.kill_none = (unit == nil) and ((guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))) or nil   -- 1.29.2
    if unit then
        trail("act", "closest %s (npc %s) at %.0f yd for %s", tostring(safe(function() return unit:get_name() end)),
            tostring(npc_id_of(unit)), d or -1, tostring(label))
        engage(player, unit, "Guide: " .. label)
        return true
    end
    return false
end

-- 1.29.1 (user): the step's enemy target within `yards` - kill / collect mobs,
-- an xp step's XP-worthy enemies. movement/mount dismounts for it.
function TK.enemy_target(player, yards)
    local goal, kind = TK.cur_goal, ES.g_cur_kind
    if type(goal) ~= "table" or not player then return nil end
    if kind == "kill" or kind == "collect" then
        local own_only = goal.target_id == nil and (goal.target == nil or goal.target == "")
        return (guide.find_mob(player, yards, goal, own_only))
    elseif kind == "xp" then
        return (nearest_xp_enemy(player, yards))
    end
    return nil
end
do
    local ok_mt, mt = pcall(require, "movement/mount")
    if ok_mt and type(mt) == "table" then mt.enemy_fn = TK.enemy_target end
end

-- guide ".xp" / "Grind to N xp": pull the nearest valid enemy within
-- ENEMY_SCAN yards of the player, then walk the grind waypoints when none
-- are in range. Sitting "waiting at" never gained the XP (01:11 log).
-- Phase 2 (I7, Polestar Engine levelCover): a level goal is passed (held as final, so the step moves on to its hand-ins)
-- when the XP of the finished quests the guide hands in within its next steps covers what is missing - quests in the log that
-- are complete (core.quests.is_quest_complete), their full XP from the Codex (psquests rec.x), the missing XP from
-- unit:get_xp / unit:get_max_xp. Only a target within the next level is judged (the XP of later levels is not known here).
-- The guide's own grind mob for that level (itemsrc.grind: the level goal's `grind` npc) is fought first.
function IS.level_target(goal)
    local text = tostring(goal.line or goal.target or goal.text or "")
    local n = tonumber(text:match("[Ll]evel%s+(%d+%.?%d*)"))
    return n
end
function IS.level_cover(player, goal)
    if goal.held then return false end
    local target = IS.level_target(goal)
    local lvl = safe(function() return player:get_level() end)
    local xp = safe(function() return player:get_xp() end)
    local max = safe(function() return player:get_max_xp() end)
    if not (target and type(lvl) == "number" and type(xp) == "number" and type(max) == "number" and max > 0) then return false end
    local whole = math.floor(target)
    local need
    if whole == lvl then need = (target - whole) * max - xp
    elseif whole == lvl + 1 then need = (max - xp) + (target - whole) * max
    else return false end
    if need <= 0 then return false end
    local okp, ps = pcall(require, "quest/polestar")
    local okq, pq = pcall(require, "quest/psquests")
    local okk, keep = pcall(require, "keep")
    if not (okp and okq and okk) or type(ps.turnins_ahead) ~= "function" then return false end
    local ahead, sum, ids = ps.turnins_ahead() or {}, 0, {}
    for _, q in ipairs(keep.log_quests()) do
        local r = pq.rec(q)
        if ahead[q] and type(r) == "table" and tonumber(r.x)
            and safe(function() return core.quests.is_quest_complete(q) end) == true then
            sum = sum + tonumber(r.x)
            ids[#ids + 1] = tostring(q)
        end
    end
    if sum < need then return false end
    local why = string.format("%d XP of finished quests to hand in (%s) cover the %d missing - cannot finish it from here",
        sum, table.concat(ids, ", "), math.floor(need))
    trail("act", "level %s goal: %s; holding the goal, hand-ins first", tostring(target), why)
    guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. why)
    return true
end
function IS.grind_unit(player, goal, range)
    local okp, ps = pcall(require, "quest/polestar")
    local oki, isrc = pcall(require, "itemsrc")
    if not (okp and oki) or type(ps.guide_id) ~= "function" then return nil end
    local row = isrc.grind(ps.guide_id(), IS.level_target(goal))
    if type(row) ~= "table" or not tonumber(row.npc) then return nil end
    local g = { index = "grind:" .. tostring(row.npc), action = "kill", target_id = tonumber(row.npc), src_ids = {}, src_names = {},
        obj_names = {} }
    local unit, d = guide.find_mob(player, range, g, true)
    return unit, d, row.npc
end

local function xp_goal(player, goal, wps, label)
    local now = izi.now()
    if now < ES.g_scan_until then
        return false
    end
    ES.g_scan_until = now + SCAN_GAP
    if IS.level_cover(player, goal) then return true end                      -- Phase 2 (I7)
    local limit = tonumber(targeting.ENEMY_SCAN) or 50
    local range = math.min(gui.slider("pull_radius", limit), limit)
    do                                                                        -- Phase 2 (I7): the guide's grind mob first
        local gu, gd, gnpc = IS.grind_unit(player, goal, range)
        if gu then
            trail("act", "xp grind: the guide's mob %s (npc %s) at %.0f yd", tostring(safe(function() return gu:get_name() end)),
                tostring(gnpc), gd or -1)
            engage(player, gu, "Guide: " .. (label or "grinding"))
            return true
        end
    end
    local unit, d = nearest_xp_enemy(player, range)
    if not unit then
        return false
    end
    trail("act", "xp grind: %s at %.0f yd (within %.0f yd of the player)",
        tostring(safe(function() return unit:get_name() end)), d or -1, range)
    engage(player, unit, "Guide: " .. (label or "grinding"))
    return true
end

-- ----------------------------------------------------------------------------
-- TICK
-- ----------------------------------------------------------------------------

local function goal_label(goal, wps)
    local o = guide.goal_objective(goal)
    if o and o.text then
        return o.text
    end
    if goal.text then
        return goal.text
    end
    if wps[1] and wps[1].title then
        return wps[1].title
    end
    return tostring(goal.quest_id or goal.action or "?")
end

-- CONTINUOUS ROUTE WALKING (2.241.0; 1.20.0: the guide's chain again, the
-- 1.4.0 / 1.5.0 one-walk-per-waypoint spec is retired). Replaces the end of
-- tick_inner, which walked one waypoint at a time and stood still at a
-- single-waypoint goal.
--   * kill / collect / xp goals walk guide.route: every step waypoint, the
--     arrow, and a patrol ring around a lone point - looped, never "waiting at";
--   * the next point is handed to the path CHAIN_WP yards before the current
--     one is reached (a seamless retarget), moving or not, so the walk never
--     stops on a point;
--   * back from a fight, loot or rest (the route was not walked for
--     IS.rt.GAP s) the walk resumes at the NEAREST route point, not the stale
--     one it was heading for before the fight;
--   * a point the path reports unreachable / off the mesh is skipped for the
--     next one instead of standing on "cannot reach".
-- Accept / turn-in / talk / fly goals keep their own waypoints and arrival.
-- Kept on IS, outside tick_inner: tick_inner sits at the 60-upvalue limit.
IS.rt = { t = 0, GAP = 1.0 }

-- 2.298.0: NOT MOVING WHILE WALKING. The 02:31 and 02:32 sessions asked
-- AXIOM for a Rumbleshot's Ammo route point 153 yd away, got
-- "no_path (no height at that spot)" once, and then stood still with
-- "Guide: 0/1 Rumbleshot's Ammo" - no new request, no next point, until the
-- 5-minute watchdog. Two nets: a route point whose path failed (any reason,
-- not only off-mesh) is skipped for the next one; and STILL_S seconds
-- without STILL_YD yards of movement while the bot means to walk forces a
-- fresh path (and the next point on a route), logged with the movement state.
IS.still = { x = nil, y = nil, t = 0, seen = 0, S = 6.0, YD = 2.0 }   -- 2.319.0: S was 10

-- 2.319.0: WHERE EACH QUEST'S WORK IS. A kill / collect goal records its
-- goal and waypoints by quest id, so a turn-in that the game says is not
-- ready (is_quest_complete false, the quest in the log) goes back there and
-- finishes the objectives first (20:20 log: a Webwood Venom turn-in with
-- 1/10 sacs - "NOT confirmed - still on the quest", three times).
IS.qwork = {}
IS.remember_work = function(goal, kind, wps)
    if (kind ~= "kill" and kind ~= "collect") or type(wps) ~= "table" or #wps == 0 then return end
    local ids = type(guide.goal_quest_ids) == "function" and guide.goal_quest_ids(goal) or nil
    if type(ids) ~= "table" or #ids == 0 then ids = { goal.quest_id } end
    for i = 1, #ids do
        local q = tonumber(ids[i])
        if q and q > 0 then IS.qwork[q] = { goal = goal, kind = kind, wps = wps, t = izi.now() } end
    end
end
--- An unfinished turn-in: the work goal to do instead (goal, kind, wps, label), or nil.
IS.finish_first = function(goal, kind)
    if kind ~= "turnin" then return nil end
    local q = tonumber(goal and goal.quest_id)
    if not q or q <= 0 then return nil end
    local okn, npcm = pcall(require, "quest/npc")
    if not okn or type(npcm) ~= "table" then return nil end
    local in_log = type(npcm.in_log) == "function" and npcm.in_log(q, nil) or nil
    -- audit 1.19.0: `f() or nil` turned quest_ready's false into nil
    local ready = nil
    if type(npcm.quest_ready) == "function" then ready = npcm.quest_ready(q) end
    if in_log ~= true or ready ~= false then return nil end
    if type(guide.needs_progress) == "function" and guide.needs_progress(q) ~= true then return nil end
    local w = IS.qwork[q]
    if not w then
        if IS.finish_logged ~= q then
            IS.finish_logged = q
            trail("quest", "turn-in of quest %d: objectives not done, and no gathering spot known - turning in as the guide says", q)
        end
        return nil
    end
    if IS.finish_logged ~= q then
        IS.finish_logged = q
        local objs = type(guide.objectives) == "function" and guide.objectives(q) or {}
        local parts = {}
        for i = 1, #objs do parts[#parts + 1] = tostring(objs[i].text or objs[i].description or "?") end
        trail("quest", "turn-in of quest %d not ready (%s) - back to finish it first",
            q, #parts > 0 and table.concat(parts, "; ") or "objectives not done")
    end
    return w.goal, w.kind, w.wps, "finish before turn-in: " .. tostring(w.goal and w.goal.text or q)
end

-- 2.311.0: route points are no longer moved to a terrain height (2.300.0 /
-- 2.308.0 IS.fix_z, a terrain ray per point) - they keep the guide's height
-- and AXIOM finds the ground there.

IS.watch_still = function(pts, must_do, label)
    local now = izi.now()
    local me = safe(function() local me = izi.me() return me and me:get_position() end)
    local w = IS.still
    if not me then return end
    -- ticks spent fighting / resting / looting are not this walk's time
    if not w.x or (now - w.seen) > 2.0
        or geometry.distance_flat(me, { x = w.x, y = w.y, z = me.z }) > w.YD then
        w.x, w.y, w.t = me.x, me.y, now
    end
    w.seen = now
    -- 1.7.18 (user: outdoors, alive or dead, the outdoor unstick - left / right
    -- with 3 jumps, movement.lua - is the ONLY stuck logic): no fresh-path stop
    -- here outdoors; it would end an unstick try mid-way
    if safe(function() local me = izi.me() return me and me:is_indoors() end) ~= true then
        w.t = now
        return
    end
    local target = pts[math.min(ES.g_move, #pts)].pos
    local d = geometry.distance_flat(me, target)
    if type(d) ~= "number" or d <= (must_do and TALK_ARRIVE or ARRIVE) + 2 then
        w.t = now                    -- there: standing is fine
        return
    end
    if (now - w.t) < w.S then return end
    w.t = now
    trail("route", "no movement for %.0f s toward point %d of %d (%.0f yd) for %s - moving %s, owner %s, state %s, last fail %s - fresh path%s",
        w.S, ES.g_move, #pts, d, tostring(label), tostring(movement.is_moving()),
        tostring(safe(movement.owner)), tostring(safe(movement.state)),
        tostring(movement.last_fail_reason()), (#pts > 1 and not must_do) and ", next point" or "")
    movement.clear_fail()
    g_force_path = true
    if #pts > 1 and not must_do and not indoors() then IS.next_wp(#pts) end
end

IS.next_wp = function(n)
    ES.g_move = ES.g_move + 1
    if ES.g_move > n then
        ES.g_move = 1
    end
end

-- 0.1.66 IDLE GUARD (log 2026-12-09 21:17-21:29: "Guide: cannot reach 4/15 Blackrock Champion slain" for 10 minutes, standing
-- still with no walk, no fight and no hold - longstuck.lua only watches running walks and every wandering mob restarted it).
-- A kill / collect / use / xp goal with the player standing out of combat, with no walk and nothing else to do, for IDLE.S
-- seconds: first the route moves on to its next waypoint with a fresh path (IS.idle_next, read where the route walks); still
-- idle IDLE.S seconds later on the same goal, the goal is held "blocked:" and the 2-minute blocked-goal rule skips the step.
-- 0.1.86 (log 2026-12-11 20:45 Duskwood, "Gooey Spider Leg"): the guard is only called while the guide goal owns the tick, so
-- a fight, a death + corpse run or a loot walk in between (nothing calls it) counted as idle - "idle 131 s" the moment the bot
-- came back from a death, and "idle 153 s" with the goal at 1/6 and a spider just killed: the goal was held and the step
-- skipped while it was progressing. A gap of more than IDLE.GAP s between two calls, and any change of the goal's progress,
-- now restart the clock (and the level).
IS.IDLE = { S = 75, YD = 8, GAP = 2, KINDS = { kill = true, collect = true, object = true, xp = true } }
IS.idle = { key = nil, x = nil, y = nil, t = 0, level = 0, seen = nil, prog = nil }
local function goal_progress(goal)
    if type(goal) ~= "table" then return nil end
    if goal.progress ~= nil then return tostring(goal.progress) end
    local text = tostring(goal.text or "")
    return text:match("(%d+%s*/%s*%d+)")
end
IS.idle_next = false
--- Pure: the idle level the clock has reached (0 none, 1 next waypoint, 2 hold) for `idle_s` seconds.
function IS.idle_level(idle_s) return idle_s >= 2 * IS.IDLE.S and 2 or (idle_s >= IS.IDLE.S and 1 or 0) end
function IS.idle_guard(player, goal, kind)
    local w, now = IS.idle, izi.now()
    local me = safe(function() return player:get_position() end)
    local key = tostring(guide.step_num()) .. "|" .. tostring(goal and goal.index)
    local gap = w.seen ~= nil and (now - w.seen > IS.IDLE.GAP or now < w.seen)
    w.seen = now
    local prog = goal_progress(goal)
    if gap or (w.key == key and prog ~= w.prog) then w.t, w.level = now, 0 end
    w.prog = prog
    local busy = not IS.IDLE.KINDS[tostring(kind)] or not me
        or safe(function() return player:is_in_combat() end) == true
        or safe(function() return player:is_moving() end) == true
        or safe(function() return player:is_casting_spell() == true or player:is_channelling_spell() == true end) == true
        or (type(movement.nav_active) == "function" and safe(movement.nav_active) == true)
        or (healing and type(healing.is_resting) == "function" and healing.is_resting() == true)
        or (loot and type(loot.has_work) == "function" and safe(function() return loot.has_work(player) end) == true)
        or (type(IS.party_hold) == "function" and IS.party_hold() ~= nil)   -- Phase 1 D3: waiting for a party member by design
    if busy or w.key ~= key or not w.x or geometry.distance_flat(me, { x = w.x, y = w.y, z = me.z }) > IS.IDLE.YD then
        if busy then w.t = now end
        if w.key ~= key or (me and w.x and geometry.distance_flat(me, { x = w.x, y = w.y, z = me.z }) > IS.IDLE.YD) then
            w.level = 0
        end
        w.key, w.t = key, (w.key ~= key) and now or w.t
        if me then w.x, w.y = me.x, me.y end
        if busy then return false end
    end
    local lvl = IS.idle_level(now - w.t)
    if lvl > w.level then
        w.level = lvl
        local note = tostring(state.get_note and safe(state.get_note) or "")
        if lvl == 1 then
            trail("quest", "idle %d s on %s goal %s (%s) - next waypoint, fresh path", math.floor(now - w.t), tostring(kind),
                key, note)
            IS.idle_next = true
            g_force_path = true
            movement.clear_fail()
        elseif goal and not goal.held then
            trail("quest", "idle %d s on %s goal %s (%s) - holding the goal as blocked", math.floor(now - w.t), tostring(kind),
                key, note)
            guide.hold_goal(guide.step_num(), goal.index, "blocked: idle " .. math.floor(now - w.t) .. " s - nothing to do here")
            return true
        end
    end
    return false
end

-- GUIDE MISMATCH (2.281.0, quest/mismatch.lua): a step in another zone with
-- no path on foot - the guide for another race / start zone is loaded. The
-- bot holds with a note instead of walking at it forever.
IS.mm = require("quest/mismatch")

IS.DONE = require("quest/done")               -- 1.13.0: the completed-quest set
IS.done_said = {}
--- 1.13.0: a goal for quests this character has completed (and none in the
--- log) is skipped at once, with one line; the step it belongs to is noted
--- (IS.done_step) so the step-complete branch can skip it in the guide.
IS.done_skip = function(goal, kind)
    local yes, ids = IS.DONE.skip(goal, kind)
    if not yes then return false end
    local key = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
    if not IS.done_said[key] then
        IS.done_said[key] = true
        trail("quest", "step %d goal %d: quest %s already completed - goal skipped", guide.step_num(),
            goal.index or 0, table.concat(ids, ", "))
    end
    guide.mark_goal_done(guide.step_num(), goal.index)
    IS.done_step = guide.step_num()
    state.set_note("Quest", "Guide: quest already completed - skipped")
    return true
end
-- GUIDE HEARTH (user, 2026-10-17): item Hearthstone 6948, used out of
-- combat while standing still; guide completes the goal when the zone
-- matches its param (not in the API goal table). On cooldown / not carried:
-- the bot waits here and says why (no guessing at another way there).
IS.HEARTH_ID = 6948
IS.HEARTH_GAP = 15
IS.HEARTH_WAIT_MAX = 300      -- 0.1.3: a longer cooldown skips the step
IS.hearth = { key = nil, used_t = -1e9 }
-- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, H3; Polestar Core/Engine.lua Own.hearthElsewhere #667): a bind LEARNED by a
-- landing (bindhearth) more than HEARTH_ELSEWHERE yd from the hearth goal's place would land at another inn - the step is
-- skipped and the next step's route (Polestar's planner: flights, boats) takes the bot there, as with a cooldown over 5 min
IS.HEARTH_ELSEWHERE = 500
IS.hearth_goal = function(player, goal, label, wps)
    local key = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
    if IS.hearth.key ~= key then IS.hearth.key, IS.hearth.used_t, IS.hearth.said = key, -1e9, nil end
    local now = izi.now()
    if safe(function() return player:is_casting_spell() end) == true then
        state.set_note("Quest", "Guide: casting Hearthstone")
        return true
    end
    -- PP 0.3.5 / PQ 0.1.110 (H4): a ghost cannot use the Hearthstone (death.lua owns the run back)
    if safe(function() return player:is_dead_or_ghost() end) == true then
        state.set_note("Quest", "Guide: Hearthstone after the resurrection")
        return true
    end
    -- 0.1.3: a use in a fight is cancelled by the first hit; wait for it to end
    if safe(function() return player:is_in_combat() end) == true then
        state.set_note("Quest", "Guide: Hearthstone after the fight")
        return true
    end
    local okb, bags = pcall(require, "bags")
    -- 0.1.3: no Hearthstone in the bags, or one on a cooldown longer than IS.HEARTH_WAIT_MAX: the
    -- step is skipped (a Shaman's Astral Recall still counts) instead of pausing the route for good
    local have = okb and type(bags) == "table" and bags.count(IS.HEARTH_ID) > 0
    local cd = safe(function() return player:get_item_cooldown(IS.HEARTH_ID) end)
    local hearth = require("bindhearth")
    local recall = hearth.recall_spell(player, cd)
    local place = type(wps) == "table" and wps[1] and wps[1].pos or nil
    local away = type(hearth.bind_distance) == "function" and hearth.bind_distance(place) or nil
    if type(away) == "number" and away > IS.HEARTH_ELSEWHERE then
        local why = string.format("Hearthstone bound %.0f yd from the goal's inn", away)
        if IS.hearth.said ~= why then
            IS.hearth.said = why
            trail("act", "%s - skipping '%s'", why, tostring(label))
        end
        if type(guide.skip_current) == "function" then guide.skip_current(why) end
        state.set_note("Quest", "Guide: " .. why .. " - step skipped")
        return true
    end
    if not recall and (not have or (type(cd) == "number" and cd > IS.HEARTH_WAIT_MAX)) then
        local why = not have and "no Hearthstone in the bags"
            or string.format("Hearthstone on cooldown (%.0f min)", cd / 60)
        if IS.hearth.said ~= why then
            IS.hearth.said = why
            trail("act", "%s - skipping '%s'", why, tostring(label))
        end
        if type(guide.skip_current) == "function" then guide.skip_current(why) end
        state.set_note("Quest", "Guide: " .. why .. " - step skipped")
        return true
    end
    if type(cd) == "number" and cd > 0 and not recall then
        state.set_note("Quest", string.format("Guide: Hearthstone on cooldown (%.0f s) - waiting", cd))
        return true
    end
    movement.nav_stop()
    if safe(function() return player:is_mounted() end) == true then
        -- 0.1.3: a mount is left first (once a second); the use comes on the next tick
        if now - (IS.hearth.dismount_t or -1e9) >= 1.0 then
            IS.hearth.dismount_t = now
            pcall(core.input.dismount)
        end
        state.set_note("Quest", "Guide: dismount to use the Hearthstone")
        return true
    end
    if movement.is_moving() then
        state.set_note("Quest", "Guide: stopping to use the Hearthstone")
        return true
    end
    do  -- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, H2): a party leader gathers its party first (travelgate.lua)
        local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
        local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("hearth", "Hearthstone") or nil
        if held then
            state.set_note("Quest", "Guide: waiting to use the Hearthstone - " .. held)
            return true
        end
    end
    if now - IS.hearth.used_t >= IS.HEARTH_GAP then
        IS.hearth.used_t = now
        local used
        if recall then used = hearth.cast_recall(player, recall) else used = bags.use_id(IS.HEARTH_ID) end
        if used then trail("act", "%s used - %s", recall and "Astral Recall" or "Hearthstone", tostring(label)) end
    end
    state.set_note("Quest", "Guide: " .. (recall and "Astral Recall" or "Hearthstone") .. " - " .. tostring(label))
    return true
end

-- GUIDE CONFIRM: completes only when clicked in the guide's own window, which no
-- API can click - the bot holds and asks the user to click it.
IS.confirm_goal = function(player, goal)
    movement.nav_stop()
    state.set_note("Quest", "PAUSED: Polestar step " .. guide.step_num()
        .. " has a confirm button - click it in the Polestar window to carry on")
    return true
end

IS.mismatch = function(player, goal, wps)
    local me = safe(function() return player:get_position() end)
    local key = guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal and goal.index))
    local held, text = IS.mm.check(key, wps, me)
    if held then
        movement.nav_stop()
        state.set_note("Quest", text)
        return true
    end
    return false
end

-- 1.7.6: another continent with a walk-in portal (the guide's data, quest/guide
-- PORTALS): the portal is walked like a waypoint (1.20.0: a plain walk_to) at
-- the player's own height (the server snaps the end to the mesh), then stepped
-- into; the loading screen and the new continent end it. True while handled.
-- 1.2.32 BOAT (movement/boat): Stormwind Harbor <-> Auberdine. A goal on the other continent
-- (Darkshore from the Eastern Kingdoms, or back) is the boat run: dock, wait for the ship, board,
-- ride, get off. True while the run is handled.
IS.walk_boat = function(player, dest_map)
    if type(movement.boat_wants) ~= "function" then return false end
    -- 2026-12-06: AXIOM's travel_to takes the ships itself (guide.travel_destination above); the hand-made boat run
    -- (straight steps onto the moving deck) is only for clients without it
    if not (type(movement.boat_active) == "function" and movement.boat_active())
        and type(movement.travel_supported) == "function" and movement.travel_supported() then return false end
    if not (type(movement.boat_active) == "function" and movement.boat_active()) then
        local route = movement.boat_wants(dest_map)
        if not route then return false end
        if not movement.boat_start(route) then return false end
    end
    state.set_note("Quest", "Boat: " .. tostring(type(movement.boat_status) == "function" and movement.boat_status() or "-"))
    return true
end

IS.walk_portal = function(player, dest_map)
    if type(guide.portal_toward) ~= "function" then return false end
    local p, title, node, step = guide.portal_toward(dest_map)
    if not p then return false end
    local me = safe(function() return player:get_position() end)
    if not me then return false end
    local pos = require("common/geometry/vector_3").new(p.x, p.y, me.z or 0)
    if walk_to(pos, "walking to " .. tostring(title), 1.5, false) then return true end
    -- 1.7.7: at the entry: a straight walk STEP_IN yd on, into the portal
    IS.portal_t = IS.portal_t or safe(function() return izi.now() end) or 0
    local t = safe(function() return izi.now() end) or 0
    if step and type(movement.step_into) == "function" then
        pcall(movement.step_into, require("common/geometry/vector_3").new(step.x, step.y, me.z or 0))
    end
    if t - IS.portal_t > 8 then
        state.set_note("Quest", "PAUSED: at " .. tostring(title) .. " - step into it; the bot carries on on the other side")
    else
        state.set_note("Quest", "Stepping into " .. tostring(title))
    end
    return true
end

-- 1.7.9: while a walk of a guide step runs (out of combat, not resting, not
-- at an NPC / in a dialog), the path ahead (PATH_AHEAD yd) is checked every
-- PATH_GAP s for eligible hostiles whose estimated threat radius it enters.
-- The first boundary along the route is engaged; combat uses lowest HP
-- among actual attackers, then quest travel resumes.
IS.PATH_AHEAD, IS.PATH_GAP, IS.path_t = 40, 0.5, -1e9
local IS_AVOID_SAID = {}       -- 1.11.0: "walked round" logged once per mob
IS.path_threat = function(player)
    if type(targeting.path_threats) ~= "function" or type(movement.path_ahead) ~= "function" then return false end
    if not (type(movement.is_navigating) == "function" and movement.is_navigating()) then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    if type(movement.npc_holding) == "function" and movement.npc_holding() then return false end
    local now = izi.now()
    if now - IS.path_t < IS.PATH_GAP then return false end
    IS.path_t = now
    -- Elites, guide-avoided units and +/-10 levels receive AXIOM avoidance
    -- zones before ordinary route threats are considered for combat.
    -- 0.1.15: AHEAD_S s of travel at the player's own speed (aggro_ahead.ahead_yards), IS.PATH_AHEAD without it
    local okA, AA = pcall(require, "aggro_ahead")
    local ahead = movement.path_ahead(okA and type(AA) == "table" and AA.ahead_yards(player) or IS.PATH_AHEAD)
    if targeting.pack_on_approach and targeting.pack_on_approach(player, ahead) then
        movement.nav_stop()
        state.set_note("Quest", "Guide: avoiding a pack of 4+ same-level or higher mobs")
        return true
    end
    if type(targeting.path_dangers) == "function" and type(movement.avoid_area) == "function" then
        local dangers = targeting.path_dangers(player, ahead) or {}
        local zoned = 0
        for i = 1, #dangers do
            local d = dangers[i]
            local nm = tostring(safe(function() return d.unit:get_name() end))
            local why = string.format("%s (level %s%s), aggro %.0f yd", nm, tostring(d.level),
                d.elite and ", elite" or "", d.r)
            local avoided = movement.avoid_area({ x = d.x, y = d.y, z = d.z }, d.r + 6, why)
            if not avoided then
                -- 1.2.58 (log 12:29-12:30, 1.2.56): the live stub declares no obstacle:add_zone, so avoid_area is always false.
                -- This branch STOPPED the walk every 0.5 s and the guide started it again each second - a stop, a plan_route
                -- and a follow_path per second for over a minute (and a path query to the server each time). Nothing is held
                -- now: the plan audit (movement/nav N.danger_at) already asks for a route round the danger before it is walked.
                local nk = "na" .. nm .. math.floor(d.x / 10)
                if now - (IS_AVOID_SAID[nk] or -1e9) > 60 then
                    IS_AVOID_SAID[nk] = now
                    trail("act", "%s is on the path: no avoidance zone available - the route planner walks round it, nothing is held", why)
                end
            else
                zoned = zoned + 1
                if not IS_AVOID_SAID[nm .. d.x] then
                    IS_AVOID_SAID[nm .. d.x] = true
                    trail("act", "%s is on the path: walked round (AXIOM avoidance zone)", why)
                end
            end
        end
        -- 2026-11-29: only a zoned move_to is re-routed by the zones (a planned / followed route is
        -- not - its own audit went round the danger); otherwise the ordinary threats below still run
        if zoned > 0 and type(movement.zoned_walk) == "function" and movement.zoned_walk() then
            state.set_note("Quest", "Guide: AXIOM routing around excluded enemies")
            return true -- do not pull an ordinary mob using the route being replaced
        end
    end
    -- 0.1.57: Grind while Questing unticked - nothing is pulled off the path (the zones above still walk round)
    if type(targeting.grind_questing) == "function" and not targeting.grind_questing() then return false end
    local list = targeting.path_threats(player, ahead)
    local u = list[1]
    if not u then return false end
    trail("act", "%s (level %s) - its threat range is on the path: kill it first",
        tostring(safe(function() return u:get_name() end)), tostring(safe(function() return u:get_level() end)))
    targeting.combat_active()
    engage(player, u, "Guide: clearing the path")
    IS.pull = { guid = state.target.guid, t = izi.now() }   -- 2026-12-06: quest.path_pull follows it through
    return true
end

-- 1.68.0: later incomplete guide work of this step (or a sticky after it).
local function later_guide_work(goal)
    if type(goal) ~= "table" then return false end
    local function is_work(g)
        return type(g) == "table" and g.is_complete ~= true
            and g.action ~= nil and g.action ~= "" and g.action ~= "text" and g.action ~= "info"
    end
    local idx = tonumber(goal.index) or 0
    if not goal.sticky then
        local gl = (guide.step() or {}).goals or {}
        for j = idx + 1, #gl do
            if is_work(gl[j]) then return true end
        end
    end
    local stickies = type(guide.stickies) == "function" and (guide.stickies() or {}) or {}
    for s = 1, #stickies do
        local st = stickies[s]
        local sgl = type(st) == "table" and st.goals or {}
        local st_slot = type(st) == "table" and tonumber(st.slot) or s
        for i = 1, #sgl do
            if (1000 * st_slot + i) > idx and is_work(sgl[i]) then return true end
        end
    end
    return false
end

-- A goal with no waypoint at all and nothing to act on (log 2026-11-15, step 57 "click Felix's Box",
-- 0 waypoints: "no usable waypoint" every tick for a minute, never ending). guide hides a waypoint
-- that belongs to a conditional line, and the object was not in the object list. Ladder, once per
-- goal: look for the named object across the whole object list and walk to it (the 2026-11-15 log shows the box
-- resolving itself after ~75 s, once streamed in, so the wait is long); after NOWP_WAIT s
-- with neither, hold the goal locally so the step's other goals remain available.
IS.nowp = IS.nowp or {}
local NOWP_WAIT = 120 -- Streaming/search timeout, independent of the NPC interaction wait.
function IS.no_waypoint(player, goal, kind, label)
    local key = (guide.goal_key and guide.goal_key(goal)) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index))
    local st = IS.nowp[key]
    local now = izi.now()
    if not st then
        IS.nowp = { [key] = { t = now } }
        st = IS.nowp[key]
        trail("act", "%s (%s): no waypoint and nothing in sight - searching for up to %d s before holding this goal", tostring(label), tostring(kind), NOWP_WAIT)
    end
    if kind == "object" or kind == "collect" or kind == "item" then
        local obj = guide.find_object(player, 300, goal, object_skip_set(), nil, TK.area("item", goal, player))
        if obj then
            local opos = safe(function() return obj:is_valid() and obj:get_position() end)
            if opos and walk_to(opos, label, ARRIVE, true) then
                st.t = now
                return
            end
        end
        if OX.esp_approach(player, goal, label) then return end
    end
    -- 1.2.11 CAMP MEMORY: a kill / collect goal that had waypoints earlier this run (IS.qwork, by quest id)
    -- and has none now goes back to the nearest of them and patrols there (log 16:43-17:01: "no usable
    -- waypoint for Dark Iron Spies" 55 times while the camp was known).
    if kind == "kill" or kind == "collect" then
        local w = IS.qwork[tonumber(goal and goal.quest_id) or -1]
        local me = w and safe(function() local me = izi.me() return me and me:get_position() end)
        if w and me and type(w.wps) == "table" then
            local best, best_d = nil, nil
            for i = 1, #w.wps do
                local d = w.wps[i].pos and geometry.distance_flat(me, w.wps[i].pos)
                if type(d) == "number" and (not best_d or d < best_d) then best, best_d = w.wps[i], d end
            end
            if best and best_d > ARRIVE and walk_to(best.pos, label, ARRIVE) then
                if not st.camp_said then
                    st.camp_said = true
                    trail("act", "%s: no point now - walking back to the camp remembered from earlier", tostring(label))
                end
                st.t = now
                return
            end
        end
    end
    -- the guide's live arrow is the step's destination even when it names a later goal (action log 2026-11-15, step
    -- 137: the kill had no point, the arrow pointed at the step's camp 550 yd away and the bot stood still).
    -- Work goals walk to it; accept / turn-in / talk goals do not (that would be another task's NPC).
    if kind == "kill" or kind == "collect" or kind == "xp" or kind == "object" or kind == "item" then
        local apos = type(guide.waypoint) == "function" and guide.waypoint() or nil
        if apos and walk_to(apos, label, ARRIVE) then
            if not st.arrow_said then
                st.arrow_said = true
                trail("act", "%s: no point of its own - walking to Polestar's arrow", tostring(label))
            end
            st.t = now
            return
        end
    end
    if (now - st.t) >= NOWP_WAIT and not st.done then
        st.done = true
        local why = "no waypoint and nothing to act on for " .. NOWP_WAIT .. " s"
        guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. why)
        trail("quest", "%s: held locally; remaining goals stay available (%s)", tostring(label), why)
    end
end

--- 1.2.187 A "complete" LINE WITH A POINT IS A PLACE TO GET TO (step 253,
--- "Enter the Deeprun Tram"): walk onto the point; there and still open, walk on
--- through it the way we came (a portal / subzone edge), TK.THROUGH_TRIES times.
--- True while it is being worked; false once there is nothing more to try.
TK.AT_POINT, TK.THROUGH_YD, TK.THROUGH_TRIES = 6, 4, 3
function IS.travel_condition(player, goal, wps, label)
    local key = (guide.goal_key and guide.goal_key(goal)) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index))
    local st = IS.through
    if not st or st.key ~= key then
        st = { key = key, tries = 0, next_t = 0 }
        IS.through = st
    end
    local pos = wps[1].pos
    local me = safe(function() return player:get_position() end)
    local d = me and pos and geometry.distance_flat(me, pos)
    if type(d) ~= "number" then return false end
    local there = d <= TK.AT_POINT or (d <= 15 and type(movement.reached_short) == "function"
        and movement.reached_short(pos) == true)
    if not there and st.tries == 0 then
        if d <= 40 then st.from = { x = me.x, y = me.y } end
        st.at, IS.complete_wait = nil, nil              -- not there: nothing to give up on yet
        IS.walk_route(player, goal, "wait", wps, label)
        return true
    end
    if movement.is_moving() then return true end
    local now = izi.now()
    st.at = st.at or now
    if st.tries < TK.THROUGH_TRIES then
        if now - st.at >= 3 and now >= st.next_t and type(movement.step_into) == "function" then
            local from = st.from or me
            local dx, dy = pos.x - from.x, pos.y - from.y
            local len = math.sqrt(dx * dx + dy * dy)
            if len < 0.5 then return false end
            st.tries, st.next_t = st.tries + 1, now + 4
            trail("quest", "%s: at the point, still open - walking on through it (try %d)", tostring(label), st.tries)
            movement.step_into(require("common/geometry/vector_3").new(pos.x + dx / len * TK.THROUGH_YD,
                pos.y + dy / len * TK.THROUGH_YD, me.z or pos.z or 0))
        end
        state.set_note("Quest", "Guide: entering " .. tostring(label))
        return true
    end
    return false
end

--- 1.2.189 THE DEEPRUN TRAM (step 257 "Ride the Tram / turnin Me Brother, Nipsy").
--- AXIOM 1.35+ rides it inside a travel_to between Ironforge and Stormwind. Nothing
--- in the tram has a recorded position, so a trip is aimed at a point the guide names
--- in the far city and ended as soon as Nipsy is in sight, off the cars.
--- 1.2.190 (log 2026-11-30 19:27: the trip ran on past Nipsy into Stormwind City):
--- also taken from either city, since the way past Nipsy is through the tram.
TK.TRAM = { instance = 369, nipsy = 13018, leave_quest = 1338, TRIES = 3,
    stormwind = { map = 1453, x = 0.6460, y = 0.3722 },    -- Furen Longbeard
    ironforge = { map = 1455, x = 0.7658, y = 0.5114 },    -- "Enter the Deeprun Tram"
    CAR = { tram_to_edge = true, tram_at_edge = true, tram_board = true, tram_ride = true, tram_off = true } }
function IS.tram_met(player)
    if safe(function() return core.get_instance_id() end) ~= TK.TRAM.instance then return false end
    local phase = type(movement.travel_phase) == "function" and movement.travel_phase() or nil
    if type(phase) ~= "string" or TK.TRAM.CAR[phase] then return false end   -- never on or beside a car
    return targeting.find_npc(player, TK.TRAM.nipsy, 80) ~= nil
end
function IS.tram_trip(player, goal)
    local instance = safe(function() return core.get_instance_id() end)
    local inside = instance == TK.TRAM.instance
    local for_nipsy = false
    for _, g in ipairs(guide.goals() or {}) do
        if g.npc_id == TK.TRAM.nipsy and g.is_complete ~= true then for_nipsy = true break end
    end
    local to = TK.TRAM.stormwind
    if for_nipsy then
        if targeting.find_npc(player, TK.TRAM.nipsy, 80) then return false end   -- here: the dialog goal
        if not inside then
            if instance ~= 0 or safe(function() return core.game_ui.is_map_open() end) == true then return false end
            local map = safe(function() return core.game_ui.get_current_map_id() end)
            if map == TK.TRAM.stormwind.map then to = TK.TRAM.ironforge
            elseif map ~= TK.TRAM.ironforge.map then return false end
        end
    elseif not (inside and goal.action == "complete" and tonumber(goal.quest_id) == TK.TRAM.leave_quest
        and #(guide.goal_waypoints(goal) or {}) == 0) then
        return false
    end
    local step = guide.step_num and guide.step_num() or 0
    if not IS.tram or IS.tram.step ~= step then IS.tram = { step = step, n = 0 } end
    if IS.tram.n >= TK.TRAM.TRIES then
        movement.nav_stop()
        state.set_note("Quest", "Deeprun Tram: " .. TK.TRAM.TRIES .. " trips without finishing the step - do it yourself")
        return true
    end
    local at = guide.map_point(to.map, to.x, to.y)
    if not at then
        state.set_note("Quest", "Deeprun Tram: the destination point could not be read")
        return true
    end
    local place = { x = at.x, y = at.y, z = 0, map_id = 0 }
    if type(movement.travel_to) == "function" and movement.travel_to(place, function(ok, code)
            trail("quest", "Deeprun Tram trip ended: %s %s", tostring(ok), tostring(code))
        end) then
        IS.tram.n = IS.tram.n + 1
        if for_nipsy and type(movement.travel_until) == "function" then
            movement.travel_until(function() return IS.tram_met(player) end)
        end
        trail("quest", "Deeprun Tram: AXIOM travel to %s%s", to == TK.TRAM.stormwind and "Stormwind" or "Ironforge",
            for_nipsy and " (until Nipsy is in sight)" or "")
        state.set_note("Quest", "Riding the Deeprun Tram with Axiom Navigation")
    else
        state.set_note("Quest", "Deeprun Tram: waiting for Axiom travel (needs AXIOM NAV 1.35+)")
    end
    return true
end

IS.walk_route = function(player, goal, kind, wps, label)
    -- 1.3.1 (log 15:09: step 2 in Un'Goro, player in Stormwind): a goal whose
    -- own point is on another continent. the guide's arrow, when it is a travel
    -- leg (route) on this continent, is walked; otherwise the bot pauses -
    -- boats / zeppelins / portals cannot be taken through the documented API.
    if #wps == 0 and type(guide.goal_off_continent) == "function" then
        local off, map_id, title = guide.goal_off_continent(goal)
        if off then
            local leg, leg_title = guide.route_leg()
            if leg then
                if walk_to(leg, "travel leg " .. tostring(leg_title or ""), ARRIVE) then return end
                state.set_note("Quest", "PAUSED: at Polestar's travel point " .. tostring(leg_title or "")
                    .. " - take the boat / zeppelin / portal there; the bot carries on when you arrive")
                return
            end
            if IS.walk_boat(player, map_id) then return end            -- 1.2.32
            if IS.walk_portal(player, map_id) then return end          -- 1.7.6
            movement.nav_stop()
            -- PP 0.3.2 / PQ 0.1.108: why AXIOM's trip there was not sent (movement/nav_replan N.trip_refusal), once per reason
            local nv = package.loaded["movement/nav"]
            local why = type(nv) == "table" and nv.trip_refusal or nil
            if why and IS.trip_why_said ~= why then
                IS.trip_why_said = why
                trail("quest", "step %d on another continent: AXIOM trip not sent - %s", guide.step_num(), tostring(why))
            end
            state.set_note("Quest", string.format("PAUSED: Polestar step %d is on another continent (%s, map %s) - travel there "
                .. "(boat / zeppelin / portal); the bot carries on when you arrive%s", guide.step_num(),
                tostring(title or "?"), tostring(map_id), why and (" [trip not sent: " .. tostring(why) .. "]") or ""))
            return
        end
    end
    if #wps == 0 then
        if guide.wrong_continent() then
            -- 1.7.6: the guide's arrow on another continent (a goal with no point of
            -- its own, e.g. "talk Sid Limbardi" in Honor Hold): its portal
            local om = type(guide.offworld_map) == "function" and guide.offworld_map() or nil
            if om and IS.walk_boat(player, om) then return end         -- 1.2.32
            if om and IS.walk_portal(player, om) then return end
            IS.portal_t = nil
            state.set_note("Quest", "Guide: target is on another continent")
        else
            state.set_note("Quest", "Guide: no usable waypoint for " .. label)
            IS.no_waypoint(player, goal, kind, label)
        end
        return
    end
    local must_do = kind == "accept" or kind == "turnin" or kind == "talk" or kind == "fly" or kind == "goto"
    -- 1.20.0: the guide's chain - kill / collect / xp goals walk guide.route
    -- (step waypoints, the arrow, a patrol ring around a lone point); accept /
    -- turn-in / talk / fly keep the guide's own waypoints
    local pts = wps
    -- 1.2.187: no patrol ring round the point of a "complete" line - it is a place
    if not must_do and not (kind == "wait" and goal.action == "complete")
        and type(guide.route) == "function" and #wps == 1 then
        if IS.patrol_anchor ~= ES.g_key and near(wps[1].pos, ARRIVE, false, true) then IS.patrol_anchor = ES.g_key end
        if IS.patrol_anchor == ES.g_key then pts = guide.route(goal, kind, wps) or wps end
    end
    local authored = pts == wps
    IS.remember_work(goal, kind, wps)          -- 2.319.0
    -- audit P4: no second reach_z pass here - guide.to_world already measured
    -- each point's height (and applied nav.reach_z) for this goal's waypoints
    if ES.g_move > #pts then
        ES.g_move = 1
    end
    local now = izi.now()
    -- Resume a generated patrol at the nearest point. Authored points retain their order.
    if not authored and #pts > 1 and now - IS.rt.t > IS.rt.GAP then
        local me = safe(function() local me = izi.me() return me and me:get_position() end)
        if me then
            local best, best_d = ES.g_move, nil
            for i = 1, #pts do
                local d = geometry.distance_flat(me, pts[i].pos)
                if type(d) == "number" and (not best_d or d < best_d) then best, best_d = i, d end
            end
            -- 2.308.0: standing on the nearest point (within CHAIN_WP) means it
            -- is done - resume at the NEXT one. Resuming at it undid the chain
            -- step every time a tick was missed: the 15:22 session flipped
            -- between point 8 (7 yd) and point 1 (148 yd) once a second, and
            -- the character ran in circles until it was stopped.
            if best_d and best_d <= CHAIN_WP then
                best = best % #pts + 1
            end
            if best ~= ES.g_move then
                trail("route", "resume at point %d of %d (%.0f yd) for %s", best, #pts, best_d or -1, tostring(label))
            end
            ES.g_move = best
        end
    end
    IS.rt.t = now
    -- REACHABILITY FIRST (2.59.0): the Axiom Navigation client's reachability
    -- answer (movement.reachable), cached.
    -- A waypoint it reports unreachable is skipped for the next one; when
    -- every waypoint of the goal is unreachable the goal is skipped with a log
    -- line, instead of walking into the 5-minute stuck watchdog.
    -- Never for an accept / turn-in / talk goal (2.71.0): the guide cannot
    -- move on without it, so skipping it left the bot idle on "step complete"
    -- with the quest never taken. Those keep walking to their waypoint.
    if type(movement.reachable) == "function" and not authored and not must_do and not indoors() then
        local tried = 0
        -- 1.67.0: skip only after validate_destination (and its floor retry)
        -- has answered. A pending height query is not "unreachable".
        while tried < #pts do
            local pos = pts[ES.g_move].pos
            if type(movement.reach_settled) == "function" and movement.reach_settled(pos) ~= true then
                break
            end
            if movement.reachable(pos) ~= false then break end
            IS.next_wp(#pts)
            tried = tried + 1
        end
        -- 2.319.0: NEVER SKIP UNFINISHED QUEST WORK FOR "UNREACHABLE". The
        -- answers were asked at guessed heights; the quest still needs these
        -- kills / items (a skipped step reached the turn-in with 1/10 sacs).
        -- The points' answers are dropped, and the walk itself (with its
        -- height search) is tried for UNREACH_RETRY s before any skip.
        if tried >= #pts then
            local q = tonumber(goal.quest_id)
            local unfinished = q and q > 0 and type(guide.needs_progress) == "function" and guide.needs_progress(q) == true
            local key = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
            IS.unreach_first = IS.unreach_first or {}
            local first = IS.unreach_first[key]
            if not first then first = now IS.unreach_first[key] = now end
            if unfinished and (now - first) < 180 then
                if type(movement.reach_forget) == "function" then
                    for i = 1, #pts do pcall(movement.reach_forget, pts[i].pos) end
                end
                trail("quest", "every waypoint of goal %d read unreachable, but quest %d is not done - walking there anyway",
                    goal.index or 0, q)
                tried = 0
            end
        end
        if tried >= #pts then
            -- Preserve siblings until the extended step watchdog decides to skip.
            local sk = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
            IS.unreach_key = sk
            trail("quest", "every waypoint of goal %d is unreachable - skipping it", goal.index or 0)
            require("actlog").console_warn("[Master Farmer - Polestar Party] Quest goal '" .. tostring(label)
                .. "': Axiom Navigation reports every waypoint unreachable - holding this goal.")
            guide.hold_goal(guide.step_num(), goal.index, "blocked: every waypoint unreachable")
            return
        end
    end
    -- DEATH ZONES (2.247.0): route points inside an area the player died in 3
    -- times are skipped; with every point inside, the goal waits outside.
    if not must_do or kind == "goto" then
        local ok_dz, dz = pcall(require, "deathzones")
        if ok_dz and type(dz) == "table" and type(dz.zone_at_pos) == "function" then
            local tried = 0
            while tried < #pts and dz.zone_at_pos(pts[ES.g_move].pos) do
                IS.next_wp(#pts)
                tried = tried + 1
            end
            if tried >= #pts then
                local zn = dz.zone_at_pos(pts[ES.g_move].pos)
                state.set_note("Quest", string.format("Guide: avoiding the %s area (died there %d times)",
                    tostring(zn and zn.name or "?"), zn and zn.deaths or 3))
                TK.dz_hold(zn, goal, now, label)
                return
            end
        end
    end
    -- 1.67.0: a kill / collect / xp patrol ring is one AXIOM plan_route +
    -- follow_path, not a chain of move_to at the centre's height.
    if not must_do and #pts >= 3 and type(movement.follow_nodes) == "function" then
        local npat = 0
        for i = 1, #pts do
            if pts[i].patrol == true then npat = npat + 1 end
        end
        if npat >= 3 then
            local nodes = {}
            for i = 1, #pts do
                local p = pts[i].pos
                if type(p) == "table" then nodes[#nodes + 1] = p end
            end
            if #nodes >= 3 and not indoors() and movement.follow_nodes(nodes) then
                -- 1.75.0 (action log 2026-11-15: 50 s with the status stuck on "Looting" and no event): the
                -- patrol is a real activity - say so in the status line and the log
                state.set_note("Quest", string.format("Guide: patrolling for %s (%d points)", tostring(label), #nodes))
                trail("act", "patrol %d points for %s", #nodes, tostring(label))
                IS.watch_still(pts, must_do, label)
                return
            end
        end
    end
    if #pts > 1 and not must_do and not indoors() then
        -- A route point the path could not reach: the next one, not a stand.
        -- 2.298.0: any failed path (a "no height at that spot" no_path too),
        -- not only off-mesh, moves on to the next point
        local why = movement.last_fail_reason()
        local cp = pts[ES.g_move].pos
        -- 1.20.0 (guide 4.0.8): the nav server timed out / is down - the
        -- point is not unreachable: keep it (movement backs off and asks again)
        if why and movement.server_trouble(why) then
            movement.clear_fail()
            trail("route", "point %d of %d: nav server trouble (%s) - kept, asking again", ES.g_move, #pts, tostring(why))
            why = nil
        end
        if movement.is_blocked(cp) or (why and not authored) then
            movement.clear_fail()
            trail("route", "point %d of %d unreachable (%s) - next point", ES.g_move, #pts, tostring(why or "blocked"))
            IS.next_wp(#pts)
        end
        -- 1.20.0: chain ahead - the next point before this one is reached
        if not authored and near(pts[ES.g_move].pos, CHAIN_WP, false, true) then
            IS.next_wp(#pts)
        end
    elseif not authored and #pts > 1 and movement.is_moving() and near(pts[ES.g_move].pos, CHAIN_WP, false, true) then
        IS.next_wp(#pts)
    end
    -- 3.0.6: FLIP-FLOP GUARD. Two points stacked one over the other (a mine
    -- under a hill) made the walker swap between them every tick for a
    -- minute (log 2026-10-12 10:39). Three swaps back and forth within
    -- FLIP_WINDOW s hold the current point for FLIP_HOLD s.
    do
        local fl = IS.flip
        if not fl then fl = { last = nil, prev = nil, t = 0, n = 0, lock = nil, lock_until = 0 } IS.flip = fl end
        if fl.lock and now < fl.lock_until and fl.lock <= #pts then
            ES.g_move = fl.lock
        elseif ES.g_move ~= fl.last then
            if ES.g_move == fl.prev and (now - fl.t) < 4 then fl.n = fl.n + 1 else fl.n = 0 end
            fl.prev, fl.last, fl.t = fl.last, ES.g_move, now
            if fl.n >= 3 then
                fl.lock, fl.lock_until, fl.n = ES.g_move, now + 10, 0
                trail("route", "points %s / %d flip-flopping - holding point %d for 10 s",
                    tostring(fl.prev), ES.g_move, ES.g_move)
            end
        end
    end
    -- Polestar Questing: tell the movement layer which point follows this one (Forever
    -- Questing's next-waypoint hint) so its floors are known before the chain retarget.
    if type(movement.hint_next) == "function" then
        local nx = ES.g_move % #pts + 1
        local np = #pts > 1 and pts[nx] and pts[nx].pos or nil
        local hkey
        if np and nx ~= ES.g_move then
            hkey = string.format("%s|%s|%d", tostring(guide.step_num()), tostring(goal.index or 0), nx)
        elseif #pts <= 1 or nx == ES.g_move then
            -- 1.2.84: a goal with ONE waypoint (accept / turn-in / talk / most kills) hints the waypoint of the NEXT open goal of the
            -- step, so its floors and its path are fetched while this goal is still being walked (no wait at the goal change)
            local okg, goals = pcall(guide.goals)
            if okg and type(goals) == "table" and type(guide.goal_waypoints) == "function" then
                local from = tonumber(goal.index) or 0
                for _, g2 in ipairs(goals) do
                    local gi = tonumber(g2.index)
                    if gi and gi > from and g2.is_complete ~= true then
                        local okw, w2 = pcall(guide.goal_waypoints, g2)
                        local p2 = okw and type(w2) == "table" and w2[1] and w2[1].own and w2[1].pos or nil
                        if p2 then np, hkey = p2, string.format("%s|goal%d", tostring(guide.step_num()), gi) break end
                    end
                end
            end
        end
        if np and hkey then pcall(movement.hint_next, np, hkey) end
    end
    -- 0.1.66: the idle guard asked for the next waypoint (indoors too - the stand was in a camp marked indoor)
    if IS.idle_next then
        IS.idle_next = false
        if #pts > 1 then IS.next_wp(#pts) end
    end
    local arrive = IS.arrive_for(kind, pts[ES.g_move], must_do and TALK_ARRIVE or ARRIVE)
    if walk_to(pts[ES.g_move].pos, label, arrive) then
        IS.watch_still(pts, must_do, label)
        return
    end
    -- Standing on this waypoint with nothing to do. A kill, collect or xp
    -- loop moves on to the next of its waypoints; anything else waits here
    -- for the addon to tick the goal off.
    if #pts > 1 and (kind ~= "goto" or ES.g_move < #pts) then
        IS.next_wp(#pts)
        walk_to(pts[ES.g_move].pos, label, arrive)
        return
    end
    if kind == "xp" then
        state.set_note("Quest", "Guide: grinding - scanning for enemies")
        return
    end
    -- 1.8.1 (log 2026-10-19 16:13, step 74 "goto 52,62 / talk Foreman Biggums /
    -- turnin 10099"): the goto had no waypoint of its own (the step's one is the
    -- turnin's, goal_num 3) - the bot walked the guide's arrow there, stood next to
    -- Biggums and "waited at 52,62" for 4 min: guide never ticks a goto that is
    -- not the step's last (Goal.lua default_not_completable). Arrived at the
    -- arrow's point (own or not), the step's next goal is worked.
    if kind == "goto" and pts[ES.g_move] and IS.goto_hand_off(goal, label) then
        return
    end
    -- 1.6.0 (guide Goal.lua: talk / click / use goals are passive - never ticked):
    -- at the goal's waypoint with nothing of it in sight for TK.PASSIVE_WAIT s,
    -- the step's next goal is worked (the goal is passed over, not waited on)
    if kind == "object" or kind == "item" or kind == "talk" then
        local wk = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
        TK.wait_at = TK.wait_at or {}
        local first = TK.wait_at[wk]
        if not first then first = now TK.wait_at[wk] = now end
        if (now - first) >= TK.PASSIVE_WAIT then
            if later_guide_work(goal) then
                trail("quest", "%s: nothing of it in sight at its waypoint for %d s - the step's next goal", tostring(label),
                    TK.PASSIVE_WAIT)
                guide.hold_goal(guide.step_num(), goal.index, "nothing of it in sight at its waypoint")
                return
            end
            -- 0.1.68 (B1, log 2026-12-10 13:40-14:02): said once per goal - with the held use-item goal handed back
            -- every tick this pair of lines was written 21 000 times
            TK.last_said = TK.last_said or {}
            if not TK.last_said[wk] then
                TK.last_said[wk] = true
                trail("quest", "%s: nothing of it in sight - last guide work, keep performing the current step",
                    tostring(label))
            end
        end
    end
    state.set_note("Quest", "Guide: waiting at " .. label)
end

-- Whole-step skipping is the final recovery, after five active minutes without
-- objective progress or getting closer to the destination. Short failures hold
-- individual goals, so siblings are attempted first. Combat/rest gaps do not age it.
IS.PLAYER_VERBS = { wait = true, buff = true, learn = true, spec = true, craft = true }
IS.HELD_ONLY_S = 90
-- 0.1.86 (log 2026-12-11 20:59-21:02, steps 15 and 17: "WAITING for Polestar ... quest 57 is not complete and the bot cannot
-- finish it from here", 90 s each with nothing to do): when every open goal is held for a reason that cannot change while the
-- bot stands there - a turn-in of a quest it cannot finish here, an accept whose earlier quest is not turned in - the step is
-- skipped after IS.HELD_FINAL_S active seconds. Holds that may clear by themselves (idle, an NPC that offered nothing) keep 90.
IS.HELD_FINAL_S = 10
IS.FINAL_HOLD = { "cannot finish it from here", "turned in first", "is an escort quest", "is a group quest the bot does not do" }
function IS.final_hold(reason)
    if type(reason) ~= "string" then return false end
    for _, p in ipairs(IS.FINAL_HOLD) do
        if reason:find(p, 1, true) then return true end
    end
    return false
end
-- ----------------------------------------------------------------------------------------------------------------------------
-- Phase 1 (docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md, user decisions 2026-12-12), from Polestar's own data
-- (quest/psquests over data/polestar_quests.lua):
--   D1 escorts: "Always skip" - an open goal of an escort quest is held for a final reason, so the step watchdog skips the
--      step after IS.HELD_FINAL_S once nothing else is open (other goals of the step still run first).
--   D2 group / elite: "Solo skips, party does" - psquests.group_decide with this client's party size (1 in Polestar
--      Questing), level and side; "skip" holds the goal the same way.
--   D10 choice steps: "Skip after 30 s" - a step that waits for the player's answer in Polestar's window ("Do it with a group
--      / Skip it", or a 0.4.5 "which way" choice) is skipped when none of its goals is done within IS.CHOICE_WAIT s.
-- A quest already ready to hand in is never held (the turn-in goes on).
-- ----------------------------------------------------------------------------------------------------------------------------
IS.CHOICE_WAIT = 30
--- D3 (Polestar Party): the member Polestar's "For <name>:" waypoint waits for while this client leads (party.ps_hold), or nil.
--- Polestar Questing has no party module: always nil.
function IS.party_hold()
    local p = package.loaded["party"]
    if type(p) ~= "table" or type(p.ps_hold) ~= "function" then return nil end
    local ok, v = pcall(p.ps_hold)
    return ok and v or nil
end
function IS.party_size()
    local p = package.loaded["party"]
    if type(p) ~= "table" or type(p.status) ~= "function" then return 1 end
    local ok, st = pcall(p.status)
    if not ok or type(st) ~= "table" or st.active ~= true or type(st.members) ~= "table" then return 1 end
    local n, self_in = 0, false
    for _, m in ipairs(st.members) do
        if type(m) == "table" and m.online ~= false then
            n = n + 1
            if m.is_self == true then self_in = true end
        end
    end
    if not self_in then n = n + 1 end
    return math.max(1, n)
end
function IS.side(player)
    local okd, db = pcall(require, "npcdb")
    if okd and type(db) == "table" and type(db.side) == "function" then
        local ok, s = pcall(db.side, player)
        if ok then return s end
    end
    return nil
end
function IS.policy_tick(player)
    local okq, pq = pcall(require, "quest/psquests")
    if not okq or type(pq) ~= "table" then return false end
    local goals = guide.goals() or {}
    local step = guide.step_num()
    local now = izi.now()
    local level = safe(function() return player:get_level() end)
    local size, side = IS.party_size(), IS.side(player)
    local qids, seen, done_n = {}, {}, 0
    IS.policy_said = IS.policy_said or {}
    for i = 1, #goals do
        local g = goals[i]
        local idx = g.index or i
        local q = tonumber(g.quest_id)
        local done = g.is_complete == true or guide.goal_completed(g)
        if done then done_n = done_n + 1 end
        if q and q > 0 and not seen[q] then seen[q] = true qids[#qids + 1] = q end
        if not done and q and q > 0 and not guide.goal_held(idx, g) then
            local why = nil
            if safe(function() return core.quests.is_quest_complete(q) end) ~= true then
                if pq.is_escort(q) then
                    why = "an escort quest (user 2026-12-12: escort quests are always skipped)"
                else
                    local d, r = pq.group_decide(q, size, level, side)
                    if d == "skip" then why = "a group quest the bot does not do here (" .. tostring(r) .. ")" end
                end
            end
            if why then
                local k = tostring(guide.context_key()) .. "|" .. tostring(idx)
                if not IS.policy_said[k] then
                    IS.policy_said[k] = true
                    trail("act", "goal %d: quest %d is %s - holding the goal", idx, q, why)
                end
                guide.hold_goal(step, idx, "blocked: quest " .. tostring(q) .. " is " .. why)
            end
        end
    end
    local okp, ps = pcall(require, "quest/polestar")
    if not okp or type(ps) ~= "table" or type(ps.guide_id) ~= "function" or type(ps.raw_goals) ~= "function" then return false end
    local c = pq.choice(ps.guide_id(), pq.signature(ps.raw_goals()), qids)
    if not c then return false end
    local key = guide.context_key()
    local w = IS.choice
    if not w or w.key ~= key then
        w = { key = key, t = now, done = done_n, c = c }
        IS.choice = w
        trail("quest", "step %s waits for a player answer in Polestar (%s) - skipped if nothing on it is done within %d s",
            tostring(step), c, IS.CHOICE_WAIT)
    end
    if w.off then return false end
    if IS.party_hold() then w.t = now return false end      -- D3: the party waits for a member here; no skip
    if done_n > w.done then
        w.off = true
        trail("quest", "step %s: a goal was done - Polestar's question (%s) was answered", tostring(step), c)
        return false
    end
    local left = IS.CHOICE_WAIT - (now - w.t)
    if left > 0 then
        state.set_note("Quest", string.format("Polestar asks (%s): answer it in Polestar's window - skipping in %d s", c, math.ceil(left)))
        return false
    end
    w.off = true
    local reason = string.format("Polestar's question (%s) had no answer in %d s (user 2026-12-12)", c, IS.CHOICE_WAIT)
    trail("quest", "step %s: %s; requesting the step skip", tostring(step), reason)
    if guide.skip_current(reason) then
        IS.step_watch = nil
        movement.nav_stop()
        return true
    end
    return false
end

function IS.step_watchdog(player)
    local now = izi.now()
    local key = guide.context_key()
    local parts, seen = {}, {}
    local goals = guide.goals() or {}
    -- 0.1.32 (audit QL-02): progress the old signature could not see. An open "level" goal counts level and XP
    -- (core.character.get_xp, unit:get_level), an open "money" goal the player's copper (core.inventory.get_gold), and
    -- every goal Polestar's own progress counter. A step whose open goal is something only the player can do (wait,
    -- buff, learn, spec, craft) is never skipped here: Polestar saves a skip, and a skipped "learn" step is not undone.
    local wants_xp, wants_gold, player_step = false, false, nil
    local held_n, open_n, all_final = 0, 0, true
    for i = 1, #goals do
        local g = goals[i]
        local done = g.is_complete == true or guide.goal_completed(g)
        parts[#parts + 1] = tostring(g.index or i) .. ":" .. tostring(done) .. ":" .. tostring(g.progress)
        if not done then
            if type(guide.goal_held) == "function" and guide.goal_held(g.index or i, g) == true then
                held_n = held_n + 1
                local why = type(guide.held_reason) == "function" and guide.held_reason(g.index or i) or nil
                if not IS.final_hold(why) then all_final = false end
            else
                open_n = open_n + 1
            end
            local verb = type(g.verb) == "string" and g.verb or ""
            if verb == "level" or g.action == "level" or g.action == "xp" then wants_xp = true end
            if verb == "money" then wants_gold = true end
            if IS.PLAYER_VERBS[verb] then player_step = player_step or verb end
        end
        local q = tonumber(g.quest_id)
        if q and not seen[q] then
            seen[q] = true
            for _, o in ipairs(guide.objectives(q) or {}) do
                parts[#parts + 1] = tostring(q) .. ":" .. tostring(o.text) .. ":" .. tostring(o.num_fulfilled) .. ":" .. tostring(o.finished)
            end
        end
    end
    if wants_xp then
        parts[#parts + 1] = "lv:" .. tostring(safe(function() return player:get_level() end))
        parts[#parts + 1] = "xp:" .. tostring(safe(function() return core.character.get_xp() end))
    end
    if wants_gold then
        parts[#parts + 1] = "cu:" .. tostring(safe(function() return core.inventory.get_gold() end))
    end
    local signature = table.concat(parts, "|")
    local w = IS.step_watch
    if not w or w.key ~= key then w = { key = key, t = now, seen = now, sig = signature } IS.step_watch = w end
    -- 0.1.68 (B1, log 2026-12-10 13:40-14:02): a gap of more than 2 s (a fight, a rest, looting) PAUSES the clock; it
    -- used to restart it, so a Syndicate Pathstalker fought every 4-5 minutes kept a stuck step alive for 22 minutes.
    -- New progress (another signature) still restarts it.
    if signature ~= w.sig or now < w.seen then
        w.t = now
    elseif now - w.seen > 2 then
        w.t = w.t + (now - w.seen)
    end
    w.seen, w.sig = now, signature
    local dest = guide.waypoint()
    local pos = safe(function() return player:is_valid() and player:get_position() end)
    if dest and pos then
        local d = geometry.distance(pos, dest)
        if not w.dest or geometry.distance(w.dest, dest) > 5 then
            w.dest, w.best, w.t = {x=dest.x,y=dest.y,z=dest.z}, d, now
        elseif d < (w.best or d) - 2 then
            w.best, w.t = d, now
        end
    end
    if movement.transport_blocked and movement.transport_blocked() then w.t = now return false end
    if movement.boat_active and movement.boat_active() then w.t = now return false end      -- 1.2.32: waiting for / riding the ship is no stall
    if movement.trip_riding and movement.trip_riding() then w.t = now return false end      -- 0.1.89: an AXIOM trip's ship / tram / lift
    if IS.party_hold() then w.t = now return false end      -- Phase 1 D3: Polestar holds the step for a party member
    -- 0.1.68 (B1): every goal still open is one the bot holds (it gave up on each) - the step can only move by a skip,
    -- so it is skipped after IS.HELD_ONLY_S active seconds instead of the full 300
    local limit = (held_n > 0 and open_n == 0) and (all_final and IS.HELD_FINAL_S or IS.HELD_ONLY_S) or 300
    if now - w.t < limit or now < (w.retry or 0) then return false end
    w.retry = now + 30
    if player_step then
        if w.held ~= player_step then
            w.held = player_step
            trail("quest", "step %s: no progress for 300 active seconds on a \"%s\" goal - left to the player, not skipped",
                tostring(guide.step_num()), player_step)
        end
        state.set_note("Quest", "Guide: \"" .. player_step .. "\" step needs the player (skip it in Polestar to go on)")
        return false
    end
    local reason = (limit < 300) and string.format("every open goal held by the bot%s, no progress for %d active seconds",
        limit == IS.HELD_FINAL_S and " for a reason that cannot change here" or "", limit)
        or "no objective or destination progress for 300 active seconds"
    trail("quest", "step %s: %s; requesting final step skip", tostring(guide.step_num()), reason)
    if guide.skip_current(reason) then
        IS.step_watch = nil
        movement.nav_stop()
        state.set_note("Quest", "Guide: skipped stalled step after 5 minutes without progress")
        return true
    end
    return false
end

local tick_inner

--- The tick, plus a breadcrumb whenever the status line changes - the finest
--- grained record of what the bot was doing that is cheap enough to keep on.
function quest.tick(player)
    tick_inner(player)
    -- (1.75.0: the status line is recorded once, as an action event, by state.set_note)
    last_note = state.note
end

-- audit H1 (2026-11-28): the goal handlers through one table - tick_inner was at 57 of
-- the 60 upvalues Lua 5.1 allows (the encoded release fails to compile above it)
--- 1.2.178 THE STEP'S OBJECTS ON THE GROUND (log 2026-11-30 00:09, step 137 "kill Frostmane
--- Seers / click Shimmerweed Baskets"): only the step's first goal was worked, so the baskets
--- were never looked for. While a kill / collect goal runs, a click goal's object within
--- SIDE_RANGE yd is taken first. True while it is being worked.
TK.SIDE_RANGE = 60
function TK.side_object(player, goal)
    local function work(sg)                              -- the object handling, kept to SIDE_RANGE
        TK.object_range = TK.SIDE_RANGE
        local ok, done = pcall(object_goal, player, sg, sg.target or "quest object")
        TK.object_range = nil
        if not ok then error(done, 0) end
        return done == true
    end
    -- a use under way: its loot window is taken before anything else
    if TK.side and loot_window_open() then
        local sg = TK.side
        TK.side = nil
        return work(sg)
    end
    local list = guide.goals() or {}
    for i = 1, #list do
        local sg = list[i]
        if sg.index ~= goal.index and sg.action == "click" and not sg.quest_id and sg.is_complete ~= true
            and guide.find_object(player, TK.SIDE_RANGE, sg, object_skip_set(), nil, TK.area("item", sg, player)) then
            TK.side = sg
            return work(sg)
        end
    end
    return false
end

local GOAL = { prof = prof_goal, train = train_goal, buy = buy_goal, walk_to = walk_to, dialog = dialog_goal,
    item = item_goal, object = object_goal, kill = kill_goal, xp = xp_goal }

-- Phase 2 (I2, docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md): a reagent the game asked for that no goal of the step gives
-- (the 0.1.89 farm only reopened such a goal) is farmed from its best dropper in Polestar's QuestDB: the nearest spawn of a
-- dropper within half the best drop chance (itemsrc.best). Its mobs in range are fought as a kill goal of their own; with
-- none in sight the bot walks to the spawn. TK.reagent_tick still ends it (the reagent in the bags) or skips the step after
-- TK.REAGENT_FARM s. Object sources are not farmed here (no click target without a goal).
IS.FARM_ARRIVE = 25
function IS.reagent_farm(player)
    local f = TK.farm
    if not f or not f.reagent_id or f.ctx ~= guide.context_key() then return false end
    if not guide.item_blocked(f.item_id) or guide.reagent_in_step() then return false end
    local oki, isrc = pcall(require, "itemsrc")
    if not oki or type(isrc) ~= "table" then return false end
    local me = safe(function() return player:get_position() end)
    if not me then return false end
    local okg, gv = pcall(require, "gamever")
    local cont = okg and type(gv) == "table" and type(gv.continent_of) == "function" and gv.continent_of(me) or nil
    local ids = isrc.droppers(f.reagent_id)
    if #ids == 0 then return false end
    local label = "farm " .. tostring(f.name or ("item " .. f.reagent_id))
    local g = { index = "reagent:" .. tostring(f.reagent_id), action = "kill", src_ids = ids, src_names = {}, obj_names = {},
        target = nil, target_id = nil }
    if GOAL.kill(player, g, "kill", {}, label) then return true end
    local b = f.spot
    if not b or not f.spot_t or izi.now() - f.spot_t > 30 then
        b = isrc.best(f.reagent_id, me, cont)
        if b and b.kind ~= "npc" then b = nil end
        f.spot, f.spot_t = b, izi.now()
        if b and f.spot_said ~= b.id then
            f.spot_said = b.id
            trail("quest", "reagent %s: farming npc %d (%.0f%% drop) at %.0f yd (Polestar QuestDB)", tostring(f.name), b.id,
                b.chance or 0, b.dist or -1)
        end
    end
    if not b then return false end
    local dest = { x = b.x, y = b.y, z = me.z }
    if geometry.distance_flat(me, dest) <= IS.FARM_ARRIVE then
        state.set_note("Quest", "Guide: " .. label .. " - waiting for a spawn")
        return true
    end
    walk_to(dest, "Guide: " .. label, IS.FARM_ARRIVE)
    return true
end
local g_step_retried, g_step_hold_logged, g_unknown_logged = nil, nil, nil

tick_inner = function(player)
    g_in_dialog = false
    g_in_travel = false
    if type(movement.keep_path) == "function" then
        movement.keep_path(false)
    end
    -- FIGHT FIRST (2.38.0). Anything attacking the player, and the fight
    -- already under way, come before every other branch of this tick. The
    -- early returns below (guide not loaded, no active step, step
    -- complete, resting) used to come first, and the first two also released
    -- combat movement every tick - a mob could hit the bot with no answer.
    TK.drop_old_step_target(player)
    if type(TK.reagent_tick) == "function" then TK.reagent_tick() end     -- 0.1.88: a reagent-held use goal comes back
    -- Loot a finished kill before fight_back's "combat not over" sit and
    -- before the next pull. The 00:52 log queued every corpse, then the
    -- next wolf was engaged and each corpse timed out with 0 attempts.
    do
        local u = state.target.unit
        local live = u and state.target.kind == "kill"
            and safe(function() return u:is_valid() end) == true
            and safe(function() return u:is_dead() end) ~= true
        local attacked = type(targeting.attackers) == "function" and targeting.attackers(player) > 0
        if not live and not attacked and loot and type(loot.has_work) == "function" and loot.has_work(player) then
            if not g_loot_wait then
                g_loot_wait = true
                movement.nav_stop()
                if type(movement.combat_release) == "function" then
                    movement.combat_release()
                end
            end
            state.set_note("Quest", "Guide: looting before the next pull")
            return
        end
    end
    probe("q:fight_back")
    if fight_back(player, g_label) then
        if type(targeting.attackers) == "function" and targeting.attackers(player) > 0 then
            g_loot_wait = false
        end
        return
    end

    -- 1.7.9: a hostile mob within 3 levels whose threat range the walk is about
    -- to run into is killed first; the walk goes on afterwards
    probe("q:path_threat")
    if IS.path_threat(player) then return end

    local read_problem = guide.read_problem and guide.read_problem()
    if read_problem then
        release_combat()
        movement.nav_stop()
        state.set_note("Quest", "Polestar read pending: " .. tostring(read_problem))
        return
    end
    if not guide.is_loaded() then
        release_combat()
        trail("quest", "Polestar not loaded")
        state.set_note("Quest", "Polestar is not loaded - enable the Polestar addon")
        return
    end
    -- 0.1.44 (user 2026-12-08, finding 6): a finished guide stops the run cleanly - no step to skip, no walk; the
    -- product's own walk is stopped once, the note says to load the next guide
    if guide.guide_complete and guide.guide_complete() then
        if not IS.guide_done then
            IS.guide_done = true
            release_combat()
            movement.nav_stop()
            trail("quest", "Polestar's guide is complete - questing stopped until the next guide is loaded")
        end
        state.set_note("Quest", "Polestar: guide complete - load the next guide in Polestar")
        return
    end
    IS.guide_done = nil
    if not guide.ready() then
        release_combat()
        trail("quest", "Polestar has no active step")
        state.set_note("Quest", "Polestar: no active step - load a guide in Polestar (or the guide is finished)")
        return
    end
    -- 0.1.10: Polestar's task goals are ticked here, while the bot runs - never from a read (a stopped bot
    -- or Rotation Only reads the guide too)
    if guide.tick_tasks then guide.tick_tasks() end

    if guide.context_key and IS.context ~= guide.context_key() then
        IS.context = guide.context_key()
        TK.hold_next, TK.closing, TK.cur_goal = nil, nil, nil
        TK.wait_at, TK.kill_none, TK.last_said = {}, nil, nil
        TK.use_n, TK.use_location, TK.near_use, TK.use_said = nil, nil, nil, nil
        IS.done_step, IS.dumped_step, IS.flip = nil, nil, nil
        local ok_bs, bs = pcall(require, "quest/bagstart")
        if ok_bs and type(bs.reset) == "function" then bs.reset() end
    end
    npc.settle_hold()                                    -- 1.2.173: walk on once a quest dialog is done
    if TK.tick_bag_starters(player) then return end
    if IS.policy_tick(player) then return end                -- Phase 1 (user 2026-12-12): escorts, group quests, choice steps
    if IS.reagent_farm(player) then return end              -- Phase 2 (I2): a reagent no step goal gives
    if IS.step_watchdog(player) then return end
    probe("q:learn_npc_id")
    guide.learn_npc_id(player)

    probe("q:goal")
    local goal = guide.goal()
    -- 1.68.0: a local hold is not a skip of the guide's current step. Confirm /
    -- manual / unknown and a user skip still pause; every other held goal is
    -- still walked / talked / killed until guide marks it complete.
    if goal and goal.held then
        local kind0 = guide.classify(goal)
        local why = tostring(goal.held)
        local pause = kind0 == "confirm" or kind0 == "manual" or kind0 == "unknown"
            or why:find("skipped", 1, true) ~= nil or why:find("blocked:", 1, true) == 1
        if pause and kind0 == "turnin" and goal.quest_id
            and (npc.quest_ready(goal.quest_id) == true or npc.quest_log_state(goal.quest_id) == "complete") then
            guide.release_goal(goal.index)
            goal.held, pause, TK.notready = nil, false, nil
        end
        if pause then
            movement.nav_stop()
            state.set_note("Quest", "WAITING for Polestar: step " .. tostring(guide.step_num()) .. " - " .. tostring(goal.held))
            -- 1.2.48 A BLOCKED GOAL DOES NOT WAIT FOR EVER (action log 2026-11-18: 312 stale "WAITING for guide ... blocked: no
            -- progress after interaction retries" statuses). After BLOCKED_SKIP_S on the same held goal the step is skipped through
            -- the same request the no-actionable-goal path uses (guide may refuse it at the end of a guide).
            if why:find("blocked:", 1, true) == 1 then
                local bk = tostring(guide.step_num()) .. "|" .. tostring(goal.index)
                local nowb = izi.now()
                if IS.blocked_since == nil or IS.blocked_key ~= bk or nowb < IS.blocked_since then
                    IS.blocked_key, IS.blocked_since = bk, nowb
                end
                -- 0.1.66 (log 2026-12-09 20:40 / 21:23: "buy Soothing Spices - vendor items cannot be read on WoW Forever" waited
                -- 2.5 minutes, twice): a block that cannot clear by waiting skips the step at once
                -- 0.1.86: and a final hold (IS.FINAL_HOLD: a turn-in the bot cannot finish here, an accept whose earlier quest is
                -- not turned in) - 90-120 s of standing still in the 2026-12-11 20:45 log, steps 15 and 17
                local permanent = why:find("cannot be read on WoW Forever", 1, true) ~= nil or IS.final_hold(why)
                if permanent then
                    IS.stuck_skip("goal blocked (" .. why .. ")", true)
                elseif nowb - IS.blocked_since >= 120 then IS.stuck_skip("goal blocked for 2 min (" .. why .. ")") end
            end
            return
        end
    end
    if not goal then
        -- Every goal of the step is done and the addon has not moved on yet.
        -- Standing still is right: inventing work here would fight whatever
        -- it does next.
        commit_pending()
        -- STEP COMPLETE ONLY ON OUR SIDE (2.150.0). Goals the bot marked done
        -- itself (a trainer not found, a talk that timed out) do not move
        -- guide on; standing here waited for ever. After STEP_RETRY the
        -- marks are forgotten and the goals are tried again.
        -- GUIDE (no skip-step API, user 2026-10-17): goals the bot marked done
        -- itself do not move guide on. After STEP_RETRY they are forgotten ONCE
        -- and tried again; if the same step is still incomplete after that,
        -- the bot stops here with the step number (the marks stay, so the
        -- goals are not redone) until guide moves on or the user steps in.
        -- 1.4.0 (rule 10): the step is done - wait for guide to move get_current_step().num
        local now_c = izi.now()
        if guide.has_local_done() then
            -- 1.13.0: goals of this step were skipped as already completed
            -- (IS.done_skip): the guide moves on now, not after STEP_RETRY
            if IS.done_step == guide.step_num() and type(guide.skip_current) == "function"
                and guide.skip_current("every quest of this step is already completed") then
                IS.done_step = nil
                state.set_note("Quest", "Guide: skipped a step of completed quests")
                return
            end
            local num = guide.step_num()
            if g_step_retried == num then
                state.set_note("Quest", string.format(
                    "PAUSED: Polestar step %d is still incomplete after a retry - finish or skip it in Polestar", num))
                if g_step_hold_logged ~= num then
                    g_step_hold_logged = num
                    trail("quest", "step %d: still incomplete after its goals were retried - holding (Polestar has no skip)", num)
                end
                return
            end
            if ES.g_complete_since == 0 then ES.g_complete_since = now_c end
            if (now_c - ES.g_complete_since) >= STEP_RETRY then
                ES.g_complete_since = 0
                g_step_retried = num
                trail("quest", "step %d: Polestar did not move on in %ds - retrying its goals once",
                    num, STEP_RETRY)
                guide.forget_local_done()
                return
            end
        else
            ES.g_complete_since = 0
        end
        state.set_note("Quest", "WAITING for Polestar: step " .. tostring(guide.step_num()) .. " has no actionable goals; advance or review it in Polestar")
        IS.stuck_skip("step has no actionable goals")
        return
    end
    ES.g_complete_since = 0

    -- A rest outranks the guide.
    if healing and type(healing.is_resting) == "function" and healing.is_resting() then
        movement.nav_stop()
        pcall(function() core.input.stop_attack() end)
        return
    end

    probe("q:classify")
    local kind = guide.classify(goal)
    if IS.done_skip(goal, kind) then return end      -- 1.13.0: completed quests
    if not goal.held and IS.idle_guard(player, goal, kind) then return end    -- 0.1.66
    if safe(function() return player:is_in_combat() end) ~= true and IS.tram_trip(player, goal) then return end
    if type(guide.travel_destination) == "function" and type(movement.nav_to) == "function"
        and not (movement.boat_active and movement.boat_active())
        and safe(function() return player:is_in_combat() end) ~= true then
        local destination = guide.travel_destination(goal)
        -- 0.1.31: another continent - fly to the ship's port first (quest/travel TR.port_flight); travel_to has no flights
        -- 0.1.59: a Mage's learned city teleport to that continent first (quest/ps_travel PT.continent_tick)
        if destination and TR.ps_continent(player, goal, kind, goal_label(goal, {}), destination) then return end
        if destination and TR.port_flight(player, goal, kind, goal_label(goal, {}), destination) then return end
        -- 0.1.62 (R4): the trip goes through the one walk entry (movement/nav N.nav_to -> N.trip_to -> travel_to)
        if destination and movement.nav_to(destination, false, "guide") then
            state.set_note("Quest", "Travelling with Axiom Navigation")
            return
        end
    end
    -- GUIDE: an action nobody has defined is never guessed at - pause and
    -- prompt with the raw goal (log + note) until it is defined.
    if kind == "unknown" then
        movement.nav_stop()
        local raw = string.format("action '%s'  quest %s  npc %s (%s)  target %s (%s)", tostring(goal.action),
            tostring(goal.quest_id), tostring(goal.npc_id), tostring(goal.npc), tostring(goal.target_id or goal.item_id),
            tostring(goal.target))
        state.set_note("Quest", string.format("PAUSED: Polestar step %d goal %d - %s is not handled yet. Tell Master Farmer what it does.",
            guide.step_num(), goal.index or 0, raw))
        local k = guide.step_num() .. "|" .. tostring(goal.index) .. "|" .. tostring(goal.action)
        if g_unknown_logged ~= k then
            g_unknown_logged = k
            trail("quest", "UNKNOWN GUIDE ACTION step %d goal %d: %s", guide.step_num(), goal.index or 0, raw)
        end
        return
    end
    probe("q:goal_waypoints")
    local wps = guide.goal_waypoints(goal)
    local label = goal_label(goal, wps)
    -- An accept / turn-in is labelled by its quest (2.63.0): goal_label gave
    -- the quest's objective line, so a turn-in read "Objective Complete" and
    -- an accept "Ice Claw Bear slain: 0/6".
    if kind == "accept" or kind == "turnin" then
        local title = quest_title(goal, kind)
        if title then
            label = (kind == "accept" and "accept " or "turn in ") .. title
        end
    end

    local key = string.format("%d|%d|%s|%s|%s", guide.step_num(), goal.index or 0,
        tostring(goal.quest_id), kind, tostring(goal.action))
    key = (guide.goal_key and guide.goal_key(goal) or key) .. "|" .. tostring(kind)
    if key ~= ES.g_key then
        commit_pending()
        ES.g_key = key
        ES.g_move = 1
        ES.g_scan_until = 0
        ES.g_act_until = 0
        g_kill_until = 0
        g_nosource_since = 0
        g_talk_opened = 0
        g_bad_givers = {}
        g_bad_since = 0
        g_obj.guid, g_obj.uses = nil, 0
        TR.reset_goal()
        g_giver_walk = nil
        g_close_in = false
        g_not_ready = 0
        g_hold_until = 0
        g_bind_asked = false
        g_talk_interact_t = 0
        g_force_path = false
        stall_reset(izi.now())
        -- A step change mid-fight keeps the fight; only an idle target is
        -- dropped.
        if safe(function() return player:is_in_combat() end) ~= true then
            state.reset_target()
        end
        trail("quest", "step %d goal %d: %s [%s] %s (quest %s, %d waypoint%s)",
            guide.step_num(), goal.index or 0, tostring(goal.action), kind, tostring(label),
            tostring(goal.quest_id), #wps, #wps == 1 and "" or "s")
        -- 1.3.1: the whole step once per step (goals, waypoints, continents)
        if IS.dumped_step ~= guide.step_num() and type(guide.dump_step) == "function" then
            IS.dumped_step = guide.step_num()
            for _, line in ipairs(guide.dump_step()) do trail("guide", "%s", line) end
        end
        debug("step %d goal %d: %s %s (quest %s, %d waypoint%s)",
            guide.step_num(), goal.index or 0, tostring(goal.action), tostring(label),
            tostring(goal.quest_id), #wps, #wps == 1 and "" or "s")
    end

    g_label = label

    -- A corpse of ours to loot comes before the next pull (2.25.0). Stop our
    -- own walk once, so loot.tick's walk to the corpse is not swallowed by
    -- navigation's "already moving" answer, then wait for it to finish.
    if loot and loot.has_work(player) then
        if not g_loot_wait then
            g_loot_wait = true
            movement.nav_stop()
        end
        state.set_note("Quest", "Guide: looting before the next pull")
        return
    end
    g_loot_wait = false
    -- 2.319.0: a turn-in the game says is not ready finishes its quest first
    -- 1.4.0 (guide spec rule 2): the first incomplete goal is worked as it is -
    -- no redirect to another goal (IS.finish_first is not used)
    probe("q:act " .. kind)
    ES.g_cur_kind = kind
    TK.cur_goal = goal                       -- 1.29.1: the step's targets for the enemy dismount

    -- 1.34.0: the guide's travel router says to fly (its arrow: "Talk to <npc> / Fly to
    -- <node>") - the flight master, the map, the flight; the goal goes on after landing
    -- Party 0.2.16: Polestar's route - a teleport or hearth leg, the walk to its flight master; a flight path
    -- nearby this character has not learned (quest/ps_travel.lua, from Polestar Questing)
    if TR.ps_travel(player, goal, kind, wps, label) then
        return
    end
    if TR.route_flight(player, goal, kind, label) then
        return
    end
    -- 1.2.52: the guide's route says use the Hearthstone (6948)
    if TR.route_hearth(player, goal, kind, label) then
        return
    end
    -- 1.2.54: the learned bind is the shortcut (the guide's arrow never carries a hearth leg)
    do
        local okbh, BH = pcall(require, "bindhearth")
        if okbh and type(BH) == "table" and BH.consider(player, goal, kind, wps, label) then
            return
        end
    end
    -- A far goal: fly most of the way (2.115.0). A fly / hearth goal's
    -- waypoint is its destination elsewhere by design - no mismatch hold.
    if kind ~= "fly" and kind ~= "hearth" and kind ~= "confirm" and IS.mismatch(player, goal, wps) then
        return
    end
    -- 1.34.3 (user 2026-10-27, Telredor -> Chieftain Mummaki 2367 yd: "never attempted
    -- to use flightmaster"): a goal over FAR_TRAVEL yd away is flown toward - the
    -- nearest flight master, the known node landing closest. the guide's router flight leg
    -- never reaches the API (its arrow stays the 'way' destination). Was "fly" goals
    -- only, which far_travel itself refuses - it never ran.
    if kind ~= "fly" and kind ~= "hearth" and kind ~= "confirm" and kind ~= "fpath"
        and TR.far_travel(player, goal, kind, wps, label) then
        return
    end

    -- PP 0.2.97 / PQ 0.1.106 (user 2026-12-15): Polestar's target button, automatically - once a second the nearest mob an open
    -- kill / collect goal of the step needs, within quest/pstarget.RANGE of the player, gets the skull and is engaged; otherwise
    -- the goal and its waypoints go on below
    do
        local okt, PT = pcall(require, "quest/pstarget")
        if okt and type(PT) == "table" and type(PT.tick) == "function" then
            local okr, hit = pcall(PT.tick, player, { kind = kind, label = label, in_dialog = g_in_dialog, engage = engage })
            if not okr then
                if not PT._err_said then PT._err_said = true pcall(core.log_error, "pstarget.tick: " .. tostring(hit)) end
            elseif hit == true then return end
        end
    end

    -- QUEST TRAINER STEPS (2.149.0): questing follows the step. A guide
    -- ".train" / ".trainer" goal asks trainer.lua for a visit now (the
    -- every-3-levels rule is only for visits the bot decides on itself),
    -- walks to the step's waypoint until the class trainer is in sight, and
    -- is done when the visit finishes - or when guide ticks it off first.
    if IS.goal(player, goal, label) then
        return
    end
    -- 1.3.0: a guide trainer goal is never the class-trainer visit - its NPC
    -- not in sight yet: walk the goal's route toward it
    if IS.is_guide_trainer(goal) then
        if not IS.guide_trainer(player, goal, wps, label) then
            IS.walk_route(player, goal, kind, wps, label)
        end
        return
    end
    if GOAL.prof(player, goal, wps, label) then
        return
    end
    if GOAL.train(player, goal, wps, label) then
        return
    end
    if GOAL.buy(player, goal, wps, label) then
        return
    end

    -- BELOW LEVEL 2 (2.150.0): a ".vendor" step is still followed - guide
    -- ticks it off when the merchant window opens, and skipping it on our
    -- side left the guide on that step for good ("step complete", standing
    -- at the vendor). vendor.tick sells and buys nothing below level 2.

    -- 1.8.0: the client's own actions (quest/goal_actions on Tbc
    -- on Midnight) - one action per tick, dispatched from here
    do
        local vm = guide.version_module()
        if vm and vm.handles(kind) then
            if vm.run(player, goal, kind, { guide = guide, state = state, movement = movement, wps = wps, label = label, walk_to = GOAL.walk_to }) then
                return
            end
        end
    end
    if kind == "accept" or kind == "turnin" or kind == "talk" then
        if GOAL.dialog(player, goal, kind, wps, label) then
            g_in_dialog = true
            return
        end
    elseif kind == "fly" then
        if TR.fly_goal(player, goal, wps, label) then
            g_in_dialog = true
            return
        end
    elseif kind == "fpath" then
        if TR.fpath_goal(player, goal, wps, label) then
            g_in_dialog = true
            return
        end
    elseif kind == "hearth" then
        if IS.hearth_goal(player, goal, label, wps) then
            return
        end
    elseif kind == "confirm" then
        if IS.confirm_goal(player, goal) then
            return
        end
    elseif kind == "wait" then
        if #wps > 0 and goal.action == "complete" then
            if IS.travel_condition(player, goal, wps, label) then return end
        elseif #wps > 0 then
            IS.walk_route(player, goal, kind, wps, label)
            if movement.is_moving() then IS.complete_wait = nil return end
        else
            movement.nav_stop()
        end
        local condition = tostring(goal.action) .. " " .. tostring(goal.target or "")
        if goal.action == "complete" and goal.quest_id then
            local objs = guide.objectives(goal.quest_id) or {}
            local missing = {}
            for i = 1, #objs do
                if not objs[i].finished then missing[#missing + 1] = tostring(objs[i].text or "unfinished objective") end
            end
            condition = "quest " .. tostring(goal.quest_id) .. ": " .. (#missing > 0 and table.concat(missing, "; ") or "awaiting Polestar")
            local key = guide.goal_key(goal) .. "|" .. condition
            if not IS.complete_wait or IS.complete_wait.key ~= key then IS.complete_wait = { key = key, t = izi.now() } end
            if izi.now() - IS.complete_wait.t >= 120 then
                guide.hold_goal(guide.step_num(), goal.index, "blocked: no completion progress for 120 s; " .. condition)
                return
            end
        end
        state.set_note("Quest", "Guide: waiting for " .. condition)
        return
    elseif kind == "manual" then
        -- 1.2.0: guide wants a learn / cast / pet action / unequip, and the
        -- spell / item it needs never reaches the API goal table
        movement.nav_stop()
        state.set_note("Quest", string.format("PAUSED: Polestar step %d wants '%s' %s - the API does not say which spell / item; do it yourself, then the bot carries on",
            guide.step_num(), tostring(goal.action), tostring(goal.target or "")))
        return
    elseif kind == "item" then
        if GOAL.item(player, goal, label) then
            return
        end
    elseif kind == "object" then
        if GOAL.object(player, goal, label) then
            return
        end
    elseif (kind == "kill" or kind == "collect") and TK.side_object(player, goal) then
        return                                           -- 1.2.178: a quest object of this step is at hand
    elseif kind == "kill" then
        if GOAL.kill(player, goal, kind, wps, label) or TK.step_use(player, goal, label) then
            return
        end
    elseif kind == "collect" then
        -- Could be on the ground or a drop: look for the object first.
        if GOAL.object(player, goal, label) or GOAL.kill(player, goal, kind, wps, label)
            or TK.step_use(player, goal, label) then
            return
        end
    elseif kind == "xp" then
        if GOAL.xp(player, goal, wps, label) then
            return
        end
    end

    -- Nothing to act on here yet: walk the goal's route (2.241.0).
    IS.walk_route(player, goal, kind, wps, label)
end

-- ----------------------------------------------------------------------------
-- STATUS
-- ----------------------------------------------------------------------------

--- Was the last tick spent walking toward a waypoint? Read by the watchdog.
function quest.in_travel()
    return g_in_travel == true
end

--- Was the last tick spent on an accept / turn in / talk goal at an NPC?
--- Read by the NPC-stuck watchdog.
--- The kind of the goal being worked ("accept", "turnin", "talk", ...), or
--- nil. trainer.lua asks, so a class trainer's quest dialog is not
--- replaced by its training window (2.125.0).
function quest.current_kind()
    return ES.g_cur_kind
end

function quest.in_npc_interaction()
    return g_in_dialog == true
end

--- Count the current guide goal as done - the watchdog's way out of an NPC
--- the bot has been stuck at.
function quest.skip_current_goal()
    local goal = guide.goal()
    local skipped = false
    if goal and goal.index then
        guide.mark_goal_done(guide.step_num(), goal.index)
        skipped = true
    end
    g_talk_opened = 0
    ES.g_key = nil
    return skipped
end

function quest.is_ready(player)
    return player ~= nil and guide.is_loaded()
end

-- an older test: the step handlers and the goal key
--- 1.2.15: the path-threat check for walks the quest engine does not own (loot walk, vendor trip).
-- 2026-12-06 (log 21:32-21:33, Polestar Questing 0.1.22, Wetlands): a mob path_threat engaged on a VENDOR walk was
-- never fought. path_threat runs only while a walk is under way; the engage stopped the walk, so the next tick
-- vendor.tick walked on, path_threat engaged the same Torn Fin Oracle again - 45 s of engage / stop / walk with one
-- buff cast per round and no attack. The quest walk has fight_back before path_threat; main.lua's vendor branch
-- now calls this first: the pulled target is fought (fight_back) until it dies, is dropped or PULL_KEEP s pass.
IS.PULL_KEEP = 30
function quest.path_pull(player)
    local p = IS.pull
    if not p then return false end
    local u = state.target.unit
    local live = u ~= nil and state.target.kind == "kill" and state.target.guid == p.guid
        and safe(function() return u:is_valid() end) == true
        and safe(function() return u:is_dead() end) ~= true
        and safe(function() return u:is_dead_or_ghost() end) ~= true
    if live and safe(function() return player:is_in_combat() end) == true then p.t = izi.now() end   -- a fight keeps it
    if not live or izi.now() - p.t > IS.PULL_KEEP then
        IS.pull = nil
        return false
    end
    return (IS.pull_fight or fight_back)(player, "clearing the path") == true
end

--- 2026-12-06: the fight of a tick the quest step does not own (main.lua: a repair trip holds the step while
--- the player is attacked). fight_back answers attackers and the fight under way; true when it acted.
function quest.defend(player)
    return (IS.pull_fight or fight_back)(player, "defending") == true
end

function quest.path_threat(player)
    return IS.path_threat(player) == true
end

quest._test = { IS = IS, stalled = stalled, engage = engage, buy_goal = buy_goal,
    dz_hold = function(...) return TK.dz_hold(...) end,
    depth_hint = function(pos) return TK.depth_hint(pos) end,
    drop_old_step_target = function(p) return TK.drop_old_step_target(p) end,
    tram_trip = function(...) return IS.tram_trip(...) end,
    tram_met = function(...) return IS.tram_met(...) end,
    travel_condition = function(...) return IS.travel_condition(...) end, set_key = function(k) ES.g_key = k end,
    find_giver = find_giver,                                    -- 1.5.2
    quest_giver_at = function(...) return TK.quest_giver_at(...) end,   -- 2026-12-05
    no_giver = function(...) return TK.no_giver(...) end,
    NO_GIVER_WAIT = function() return TK.NO_GIVER_WAIT end,
    item_goal = item_goal,                                      -- 1.7.20
    is_focus = function(o) return OX.is_focus(o) end,           -- 1.2.180
    object_skipped = function(g) return g_obj_skip[g] ~= nil end,
    side_object = function(...) return TK.side_object(...) end,  -- 1.2.178
    turnin_not_ready = function(...) return TK.turnin_not_ready(...) end,   -- 1.76.1
    walk_to = walk_to, near = near, dialog_goal = dialog_goal, recover_stall = recover_stall,
    talk_can_finish = TK.talk_can_finish,
    talked = function(u) local g = u and u:get_guid() if g then g_bad_givers[g] = true end end }

-- 2026-12-02 BREATH RECOVERY (movement/swim): while the player surfaces for air the quest engine does
-- not tick. This tells the swim module which step / goal / target is being worked, and when the
-- meter is gone the old approach state is dropped so the NEXT tick re-reads the current guide step,
-- goal and target (a step that changed, or a target that vanished, is simply what that tick sees).
if type(movement.swim_context) == "function" then
    movement.swim_context(function()
        local tgt = state.target
        return { step = ES.g_key, goal = ES.g_cur_kind, guid = type(tgt) == "table" and tgt.guid or nil }
    end)
end
if type(movement.swim_on_resume) == "function" then
    movement.swim_on_resume(function(same)
        g_appr.guid, g_appr.since, g_appr.off, g_appr.released = nil, 0, false, false
        g_force_path = true
        if not same then
            g_obj.uses, g_obj.guid = 0, nil
            pcall(release_combat)
        end
    end)
end

function quest.status_text()
    return guide.describe()
end

--- What the Questing tab shows.
-- audit 2026-10-17: built in the update callback (quest.refresh_snapshot from
-- main.lua, inside the read window); the Questing tab draws the stored copy
local last_snap = { loaded = false, ready = false, step = 0, stickies = 0 }
local last_snap_t = -1

function quest.refresh_snapshot()
    local now = izi.now()
    if last_snap_t >= 0 and now >= last_snap_t and (now - last_snap_t) < 0.25 then return end
    last_snap_t = now
    local ok, snap = pcall(guide.snapshot)
    if ok and type(snap) == "table" then last_snap = snap end
end

function quest.snapshot()
    last_snap.note = state.note or ""
    return last_snap
end

return quest
