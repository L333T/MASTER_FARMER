-- ============================================================================
-- Master Farmer - Polestar Questing
-- Death run — release, path graveyard to corpse, retrieve
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

---@type vec3
local vec3 = require("common/geometry/vector_3")

---@type unit_helper
local unit_helper = require("common/utility/unit_helper")

local gui = require("gui")
local movement = require("movement")
local state = require("state")
local geometry = require("geometry")

local death = {}

local RELEASE_GAP = 3.0
-- CLOSE ENOUGH TO REVIVE (2.256.0). The walk stopped 32 yd from the "safe
-- spot" - up to ~14 yd beside the corpse when mobs stand on it - so the ghost
-- could stand ~46 yd from the corpse, out of reach, on "Retrieving corpse"
-- for good. The distance is now to the CORPSE; the ghost walks to within
-- RETRIEVE_STEPS[1] yd, and every RETRIEVE_TRIES refused revives it walks
-- closer (10 yd, then onto the corpse).
-- 1.7.32 (user: "stop as soon as the player is within range of the corpse
-- and resurrect"): the game revives from about 39 yd; the run now stops at
-- RETRIEVE_STEPS[1] = 35 yd (flat - the corpse z is approximate), or at once
-- when the game says the corpse is in range (CORPSE_IN_RANGE, events.lua).
local RETRIEVE_RANGE = 35.0
local RETRIEVE_STEPS = { 35.0, 20.0, 10.0, 4.0 }
local RETRIEVE_TRIES = 3
local HOSTILE_RANGE = 8.0
local SAFE_OFFSET = 10.0
local LEVEL_GAP = 6          -- mobs this far below the player are not a threat
local RETRIEVE_GAP = 1.5
-- 1.34.1 (user: "after running to character, when in range to resurrect
-- wait 3 seconds before resurrecting"): the ghost stands RES_SETTLE s in
-- range before the first revive (state.dead.in_range_at, reset on leaving).
local RES_SETTLE = 3.0

-- audit M4 (2026-11-28). SELF-RESURRECT: a Soulstone or a Shaman's Reincarnation is
-- offered on the death prompt. core.input.use_soulstone() (live stub, core 2.134+) takes
-- the first option the client marks usable and answers false when there is none. It is
-- tried out of combat (or after WAIT_COMBAT s), TRIES times GAP s apart, before the spirit
-- is released; an accepted one gets SETTLE s to bring the player up.
local SELF = { WAIT_COMBAT = 10.0, TRIES = 2, GAP = 1.5, SETTLE = 5.0 }
-- SPIRIT HEALER: the corpse cannot be reached - AFTER_TRIES refused revives, or no
-- PROGRESS_YD gained on the corpse for STUCK_S (longstuck.lua logs a dead player out at
-- 300 s) - the ghost walks to the spirit healer in sight (npc flag 0x4000, get_npc_flags),
-- talks to it and accepts its CONFIRM_XP_LOSS prompt (core.input.accept_xp_loss).
local SPIRIT = { AFTER_TRIES = 12, STUCK_S = 180, PROGRESS_YD = 3, FLAG = 0x4000, SCAN_YD = 250,
    NEAR = 4.5, TALK_GAP = 2.0, TALK_MAX = 8, ACCEPT_GAP = 1.0,
    -- 2026-12-05 review: a picked option whose accept answers true / nil without a resurrect is held at most PICK_HOLD s,
    -- then cleared and counted as a talk toward TALK_MAX (it used to say "Resurrecting at the spirit healer" forever)
    PICK_HOLD = 10,
    -- the healer's gossip option (gossip.lua spec): by gossip type / icon first, then by its wording
    OPTION = { icon = "HEALER", type = "healer", words = { "return me to life", "resurrect", "return to life" } } }

local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    return nil
end
--- safe(), without the closure: the same "first result, or nil on error", but
--- using pcall's own argument passing.
---
---     safe(function() return u:is_valid() end)   ->   call(u.is_valid, u)
---
--- Identical behaviour, no allocation. Used for the calls inside loops over
--- the visible object list, where the closure form allocated one per object
--- per predicate.
---
--- THE RECEIVER MUST BE NON-NIL: the index u.is_valid happens OUTSIDE the
--- pcall, so a nil receiver throws here where the closure form swallowed it.
--- Every call site keeps its `if u and ...` guard for that reason. A receiver
--- that exists but lacks the method is still fine - pcall catches calling a
--- nil value.
--- Is this value something call() may index?
---
--- call() does the index OUTSIDE the pcall, so a receiver that is not a table
--- or userdata throws before pcall can catch it. The closure form tolerated
--- any junk in a list - a boolean, a number, a leftover - and this keeps that
--- tolerance rather than narrowing it to "not nil".
local function indexable(v)
    local t = type(v)
    return t == "table" or t == "userdata"
end

local function call(fn, a, b)
    local ok, result = pcall(fn, a, b)
    if ok then
        return result
    end
    return nil
end


local function pause_path()
    local ok, path_runner = pcall(require, "path_runner")
    if ok and path_runner and type(path_runner.pause) == "function" then
        path_runner.pause()
    end
end

local function resume_path()
    local ok, path_runner = pcall(require, "path_runner")
    if ok and path_runner and type(path_runner.resume) == "function" then
        path_runner.resume()
    end
end

local function as_vec3(pos)
    -- 2.305.0: a vec3 may be userdata, not a table - read the fields guarded
    local tp = type(pos)
    if tp ~= "table" and tp ~= "userdata" then
        return nil
    end
    local okf, x, y, z = pcall(function() return pos.x, pos.y, pos.z end)
    if not okf then return nil end
    if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then
        return nil
    end
    if x == 0 and y == 0 and z == 0 then
        return nil
    end
    -- NaN or infinity (2.201.0): the corpse position read "inf" right after
    -- the release on WoW Forever, and the corpse run (AXIOM Navigation) was
    -- sent toward it.
    if x ~= x or y ~= y or z ~= z
        or math.abs(x) > 1e7 or math.abs(y) > 1e7 or math.abs(z) > 1e7 then
        return nil
    end
    return vec3.new(x, y, z)
end

-- CORPSE POSITION (2.304.0): core.game_ui.get_corpse_position() -> vec3.
-- (0, 0, z) is "no corpse" - the API's own test is x == 0 and y == 0.
-- Since the 2026-10-10 core update it reads the world map's corpse marker
-- where the direct read fails (WoW Forever used to answer inf): x, y are
-- right, z is the ground below the corpse or - terrain not loaded yet - our
-- own height. So distances to the corpse are measured flat (dist_corpse)
-- and the position is read again every tick, z settling on the way in.
-- 2.305.0: the raw answer, logged every RAW_LOG s while the corpse is not
-- known - the 13:42 daaa22 ghost waited "for corpse position" with no clue
-- what the call returned.
local RAW_LOG = 10
local raw_logged = -1e9

-- 2.305.0: WHERE THE BODY FELL survives a reload (saved with the settings).
-- A ghost after a reload had no died-at position: nothing to run to.
local saved_died = nil
do
    local ok_s, settings = pcall(require, "settings")
    if ok_s and type(settings) == "table" and type(settings.register) == "function" then
        settings.register("died_at", function()
            local d = saved_died
            return d and string.format("%.1f:%.1f:%.1f", d.x, d.y, d.z) or nil
        end, function(v)
            if type(v) ~= "string" then return end
            local x, y, z = v:match("([%-%d%.]+):([%-%d%.]+):([%-%d%.]+)")
            if x then saved_died = { x = tonumber(x), y = tonumber(y), z = tonumber(z) } end
        end)
    end
end
local function save_died(p)
    saved_died = p and { x = p.x, y = p.y, z = p.z } or nil
    local ok_s, settings = pcall(require, "settings")
    if ok_s and type(settings) == "table" and type(settings.mark_dirty) == "function" then
        pcall(settings.mark_dirty)
    end
end

local function corpse_position()
    local raw = safe(function()
        return core.game_ui.get_corpse_position()
    end)
    local okz, zero = pcall(function() return raw.x == 0 and raw.y == 0 end)
    local got = raw
    if okz and zero then
        got = nil                          -- no corpse (the API's zero vector)
    end
    local vec = as_vec3(got)
    if vec then
        state.dead.corpse = vec
        return vec
    end
    local now = izi.now()
    if now - raw_logged >= RAW_LOG then
        raw_logged = now
        local okr, rx, ry, rz = pcall(function() return raw.x, raw.y, raw.z end)
        local el_ok, el = pcall(require, "errorlog")
        if el_ok and type(el) == "table" and type(el.trail) == "function" then
            pcall(el.trail, "death", "get_corpse_position: %s (%s, %s, %s) - %s", type(raw),
                tostring(okr and rx), tostring(okr and ry), tostring(okr and rz),
                (state.dead.corpse or state.dead.died_pos or saved_died) and "using the last known / died-at position"
                    or "no fallback position")
        end
    end
    -- The client gave nothing usable (inf, 0,0,0): the last known corpse,
    -- else where the character died (2.201.0) - the body stays where it fell.
    local fb = as_vec3(state.dead.corpse) or as_vec3(state.dead.died_pos) or as_vec3(saved_died)
    -- 1.7.31 (log 2026-10-18 20:25:44: no path to the died-at (-949, 2140, 20)
    -- after get_corpse_position answered (0, 0, 0)): the height movement/nav
    -- found a path at there (its no-path height search) replaces the guess
    if fb and type(movement.reach_z) == "function" then
        local zf = safe(function() return movement.reach_z(fb) end)
        if type(zf) == "number" and zf == zf and math.abs(zf - fb.z) > 1 then
            fb = vec3.new(fb.x, fb.y, zf)
        end
    end
    return fb
end

local function dist_to(pos)
    local here = state.cached_pos
    if not here or not pos then
        return nil
    end
    -- vec3:dist_to, not sqrt of the squares by hand.
    local d = geometry.distance(here, pos)
    if type(d) == "number" then
        return d
    end
    -- A position the vector helper could not read. Say "far" rather than
    -- "here": a corpse run must not think it has arrived because a
    -- coordinate was missing.
    return math.huge
end

--- Is anything near `pos` that would actually threaten a resurrection?
---
--- `player_level` is optional. When supplied, mobs more than LEVEL_GAP levels
--- below the player are ignored: a grey mob next to the corpse is not a threat,
--- and treating it as one forces a pointless relocation every single death in
--- a low-level zone.
local function hostiles_near(pos, yards, player_level)
    if not pos then
        return false
    end
    local list = safe(function()
        return unit_helper:get_enemy_list_around(pos, yards, true, false, false, false)
    end)
    if type(list) ~= "table" then
        return false
    end
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true then
            if call(u.is_dead_or_ghost, u) ~= true then
                if call(u.is_player, u) ~= true then
                    if call(u.is_dummy, u) ~= true then
                        local ignore = false
                        if type(player_level) == "number" then
                            local lvl = call(u.get_level, u)
                            if type(lvl) == "number" and (player_level - lvl) > LEVEL_GAP then
                                ignore = true
                            end
                        end
                        if not ignore then
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

--- Snap a candidate onto the ground. Offsetting x/y while keeping the corpse's
--- z puts the point inside terrain on any slope, which then fails to path to.
local function snapped(x, y, hint_z)
    local z = hint_z
    if type(movement.ground_z) == "function" then
        local got = safe(function() return movement.ground_z(x, y, hint_z) end)
        if type(got) == "number" and got == got then
            z = got
        end
    end
    return vec3.new(x, y, z)
end

-- 0.1.51 (log 2026-12-08: revived 34 yd from the body inside Crossroads, killed again by its guards, twice): a body
-- inside an enemy / hostile town (avoidance.inside_town) is retrieved from TOWN_REVIVE_YD yd on its side AWAY from the
-- town's middle; the ghost walks there (the game's "in range" does not stop it sooner) and revives within TOWN_SPOT_YD.
local TOWN_REVIVE_YD, TOWN_SPOT_YD = 32.0, 6.0
local function town_revive_spot(corpse)
    if not corpse or type(corpse.x) ~= "number" then return nil end
    local okA, A = pcall(require, "avoidance")
    if not okA or type(A) ~= "table" or type(A.inside_town) ~= "function" then return nil end
    local ok, town = pcall(A.inside_town, corpse.x, corpse.y)
    if not ok or type(town) ~= "table" then return nil end
    local dx, dy = corpse.x - town.x, corpse.y - town.y
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 1 then dx, dy, len = 1, 0, 1 end
    local spot = snapped(corpse.x + dx / len * TOWN_REVIVE_YD, corpse.y + dy / len * TOWN_REVIVE_YD, corpse.z)
    return spot, town
end
death._town_revive_spot = town_revive_spot

-- 0.1.66 CAMP REVIVE SPOT (log 2026-12-09 20:39-20:44: three deaths in a row in a Blackrock camp - each time the ghost stopped
-- at the game's 34 yd "in range" on the camp side, came back at 50 % among 5-6 mobs and died again). Live hostiles within
-- CAMP_YD of the body: the revive spot is CAMP_REVIVE_YD from the body on the side AWAY from them (the side with the most
-- room of 8 headings), and the ghost walks there before reviving, as for an enemy town (TOWN_SPOT_YD).
local CAMP_YD, CAMP_REVIVE_YD, CAMP_CLEAR_YD = 30.0, 30.0, 18.0
-- Polestar Party 0.2.49 / logs 2026-12-11 05:34 and 05:43 (both ghosts) and 2026-12-10 10:43: the camp spot could not be reached
-- (the body lay in water) and the ghost walked at it, 30 yd from the body, until "no progress on the corpse for 180 s", found no
-- spirit healer and logged out at 5 minutes. A camp spot the ghost has not closed in on by CAMP_GAIN yd for CAMP_STALL_S s is
-- dropped for that body: the ordinary corpse run (and its revive in range) takes over.
local CAMP_STALL_S, CAMP_GAIN = 20, 2
local function hostile_points(pos, yards, player_level)
    local out = {}
    if not pos then return out end
    local list = safe(function() return unit_helper:get_enemy_list_around(pos, yards, true, false, false, false) end)
    for i = 1, (type(list) == "table" and #list or 0) do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true and call(u.is_dead_or_ghost, u) ~= true
            and call(u.is_player, u) ~= true and call(u.is_dummy, u) ~= true then
            local lvl = call(u.get_level, u)
            if not (type(player_level) == "number" and type(lvl) == "number" and (player_level - lvl) > LEVEL_GAP) then
                local p = call(u.get_position, u)
                if type(p) == "table" and type(p.x) == "number" then out[#out + 1] = { x = p.x, y = p.y } end
            end
        end
    end
    return out
end

--- Pure: the heading (radians) from `corpse` with the most room to the nearest of `pts`, CAMP_REVIVE_YD out; nil when no
--- point is within CAMP_YD. Returns angle, room (yd to the nearest hostile from that spot).
function death.camp_heading(corpse, pts)
    local cx, cy, n = 0, 0, 0
    for i = 1, #pts do
        local d = math.sqrt((pts[i].x - corpse.x) ^ 2 + (pts[i].y - corpse.y) ^ 2)
        if d <= CAMP_YD then cx, cy, n = cx + pts[i].x, cy + pts[i].y, n + 1 end
    end
    if n == 0 then return nil end
    local away = math.atan2(corpse.y - cy / n, corpse.x - cx / n)
    local best, best_room
    for k = 0, 7 do
        local step = math.floor((k + 1) / 2) * ((k % 2 == 1) and 1 or -1)
        local a = away + step * (math.pi / 4)
        local sx, sy = corpse.x + math.cos(a) * CAMP_REVIVE_YD, corpse.y + math.sin(a) * CAMP_REVIVE_YD
        local room = math.huge
        for i = 1, #pts do room = math.min(room, math.sqrt((pts[i].x - sx) ^ 2 + (pts[i].y - sy) ^ 2)) end
        if room >= CAMP_CLEAR_YD then return a, room end            -- the first clear heading, nearest to "away"
        if not best_room or room > best_room then best, best_room = a, room end
    end
    return best, best_room
end

local camp_cache = { key = nil, t = -1e9, spot = false }
local function camp_revive_spot(corpse, player_level)
    if not corpse or type(corpse.x) ~= "number" then return nil end
    local key = string.format("%.0f:%.0f", corpse.x, corpse.y)
    local now = izi.now()
    if camp_cache.key == key and now - camp_cache.t < 5 then return camp_cache.spot or nil end
    camp_cache.key, camp_cache.t, camp_cache.spot = key, now, false
    local a = death.camp_heading(corpse, hostile_points(corpse, CAMP_YD + CAMP_REVIVE_YD, player_level))
    if a then
        camp_cache.spot = snapped(corpse.x + math.cos(a) * CAMP_REVIVE_YD, corpse.y + math.sin(a) * CAMP_REVIVE_YD, corpse.z)
    end
    return camp_cache.spot or nil
end

local function safe_retrieve_pos(corpse, player_level)
    if not corpse then
        return nil
    end
    if not hostiles_near(corpse, HOSTILE_RANGE, player_level) then
        return corpse
    end
    local offsets = {
        { SAFE_OFFSET, SAFE_OFFSET },
        { -SAFE_OFFSET, SAFE_OFFSET },
        { -SAFE_OFFSET, -SAFE_OFFSET },
        { SAFE_OFFSET, -SAFE_OFFSET },
    }
    for i = 1, #offsets do
        local candidate = snapped(corpse.x + offsets[i][1], corpse.y + offsets[i][2], corpse.z)
        if not hostiles_near(candidate, HOSTILE_RANGE, player_level) then
            return candidate
        end
    end
    return corpse
end

local function dtrail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then
        pcall(el.trail, "death", fmt, ...)
    end
end

local function dist2d(a, b)
    if not a or not b or type(a.x) ~= "number" or type(b.x) ~= "number" then return nil end
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
end

local function run_to(dest)
    if not dest then return end
    -- Ghost travel goes through movement.nav_to (AXIOM Navigation) and keeps its retry pacing.
    movement.nav_to(dest, false, "corpse")
end

function death.is_down(player)
    if not player then
        return false
    end
    if safe(function() return player:is_dead_or_ghost() end) == true then
        return true
    end
    if safe(function() return player:is_dead() end) == true then
        return true
    end
    if safe(function() return player:is_ghost() end) == true then
        return true
    end
    return false
end

--- Blacklist whatever we were fighting when we died.
---
--- The reference bot does this so the target selector stops handing back the
--- exact mob that just killed us - otherwise the bot corpse-runs, res-es, walks
--- straight back into the same pull and dies again in a loop. state already has
--- the mechanism; movement/combat.lua uses it for unreachable mobs.
local function blacklist_killer()
    if type(state.mark_unreachable) ~= "function" then
        return
    end
    local unit = safe(function() return movement.combat_unit() end)
    if not unit then
        return
    end
    local guid = safe(function() return unit:get_guid() end)
    if guid == nil then
        return
    end
    state.mark_unreachable(guid)
    require("actlog").console("[Master Farmer - Polestar Questing] Blacklisted the mob that killed us: " .. tostring(guid))
end

local function begin_death()
    if state.dead.waiting then
        return
    end
    -- 2.247.0: the killer, read before blacklist_killer / reset_target
    local killer = safe(function() return movement.combat_unit() end)
    blacklist_killer()
    state.dead.waiting = true
    state.dead.corpse = nil
    -- Where the body fell (2.201.0), recorded before the release: the corpse
    -- position fallback when get_corpse_position answers inf. Not as a ghost
    -- (a reload mid corpse run): the ghost stands at the graveyard.
    state.dead.died_pos = nil
    local me = safe(function() return izi.me() end)
    if me and safe(function() return me:is_ghost() end) ~= true then
        local p = safe(function() return me:get_position() end)
        if as_vec3(p) then
            state.dead.died_pos = { x = p.x, y = p.y, z = p.z }
            save_died(state.dead.died_pos)          -- 2.305.0: kept across a reload
        end
    end
    -- DEATH ZONES (2.247.0): 3 deaths to the same enemy in one area -> that
    -- area is avoided for 10+ minutes (deathzones.lua). Only a real death
    -- spot: a ghost after a reload stands at the graveyard.
    if state.dead.died_pos then
        local ok_dz, dz = pcall(require, "deathzones")
        if ok_dz and type(dz) == "table" and type(dz.record_death) == "function" then
            pcall(dz.record_death, killer, state.dead.died_pos)
        end
        -- 0.1.88: deaths per guide step (stepdeaths.lua) - a step that keeps killing the player is skipped
        pcall(function() require("stepdeaths").note_death(izi.now()) end)
    end
    state.dead.retrieve_at = 0
    state.dead.retrieve_tries = 0
    state.dead.self = { since = izi.now(), tries = 0, t = -1e9, accepted_at = nil, done = false }   -- audit M4
    state.dead.spirit = nil
    state.dead.progress = nil
    state.dead.in_range_at = nil
    state.dead.step_logged = nil
    pcall(function() require("managems").reset() end)   -- audit N8: no "conjure" pause survives death
    state.grind.step = 1
    state.reset_target()
    if type(movement.set_resting) == "function" then
        movement.set_resting(false)
    end
    pause_path()
    movement.nav_stop()
end

local function end_death()
    if not state.dead.waiting then
        return
    end
    state.dead.waiting = false
    state.dead.corpse = nil
    state.dead.died_pos = nil
    save_died(nil)                                  -- 2.305.0: alive again
    resume_path()
    -- 1.27.0 (user: "after the player dies and resurrects, eat / drink until health
    -- and mana are 100 % before resuming Zygor questing"): resting.lua holds the
    -- cascade (quest included) until both are full; a fight comes first
    local ok_r, rest = pcall(require, "resting")
    if ok_r and type(rest) == "table" and type(rest.request_full) == "function" then
        pcall(rest.request_full, "resurrected")
    end
    dtrail("alive again - resting to full health and mana before questing")
    pcall(function() require("stepdeaths").after_revive() end)      -- 0.1.88
end

--- audit M4: true while a soulstone / Reincarnation is being tried (hold the release).
local function try_self_res(player, now)
    local s = state.dead.self
    if not s or s.done then return false end
    if s.accepted_at then
        if now - s.accepted_at < SELF.SETTLE then
            state.set_note("Death", "Self-resurrecting")
            return true
        end
        s.done = true                                    -- accepted, still dead: release
        dtrail("self-resurrect accepted but still dead after %.0f s - releasing", SELF.SETTLE)
        return false
    end
    local fighting = safe(function() return player:is_in_combat() end) == true
    if fighting and now - s.since < SELF.WAIT_COMBAT then
        state.set_note("Death", "Waiting for combat to end before self-resurrect")
        return true
    end
    if s.tries >= SELF.TRIES then s.done = true return false end
    if now - s.t < SELF.GAP then return true end
    s.t, s.tries = now, s.tries + 1
    local ok, accepted = pcall(function() return core.input.use_soulstone() end)
    if ok and accepted == true then
        s.accepted_at = now
        dtrail("soulstone / Reincarnation accepted")
        return true
    end
    if s.tries >= SELF.TRIES then s.done = true return false end
    return true
end

--- The spirit healer in sight nearest to the ghost: unit, position, distance - or nil.
local function find_spirit_healer(player)
    local okt, targeting = pcall(require, "targeting")
    if not okt or type(targeting) ~= "table" or type(targeting.visible_objects) ~= "function" then return nil end
    local list = safe(function() return targeting.visible_objects() end)
    local here = safe(function() return player:get_position() end)
    if type(list) ~= "table" or not as_vec3(here) then return nil end
    local best, best_pos, best_d = nil, nil, nil
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true and safe(function() return u:is_unit() end) == true then
            local f = safe(function() return u:get_npc_flags() end)
            if type(f) == "number" and f > 0 and math.floor(f / SPIRIT.FLAG) % 2 == 1 then
                local p = safe(function() return u:get_position() end)
                local d = as_vec3(p) and dist2d(here, p) or nil
                if d and d <= SPIRIT.SCAN_YD and (not best_d or d < best_d) then best, best_pos, best_d = u, p, d end
            end
        end
    end
    return best, best_pos, best_d
end

-- 0.1.93 / Party 0.2.75 (Phase 4, D9 / I17 - Polestar QoL/Death.lua): the run time to the corpse is yd / RUN_YPS; at a
-- spirit healer it is yd / RUN_YPS plus Resurrection Sickness (none up to level SICK_LEVEL, else SICK_S s). The healer is
-- taken when it is HYSTERESIS s faster - below level 11 that is any corpse a little farther than the healer. The healers
-- are Polestar's (world.lua, QoL/Data.lua spiritHealers), so one out of sight is walked to as well.
SPIRIT.RUN_YPS, SPIRIT.SICK_LEVEL, SPIRIT.SICK_S, SPIRIT.HYSTERESIS, SPIRIT.KNOWN_MAX = 7, 10, 600, 5, 1500
function SPIRIT.known(player)
    local okw, W = pcall(require, "world")
    local here = safe(function() return player:get_position() end)
    if not okw or type(W) ~= "table" or not as_vec3(here) then return nil end
    local c = W.continent()
    local h, d = W.nearest_healer(c, here.x, here.y)
    if not h or d > SPIRIT.KNOWN_MAX then return nil end
    return { x = h.x, y = h.y, z = here.z }, d
end
function SPIRIT.times(level, d_corpse, d_healer)
    local sick = (type(level) == "number" and level <= SPIRIT.SICK_LEVEL) and 0 or SPIRIT.SICK_S
    return d_corpse / SPIRIT.RUN_YPS, d_healer / SPIRIT.RUN_YPS + sick
end
--- A reason to take the spirit healer because it is faster, or nil.
function SPIRIT.faster(player, level, d_corpse)
    if type(d_corpse) ~= "number" then return nil end
    local _, dh = SPIRIT.known(player)
    if not dh then return nil end
    local tc, th = SPIRIT.times(level, d_corpse, dh)
    if th + SPIRIT.HYSTERESIS < tc then
        return string.format("the spirit healer is faster: %.0f s against %.0f s to the corpse", th, tc)
    end
    return nil
end

--- Should the ghost give up on the corpse? d = distance to the corpse (or nil).
local function corpse_unreachable(now, d)
    if (state.dead.retrieve_tries or 0) >= SPIRIT.AFTER_TRIES then return "revive refused " .. SPIRIT.AFTER_TRIES .. " times" end
    local pr = state.dead.progress
    if type(d) ~= "number" then return nil end
    if not pr or d < pr.best - SPIRIT.PROGRESS_YD then
        state.dead.progress = { best = d, t = now }
        return nil
    end
    if now - pr.t >= SPIRIT.STUCK_S then return string.format("no progress on the corpse for %.0f s", SPIRIT.STUCK_S) end
    return nil
end

--- The spirit-healer run. True while it acts this tick; false = go on with the corpse run.
local function spirit_healer(player, now, why)
    local sp = state.dead.spirit
    if not sp then
        sp = { why = why, talks = 0, talk_t = -1e9, accept_t = -1e9 }
        state.dead.spirit = sp
        dtrail("corpse not reachable (%s) - going to the spirit healer", tostring(why))
    end
    if sp.gave_up then return false end
    -- the visible-object scan at most once a second
    if now - (sp.scan_t or -1e9) >= 1.0 then
        sp.scan_t = now
        sp.unit = find_spirit_healer(player)
    end
    local unit = sp.unit
    if unit and safe(function() return unit:is_valid() end) ~= true then unit, sp.unit = nil, nil end
    local pos = unit and safe(function() return unit:get_position() end) or nil
    local here = safe(function() return player:get_position() end)
    local d = (as_vec3(pos) and as_vec3(here)) and dist2d(here, pos) or nil
    if not unit or not d then
        local known, kd = SPIRIT.known(player)
        if known and kd > SPIRIT.NEAR then
            if not sp.known_said then
                sp.known_said = true
                dtrail("no spirit healer in sight - walking to the nearest known one, %.0f yd", kd)
            end
            run_to(known)
            state.set_note("Death", string.format("Spirit healer  %.0f yd", kd))
            return true
        end
        if not sp.none_logged then
            sp.none_logged = true
            dtrail("no spirit healer in sight - carrying on with the corpse run")
        end
        return false
    end
    local ev = package.loaded["events"]
    local flags = type(ev) == "table" and type(ev.navflags) == "table" and ev.navflags or nil
    if d > SPIRIT.NEAR then
        run_to({ x = pos.x, y = pos.y, z = pos.z })
        state.set_note("Death", string.format("Spirit healer  %.0f yd", d))
        return true
    end
    movement.nav_stop()
    -- 2026-12-05 (log: "no resurrect prompt after 8 tries", 5x a session): talking to the healer opens its GOSSIP frame;
    -- the CONFIRM_XP_LOSS prompt only comes once its "Return me to life" option is chosen (gossip type "healer", izi icon
    -- HEALER). The option is picked, then the accept is sent (core.input.accept_xp_loss answers false + a reason while no
    -- spirit healer interaction is open, so a send before the prompt does nothing).
    local okg, gsp = pcall(require, "gossip")
    gsp = okg and type(gsp) == "table" and gsp or nil
    local gossip_open = gsp and type(gsp.is_open) == "function" and gsp.is_open() == true
    if gossip_open and not sp.picked and type(gsp.select) == "function" then
        local sent, label = gsp.select(SPIRIT.OPTION)
        if not sent then
            -- a healer's dialog has one option: taken whatever its type / icon / wording say on this client
            local opts = safe(function() return core.quests.get_gossip_options() end)
            local only = type(opts) == "table" and #opts == 1 and opts[1] or nil
            if only then
                local okid, oid = pcall(function() return only.gossip_option_id end)
                if not okid or type(oid) ~= "number" or oid == 0 then oid = 1 end
                sent = pcall(function() core.quests.select_gossip_option(oid) end)
                label = sent and (safe(function() return only.name end) or "its only option") or label
            end
        end
        if sent then
            sp.picked, sp.accept_t = now, now - SPIRIT.ACCEPT_GAP + 0.5
            dtrail("spirit healer: chose '%s' in its dialog", tostring(label))
        elseif not sp.no_option_said then
            sp.no_option_said = true
            dtrail("spirit healer: its dialog has no 'return me to life' option")
        end
    end
    if sp.picked and now - sp.picked >= SPIRIT.PICK_HOLD then
        sp.picked = nil
        sp.talks = sp.talks + 1
        if flags then flags.xp_loss = false end
        if not sp.hold_said then
            sp.hold_said = true
            dtrail("spirit healer: still dead %.0f s after the option - talking again", SPIRIT.PICK_HOLD)
        end
    end
    if (flags and flags.xp_loss == true) or sp.picked then
        if now - sp.accept_t >= SPIRIT.ACCEPT_GAP then
            sp.accept_t = now
            if flags then flags.xp_loss = false end
            local okc, accepted, why = pcall(function() return core.input.accept_xp_loss() end)
            if okc and accepted ~= false then
                if not sp.accepted_said then
                    sp.accepted_said = true
                    dtrail("spirit healer: resurrect accepted")
                end
            else
                sp.accepts = (sp.accepts or 0) + 1
                if sp.accepts == 1 or sp.accepts == SPIRIT.TALK_MAX then
                    dtrail("spirit healer: resurrect not accepted (%s)", tostring(okc and why or accepted))
                end
                -- the prompt never came after the option: talk again (the TALK_MAX budget below still ends it)
                if sp.accepts % 3 == 0 then sp.picked = nil end
            end
        end
        if sp.picked or (flags and flags.xp_loss == true) then
            state.set_note("Death", "Resurrecting at the spirit healer")
            return true
        end
    end
    if now - sp.talk_t >= SPIRIT.TALK_GAP then
        if sp.talks >= SPIRIT.TALK_MAX then
            sp.gave_up = true
            -- the healer's dialog is closed: left open, the NPC watchdog read the corpse run as "stuck at an NPC"
            if gsp and type(gsp.close) == "function" then pcall(gsp.close) end
            dtrail("spirit healer: no resurrect prompt after %d tries - carrying on with the corpse run", SPIRIT.TALK_MAX)
            return false
        end
        sp.talk_t, sp.talks = now, sp.talks + 1
        pcall(function() core.input.set_target(unit) end)
        pcall(function() core.input.interact_with_object(unit) end)
    end
    state.set_note("Death", "Talking to the spirit healer")
    return true
end

function death.tick(player)
    if not gui.is_started() then
        return false
    end
    if not death.is_down(player) then
        end_death()
        return false
    end

    begin_death()

    local now = izi.now()
    -- 1.27.0 (user: "always accept resurrection"): another player's resurrect is
    -- accepted at once (RESURRECT_REQUEST, events.lua; core.input.answer_resurrect)
    local evr = package.loaded["events"]
    if type(evr) == "table" and type(evr.navflags) == "table" and evr.navflags.res_request == true then
        evr.navflags.res_request = false
        pcall(function() core.input.answer_resurrect(true) end)
        dtrail("a resurrect was offered - accepted")
    end
    local is_ghost = safe(function() return player:is_ghost() end) == true
    if not is_ghost then
        if try_self_res(player, now) then return true end    -- audit M4: soulstone / Reincarnation first
        if (now - (state.dead.released_at or 0)) >= RELEASE_GAP then
            state.dead.released_at = now
            pcall(function()
                core.input.release_spirit()
            end)
            -- audit F6/F7: record the corpse run next to the guide's corpse
            -- arrow it ignores. This module never reads the guide: the body
            -- comes from core.game_ui.get_corpse_position. Logging only.
            do
                local dg = package.loaded["quest/diag"]
                if type(dg) == "table" and type(dg.corpse_run) == "function" then
                    pcall(dg.corpse_run, "spirit released")
                end
            end
        end
        state.set_note("Death", "Releasing spirit")
        return true
    end

    -- 0.1.66 (log 2026-12-09 19:57: get_corpse_position (0, 0, 0) 0.1 s after the release, the died-at fallback was under the
    -- ghost - "in range of the corpse at 0 yd - resurrecting in 3s" while the graveyard teleport was still to come): the first
    -- 2 s after our own release are the teleport, not the corpse run
    if (now - (state.dead.released_at or -1e9)) < 2.0 then
        state.set_note("Death", "Releasing spirit")
        return true
    end
    local corpse = corpse_position()
    if not corpse then
        state.set_note("Death", "Waiting for corpse position")
        return true
    end

    local my_level = safe(function() return player:get_level() end)
    -- 2.306.0 (audit PERF-1): the safe-revive-spot search scans enemies up
    -- to 5 times; measured 0.72 ms/frame for a ghost 273 yd out. Only within
    -- SAFE_SEARCH yd of the corpse - before that the corpse is the goal.
    local d0 = dist2d(state.cached_pos, corpse)
    local town_spot, town = town_revive_spot(corpse)
    -- 0.1.66: no town - mobs at the body: the camp revive spot (only within 90 yd: the scan costs, and far mobs move)
    local camp_spot = nil
    if not town_spot and d0 and d0 <= 90 and state.dead.camp_skip ~= corpse.x then
        camp_spot = camp_revive_spot(corpse, my_level)
        if camp_spot then
            town_spot = camp_spot
            if state.dead.camp_logged ~= corpse.x then
                state.dead.camp_logged = corpse.x
                dtrail("hostiles at the body - reviving %.0f yd out from it on the side away from them", CAMP_REVIVE_YD)
            end
        end
    end
    local dest = town_spot or ((d0 == nil or d0 <= 60) and safe_retrieve_pos(corpse, my_level) or corpse)
    -- 0.1.68 (B4, logs 2026-12-10 05:21 / 17:21 "attempt to index ... a nil value" right after the camp line): a CAMP
    -- spot sets town_spot with no town, and this line read town.kind - only a town spot is logged here
    if town_spot and town and state.dead.town_logged ~= corpse.x then
        state.dead.town_logged = corpse.x
        dtrail("the body lies inside %s %s - reviving %.0f yd out from it, away from the town", tostring(town.kind),
            tostring(town.label), TOWN_REVIVE_YD)
    end
    -- 2.304.0: flat - the corpse z is approximate until the area is loaded
    local d = d0 or dist_to(corpse) or dist_to(dest)
    -- audit M4: an unreachable corpse - the spirit healer instead of a logout at 5 minutes
    do
        local why = state.dead.spirit and state.dead.spirit.why or corpse_unreachable(now, d)
            or SPIRIT.faster(player, my_level, d)
        if why and spirit_healer(player, now, why) then return true end
    end
    if type(d) ~= "number" then
        run_to(dest)
        state.set_note("Death", "Running to corpse")
        return true
    end

    local step = math.min(#RETRIEVE_STEPS, 1 + math.floor((state.dead.retrieve_tries or 0) / RETRIEVE_TRIES))
    local reach = RETRIEVE_STEPS[step] or RETRIEVE_RANGE
    local ev = package.loaded["events"]
    local in_range = type(ev) == "table" and type(ev.navflags) == "table" and ev.navflags.corpse_in_range == true
    -- 1.27.0 (user: "always accept resurrection as soon as the player is in range of
    -- the corpse"): the game's own "in range" stops the run at ANY step (was the
    -- first only - after a refused try the ghost walked on while already in range)
    -- 0.1.51: in an enemy town, only the outer spot counts as in range (until a refused revive moves the ghost closer)
    local spot_d = town_spot and step == 1 and dist_to(town_spot) or nil
    -- 0.2.49: a camp spot the ghost does not close in on is given up (see CAMP_STALL_S)
    if spot_d and camp_spot and spot_d > TOWN_SPOT_YD then
        local cp = state.dead.camp_prog
        if not cp or cp.x ~= corpse.x or spot_d < cp.best - CAMP_GAIN then
            state.dead.camp_prog = { x = corpse.x, best = spot_d, t = now }
        elseif now - cp.t >= CAMP_STALL_S then
            state.dead.camp_skip = corpse.x
            dtrail("the spot away from the mobs is not getting closer (%.0f yd for %.0f s) - reviving at the body instead",
                spot_d, CAMP_STALL_S)
            spot_d = nil
        end
    end
    if spot_d and spot_d > TOWN_SPOT_YD then
        state.dead.in_range_at = nil
        run_to(town_spot)
        state.set_note("Death", string.format(camp_spot and "Corpse  %.0f yd (away from the mobs)" or "Corpse  %.0f yd (outside the town)", d))
        return true
    end
    if d > reach and not in_range then
        -- the safe spot while it is inside the reach, else straight to the corpse
        local dd = dist_to(dest)
        local go = (step == 1 and dest and (dist2d(dest, corpse) or 0) < reach) and dest or corpse
        state.dead.in_range_at = nil
        run_to(go)
        state.set_note("Death", string.format("Corpse  %.0f yd", d))
        if dd and step > 1 and state.dead.step_logged ~= step then
            state.dead.step_logged = step
            dtrail("revive refused %d times at %.0f yd - walking to %.0f yd of the corpse",
                state.dead.retrieve_tries or 0, d, reach)
        end
        return true
    end

    movement.nav_stop()
    if not state.dead.in_range_at then
        state.dead.in_range_at = now
        dtrail("in range of the corpse at %.0f yd - resurrecting in %.0fs", d, RES_SETTLE)
    end
    local settle = RES_SETTLE - (now - state.dead.in_range_at)
    if settle > 0 then
        state.set_note("Death", string.format("Resurrecting in %.0fs", math.ceil(settle)))
        return true
    end
    local delay = safe(function()
        return core.game_ui.get_resurrect_corpse_delay()
    end) or 0
    if type(delay) == "number" and delay > 0 then
        state.set_note("Death", string.format("Retrieve in %.0fs", delay))
        return true
    end
    if (now - (state.dead.retrieve_at or 0)) >= RETRIEVE_GAP then
        state.dead.retrieve_at = now
        state.dead.retrieve_tries = (state.dead.retrieve_tries or 0) + 1
        dtrail("revive at %.0f yd of the corpse (try %d)%s", d, state.dead.retrieve_tries,
            in_range and " - the game says it is in range" or "")
        pcall(function()
            core.input.resurrect_corpse()
        end)
    end
    state.set_note("Death", "Retrieving corpse")
    return true
end

-- tests/test_polestar_interaction_fixes.lua
death._test = { spirit_healer = spirit_healer, SPIRIT = SPIRIT }

return death
