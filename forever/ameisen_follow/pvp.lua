-- ============================================================================
-- Auto BG - pvp.lua
-- Inside the battleground: fight enemy players, otherwise stay with an ally.
-- ============================================================================
-- Every tick (alive, in the battleground):
--   SCAN (every SCAN_S): every visible player - enemies (me:can_attack) and
--     allies (friendly, party / raid members first) - with distance, class and
--     whether it is closing on us.
--   FIGHT: the nearest enemy player within the Battleground tab's "Engage
--     within (yd)" (50) becomes the target; the current one is kept while it
--     lives and stays within ENGAGE + 10. Out of casting range: one gated
--     is the only movement owner). In range: the walk stops, the player faces and
--     targets it, and the class / spec PvP rotation casts (pvp_rot).
--   REGROUP (no enemy): the closest living ally - party / raid member first -
--     is walked to with the navigation system until within "Follow distance";
--     over "Mount over (yd)" (60) the player mounts first (mount.lua; Totemic
--     Recall before a long walk when the rotation has it). Out of combat, with
--     no target, the rotation still keeps self buffs up (Lightning Shield ...).
-- 2.3.5 NEVER IDLE (user: "Never stand idle in Battleground for more than 15
--   seconds, find a player to path to"): standing still ROAM_S s while holding
--   / waiting / grouped (not fighting, not casting) -> a walk to another
--   player: the nearest enemy we may attack, else the nearest ally farther
--   than ROAM_MIN_YD. The walk runs until there (Follow distance), the player
--   is gone, or ROAM_MAX_S.
-- Dismounts once the target is within the opener's range + 10 yd (2.16.0: was any target).
-- 2.1.0 (user, after the 21:24 battle):
--   * enemies are always looked for first, before any following;
--   * TARGET CHOICE: by distance first; with more than one enemy within
--     casting distance, the one with the lowest health of those;
--   * never chase a target while another enemy is closer or coming at us -
--     that one becomes the target;
--   * no cast unless the target is in line of sight (pvp_rot.in_sight - its
--     model loaded and no "not in line of sight" refusal from the game): in
--     range but not in sight, the player walks closer;
--   * following an ally out of combat is SENTINEL'S OWN FOLLOWER, by name -
--     never a path of our own (the test "following is the library follower by
--     name - never follow_path" locks this). 2.1.0 - 2.21.x walked the ally's
--     saved positions through bgnav.follow_path; the 2.22.0 Sentinel port
--     replaced that, and crumbs.lua has been orphaned since - only crumbs.steep
--     is still used, by bgpaths. In combat (2.2.1) the walk is a straight
--     combat walk only;
--   * the followed ally standing still for IDLE_S s is swapped for another
--     (it is passed over for IDLE_BAN s);
--   * out of combat, a hurt party / raid member nearby is healed first.
-- ============================================================================

local follow = require("follow")
local bgnav = require("bgnav")
-- COMBAT_HOLD / COMBAT_MOVE / RETURN, the gate before every move_to). The
-- movement-key combat walker and the trail walk (follow_path) are gone.
local navsm = require("navsm")
local mount = require("mount")
local spec = require("spec")
local H = require("pvp_rot")
local WT = require("wsg_tracks")         -- 2.35.0: Warsong Gulch track pathing (validated tracks)
local MESH = require("wsg_mesh")         -- 2.41.0: Warsong Gulch structural mesh (A* over the base)
local CHAT = require("chat")             -- 2.47.0: battleground raid messages
local WR = require("wsg_record")         -- 2.36.0: Warsong Gulch tracks recorded in the match
local rest = require("rest")                  -- 2.4.0: eat / drink under 10 %
local ilog = require("ialog")
local bgpaths = require("bgpaths")    -- 2.11.0: map paths and unit trails

local M = {}
local m = follow.m

local SCAN_S = 0.1                      -- 2.5.0: was 0.25 (enemies seen sooner)
local ENEMY_DISMOUNT_YD = 20            -- 3.16.0: off the mount within 20 yd of the enemy target
M.ENEMY_DISMOUNT_YD = ENEMY_DISMOUNT_YD
local SEEK_S = 0.5                     -- 2.2.6 / 2.5.0 (was 1.5): least time a walk toward an unseen target runs
local IDLE_S, IDLE_BAN = 30, 60        -- 2.1.0: a followed ally idle this long is swapped
local PICK_S = 0.2                     -- s between two target re-choices (2.5.0: 0.2, was 0.5)
local MOVING_S = 3.0                   -- 2.4.0: an ally counts as moving this long after it last moved
local ROAM_S, ROAM_MAX_S, ROAM_MIN_YD = 6, 12, 15    -- 2.3.5 / 2.5.0: idle 6 s (was 15) before a roam walk
-- 2.3.6 SMARTER FOLLOWING (user: "use more intelligent following and pause
-- following instantly when any enemy target is within casting range (36 yd)"):
--   * PAUSE: any enemy player within Attack range (36 yd) - one we may not
--     attack too - stops every follow / roam walk on the next update (the
--     walk-stop crash rule still lets a walk under 1.5 s old finish to 1.5 s);
--   * WHO: every ally is scored - party / raid member (the battleground raid
--     roster from get_party_members, not only the 5-man party) +40, +6 per
--     other ally within CLUSTER_YD of it (go where the group is), +10 moving,
--     +8 in combat, -0.5 per yd away. The followed ally is kept unless another
--     scores STICKY more (no flapping);
--   * SPACING: the walk starts past Follow distance + FOLLOW_SLACK and ends at
--     Follow distance - no stop / start every step the ally takes.
local CLUSTER_YD, STICKY, FOLLOW_SLACK = 20, 15, 4
local ROSTER_S = 2.0
local KEEP_EXTRA = 10
local LOCK_GRACE_S = 4                   -- 3.20.0: s a target lock outlives its last in-reach update
local LOCK_SLACK_YD = 8                  -- 3.20.0: ...while no more than this past where it was in reach
M.LOCK_GRACE_S, M.LOCK_SLACK_YD = LOCK_GRACE_S, LOCK_SLACK_YD
-- Visible raid carriers remain eligible beyond ordinary follow distances.
-- 2.11.3 PATHING INTO CASTING RANGE - HARDCODED (user: "HARDCODE the settings for
-- pathing into casting range of enemy target"). No menu slider and no class / spec
-- default changes any of these; the Attack within (yd) slider is gone from the window.
--   in range     = the opener's core.spell_book.is_spell_in_range (and outside its
--                  min range) - the client's own answer, talents included
--   approach to  = APPROACH_INSIDE_YD inside the opener's max range, on the line
--                  from the enemy to the player (melee: MELEE_APPROACH_YD off it)
--   no sight     = NO_SIGHT_FACTOR of the distance, never inside min range + 1
--   cast reach   = the main nuke's max range (Lightning: LONG_REACH_YD, pvp_rot);
--                  CAST_RANGE_DEFAULT without a known nuke; melee MELEE_RANGE
--   follow pause = any enemy within the cast reach stops following
-- navsm.lua holds the walk pacing (OUT_S, MOVE_GAP, APPROACH_GAP, APPROACH_STEPS).
local APPROACH_INSIDE_YD = 5
local MELEE_APPROACH_YD = 2
local NO_SIGHT_FACTOR = 0.6
local CAST_RANGE_DEFAULT = 30
M.APPROACH = { inside = APPROACH_INSIDE_YD, melee = MELEE_APPROACH_YD, no_sight = NO_SIGHT_FACTOR,
    default_reach = CAST_RANGE_DEFAULT }
-- 2.3.2 (user: "Ignore following Ally when Enemy Player is within 50 yards of
-- the Player, only use follow ally logic when NO enemy players are present"):
-- any visible enemy player within NO_FOLLOW_YD (or Engage, if larger) - even
-- one passed over (immune) - blocks every ally follow; the player holds.
M.NO_FOLLOW_YD = 50
local MELEE_RANGE = 4.5
-- 3.15.0 (user 2026-12-13: "Enhancement is a Melee spec the player should navigate within
-- 4 yards of the enemy player target"): an Enhancement Shaman holds only within ENH_MELEE_YD
-- (centre to centre, no slack, no hysteresis) and approaches to ENH_APPROACH_YD.
local ENH_MELEE_YD, ENH_APPROACH_YD = 4, 3
M.ENH_MELEE_YD, M.ENH_APPROACH_YD = ENH_MELEE_YD, ENH_APPROACH_YD
-- 3.15.0: a new target is scored by the rotation (rot.pick, pvp_helper) among the
-- attackable enemies within PICK_YD; flag carriers keep their priority.
local PICK_YD = 30
M.PICK_YD = PICK_YD
-- 2.66.0 HANDOFF TO COMBAT MOVEMENT (user 2026-11-01: "Correct the sentinel
-- navigation logic errors when changing to enemy target, ensure player is within
-- attacking distance and enemy is in los before changing to combat movement").
-- Handing movement from Sentinel to the combat mover stops the running Sentinel
-- walk and takes the facing on movement_handler, so it must not happen on a
-- reading that is about to flip back. In the 2026-11-01 06:01 log it did, three
-- times in seven seconds: an approach move_to went out at t=1249.94, the next
-- update read "in range" and asked for the stop (sent at t=1250.94, the earliest
-- a 1 s old leg may be stopped), the reading flipped back, another approach went
-- out at t=1253.50, and at t=1255.35 the enemy was "out of reach or sight" and
-- the target changed. Three things are wrong with the old test (in_reach and
-- sight, as read on one update) and all three are fixed here:
--   * ATTACKING DISTANCE is now also checked geometrically. is_spell_in_range is
--     the game's answer and stays the first word, but it is a boolean with no
--     distance in it, and the row's own 3D distance must agree with the opener's
--     band (plus REACH_SLACK_YD for the two combat reaches, since spell range is
--     measured edge to edge and row.dist centre to centre).
--   * LINE OF SIGHT must be a real answer. H.in_sight falls back to a world ray,
--     and that ray answers "clear" without asking when the rays are off for the
--     session - which is what happened at t=1250.74, 4.6 s before the swap.
--     H.sight_sure says so and an unverified sight has to hold longer.
--   * IT MUST NOT FLIP STRAIGHT BACK. Once movement HAS been handed over, the
--     enemy must leave the band by REACH_HYST_YD before it goes back to Sentinel:
--     a 36 yd nuke and two players closing at ~14 yd/s cross the band every few
--     updates, and each crossing used to cost a stop plus a fresh approach path.
--     A target change drops that state, so one enemy's hysteresis never holds the
--     movement for the next one.
-- Entering combat is NOT delayed by any of this - no confirmation window, no
-- settling time. 2.63.0 ("Player targeting reaction not quick enough") made the
-- handoff and the first cast happen on the very update the enemy comes into range,
-- and that stays: these checks only refuse a claim that is wrong, they never hold
-- back one that is right.
-- Caster handoffs use their strict inner buffer; other combat roles retain these allowances.
local REACH_SLACK_YD = 5.0
local REACH_HYST_YD = 4.0
M.HANDOFF = { slack = REACH_SLACK_YD, hyst = REACH_HYST_YD }
local hand = { guid = nil, held = false }
M._hand = hand                           -- read by the tests

--- 2.66.0: may movement be handed to the combat mover for this enemy now?
local function handoff_ok(row, in_reach, sight, cap, dist, buffered)
    local g = tostring(row.guid)
    if g ~= hand.guid then hand.guid, hand.held = g, false end
    local ok = in_reach == true and sight == true
    if not buffered and not ok and hand.held and sight == true and type(cap) == "number" and type(dist) == "number"
        and dist <= cap + REACH_SLACK_YD + REACH_HYST_YD then
        ok = true                        -- hysteresis: still fighting, not walking again yet
    end
    hand.held = ok
    return ok
end
local HEAL_RETRY_S = 4.0     -- 2.65.0: s out of heal mode after a heal could not be cast
local MELEE_CLASSES = { [1] = true, [2] = true, [4] = true }   -- 2.11.1: Paladin (no ranged nuke in TBC)

local opts = {
    engage = function() return 50 end,          -- 2.3.2: 50 yd
    mount_over = function() return 60 end,
    follow_yd = function() return 8 end,
}
function M.bind(o) for k, v in pairs(o) do opts[k] = v end end

local st = {
    scan_t = -1e9, enemies = {}, allies = {}, prev = {},
    target = nil, target_guid = nil, kills = 0, ally = nil, note = "-", last_ally_name = nil,
    was_target = false,
    pick_t = -1e9, ally_guid = nil, ally_pos = nil, ally_still_t = nil, ally_ban = {},
    roster = {}, roster_t = -1e9, ppos = {}, following = false, moved_t = {},
}
M.stats = { kills = 0, engages = 0 }

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function alive(u)
    return u ~= nil and m(u, "is_valid") == true and m(u, "is_dead") ~= true and m(u, "is_ghost") ~= true
end

--- 2.3.6: names in our party / battleground raid (lower case), every ROSTER_S.
local function roster(t)
    if t - st.roster_t < ROSTER_S then return st.roster end
    st.roster_t = t
    local names = {}
    for _, r in ipairs(follow.party_records()) do      -- 2.14.0: documented fallbacks too
        names[r.name:lower()] = true
    end
    st.roster = names
    return names
end

-- 2.5.0 (user's target-acquisition example): the enemy list comes from
-- common/utility/unit_helper:get_enemy_list_around. 2.14.0 (review): called with
-- (pos, range, incl_out_combat = true, incl_blacklist = false, players_only = true) -
-- with false, false an enemy not yet in combat was left out of the list, and the
-- list replaced the can_attack test, so that enemy became an ALLY (followed, healed).
-- Now the list only adds enemies: can_attack / is_enemy_with still decide for every
-- player it omits, and an ally must read is_friend_with (never "everyone left over").
local unit_helper = nil
do
    local ok_u, lib = pcall(require, "common/utility/unit_helper")
    if ok_u and type(lib) == "table" and type(lib.get_enemy_list_around) == "function" then unit_helper = lib end
end
-- 2.11.0: target_selector when unit_helper is not installed. 2.13.8: not loaded -
-- it scores battleground units every frame from its own callback, through the
-- leave_battlefield loading screen (sense.TRACKING); the visible-object scan is
-- the fallback.
M.ENEMY_SCAN_YD = 100

local function helper_enemies(mp)
    if not unit_helper then return nil end
    local ok_l, list = pcall(unit_helper.get_enemy_list_around, unit_helper, follow.vec3(mp), M.ENEMY_SCAN_YD, true, false, true)   -- 3.11.1: point: vec3
    if not ok_l or type(list) ~= "table" then return nil end
    local set = {}
    for i = 1, #list do
        local g = m(list[i], "get_guid")
        if g ~= nil then set[tostring(g)] = true end
    end
    M.stats.helper_scans = (M.stats.helper_scans or 0) + 1
    return set
end

-- 3.22.0 (user 2026-12-13: "ensure the players are not underground"): a player is UNDERGROUND when the
-- ground cast from high above it (coords_helper:get_terrain_height, extra = its z - ours + UNDER_TOP_YD) lies
-- over UNDER_YD above it AND no floor is under its feet (the same cast from just above it lands over
-- UNDER_FLOOR_YD away). Someone under a bridge or a building floor stands on a floor and is not. Enemies
-- underground are left out of the scan (never targeted, chased or walked to); allies underground are not
-- followed. Only within UNDER_SCAN_YD, once per player per UNDER_TTL s, and never while the rays are off
-- (pvp_rot H.LOS_TRACE - the shared client-health flag). No answer = not underground.
local UNDER_YD, UNDER_FLOOR_YD, UNDER_TOP_YD, UNDER_SCAN_YD, UNDER_TTL = 6, 3, 40, 80, 1.0
M.UNDER_YD, M.UNDER_FLOOR_YD, M.UNDER_SCAN_YD = UNDER_YD, UNDER_FLOOR_YD, UNDER_SCAN_YD
local coords_lib = nil
local function underground(p, mp, key, t)
    if not H.LOS_TRACE or type(p) ~= "table" or type(p.z) ~= "number" or type(mp) ~= "table" then return false end
    st.under = st.under or {}
    local c = key and st.under[key]
    if c and t - c.t < UNDER_TTL then return c.v end
    if coords_lib == nil then
        local okc, lib = pcall(require, "common/utility/coords_helper")
        coords_lib = (okc and type(lib) == "table" and type(lib.get_terrain_height) == "function") and lib or false
    end
    local v = false
    if coords_lib then
        local ok1, top = pcall(coords_lib.get_terrain_height, coords_lib, p.x, p.y, (p.z - mp.z) + UNDER_TOP_YD)
        if ok1 and type(top) == "number" and top ~= 0 and top - p.z > UNDER_YD then
            local ok2, floor = pcall(coords_lib.get_terrain_height, coords_lib, p.x, p.y, (p.z - mp.z) + 1)
            v = ok2 and type(floor) == "number" and math.abs(floor - p.z) > UNDER_FLOOR_YD or false
            -- 3.24.1: the terrain reads no building floor (WSG tunnels, flag rooms) - a down ray must find
            -- nothing under it as well; no answer counts as a floor (never left out on a guess)
            if v then
                local okf, fl = pcall(H.floor_below, p)
                v = okf and fl == false
            end
        end
    end
    if key then st.under[key] = { t = t, v = v } end
    return v
end
M._underground = underground

-- 3.23.0 (user 2026-12-13: "Use prediction logic to attempt to predict if enemy target is within =< 5 yards
-- of casting range then predict location"): an enemy no more than PREDICT_YD outside our casting band and
-- moving (over PREDICT_MIN_SPEED yd/s) is approached at the spot it will be in after the lead time (the time
-- we need to close the gap at RUN_YDS plus PREDICT_BASE_S, at most PREDICT_MAX_S) - only when that spot is
-- farther from us than the enemy is now (it runs or strafes away); one coming at us walks into range on its
-- own and keeps the plain approach (a point past us would back us off).
local VEL_MIN_S, VEL_MAX_S = 0.2, 0.6
local PREDICT_YD, PREDICT_MIN_SPEED, PREDICT_BASE_S, PREDICT_MAX_S, RUN_YDS = 5, 1.0, 0.4, 1.5, 7
M.PREDICT_YD = PREDICT_YD
function M.predict(me, row, cap)
    if not row or not row.pos or type(row.vx) ~= "number" or type(cap) ~= "number" or cap <= 0 then return nil end
    local gap = (tonumber(row.dist) or 0) - cap
    if gap <= 0 or gap > PREDICT_YD then return nil end
    local speed = math.sqrt(row.vx * row.vx + row.vy * row.vy)
    if speed < PREDICT_MIN_SPEED then return nil end
    local mp = m(me, "get_position")
    if not mp then return nil end
    local lead = math.min(PREDICT_MAX_S, PREDICT_BASE_S + gap / RUN_YDS)
    local pp = { x = row.pos.x + row.vx * lead, y = row.pos.y + row.vy * lead, z = row.pos.z or 0 }
    local now_d = math.sqrt((row.pos.x - mp.x) ^ 2 + (row.pos.y - mp.y) ^ 2)
    local then_d = math.sqrt((pp.x - mp.x) ^ 2 + (pp.y - mp.y) ^ 2)
    if then_d <= now_d then return nil end
    M.stats.predicted = (M.stats.predicted or 0) + 1
    ilog.write("predict_" .. tostring(row.guid), 3, "%s %.0f yd outside range, %.1f yd/s - heading for where it will be in %.1f s",
        tostring(m(row.unit, "get_name") or "?"), gap, speed, lead)
    return pp, lead
end

local function scan(me, t)
    if t - st.scan_t < SCAN_S then return false end
    st.scan_t = t
    local group = roster(t)
    local ppos = {}
    local ok, list = pcall(core.object_manager.get_visible_objects)
    if not ok or type(list) ~= "table" then return end
    local mp = m(me, "get_position")
    if not mp then return end
    local hostile = helper_enemies(mp)
    local enemies, allies, prev, epos = {}, {}, {}, {}
    for i = 1, #list do
        local u = list[i]
        if u and m(u, "is_player") == true and not follow.same(u, me) and alive(u) then
            local p = m(u, "get_position")
            if p then
                local d = math.sqrt((p.x - mp.x) ^ 2 + (p.y - mp.y) ^ 2 + (p.z - mp.z) ^ 2)
                local g = m(u, "get_guid")
                local row = { unit = u, dist = d, class_id = m(u, "get_class"), guid = g, pos = p }
                if g ~= nil then
                    local before = st.prev[tostring(g)]
                    row.closing = before ~= nil and d < before - 0.3
                    row.opening = before ~= nil and d > before + 0.3     -- 2.65.0: really moving away
                    prev[tostring(g)] = d
                    bgpaths.observe(g, p, t)     -- 2.11.0
                    -- 3.23.0: velocity (yd/s) over an anchor VEL_MIN_S..VEL_MAX_S old (scan jitter averaged out)
                    local q = st.epos and st.epos[tostring(g)]
                    if q and t - q.t >= VEL_MIN_S then
                        row.vx, row.vy = (p.x - q.x) / (t - q.t), (p.y - q.y) / (t - q.t)
                    end
                    epos[tostring(g)] = (q and t - q.t < VEL_MAX_S) and q or { x = p.x, y = p.y, t = t }
                end
                -- 2.14.0: the helper list adds enemies; the unit's own answers decide the rest
                local is_enemy = (hostile ~= nil and g ~= nil and hostile[tostring(g)] == true)
                    or m(me, "can_attack", u) == true or m(me, "is_enemy_with", u) == true
                local friend = not is_enemy and m(me, "is_friend_with", u)
                if friend == nil and not is_enemy then friend = true end     -- a client without is_friend_with
                local under = d <= UNDER_SCAN_YD and underground(p, mp, g ~= nil and tostring(g) or nil, t)
                if under then                                               -- 3.22.0
                    M.stats.underground = (M.stats.underground or 0) + 1
                    ilog.write("under_" .. tostring(g), 10, "%s %s at %.0f yd is under the ground - left out",
                        is_enemy and "enemy" or "ally", tostring(m(u, "get_name") or "?"), d)
                elseif is_enemy then
                    enemies[#enemies + 1] = row
                elseif friend == true then
                    local nm = m(u, "get_name")
                    row.party = m(u, "is_party_member") == true
                        or (type(nm) == "string" and group[nm:lower()] == true)
                    row.combat = m(u, "is_in_combat") == true
                    row.moving = m(u, "is_moving") == true
                    if g ~= nil then              -- 2.3.6: moving (over 1 yd/s since the last look)
                        local q = st.ppos[tostring(g)]
                        if q and t > q.t then
                            row.moving = row.moving or math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2) / (t - q.t) > 1.0
                        end
                        if row.moving then st.moved_t[tostring(g)] = t end
                        row.moved_recently = (t - (st.moved_t[tostring(g)] or -1e9)) <= MOVING_S
                        ppos[tostring(g)] = { x = p.x, y = p.y, t = t }
                    end
                    row.ally = true
                    allies[#allies + 1] = row
                end
            end
        end
    end
    table.sort(enemies, function(a, b) return a.dist < b.dist end)
    table.sort(allies, function(a, b)
        if a.party ~= b.party then return a.party == true end
        return a.dist < b.dist
    end)
    st.enemies, st.allies, st.prev, st.ppos, st.epos = enemies, allies, prev, ppos, epos
    return true
end

local function find(list, g)
    if g == nil then return nil end
    -- 2.11.2: as strings - a fresh get_guid read need not be == (follow.same)
    local k = tostring(g)
    for i = 1, #list do if list[i].guid ~= nil and tostring(list[i].guid) == k then return list[i] end end
    return nil
end

--- The rotation module for this character.
local function rotation(me)
    local cid, sp = spec.get(me)
    return H.rotation_for(cid, sp)
end

--- 3.16.0: an enemy player (the visible-enemy scan, or the game target) within `yd` of `me`?
--- mount.ride_tick refuses AXIOM's get-on point with one this close.
function M.enemy_within(me, yd)
    yd = tonumber(yd) or 20
    for _, e in ipairs(st.enemies or {}) do
        if e.unit and m(e.unit, "is_dead") ~= true and (tonumber(e.dist) or 999) <= yd then return true end
    end
    local tg = me and m(me, "get_target")
    if tg and m(tg, "is_player") == true and m(tg, "is_dead") ~= true and m(me, "can_attack", tg) == true then
        local d = follow.dist(me, tg)
        if d and d <= yd then return true end
    end
    return false
end

--- 3.15.0: an Enhancement Shaman (class 7, spec 2)?
local function is_enh(me)
    if m(me, "get_class") ~= 7 then return false end
    local _, sp = spec.get(me)
    return sp == 2
end
M._is_enh = is_enh

--- 3.15.0: the rotation's own scored pick (rot.pick) among `rows`, or nil.
local function rot_pick(me, rows, kill_bar)
    local rot = rotation(me)
    if type(rot) ~= "table" or type(rot.pick) ~= "function" or #rows == 0 then return nil end
    local ok, best = pcall(rot.pick, me, rows, kill_bar)
    if ok and type(best) == "table" then return best end
    return nil
end
M._rot_pick = rot_pick

--- How close to stand to cast: the main nuke's range, or melee; and the nuke's
--- id (the line-of-sight probe).
local function fight_range(me)
    local cid = m(me, "get_class")
    -- 2.65.0: a Feral Druid (or any Druid in Cat / Bear form) fights in melee.
    -- Druid is not in MELEE_CLASSES, so it got Wrath's 30 yd, and the opener
    -- band (Wrath again: R[11] has no OPENER) held it there - cat and bear
    -- attacks never reached. No nuke id either: the melee fallback reach decides.
    if cid == 11 then
        local _, sp = spec.get(me)
        if sp == 2 or H.aura(me, "Cat Form") or H.aura(me, "Bear Form") or H.aura(me, "Dire Bear Form") then
            return MELEE_RANGE, nil
        end
    end
    -- Enhancement Shaman fights in melee (Stormstrike). Lightning Bolt's 30 yd
    -- used to hold spec 2 at caster range, so Stormstrike never reached.
    if cid == 7 then
        local _, sp = spec.get(me)
        if sp == 2 then return ENH_MELEE_YD, H.id("Stormstrike") end     -- 3.15.0: 4 yd
    end
    local nuke = nil
    for _, name in ipairs({ "Lightning Bolt", "Frostbolt", "Shadow Bolt", "Smite", "Wrath", "Mind Blast", "Fireball" }) do
        local id = H.id(name)
        local r = id and H.max_range(id)
        if r then
            if MELEE_CLASSES[cid] then return MELEE_RANGE, id end
            -- 2.11.3: the nuke's own reach (hardcoded - no Attack within slider)
            return math.max(5, r), id
        end
        nuke = nuke or id
    end
    if MELEE_CLASSES[cid] then return MELEE_RANGE, nuke end
    return CAST_RANGE_DEFAULT, nuke
end

-- 2.10.0 (user spec): the opener's range band from the spell book - the first
-- spell of the rotation's OPENER list that is known, else the main nuke (the
-- LOS probe of fight_range). max_range 0 = melee: is_spell_in_range alone.
local function opener_id(rot, nuke)
    if type(rot) == "table" and type(rot.OPENER) == "table" then
        for _, name in ipairs(rot.OPENER) do
            local id = H.id(name)
            if id then return id end
        end
    end
    return nuke
end

--- in_range (the opener can reach it now), max_range, min_range.
local function opener_band(me, unit, upos, id, fallback_reach, dist)
    if not id then return dist <= fallback_reach, 0, 0, false end
    local okx, mx = pcall(core.spell_book.get_spell_max_range, id)
    local okn, mn = pcall(core.spell_book.get_spell_min_range, id)
    mx = (okx and type(mx) == "number") and mx or 0
    mn = (okn and type(mn) == "number") and mn or 0
    local oki, inr = pcall(core.spell_book.is_spell_in_range, id, unit, me)
    if not oki or type(inr) ~= "boolean" then return dist <= fallback_reach, mx, mn, false end
    local in_range = inr
    if in_range and mn > 0 then
        local mp = m(me, "get_position")
        if mp and upos then
            local d2
            if type(mp.squared_dist_to_ignore_z) == "function" then d2 = mp:squared_dist_to_ignore_z(upos)
            else d2 = (mp.x - upos.x) ^ 2 + (mp.y - upos.y) ^ 2 end
            if d2 < mn * mn then in_range = false end
        end
    end
    return in_range, mx, mn, true
end

-- 2.13.3 WARSONG GULCH (user: "defend your flag carrier ... if carrying the flag yourself,
-- prioritize survival and positioning over casting damage spells"). The carrier holds the
-- other side's flag as an aura: Warsong Flag (Alliance carrier) / Silverwing Flag (Horde).
local FLAG_AURAS = { ["Warsong Flag"] = true, ["Silverwing Flag"] = true,
    ["Netherstorm Flag"] = true }            -- 2.25.0: Eye of the Storm's flag too
local FC_NEAR, FC_LEASH, FC_CHASE = 40, 25, 30   -- yd: a carrier this near is guarded; stay within; chase no farther from it
local FC_GUARD_YD = 12                  -- 2.25.0: an enemy this near our carrier (or targeting it) is on it
local FC_HEAL_HP = 70                   -- 2.25.0: our carrier under this % is healed first (healer classes)
M.FLAG_AURAS = FLAG_AURAS
-- 2.30.0 (user: "Make killing enemy flag carrier and protecting ally flag carrier a priority
-- when in the WG battleground"): the carrier aura is also matched by its spell id (buff_id,
-- .api buff) - Warsong Flag 23333, Silverwing Flag 23335, Netherstorm Flag 34976 - so a client
-- naming it differently still finds the carrier; our carrier is seen up to FC_SEEK_YD (it is
-- the pack to run to), guarded within FC_NEAR as before.
local FLAG_IDS = { [23333] = true, [23335] = true, [34976] = true }
local FC_SEEK_YD = math.huge
M.FLAG_IDS, M.FC_SEEK_YD = FLAG_IDS, FC_SEEK_YD

local function has_flag(u)
    if H.any_aura(u, FLAG_AURAS, false) ~= nil then return true end
    local list = m(u, "get_buffs")
    if type(list) ~= "table" then return false end
    for i = 1, #list do
        local a = list[i]
        if type(a) == "table" and FLAG_IDS[tonumber(a.buff_id) or -1] then return true end
    end
    return false
end
M.has_flag = has_flag

--- Our flag carrier in sight (an ally row) and whether we carry a flag ourselves.
local function flags(me)
    st.carrying = has_flag(me)
    st.fc, st.fc_any = nil, nil
    for _, a in ipairs(st.allies) do
        if a.party and has_flag(a.unit) then
            st.fc_any = a                                   -- 2.30.0: run to it from afar
            if a.dist <= FC_NEAR then st.fc = a end
            break
        end
    end
    -- 2.25.0 (user: "Always attack the enemy flag carrier"): an enemy holding a flag, anywhere
    -- in the scan (st.enemies is sorted by distance - the nearest one)
    st.efc = nil
    for _, e in ipairs(st.enemies) do
        if has_flag(e.unit) then st.efc = e break end
    end
    -- 2.25.0 (user: "protect the ally flag carrier"): the enemy nearest our carrier that is
    -- on it - within FC_GUARD_YD of it, or with it targeted (2.30.0: our carrier anywhere in sight)
    st.fc_threat = nil
    local fc = st.fc_any
    if fc and fc.pos then
        local best_d = nil
        for _, e in ipairs(st.enemies) do
            if e.pos then
                local d = math.sqrt((e.pos.x - fc.pos.x) ^ 2 + (e.pos.y - fc.pos.y) ^ 2)
                local on_it = d <= FC_GUARD_YD or follow.same(m(e.unit, "get_target"), fc.unit)
                if on_it and (not best_d or d < best_d) then st.fc_threat, best_d = e, d end
            end
        end
    end
end
-- 3.24.0 (user 2026-12-13: "When ally has flag then always follow and protect the flag carrier, if enemy target
-- has flag then always attack enemy target that's carrying flag"): a held target gives way at once to the enemy
-- flag carrier in reach, then to an enemy on our carrier in reach (unless the held one is on our carrier too).
local function on_our_fc(e)
    local fc = st.fc_any
    if not e or not fc or not fc.pos or not e.pos then return false end
    return math.sqrt((e.pos.x - fc.pos.x) ^ 2 + (e.pos.y - fc.pos.y) ^ 2) <= FC_GUARD_YD
        or follow.same(m(e.unit, "get_target"), fc.unit)
end
function M._carrier_first(cur, inr)
    if not cur then return false end
    local function in_list(g)
        for _, e in ipairs(inr or {}) do if tostring(e.guid) == tostring(g) then return e end end
        return nil
    end
    local efc = st.efc and in_list(st.efc.guid)
    if efc then
        if tostring(cur.guid) == tostring(efc.guid) then return false end
        ilog.write("fcfirst_" .. tostring(efc.guid), 3, "enemy flag carrier %s in reach - leaving %s for it",
            tostring(m(efc.unit, "get_name") or "?"), tostring(m(cur.unit, "get_name") or "?"))
        return true
    end
    local thr = st.fc_threat and in_list(st.fc_threat.guid)
    if thr and tostring(cur.guid) ~= tostring(thr.guid) and not on_our_fc(cur) then
        ilog.write("fcfirst_" .. tostring(thr.guid), 3, "%s is on our flag carrier - leaving %s for it",
            tostring(m(thr.unit, "get_name") or "?"), tostring(m(cur.unit, "get_name") or "?"))
        return true
    end
    return false
end

function M.flag_carrier() return st.fc end
function M.flag_carrier_any() return st.fc_any end
function M.fc_threat() return st.fc_threat end
function M.enemy_flag_carrier() return st.efc end

local target_attempted = false
local function select_enemy(row)
    if target_attempted then return false end
    target_attempted = true
    return require("actions").send("target", row.guid, core.input.set_target, row.unit)
end

local function ctx_for(me, target, t, moving, in_reach)
    local raw = m(me, "is_in_combat") == true
    local rot = rotation(me) or {}
    return {
        fc = st.fc, carrying = st.carrying,            -- 2.13.3: the rotation guards the carrier / survives
        me = me, target = target, enemies = st.enemies, allies = st.allies, now = t, moving = moving,
        in_combat = raw or target ~= nil, me_in_combat = raw, in_reach = in_reach == true,
        trinket_gate = rot.trinket_gate,                     -- 2.3.9: the class rotation's burst gate
        owns_lust = rot.owns_lust == true,                   -- 2.64.1: the rotation times Heroism itself
        target_fleeing = target ~= nil and (function()
            local row = find(st.enemies, m(target, "get_guid"))
            -- 2.65.0: moving away, not merely "not closing" (a target standing
            -- still or strafing was "fleeing" and drew Frost Shock off the interrupt)
            return row ~= nil and row.opening == true and row.dist > 12
        end)() or false,
    }
end

--- 2.1.0 TARGET CHOICE: by distance; with 2+ enemies within casting distance
--- the lowest health of those; a target out of reach is dropped for any enemy
--- that is closer or coming at us.
local SWITCH_YD = 2.0                   -- 2.3.3: closer by this much -> new target (no flapping)
local KILL_HP = 30                      -- 2.13.3: % health - a kill target in range beats the closest enemy
-- 2.46.0 (user: "attack enemy based on the number of enemy targets"): with more enemies
-- in reach the bar for "worth finishing" rises - each extra one adds KILL_HP_PER, up to
-- KILL_HP_MAX. Alone it stays at KILL_HP, so a one-on-one fight is unchanged.
local KILL_HP_PER, KILL_HP_MAX = 10, 55
--- The kill-target health bar for `n` enemies in reach.
function M.kill_hp_for(n)
    n = tonumber(n) or 1
    if n < 1 then n = 1 end
    return math.min(KILL_HP_MAX, KILL_HP + (n - 1) * KILL_HP_PER)
end

-- 2.8.0 (user: "Make Player Enemy Target engagement the priority, just use the
-- party follow logic to find enemy targets"): every visible enemy player we can
-- fight is a target - up to the enemy scan range (ENEMY_SCAN_YD), not only
-- within Engage; following party / raid members only brings the player to them.
-- One limit for picking AND keeping (2.7.x picked within Engage but kept to
-- Engage + 10: an enemy between the two flipped fight / follow every 0.2 s -
-- the follow start / stop churn of the 2026-10-17 20:01 battle).
-- 2.30.0 / 3.0.0 ROUTE SEARCH: while the bot runs to the raid pack out of combat, an
-- enemy is picked only when it is within the Engage slider of the player or within
-- ROUTE_SEARCH_YD of the Sentinel walk being taken (navsm.route_points) - the enemies
-- on the way, not one far off to the side. The flag carriers (and an enemy on our
-- carrier) are always taken. In combat, and standing with the pack, nothing changes.
local ROUTE_SEARCH_YD = 35
M.ROUTE_SEARCH_YD = ROUTE_SEARCH_YD

--- Flat distance from `p` to the polyline `pts`.
local function route_dist(p, pts)
    local best = nil
    for i = 1, #pts do
        local a, b = pts[i], pts[i + 1] or pts[i]
        local vx, vy = b.x - a.x, b.y - a.y
        local l2 = vx * vx + vy * vy
        local f = l2 > 0 and math.max(0, math.min(1, ((p.x - a.x) * vx + (p.y - a.y) * vy) / l2)) or 0
        local dx, dy = p.x - (a.x + vx * f), p.y - (a.y + vy * f)
        local d = math.sqrt(dx * dx + dy * dy)
        if not best or d < best then best = d end
    end
    return best or math.huge
end
M._route_dist = route_dist

local function flagged(e)
    local g = e and e.guid ~= nil and tostring(e.guid) or nil
    return g ~= nil and ((st.efc and tostring(st.efc.guid) == g) or (st.fc_threat and tostring(st.fc_threat.guid) == g))
end

-- 3.10.0 PACK LEASH (user 2026-12-06: "Keep the player closer to the party members"; logs
-- 2026-11-02: "engaging Eulogee (Druid) at 96 yd" - choose() searches the whole 100 yd scan,
-- so the bot ran off alone after enemies nobody in the raid was near). With a raid pack in
-- sight, an enemy the bot cannot reach from where it stands is chased only when it is within
-- PACK_LEASH_YD of the pack's centre (a chase already running: PACK_LEASH_KEEP_YD). Flag
-- carriers (ours threatened, theirs) are always taken; enemies in reach are always fought.
local PACK_LEASH_YD, PACK_LEASH_KEEP_YD = 40, 50
M.PACK_LEASH_YD, M.PACK_LEASH_KEEP_YD = PACK_LEASH_YD, PACK_LEASH_KEEP_YD

--- 3.10.0: true when `e` is out of reach and farther than `yd` from the raid pack.
local function off_leash(e, reach, yd)
    local pk = M.PACK_FOLLOW and st.pack or nil
    if not pk or not pk.center or not e or not e.pos or flagged(e) then return false end
    if (tonumber(e.dist) or 0) <= (tonumber(reach) or 0) then return false end
    local c = pk.center
    return math.sqrt((e.pos.x - c.x) ^ 2 + (e.pos.y - c.y) ^ 2) > yd
end
M._off_leash = off_leash

--- 2.30.0: on the way to the pack - is `e` near the route (or within Engage)?
local function on_the_way(e, engage_yd, route)
    if flagged(e) or e.dist <= engage_yd then return true end
    return e.pos ~= nil and route_dist(e.pos, route) <= ROUTE_SEARCH_YD
end

-- 3.21.0 (user 2026-12-13: "intelligently choose movements to defend flag carrier, Stay with party attack
-- with party, attack a close enemy target that has no allies"): a TACTICAL pick among fresh candidates (a
-- held target is never replaced by it). PARTY FOCUS = the enemy FOCUS_MIN+ raid members target; LONE = an
-- enemy within LONE_PICK_YD with no other enemy player within LONE_YD of it. Only a focus or lone enemy is
-- returned (nil otherwise, and the older rules decide). Score: focus 30 per member, lone 25, missing
-- health 0.2 per %, distance -0.3 per yd. The flag carriers (enemy carrier, enemies on ours) stay first.
-- 3.22.0 (user 2026-12-13: "Ensure player doesnt attempt to target or attack enemy targets that is not in
-- LoS of the player"): within SIGHT_GATE_YD (the loaded-model distance the line-of-sight check answers at)
-- a NEW target must be in sight (pvp_rot H.in_sight: the game's own answer, else the world ray), and a held
-- target that stayed out of sight for LOS_DROP_S is dropped - the bot does not hunt behind walls. Farther
-- enemies are only walked toward; the game target is selected only in range AND in sight, and every cast
-- still passes H.ready's own sight check.
local SIGHT_GATE_YD, LOS_DROP_S = 45, 2.5
M.SIGHT_GATE_YD, M.LOS_DROP_S = SIGHT_GATE_YD, LOS_DROP_S
local function seen(me, e)
    if not e or not e.unit then return false end
    if (tonumber(e.dist) or 999) > SIGHT_GATE_YD then return true end
    local ok, v = pcall(H.in_sight, me, e.unit, nil)
    return not ok or v ~= false
end
--- Out of sight (inside the gate) for over LOS_DROP_S? Tracks when each target was last seen.
local function los_lost(me, e, t)
    if not e then return false end
    st.seen_t = st.seen_t or {}
    local k = tostring(e.guid)
    if seen(me, e) then st.seen_t[k] = t return false end
    if not st.seen_t[k] then st.seen_t[k] = t end
    return t - st.seen_t[k] > LOS_DROP_S
end
M._seen = seen
M._los_lost = los_lost

local FOCUS_MIN, LONE_YD, LONE_PICK_YD = 2, 15, 30
M.FOCUS_MIN, M.LONE_YD, M.LONE_PICK_YD = FOCUS_MIN, LONE_YD, LONE_PICK_YD
local function tactic_pick(rows)
    local best, bscore, bwhy = nil, nil, nil
    for _, e in ipairs(rows or {}) do
        local g = tostring(e.guid)
        local focus = 0
        for _, a in ipairs(st.allies or {}) do
            if a.party == true and a.unit and m(a.unit, "is_dead") ~= true then
                local at = m(a.unit, "get_target")
                if at and tostring(m(at, "get_guid")) == g then focus = focus + 1 end
            end
        end
        local others = 0
        if e.pos then
            for _, o in ipairs(st.enemies or {}) do
                if o ~= e and o.pos and tostring(o.guid) ~= g
                    and math.sqrt((o.pos.x - e.pos.x) ^ 2 + (o.pos.y - e.pos.y) ^ 2) <= LONE_YD then others = others + 1 end
            end
        end
        local lone = others == 0 and (e.dist or 99) <= LONE_PICK_YD
        if focus >= FOCUS_MIN or lone then
            local score = (focus >= FOCUS_MIN and focus * 30 or 0) + (lone and 25 or 0)
                + (100 - H.hp(e.unit)) * 0.2 - (e.dist or 0) * 0.3
            if not bscore or score > bscore then
                best, bscore = e, score
                bwhy = (focus >= FOCUS_MIN and string.format("party focus (%d on it)", focus) or "")
                    .. ((focus >= FOCUS_MIN and lone) and ", " or "") .. (lone and "alone - no ally of its within 15 yd" or "")
            end
        end
    end
    return best, bwhy
end
M._tactic_pick = tactic_pick

local function choose(me, t, engage, reach)
    local engage_yd = tonumber(engage) or 50           -- 2.30.0: the slider, before the scan range
    engage = math.max(engage or 0, M.ENEMY_SCAN_YD)
    local route = (st.following and m(me, "is_in_combat") ~= true) and navsm.route_points() or nil
    local cur = find(st.enemies, st.target_guid)
    if cur and cur.dist > engage + KEEP_EXTRA then cur = nil end
    -- 2.2.0: an enemy immune to our spells (Divine Shield, Ice Block, Cloak of
    -- Shadows ...) is dropped at once and passed over
    if cur and not H.attackable(me, cur.unit) then cur = nil end       -- 2.20.0: immune or a breakable CC
    -- 2.11.4: an enemy navsm could not path to (4 approaches refused) is passed over
    -- for 15 s here - this choice only walks; one in range is taken before (inr)
    if cur and navsm.unreachable(cur.guid) then cur = nil end
    if cur and off_leash(cur, reach, PACK_LEASH_KEEP_YD) then             -- 3.10.0: it ran from the pack
        ilog.write("leash_" .. tostring(cur.guid), 10, "%s at %.0f yd is over %d yd from the raid pack - not chased",
            tostring(m(cur.unit, "get_name") or "?"), cur.dist, PACK_LEASH_KEEP_YD)
        cur = nil
    end
    if cur and los_lost(me, cur, t) then                                 -- 3.22.0
        ilog.write("losdrop_" .. tostring(cur.guid), 10, "%s at %.0f yd out of line of sight for %.1f s - dropped",
            tostring(m(cur.unit, "get_name") or "?"), cur.dist, LOS_DROP_S)
        M.stats.los_drops = (M.stats.los_drops or 0) + 1
        cur = nil
    end
    if cur then return cur end -- keep a valid chase target; in-range replacements are handled first
    local candidates = {}
    for _, e in ipairs(st.enemies) do
        if H.attackable(me, e.unit) and not navsm.unreachable(e.guid) and seen(me, e)
            and (not route or on_the_way(e, engage_yd, route))
            and not off_leash(e, reach, PACK_LEASH_YD) then candidates[#candidates + 1] = e end
    end
    if route and cur and not on_the_way(cur, engage_yd, route) then cur = nil end      -- 2.30.0
    -- 2.3.3 (user: "If in combat and a enemy player is closer to your player,
    -- change targets to the closest enemy"): in combat the closest enemy is
    -- the target - at once, no lowest-health choice, no PICK_S wait
    -- 3.15.0: the rotation scores a fresh pick among the enemies within PICK_YD (pvp_helper)
    if not cur then
        local near = {}
        for _, e in ipairs(candidates) do if e.dist <= PICK_YD then near[#near + 1] = e end end
        local best = rot_pick(me, near, M.kill_hp_for(#near))
        if not best then                                          -- 3.21.0: party focus / a lone enemy
            local tp, why = tactic_pick(near)
            if tp then
                st.pick_t = t
                ilog.write("tpick_" .. tostring(tp.guid), 3, "target %s at %.0f yd: %s",
                    tostring(m(tp.unit, "get_name") or "?"), tp.dist, why)
                return tp
            end
        end
        if best then
            st.pick_t = t
            ilog.write("rpick_" .. tostring(best.guid), 3, "scored pick %s at %.0f yd (of %d within %d yd)",
                tostring(m(best.unit, "get_name") or "?"), best.dist, #near, PICK_YD)
            return best
        end
    end
    if m(me, "is_in_combat") == true then
        local nearest = candidates[1]
        if not nearest or nearest.dist > engage then return cur end
        if cur and cur ~= nearest and nearest.dist >= cur.dist - SWITCH_YD then return cur end
        if cur and cur ~= nearest then
            ilog.info("closer enemy %s at %.0f yd (target %.0f yd) - switching",
                tostring(m(nearest.unit, "get_name") or "?"), nearest.dist, cur.dist)
        end
        st.pick_t = t
        return nearest
    end
    if cur and t - st.pick_t < PICK_S then return cur end
    st.pick_t = t
    local in_range = {}
    for _, e in ipairs(candidates) do
        if e.dist <= reach then in_range[#in_range + 1] = e end
    end
    if #in_range >= 2 then
        local best = in_range[1]
        for _, e in ipairs(in_range) do
            if H.hp(e.unit) < H.hp(best.unit) - 0.5 then best = e end
        end
        return best
    end
    if #in_range == 1 then return in_range[1] end
    -- nobody in casting distance: the nearest within Engage (never chase past a
    -- closer one or one coming at us)
    local nearest = candidates[1]
    if not nearest or nearest.dist > engage then return nil end
    if cur and cur ~= nearest then
        -- 2.9.0 (log 20:13: Kohhan / Deanski / Linklink flipped every 0.2 - 0.6 s at
        -- 50 - 54 yd): another enemy only when SWITCH_YD closer ("coming at us" flips with jitter)
        for _, e in ipairs(candidates) do
            if e ~= cur and e.dist <= engage and e.dist < cur.dist - SWITCH_YD then
                return e
            end
        end
    end
    return cur or nearest
end

--- Walk after a unit along its trail: combat walker in combat, navigation out of it.
--- 2.3.6: self buffs (Lightning Shield) while walking / holding, when the rotation has it.
local function upkeep(me)
    local rot = rotation(me)
    if rot and type(rot.upkeep) == "function" then pcall(rot.upkeep, me) end
end

local function follow_unit(me, row, why, t, fighting)
    -- only); any other player (a roam to an enemy) is one gated move_to
    if row.ally then
        if fighting then return navsm.hold_idle("in combat - no follow") end
        -- 2.9.0: the stand-off distance; 2.11.7: the ally's movement picks the fluid set
        navsm.set_follow_distance(opts.follow_yd(), row.moving == true, t)
        return navsm.follow(row.unit, m(row.unit, "get_name"), t)
    end
    local dest = row.pos
    local guided = bgpaths.step(m(me, "get_position"), row.pos, row.unit)
    if guided then dest = guided end
    return navsm.go_to(dest, why, t, row.unit)
end

--- 2.3.6: the ally to follow - scored (see FOLLOWING above), the current one kept.
local function ally_score(a)
    local n = 0
    for _, b in ipairs(st.allies) do
        if b ~= a and a.pos and b.pos and math.sqrt((a.pos.x - b.pos.x) ^ 2 + (a.pos.y - b.pos.y) ^ 2) <= CLUSTER_YD then
            n = n + 1
        end
    end
    a.nearby = n
    -- 2.8.0: in combat +30 (was 8) - follow toward the fight to find enemy targets
    return (a.party and 40 or 0) + 6 * math.min(n, 5) + (a.moving and 10 or 0) + (a.combat and 30 or 0) - 0.5 * a.dist
end

-- 2.4.0 (user: "Follow only a party/raid member that is moving"): only a
-- party / raid member that moved within MOVING_S is ever followed.
local function followable(a)
    -- 2.8.0: a party / raid member in combat is followed too - it is where the enemies are
    return a.party == true and (a.moved_recently == true or a.combat == true)
end
M.followable = followable

-- 2.11.2 (log 2026-10-21 19:47: a new ally every 1.5 - 5 s, each swap a follow
-- stop + the 1.5 s FOLLOW_GAP standing still): the followed party member is kept
-- through a pause of up to KEEP_PAUSE_S (2.4.0 still holds: one standing longer
-- is not followed), and GUIDs are compared as strings (a fresh get_guid read
-- need not be ==, see follow.same).
local KEEP_PAUSE_S = 8
local KEEP_MIN_S = 30                    -- 2.25.0 (user: "Retargets should only happen every 30 seconds"): was 10
-- 2.13.1 (user: "find where 2 or more players are, follow a player that's near other
-- allies"): a GROUP is an ally with GROUP_MIN - 1 or more other allies within CLUSTER_YD.
-- Any grouped ally beats any lone one (the cluster bonus alone lost to distance: a lone
-- ally 10 yd away outscored one standing with two others 60 yd away); among grouped
-- allies the score decides. A lone followed ally gives way to a group once KEEP_MIN_S
-- has passed, whatever the score gap. No group in sight: the score alone, as before.
-- 2.25.0 (user: "ensure to follow a player that is around several raid members"): a group is
-- 3+ players together (the ally and 2 others within CLUSTER_YD) - was 2; among grouped allies
-- the bigger group wins (GROUP_TIER per extra member), then the score
local GROUP_MIN = 3
local GROUP_TIER = 25
local function grouped(a) return (a.nearby or 0) >= GROUP_MIN - 1 end
M.GROUP_MIN = GROUP_MIN

local function pick_ally(t)
    -- 2.13.3: our flag carrier in sight is the one to follow (defend it), moving or not
    if st.fc and not (st.fc.guid ~= nil and (st.ally_ban[tostring(st.fc.guid)] or 0) > t) then
        if tostring(st.fc.guid) ~= tostring(st.ally_guid) then
            ilog.write("ally_pick_fc", 5, "following the flag carrier %s (%.0f yd)", tostring(m(st.fc.unit, "get_name") or "?"),
                st.fc.dist)
        end
        return st.fc
    end
    local best, bs, cur, cs = nil, nil, nil, nil
    local gbest, gbs = nil, nil                      -- 2.13.1: the best ally inside a group
    local cur_key = st.ally_guid ~= nil and tostring(st.ally_guid) or nil
    for _, a in ipairs(st.allies) do
        local key = a.guid ~= nil and tostring(a.guid) or nil
        local is_cur = key ~= nil and key == cur_key
        local paused = is_cur and a.party == true and t - (st.moved_t[key] or -1e9) <= KEEP_PAUSE_S
        if (followable(a) or paused) and not (key and (st.ally_ban[key] or 0) > t) then
            local sc = ally_score(a)
            if not bs or sc > bs then best, bs = a, sc end
            local gsc = sc + GROUP_TIER * math.min(a.nearby or 0, 6)       -- 2.25.0: the bigger group first
            if grouped(a) and (not gbs or gsc > gbs) then gbest, gbs = a, gsc end
            if is_cur then cur, cs = a, sc end
        end
    end
    -- 2.13.1: a group in sight - its best member is the choice (a lone ally is passed over)
    if gbest then best, bs = gbest, ally_score(gbest) end
    -- 2.11.2: a followed ally is kept at least KEEP_MIN_S (no swap on score jitter);
    -- 2.13.1: past that, a lone followed ally always gives way to a group
    local young = t - (st.ally_since or -1e9) < KEEP_MIN_S
    if cur then
        if young then return cur end
        local cur_lone = not grouped(cur)
        if not (cur_lone and gbest) and cs >= bs - STICKY then return cur end
    end
    if best and best ~= cur then
        ilog.write("ally_pick", 5, "following %s (%s, %d allies near it, %.0f yd)%s", tostring(m(best.unit, "get_name") or "?"),
            best.party and "party / raid" or "battleground", best.nearby or 0, best.dist,
            grouped(best) and " - a group" or " - no group in sight")
    end
    return best
end

-- 2.29.0 RAID PACK (user: "Remove distance between positions, just use intelligent pathing to
-- follow raid pack, then use intelligent targeting logic to attack the best target"). No
-- followed player and no Follow distance any more: the PACK is the biggest cluster of raid
-- members (each within CLUSTER_YD of the anchor), the nearer one on a tie; its goal is the
-- member standing closest to the pack's centre (a spot on the navmesh), walked through navsm's
-- gated Sentinel walk. Inside PACK_IN_YD of the centre the bot stands with them (walks again
-- past PACK_OUT_YD). The pack changes at most every KEEP_MIN_S (the 2.25.0 30 s rule) unless
-- it broke up (fewer than 2 left near its old centre). Our flag carrier in sight IS the pack.
-- 2.64.0 (user: port from Desktop\BG\bg_movement.lua fight_point, which scores each party
-- member by friends + enemies around it): a cluster also scores the enemy players within
-- PACK_FIGHT_YD of its anchor, PACK_FIGHT_PTS each and at most PACK_FIGHT_MAX of them. One
-- enemy is worth less than one more ally (100), so a big group still wins over a small
-- one, but between two groups of about the same size the bot joins the one that is
-- fighting instead of the one standing at a flag or a graveyard.
-- 3.10.0 (user 2026-12-06: "Keep the player closer to the party members. Eat and Drink closer
-- to party members"): every pack is stood with inside PACK_IN_YD and walked to again past
-- PACK_OUT_YD (the ordinary pack used the 10 yd Follow distance + 3 = 13 yd). Raid members who
-- stand still but moved within HOLD_RECENT_S (holding a node, a flag room, a choke) are a pack
-- too when nobody is fighting or moving - before, nobody counted and the bot walked away to the
-- objective or stood alone. A member never seen moving (away from keyboard) still does not count.
-- Resting: under the rest threshold, the bot first walks to within REST_NEAR_YD of the pack and
-- eats / drinks there; seated, it gets up only when the pack is past REST_LEAVE_YD.
local PACK_IN_YD, PACK_OUT_YD, PACK_KEEP_YD = 6, 10, 25
local PACK_FIGHT_YD, PACK_FIGHT_PTS, PACK_FIGHT_MAX = 30, 60, 4
-- 3.20.0 (user 2026-12-13: "Check logs player swapping pathing too much not completing a path"; log
-- 2026-12-13 20:09 WSG: a new 1-player "pack" every 3-4 s, alternating ends of the map 200-360 yd away,
-- every swap a new walk). The followed ally (its GUID) is kept for KEEP_MIN_S whatever its pack size or
-- state; after that a pack replaces it only with PACK_SWITCH_PTS more score (half a member: a pack one
-- bigger still wins, a lone ally only when 100 yd nearer); the
-- distance counts PACK_DIST_PTS per yd (was 0.2: 300 yd cost 60, less than one enemy at the cluster).
local PACK_SWITCH_PTS, PACK_DIST_PTS = 50, 0.5
M.PACK_SWITCH_PTS, M.PACK_DIST_PTS = PACK_SWITCH_PTS, PACK_DIST_PTS
local HOLD_RECENT_S = 45
local REST_NEAR_YD, REST_LEAVE_YD = 8, 20
M.PACK_IN_YD, M.PACK_OUT_YD, M.HOLD_RECENT_S = PACK_IN_YD, PACK_OUT_YD, HOLD_RECENT_S
M.REST_NEAR_YD, M.REST_LEAVE_YD = REST_NEAR_YD, REST_LEAVE_YD
M.PACK_FIGHT_YD, M.PACK_FIGHT_PTS, M.PACK_FIGHT_MAX = PACK_FIGHT_YD, PACK_FIGHT_PTS, PACK_FIGHT_MAX

local function make_pack(members)
    local n = #members
    if n == 0 then return nil end
    local cx, cy, cz = 0, 0, 0
    for _, b in ipairs(members) do cx, cy, cz = cx + b.pos.x, cy + b.pos.y, cz + (b.pos.z or 0) end
    local c = { x = cx / n, y = cy / n, z = cz / n }
    local goal, gd = nil, nil
    for _, b in ipairs(members) do
        local d = (b.pos.x - c.x) ^ 2 + (b.pos.y - c.y) ^ 2
        if not gd or d < gd then goal, gd = b, d end
    end
    return { members = members, n = n, center = c, unit = goal.unit, pos = goal.pos, guid = goal.guid }
end

local function flat(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end

--- 2.64.0: enemy players within PACK_FIGHT_YD of `pos`, at most PACK_FIGHT_MAX.
local function fight_at(pos)
    local n = 0
    for _, e in ipairs(st.enemies) do
        if e.pos and flat(pos, e.pos) <= PACK_FIGHT_YD then n = n + 1 end
    end
    return n > PACK_FIGHT_MAX and PACK_FIGHT_MAX or n
end

--- The raid pack to be with (st.pack), or nil when no living ally is in sight.
local route_lookups, next_route_lookup, route_match = {}, 0, nil

local function match_key()
    local map, instance = core.get_map_id(), core.get_instance_id()
    if type(map) == "number" and type(instance) == "number" then
        return tostring(map) .. ":" .. tostring(instance)
    end
end

local function pack_distance(ally, t)
    local match = match_key()
    if route_match ~= match then route_lookups, next_route_lookup, route_match = {}, 0, match end
    local axiom = require("axiom")
    local c, origin = axiom.client(), m(follow.me(), "get_position")
    if not match or not c or not origin or not ally.guid then return ally.dist end
    local cached = route_lookups[ally.guid]
    if cached and cached.client == c and t - cached.at < 5
        and flat(ally.pos, cached.pos) < 10 and flat(origin, cached.from) < 10 then
        if cached.estimated then return (ally.dist + cached.distance) / 2 end
        return cached.distance or ally.dist
    end
    if t >= next_route_lookup then
        next_route_lookup = t + 0.8
        for guid, row in pairs(route_lookups) do
            if t - row.at >= 5 then route_lookups[guid] = nil end
        end
        local guid = ally.guid
        local row = {at = t, pos = {x = ally.pos.x, y = ally.pos.y, z = ally.pos.z},
            from = {x = origin.x, y = origin.y, z = origin.z}, client = c}
        route_lookups[guid] = row
        axiom.walk_distance(c, origin, ally.pos, function(ok, result)
            if not ok or not result or match_key() ~= match or axiom.client() ~= c
                or route_lookups[guid] ~= row then return end
            local current = m(follow.me(), "get_position")
            if not current or flat(current, row.from) >= 10 then return end
            if result.reached and type(result.distance) == "number" then
                row.distance = result.distance
            elseif result.cut and type(result.distance) == "number" and type(result.left) == "number" then
                row.distance, row.estimated = result.distance + result.left, true
            end
        end)
    end
    return ally.dist
end

-- 3.24.0 (user 2026-12-13: "navigate and follow a warrior or paladin, If raid has no warrior or Paladin then
-- follow Hunter looking for enemy targets to attack"): with no carrier of ours to escort, the pack to follow is a
-- LEADER - a raid Warrior or Paladin, else a raid Hunter (alive, not banned); the best-scored one of the best
-- class tier (ally_score: in combat, moving, allies near it, the nearer). A leader is kept while it is still of
-- the best tier in sight; only then the 3.20.0 raid pack. Enemies are leashed to the leader (off_leash).
local LEAD_TIER = { [1] = 1, [2] = 1, [3] = 2 }      -- Warrior, Paladin; Hunter
M.LEAD_TIER = LEAD_TIER
local function class_lead(t)
    local best, bs, btier, cur = nil, nil, nil, nil
    for _, a in ipairs(st.allies) do
        local tier = LEAD_TIER[tonumber(a.class_id) or -1]
        local key = a.guid ~= nil and tostring(a.guid) or nil
        if tier and a.party == true and a.pos and alive(a.unit) and not (key and (st.ally_ban[key] or 0) > t) then
            local sc = ally_score(a)
            if not btier or tier < btier or (tier == btier and sc > bs) then best, bs, btier = a, sc, tier end
            if key and key == st.lead_guid then cur = a end
        end
    end
    if cur and LEAD_TIER[tonumber(cur.class_id)] == btier then return cur end
    if best and tostring(best.guid) ~= tostring(st.lead_guid) then
        ilog.write("lead_" .. tostring(best.guid), 5, "following %s %s (%.0f yd) - %s", btier == 1 and "the" or "the Hunter",
            tostring(m(best.unit, "get_name") or "?"), best.dist,
            btier == 1 and "a Warrior / Paladin in the raid" or "no Warrior or Paladin in the raid")
    end
    st.lead_guid = best and best.guid or nil
    return best
end
M._class_lead = class_lead

local function pick_pack(t)
    local fc = st.fc or st.fc_any                         -- 2.30.0: our carrier up to FC_SEEK_YD
    if fc and fc.pos and not st.carrying then
        st.pack = { members = { fc }, n = 1 + (fc.nearby or 0), center = fc.pos, unit = fc.unit,
            pos = fc.pos, guid = fc.guid, fc = true }
        return st.pack
    end
    -- 3.26.0 (user 2026-12-15): in Alterac Valley the raid member IN FRONT of us moving toward the
    -- AV objective (av.lua A.lead) is followed; the trip length to the objective keeps the ride
    if not st.carrying then
        local AV = require("av")
        if AV.active() then
            local mp = m(follow.me(), "get_position")
            local lead = AV.lead(st.allies, mp, t, alive)
            if lead then
                local goal = AV.goal()
                if goal and mp then mount.hint_trip(AV.flat(mp, goal), t) end
                st.pack = { members = { lead }, n = 1 + (lead.nearby or 0), center = lead.pos, unit = lead.unit,
                    pos = lead.pos, guid = lead.guid, av_lead = true, row = lead }
                return st.pack
            end
        end
    end
    local lead = (M.CLASS_LEAD and not st.carrying) and class_lead(t) or nil      -- 3.24.0
    if lead then
        st.pack = { members = { lead }, n = 1 + (lead.nearby or 0), center = lead.pos, unit = lead.unit,
            pos = lead.pos, guid = lead.guid, lead = lead.class_id }
        return st.pack
    end
    local list, moving, holding = {}, {}, {}
    for _, a in ipairs(st.allies) do
        if a.party == true and a.pos and alive(a.unit) then
            if a.combat == true then list[#list + 1] = a
            elseif a.moving == true or a.moved_recently == true then moving[#moving + 1] = a
            elseif a.guid ~= nil and t - (st.moved_t[tostring(a.guid)] or -1e9) <= HOLD_RECENT_S then
                holding[#holding + 1] = a                        -- 3.10.0: standing at a spot, not AFK
            end
        end
    end
    local priority = "combat"
    if #list == 0 then list, priority = moving, "moving" end
    if #list == 0 then list, priority = holding, "holding" end
    if #list == 0 then st.pack = nil return nil end
    local prev = st.pack
    local function score_of(a)
        local members = {}
        for _, b in ipairs(list) do if flat(a.pos, b.pos) <= CLUSTER_YD then members[#members + 1] = b end end
        local fight = fight_at(a.pos)                             -- 2.64.0: enemies at this cluster
        -- the size first, then the fight there, then the nearer
        return #members * 100 + fight * PACK_FIGHT_PTS - pack_distance(a, t) * PACK_DIST_PTS, members, fight
    end
    -- 3.20.0 the followed ally: found again by GUID in any of the three lists (fighting, moving, holding)
    -- every candidate ally once (list may BE the moving / holding table)
    local all, seen = {}, {}
    for _, l in ipairs({ list, moving, holding }) do
        for _, a in ipairs(l) do
            local k = tostring(a.guid)
            if not seen[k] then seen[k] = true all[#all + 1] = a end
        end
    end
    local anchor = nil
    if prev and prev.guid and not prev.fc then
        -- 2.93: a fight takes priority at once - while allies fight, only a fighting ally is kept
        for _, l in ipairs({ priority == "combat" and list or all }) do
            for _, a in ipairs(l) do
                if tostring(a.guid) == tostring(prev.guid) then anchor = a break end
            end
            if anchor then break end
        end
    end
    local function keep(a)
        local members = {}
        for _, b in ipairs(all) do if flat(a.pos, b.pos) <= CLUSTER_YD then members[#members + 1] = b end end
        local kp = make_pack(members)
        kp.unit, kp.pos, kp.guid = a.unit, a.pos, a.guid          -- the same ally stays the goal
        kp.priority, kp.fight = priority, fight_at(a.pos)
        st.pack = kp
        return kp
    end
    -- the 30 s rule: the ally followed is kept (alone or not, fighting or not) while it is in sight
    if anchor and t - (st.pack_since or -1e9) < KEEP_MIN_S then return keep(anchor) end
    local best, bscore, bfight = nil, nil, 0
    for _, a in ipairs(list) do
        local score, members, fight = score_of(a)
        if not bscore or score > bscore then best, bscore, bfight = members, score, fight end
    end
    -- after it: only a clearly better pack replaces the ally followed (one more member's worth)
    if anchor then
        local kn = 0
        for _, b in ipairs(all) do if flat(anchor.pos, b.pos) <= CLUSTER_YD then kn = kn + 1 end end
        local kscore = kn * 100 + fight_at(anchor.pos) * PACK_FIGHT_PTS - pack_distance(anchor, t) * PACK_DIST_PTS
        if not bscore or bscore < kscore + PACK_SWITCH_PTS then
            st.pack_since = t                                     -- another KEEP_MIN_S with it
            return keep(anchor)
        end
    end
    local pack = make_pack(best)
    pack.fight, pack.priority = bfight, priority
    if not prev or not prev.center or prev.fc or flat(prev.center, pack.center) > PACK_KEEP_YD then
        st.pack_since = t
        ilog.write("pack_pick", 5, "raid pack: %d players around %s (%.0f yd)%s", pack.n,
            tostring(m(pack.unit, "get_name") or "?"), flat(pack.pos, m(follow.me(), "get_position") or pack.pos),
            bfight > 0 and string.format(" - %d enemies there", bfight) or "")
    end
    st.pack = pack
    return pack
end
M.pack = function() return st.pack end

--- 2.3.6: an enemy player within Attack range (any - immune too).
local function enemy_in_cast_range(reach)
    local e = st.enemies[1]
    if e and e.dist <= (tonumber(reach) or CAST_RANGE_DEFAULT) then return e end      -- 2.11.3: hardcoded reach
    return nil
end

-- 2.32.0 THE OBJECTIVE WHEN NOBODY IS IN SIGHT (Desktop\Helper pvp.lua +
-- data/pvp_points.lua): no raid member in sight and not at a graveyard (there the
-- group resurrects together - wait for it) -> walk (Sentinel route legs) to the
-- battleground's objective for our side instead of standing at "waiting".
-- Instance map ids: 489 Warsong Gulch, 529 Arathi Basin, 30 Alterac Valley.
-- Dest [1] = the Alliance's (get_battlefield_arena_faction 1), [2] = the Horde's (0).
local BG_DEST = {
    [489] = { { x = 1151.25, y = 1463.42, z = 310.7 }, { x = 1350.12, y = 1463.01, z = 323.41 } },   -- outside the enemy tunnel
    [30] = { { x = -1432.88, y = -316.0, z = 89.6 }, { x = 837.30, y = -370.1, z = 29.78 } },        -- the enemy base
    [529] = { { x = 992.13, y = 1025.0, z = -43.0 }, { x = 992.13, y = 1025.0, z = -43.0 } },        -- the centre
}
local BG_GY = {
    [489] = { { 1474.0, 1422.5, 241.6 }, { 1049.0, 1385.2, 340.8 } },
    [529] = { { 1211.5, 781.5, -82.7 }, { 1354.5, 1270.3, -11.1 }, { 1211.9, 1166.4, -55 }, { 1196.8, 786.09, -83 },
        { 785.2, 1198.6, 14.32 }, { 1006, 972, -42 }, { 815.1, 784, -57 } },
    [30] = { { 673.16, -370.11, 29.78 }, { 73.02, -497.8, 48.75 }, { -208.4, -107.56, 78.92 }, { -533.62, -406.38, 49.66 },
        { -1091.74, -252.49, 57.65 }, { 820.23, -497.12, 100.45, 200 }, { -157.124, 32.541, 77.05, 200 } },   -- [4] = radius (the caves)
}
local GY_YD = 60
local function objective_dest(mp)
    local okm, map = pcall(core.get_map_id)
    local row = okm and BG_DEST[map] or nil
    if not row or not mp then return nil end
    for _, g in ipairs(BG_GY[map] or {}) do
        if math.sqrt((mp.x - g[1]) ^ 2 + (mp.y - g[2]) ^ 2) < (g[4] or GY_YD) then return nil end
    end
    local okf, fac = pcall(core.game_ui.get_battlefield_arena_faction)
    if not okf then return nil end
    if fac == 1 then return row[1] end
    if fac == 0 then return row[2] end
    return nil
end
M._objective_dest = objective_dest

--- 2.3.5: stand still - unless a roam walk (never idle) is running.
local function hold(t)
    if st.roam and t < st.roam.till then return end
    navsm.hold_idle("hold")
end

-- 2.23.0 FLEE (restedXP_questing 4.14.0 improvement 3, same thresholds): FLEE_HP %
-- health or less with FLEE_N+ enemy players within FLEE_YD yd (the scan's own
-- list - players are the threats here) -> Sentinel's flee path (navsm.flee,
-- away from all of them) walked through navsm.go_to for FLEE_TIME s, at most
-- once per FLEE_GAP s. Nothing is attacked while it runs; H.common still runs
-- (PvP trinket out of a stun, Gift of the Naaru). Auto BG had no low-health
-- retreat of its own to hook into (rest.lua eats under 10 % out of combat only;
-- the Ghost Wolf disengage is the shaman rotation's melee step-away).
local FLEE_HP, FLEE_N, FLEE_YD, FLEE_TIME, FLEE_GAP, FLEE_WAIT = 20, 3, 10, 5.0, 45.0, 2.0
M.FLEE_HP, M.FLEE_N, M.FLEE_YD = FLEE_HP, FLEE_N, FLEE_YD
local flee = { until_t = 0, t = -1e9, pending = false, pending_t = 0, point = nil, sent = false }
M._flee = flee                          -- read by the tests
M._fight_range = fight_range            -- read by the tests (2.65.0)

--- True while fleeing (asked, or the flee walk runs).
local function flee_check(me, t)
    if flee.pending and t - flee.pending_t > FLEE_WAIT then flee.pending = false end   -- no answer
    if flee.pending then return true end
    if t < flee.until_t then
        if flee.point and not flee.sent then
            flee.sent = navsm.go_to(flee.point, "flee: overwhelmed", t) == true
        end
        return true
    end
    flee.point = nil
    if (t - flee.t) < FLEE_GAP then return false end
    local hp = H.hp(me)
    if type(hp) ~= "number" or hp > FLEE_HP then return false end
    local threats = {}
    for _, e in ipairs(st.enemies) do
        if e.dist <= FLEE_YD and e.pos and alive(e.unit) then threats[#threats + 1] = { x = e.pos.x, y = e.pos.y, z = e.pos.z } end
    end
    if #threats < FLEE_N then return false end
    local mp = m(me, "get_position")
    if not mp then return false end
    flee.t, flee.pending, flee.pending_t = t, true, t
    local asked = navsm.flee(mp, threats, function(point)
        flee.pending = false
        if point then
            flee.point, flee.sent, flee.until_t = point, false, now() + FLEE_TIME
            ilog.info("flee: %.0f%% health, %d enemy players within %d yd - to (%.0f, %.0f)", hp, #threats, FLEE_YD,
                point.x or 0, point.y or 0)
        end
    end)
    if not asked then flee.pending = false return false end
    return true
end
M._flee_check = flee_check

--- One tick inside the battleground (fight / regroup).
-- 2.29.0: the pre-2.29 regroup (one followed ally at the Follow distance; holds for enemies
-- nearby) - kept only behind M.PACK_FOLLOW = false (the older tests); the product follows
-- the raid pack.
M.PACK_FOLLOW = true
M.CLASS_LEAD = true          -- 3.24.0: follow a Warrior / Paladin, else a Hunter (pick_pack)
local function legacy_regroup(me, t, fighting, engage, rot)
    local reach = st.reach
    -- 2.3.6: an enemy within casting range: every follow / roam walk paused now
    local close = enemy_in_cast_range(reach)
    if close then
        st.roam, st.following = nil, false
        navsm.hold_idle("enemy in casting range")
        upkeep(me)
        st.note = string.format("Enemy %s %.0f yd - following paused", tostring(m(close.unit, "get_name") or "?"), close.dist)
        return "paused"
    end

    -- 2.3.2: an enemy player within 50 yd: no ally following at all
    local near = st.enemies[1]
    if near and near.dist <= math.max(M.NO_FOLLOW_YD, engage) then
        hold(t)
        upkeep(me)
        st.note = string.format("Enemy %s %.0f yd - not following allies",
            tostring(m(near.unit, "get_name") or "?"), near.dist)
        return "holding"
    end

    -- the ally to follow: scored (2.3.6); one idle for IDLE_S is swapped
    local ally = pick_ally(t)
    if ally and tostring(ally.guid) ~= tostring(st.ally_guid) then      -- 2.11.2: string compare
        st.ally_guid, st.ally_pos, st.ally_still_t, st.ally_since = ally.guid, ally.pos, t, t
    elseif ally then
        local ap = st.ally_pos
        if ap and ally.pos and math.sqrt((ap.x - ally.pos.x) ^ 2 + (ap.y - ally.pos.y) ^ 2) > 3 then
            st.ally_pos, st.ally_still_t = ally.pos, t
        elseif st.ally_still_t and t - st.ally_still_t >= IDLE_S then
            st.ally_ban[tostring(ally.guid)] = t + IDLE_BAN
            ilog.info("%s idle for %d s - following another ally", tostring(m(ally.unit, "get_name") or "?"), IDLE_S)
            st.ally_guid = nil
            return "switching"
        end
    end
    if not ally then
        hold(t)
        rot.tick(ctx_for(me, nil, t, false))
        st.note = "No moving party / raid member in sight - waiting"
        return "waiting"
    end
    local near = tonumber(opts.follow_yd()) or 8
    -- 2.3.6: start past Follow distance + FOLLOW_SLACK, stop at Follow distance
    if ally.dist <= near or (not st.following and ally.dist <= near + FOLLOW_SLACK) then
        st.following = false
        -- 2.7.0: the follower stands inside 3 yd (not while a roam walk runs: one owner)
        if fighting then hold(t) elseif not (st.roam and t < st.roam.till) then follow_unit(me, ally, "ally", t, false) end
        rot.tick(ctx_for(me, nil, t, false))
        st.note = "With " .. tostring(m(ally.unit, "get_name") or "?")
        return "grouped"
    end
    st.following = true
    if fighting then
        upkeep(me)
        follow_unit(me, ally, "ally (in combat)", t, true)
        st.note = string.format("In combat - to %s  %.0f yd", tostring(m(ally.unit, "get_name") or "?"), ally.dist)
        return "regroup_combat"
    end
    if ally.dist > (tonumber(opts.mount_over()) or 60) then
        if type(rot.before_travel) == "function" and rot.before_travel(me, t) then return "recall" end
        -- 3.16.0: no mount here - the walk is sent with mount = true (navsm / mount.want_ride)
        -- and AXIOM stops at an outdoor get-on point (mount_here, mount.ride_tick)
    end
    upkeep(me)
    follow_unit(me, ally, "ally", t, false)
    st.note = string.format("To %s  %.0f yd", tostring(m(ally.unit, "get_name") or "?"), ally.dist)
    return "regroup"
end

-- 3.26.0 (user 2026-12-15: "Engage enemy targets with other raid members DO NOT attack a large group
-- alone"): an enemy standing with LARGE_GROUP or more enemy players (itself included, within GROUP_YD
-- of it) is attacked only with support - raid members within SUPPORT_YD of us, so that we are no more
-- than one fewer than them (and never with nobody). Flag carriers / enemies on our carrier are always
-- taken; an enemy already hitting us in reach is fought back. Otherwise the bot goes back to the raid
-- (its pack / AV leader) or holds, and attacks when the raid is there.
M.GROUP_YD, M.LARGE_GROUP, M.SUPPORT_YD = 15, 3, 30
function M._outnumbered(me, row)
    if not row or not row.pos or flagged(row) then return false, 0, 0 end
    local group = 0
    for _, e in ipairs(st.enemies) do
        if e.pos and alive(e.unit) and flat(e.pos, row.pos) <= M.GROUP_YD then group = group + 1 end
    end
    if not find(st.enemies, row.guid) then group = group + 1 end         -- the game target, not scanned
    if group < M.LARGE_GROUP then return false, group, 0 end
    local allies = 0
    for _, a in ipairs(st.allies) do
        if a.party == true and alive(a.unit) and (tonumber(a.dist) or 999) <= M.SUPPORT_YD then allies = allies + 1 end
    end
    return (allies == 0 or allies + 1 < group - 1), group, allies
end

local function tick_inner(me, t)
    if scan(me, t) then flags(me) end -- carrier aura scan shares the visible-object cadence
    -- Carrier destinations survive target switches and temporary attack immunity.
    -- Defend our nearer threatened carrier; otherwise recover our flag first.
    local objective = not st.carrying and (st.efc or st.fc_any) or nil
    if objective and st.fc_any and st.fc_threat and st.fc_any.dist < objective.dist then
        objective = st.fc_any
    end
    WT.tick(me)                         -- 2.35.0: WSG tracks validated against Sentinel
    pcall(MESH.tick, me)                -- 2.41.0: the WSG structural mesh (nodes resolved + proved)
    -- 2.47.0 RAID MESSAGES: every enemy player seen is remembered by guid, and the rogue
    -- count goes out once, ANNOUNCE_AT s after the gates open. tick_inner only runs
    -- inside a battleground (bg.tick calls pvp.tick there), so that is the whole gate.
    do
        -- 2.64.1 (audit): the key was map:get_instance_id, but get_instance_id is the
        -- instance MAP id (489 for every Warsong Gulch), so from the second match on the
        -- key never changed and the rogue count was never announced again. bg.lua's count
        -- of battlegrounds entered this session changes with every match.
        local okm, mid = pcall(core.get_map_id)
        local bgm = package.loaded["bg"]
        local okn, no = false, nil
        if type(bgm) == "table" and type(bgm.match_no) == "function" then okn, no = pcall(bgm.match_no) end
        pcall(CHAT.match, tostring(okm and mid or "?") .. ":" .. tostring(okn and no or "?"))
        pcall(CHAT.tick, t, not H.aura(me, "Preparation"), st.enemies)
    end
    pcall(WR.tick, me, st.carrying, st.fc_any, st.efc)   -- 2.36.0: carries / enemy carrier / corpse runs recorded
    local rot = rotation(me)
    if not (rot and rot.stationary_combat) and not H.casting(me) and flee_check(me, t) then
        if flee.point and t < flee.until_t then
            pcall(H.common, ctx_for(me, nil, t, true, false))
        end
        st.note = "Fleeing - low health, outnumbered"
        return "fleeing"
    end
    local engage = tonumber(opts.engage()) or 50
    local reach, nuke = fight_range(me)
    st.reach = reach                    -- 2.11.3: the hardcoded cast reach (roam_target reads it)

    -- the kill of the previous target
    -- 2.10.1 (log 20:33: "engaging Pestilance" ~100 times a second): the player's
    -- target was not in our scan list, so it was dropped and engaged again every tick.
    -- Dropped now only when it is dead / invalid, or neither listed nor the player's target.
    local tgt_now = m(me, "get_target")
    local listed = st.target_guid ~= nil and find(st.enemies, st.target_guid) ~= nil
    local still_target = st.target ~= nil and follow.same(tgt_now, st.target) and m(st.target, "is_valid") == true
        and m(st.target, "is_dead") ~= true
    if st.target_guid ~= nil and not listed and not still_target then
        if st.target and m(st.target, "is_valid") == true and m(st.target, "is_dead") == true then
            st.kills = st.kills + 1
            M.stats.kills = M.stats.kills + 1
            if type(M.on_kill) == "function" then pcall(M.on_kill) end
            ilog.info("killed %s - looking for the next enemy, else the closest ally",
                tostring(m(st.target, "get_name") or "?"))
        end
        st.target, st.target_guid = nil, nil
    end

    -- 3.26.0 ALTERAC VALLEY (av.lua): the gates open - out of the start cave first, nothing else
    -- (resting, healing, following) until outside; outside, the chosen / preferred mount before
    -- following the raid member in front toward the objective
    local AV = require("av")
    local in_av = AV.active()
    local prep = in_av and H.aura(me, "Preparation") ~= nil
    if in_av then
        local bgm = package.loaded["bg"]
        local okn, no = false, nil
        if type(bgm) == "table" and type(bgm.match_no) == "function" then okn, no = pcall(bgm.match_no) end
        AV.match(okn and no or "?")
        local goal, e1 = AV.goal(), st.enemies[1]
        local fight_here = e1 ~= nil and e1.dist <= (tonumber(reach) or 30) and H.attackable(me, e1.unit)
        if goal and not fight_here and not H.casting(me) and AV.in_cave(me, t, prep) then
            navsm.route_to(goal, "AV objective: out of the cave", t)
            upkeep(me)
            M.stats.av_cave = (M.stats.av_cave or 0) + 1
            st.note = "Alterac Valley - out of the cave first"
            return "av_cave"
        end
    end
    -- 3.10.0: the raid pack read before targeting, so the pack leash (off_leash) is current
    if M.PACK_FOLLOW then pick_pack(t) end
    -- 2.4.0 (user #9): health or mana under 10 %, out of combat and no enemy
    -- within Engage range: eat / drink to 50 % (an enemy coming in ends it)
    do
        local e1 = st.enemies[1]
        if not objective and m(me, "is_in_combat") ~= true and not (e1 and e1.dist <= engage) then
            -- 3.10.0: eat / drink beside the raid pack - walk to it first, get up when it leaves
            if M.PACK_FOLLOW and rest.wants(me, t) then
                local pack = pick_pack(t)
                local mp = m(me, "get_position")
                local dc = (pack and mp) and flat(mp, pack.pos) or 0
                local near = rest.seated(me) and REST_LEAVE_YD or REST_NEAR_YD
                if pack and dc > near and not H.casting(me) then
                    navsm.route_to(pack.pos, "to the raid pack to eat / drink", t, pack.unit)
                    st.following = true
                    st.note = string.format("To the raid pack to rest (%d players)  %.0f yd", pack.n, dc)
                    return "rest_regroup"
                end
            end
            if rest.tick(me, t) then
                navsm.hold_idle("resting")
                st.note = "Resting (eat / drink)"
                return "resting"
            end
        elseif rest.active() then
            rest.reset()
        end
    end

    -- 2.10.0 (user spec): the enemy is player:get_target() when it is valid, alive
    -- and an enemy (is_enemy_with / can_attack); Auto BG's own pick (the visible
    -- enemies it scans - never get_all_objects) only when there is no such target
    local row = nil
    do
        local tg = m(me, "get_target")
        if tg ~= nil and m(tg, "is_valid") == true and m(tg, "is_player") == true and m(tg, "is_dead") ~= true
            and (m(me, "is_enemy_with", tg) == true or m(me, "can_attack", tg) == true) and H.attackable(me, tg)
            and not navsm.unreachable(m(tg, "get_guid")) then         -- 2.11.4: in range it is still taken (inr below)
            local tp = m(tg, "get_position")
            local found = find(st.enemies, m(tg, "get_guid"))
            if found then row = found
            elseif tp then
                local mp = m(me, "get_position")
                row = { unit = tg, pos = tp, guid = m(tg, "get_guid"), class_id = m(tg, "get_class"),
                    dist = mp and math.sqrt((tp.x - mp.x) ^ 2 + (tp.y - mp.y) ^ 2 + (tp.z - mp.z) ^ 2) or 99 }
            end
        end
    end
    -- 3.10.0: the game target ran out of reach and away from the raid pack - not chased alone
    if row and off_leash(row, reach, PACK_LEASH_KEEP_YD) then
        ilog.write("leash_" .. tostring(row.guid), 10, "%s at %.0f yd is over %d yd from the raid pack - not chased",
            tostring(m(row.unit, "get_name") or "?"), row.dist, PACK_LEASH_KEEP_YD)
        row = nil
    end
    -- 2.10.1 (user: "attack ANY close enemy target - do NOT follow when an enemy is
    -- within casting distance"): an enemy the opener reaches now beats the player's
    -- target out of range: the current one if in range, else the lowest health of
    -- those in range (2+), else the nearest in range
    do
        local oid_r = opener_id(rot, nuke)
        -- 2.20.0: in range AND attackable AND in sight - an enemy behind a wall, immune or
        -- held in a breakable CC is not where the damage goes; the best one that is, is
        local checked = {}
        local function reaches(e)
            if not e or not e.unit then return false end
            local key = tostring(e.guid)
            if checked[key] ~= nil then return checked[key] end
            checked[key] = false
            if not H.attackable(me, e.unit) then return false end
            -- Refresh candidate geometry now; do not wait for the roster scan
            -- when an already visible enemy crosses into attacking distance.
            local ep, mp = m(e.unit, "get_position"), m(me, "get_position")
            if ep and mp then
                e.pos = ep
                e.dist = math.sqrt((ep.x-mp.x)^2 + (ep.y-mp.y)^2 + (ep.z-mp.z)^2)
            end
            local ok_b, inr = pcall(opener_band, me, e.unit, e.pos, oid_r, reach, e.dist)
            if not (ok_b and inr == true) then return false end
            local oks, seen = pcall(H.in_sight, me, e.unit, oid_r or nuke)
            checked[key] = not oks or seen ~= false
            return checked[key]
        end
        local locked = find(st.enemies, st.target_guid)
            or (row and tostring(row.guid) == tostring(st.target_guid) and row)
        -- Range/LOS jitter starts a Sentinel approach, not a new target selection.
        if locked then
            reaches(locked) -- refresh geometry for the retained target
            if not H.attackable(me, locked.unit) or navsm.unreachable(locked.guid)
                or locked.dist > M.ENEMY_SCAN_YD + KEEP_EXTRA or M._los_lost(me, locked, t) then locked = nil end
        end
        -- Finish a vulnerable enemy we can hit now instead of chasing a healthy
        -- target. Once finishing one, keep it until dead, protected or out of reach.
        -- Never replace the target during a cast/channel or repeatedly after a heal.
        if not H.casting(me) and t - (st.finish_pick_t or -1e9) >= 3
            and not (locked and reaches(locked) and H.hp(locked.unit) <= KILL_HP) then
            local finish, finish_hp
            for _, e in ipairs(st.enemies) do
                if m(e.unit, "is_valid") == true then
                    local hp = H.hp(e.unit)
                    if hp > 0 and hp <= KILL_HP and (not finish_hp or hp < finish_hp)
                        and not navsm.unreachable(e.guid) and reaches(e) then
                        finish, finish_hp = e, hp
                    end
                end
            end
            if finish and tostring(finish.guid) ~= tostring(st.target_guid) then
                locked = finish
                st.finish_pick_t = t
                ilog.write("finish_" .. tostring(finish.guid), 3,
                    "finish target %s: %.0f%% health, %.0f yd, in attack range",
                    tostring(m(finish.unit, "get_name") or "?"), finish_hp, finish.dist)
            end
        end
        -- A chase lock must not carry us past an enemy we can fight here.
        -- Preserve the lock while it is attackable from this position; otherwise
        -- let the normal in-range ranking choose the encounter before travelling.
        -- 3.20.0 (same log: a new target every 2-3 s, each "out of reach or sight" at 36-39 yd): the
        -- lock is kept LOCK_GRACE_S after it was last in reach - a caster at max range and a strafing
        -- enemy cross the band edge every few updates; only a lock out of reach that long gives way
        -- (2.97 still holds: an enemy that ran LOCK_SLACK_YD past where it was last in reach is let go)
        if locked and reaches(locked) then
            st.lock_ok_guid, st.lock_ok_t, st.lock_ok_dist = tostring(locked.guid), t, locked.dist
        end
        local in_grace = locked and st.lock_ok_guid == tostring(locked.guid)
            and t - (st.lock_ok_t or -1e9) < LOCK_GRACE_S and locked.dist <= (st.lock_ok_dist or 0) + LOCK_SLACK_YD
        if locked and not in_grace and not reaches(locked) then
            for _, e in ipairs(st.enemies) do
                if not navsm.unreachable(e.guid) and reaches(e) then
                    locked = nil
                    break
                end
            end
        end
        local inr = {}
        if locked then
            inr[1] = locked
        else
            for _, e in ipairs(st.enemies) do
                if e.dist <= (M.ENEMY_SCAN_YD or 100) and reaches(e) then inr[#inr + 1] = e end
            end
        end
        st.attack_now = #inr > 0 and reaches(inr[1])
        if #inr > 0 and st.target_guid and tostring(inr[1].guid) ~= tostring(st.target_guid) then
            local cur0 = find(st.enemies, st.target_guid)
            if cur0 and not reaches(cur0) then
                local _, why = H.attackable(me, cur0.unit)
                ilog.write("swap_" .. tostring(cur0.guid), 3, "target %s: %s - swapping to the best attackable enemy",
                    tostring(m(cur0.unit, "get_name") or "?"), why or "out of reach or sight")
            end
        end
        if #inr > 0 then
            local cur = locked
            if cur and M._carrier_first(cur, inr) then cur = nil end              -- 3.24.0
            local pick
            if cur then
                pick = cur
            elseif m(me, "is_in_combat") == true then
                pick = inr[1] -- fresh acquisition; priority rules below choose the best candidate
            elseif #inr >= 2 then
                pick = inr[1]                                   -- out of combat: the lowest health in range
                for _, e in ipairs(inr) do if H.hp(e.unit) < H.hp(pick.unit) - 0.5 then pick = e end end
            else
                pick = inr[1]
            end
            -- 2.13.3 (user checklist: "prioritize healers, dangerous casters, vulnerable kill
            -- targets"): inside casting range, a kill target under KILL_HP % (lowest first),
            -- then an enemy casting a heal, beat the closest one (2.3.3 otherwise)
            -- 2.46.0 (user: "attack enemy based on the number of enemy targets"): the
            -- kill bar rises with the crowd. One on one, only a nearly dead enemy
            -- (KILL_HP) is worth leaving the closest target for. With more enemies in
            -- reach every one of them is hitting us, so finishing the weakest fastest is
            -- what cuts the incoming damage - each extra enemy raises the bar.
            local kill_bar = M.kill_hp_for(#inr)
            local kill, healer, kill_eff = nil, nil, nil
            for i = 1, (cur and 0 or #inr) do
                local e = inr[i]
                local hp = H.hp(e.unit)
                -- 2.21.0: a kill target with its defensives spent counts 15 % lower (Cooldown Tracker)
                local eff = hp + (H.defensive_up(e.unit) == true and 15 or 0)
                if hp < kill_bar and (not kill or eff < kill_eff) then kill, kill_eff = e, eff end
                if not healer then
                    local ci = H.cast_info(e.unit, me)
                    if ci and H.HEAL_NAMES[ci.name] then healer = e end
                end
            end
            -- 2.25.0 (user: "Always attack the enemy flag carrier, and protect the ally flag
            -- carrier"): in reach, the enemy flag carrier first, then the enemy on our carrier
            local efc_r = st.efc and find(inr, st.efc.guid) or nil
            local thr_r = st.fc_threat and find(inr, st.fc_threat.guid) or nil
            local pri = efc_r or thr_r or kill or healer
            local tac, tac_why = nil, nil
            if not cur and not pri then tac, tac_why = tactic_pick(inr) pri = tac end     -- 3.21.0
            -- 3.15.0: a rotation that scores targets (Enhancement: pvp_helper) replaces the
            -- kill / healer pick; the flag carriers still come first
            if not cur and not efc_r and not thr_r then
                local rp = rot_pick(me, inr, kill_bar)
                if rp then pri = rp end
            end
            if not cur and pri and pri ~= pick then
                local why = (pri == efc_r and "the enemy flag carrier") or (pri == thr_r and "on our flag carrier")
                    or (pri == tac and tac_why)
                    or (kill and string.format("a kill target at %.0f%% (bar %.0f%%, %d in reach)", H.hp(pri.unit),
                    kill_bar, #inr)) or "casting a heal"
                ilog.write("pri_" .. tostring(pri.guid), 3, "target %s: %s", tostring(m(pri.unit, "get_name") or "?"), why)
                pick = pri
            end
            row = pick
        end
    end
    -- Fight an enemy already in reach along the route. Otherwise prefer a
    -- carrier threat; the independent objective below still owns travel.
    do
        local efc, thr = st.efc, st.fc_threat
        local function ok(e) return e ~= nil and H.attackable(me, e.unit) end
        local function is(a, b) return a ~= nil and b ~= nil and tostring(a.guid) == tostring(b.guid) end
        local row_flag = st.attack_now and row ~= nil
        if not row_flag then
            local want = nil
            if ok(efc) and ok(thr) then want = (thr.dist < efc.dist) and thr or efc
            elseif ok(efc) then want = efc
            elseif ok(thr) then want = thr end
            if want and not is(row, want) then
                if not row or not st.attack_now or tostring(st.target_guid) ~= tostring(want.guid) then
                    ilog.write("flagpri_" .. tostring(want.guid), 5, "%s %s at %.0f yd - chasing it",
                        is(want, efc) and "enemy flag carrier" or "enemy on our flag carrier",
                        tostring(m(want.unit, "get_name") or "?"), want.dist)
                end
                row = want
            end
        end
    end
    -- 2.35.0 (user: "intelligent pathing logic in warsong gulch ... killing enemy player flag
    -- carrier"): the enemy carrier out of reach and running one of our base's tracks - go to
    -- the waypoint ahead of it that we reach first (cut it off) instead of chasing behind
    if row and st.efc and tostring(row.guid) == tostring(st.efc.guid) and not st.carrying
        and row.dist > (tonumber(reach) or 30) + 5 then
        local cut = WT.intercept(m(me, "get_position"), st.efc)
        local why = "cut off the enemy flag carrier"
        if not cut then
            -- 2.42.0: no validated track under the carrier - the mesh walks the way it
            -- still has to run and picks the node we reach first
            local mc = MESH.intercept(m(me, "get_position"), st.efc.pos or st.efc)
            if mc then cut, why = mc, "cut off the enemy flag carrier (mesh: " .. tostring(mc.name) .. ")" end
        end
        if cut then
            navsm.route_to(cut, why, t)
            upkeep(me)
            st.note = string.format("Cutting off the enemy flag carrier %s  %.0f yd", tostring(m(row.unit, "get_name") or "?"),
                row.dist)
            return "intercept"
        end
    end
    -- 2.25.0: our carrier hurt - a healer class heals it before anything else in reach
    if st.fc and st.fc.dist <= 40 and H.hp(st.fc.unit) < FC_HEAL_HP and m(st.fc.unit, "is_dead") ~= true then
        local hctx = ctx_for(me, nil, t, false, false)
        hctx.moving = m(me, "is_moving") == true
        hctx.allies = { st.fc }
        local who = H.heal_pick(hctx)
        if who and follow.same(who, st.fc.unit) and (st.heal_skip_until or 0) <= t then
            navsm.hold_idle("healing the flag carrier")
            if not hctx.moving then
                if H.heal_raid(hctx) then
                    ilog.write("heal_fc", 3, "healing our flag carrier %s at %.0f%%", tostring(m(who, "get_name") or "?"), H.hp(who))
                elseif not H.casting(me) then
                    st.heal_skip_until = t + HEAL_RETRY_S
                end
            end
            st.note = string.format("Healing the flag carrier %s %.0f%%", tostring(m(who, "get_name") or "?"), H.hp(who))
            return "healing"
        end
    end
    -- Route to the carrier, never an ordinary enemy outside attacking range.
    -- Encounters in attack range stop carrier travel until the fight is resolved;
    -- active casts finish before movement takes ownership again.
    if objective and not H.casting(me) and objective.dist > FC_LEASH
        and not st.attack_now then
        local escort = objective == st.fc_any
        if escort then pick_pack(t) end
        navsm.route_to(objective.pos, escort and "protect allied flag carrier" or "pursue enemy flag carrier", t, objective.unit)
        if row then st.target, st.target_guid = row.unit, row.guid end
        if st.attack_now and row then
            local ctx = ctx_for(me, row.unit, t, true, false)
            if not H.common(ctx) then rot.tick(ctx) end
        else upkeep(me) end
        ilog.write("carrier_route", 5, "%s %s at %.0f yd", escort and "protecting flag carrier" or "pursuing enemy flag carrier",
            tostring(m(objective.unit, "get_name") or "?"), objective.dist)
        st.note = string.format("%s flag carrier %s  %.0f yd", escort and "Protecting" or "Pursuing", tostring(m(objective.unit, "get_name") or "?"), objective.dist)
        return "to_fc"
    end
    row = row or choose(me, t, engage, reach)
    -- 2.20.0 HEAL WHILE NOTHING IS ATTACKABLE: no enemy attackable in reach and in sight,
    -- and we or an ally within 40 yd under HEAL_BELOW %: stand and heal until one is
    if not st.attack_now then
        local hctx = ctx_for(me, nil, t, false, false)
        hctx.moving = m(me, "is_moving") == true
        local who, whp = H.heal_pick(hctx)
        if who and (st.heal_skip_until or 0) <= t then
            navsm.hold_idle("healing - nothing attackable")
            if not hctx.moving then
                if H.heal_raid(hctx) then
                    ilog.write("heal_mode", 3, "no attackable enemy in reach - healing %s at %.0f%%",
                        tostring(m(who, "get_name") or "?"), whp)
                elseif not H.casting(me) then
                    -- 2.65.0: standing still and still no heal went out (no mana,
                    -- silenced, a form, no sight): not "healing" for a while, so
                    -- the enemies are approached instead of the bot freezing
                    st.heal_skip_until = t + HEAL_RETRY_S
                end
            end
            st.note = string.format("Healing %s %.0f%% - no attackable enemy", tostring(m(who, "get_name") or "?"), whp)
            return "healing"
        end
    end
    -- 2.9.0: the frozen ladder (step 3) asked for another target - only from our own enemy list
    if row and not st.attack_now and not objective and navsm.take_retarget() then
        for _, e in ipairs(st.enemies) do
            if e ~= row and tostring(e.guid) ~= tostring(row.guid) and alive(e.unit) and not H.immune(e.unit)
                and m(me, "is_enemy_with", e.unit) == true then
                ilog.info("frozen on %s - switching to %s", tostring(m(row.unit, "get_name") or "?"), tostring(m(e.unit, "get_name") or "?"))
                row = e
                st.pick_t = t
                break
            end
        end
    end
    -- 3.26.0: never a large enemy group alone (M._outnumbered) - back to the raid until it is here
    if row then
        local outn, grp, ally_n = M._outnumbered(me, row)
        local hit_back = st.attack_now and follow.same(m(row.unit, "get_target"), me)
        if outn and not hit_back then
            M.stats.outnumbered = (M.stats.outnumbered or 0) + 1
            ilog.write("outnumbered_" .. tostring(row.guid), 5,
                "%s is with %d enemy players and %d raid members are near me - not attacking a large group alone",
                tostring(m(row.unit, "get_name") or "?"), grp, ally_n)
            st.target, st.target_guid = nil, nil
            local pk = M.PACK_FOLLOW and st.pack or nil
            local mp = m(me, "get_position")
            if pk and pk.pos and mp and flat(mp, pk.pos) > PACK_IN_YD and not H.casting(me) then
                navsm.route_to(pk.pos, "large enemy group - back to the raid", t, pk.unit)
            else
                navsm.hold_idle("large enemy group - waiting for the raid")
            end
            upkeep(me)
            st.note = string.format("%d enemies together - waiting for the raid (%d near)", grp, ally_n)
            return "outnumbered"
        end
    end
    if row then
        if tostring(row.guid) ~= tostring(st.target_guid) and tostring(row.guid) ~= tostring(st.logged_guid) then
            st.logged_guid = row.guid
            M.stats.engages = M.stats.engages + 1
            ilog.info("engaging %s (%s) at %.0f yd, %.0f%% health", tostring(m(row.unit, "get_name") or "?"),
                tostring(spec.CLASS[row.class_id] or row.class_id), row.dist, H.hp(row.unit))
        end
        st.target, st.target_guid = row.unit, row.guid
        -- 2.10.0: in range = the opener's is_spell_in_range (and not inside its min
        -- range); the line of sight the game refused (pvp_rot LOS block) still walks closer
        local oid = opener_id(rot, nuke)
        local in_reach, maxr, minr = opener_band(me, row.unit, row.pos, oid, reach, row.dist)
        -- 2.66.0: WITHIN ATTACKING DISTANCE, geometrically as well. H.max_range (not
        -- the raw get_spell_max_range opener_band reads) so Lightning Bolt / Chain
        -- Lightning keep their 36 yd, and the melee / fallback reach when the band is 0.
        local cap = math.max(tonumber(oid and H.max_range(oid)) or 0, tonumber(maxr) or 0)
        if cap <= 0 then cap = math.max(tonumber(reach) or 0, MELEE_RANGE) end
        local cid = m(me, "get_class")
        local buffered = (cid == 5 or cid == 7 or cid == 8 or cid == 9 or cid == 11)
            and reach > MELEE_RANGE and maxr > MELEE_RANGE
        local position_cap = buffered and math.max(minr + 1, cap - APPROACH_INSIDE_YD) or cap
        local range_limit = buffered and cap or (cap + REACH_SLACK_YD)
        local enh = is_enh(me)
        if enh then                     -- 3.15.0: within 4 yd, measured, nothing added
            cap, range_limit = ENH_MELEE_YD, ENH_MELEE_YD
        end
        local strict = buffered or enh
        -- 3.17.0 (user: "Use Max range on enemy targets" - Frost Mage): a rotation with MAX_RANGE
        -- approaches to its spell's max range less MAX_RANGE_INSIDE, not APPROACH_INSIDE_YD inside
        if buffered and type(rot) == "table" and rot.MAX_RANGE == true then
            position_cap = math.max(minr + 1, cap - (tonumber(rot.MAX_RANGE_INSIDE) or 1.5))
        end
        if in_reach and row.dist > range_limit then
            in_reach = false
            ilog.write("reach_" .. tostring(row.guid), 5,
                "%s at %.0f yd - moving inside %.0f yd (spell maximum %.0f yd)",
                tostring(m(row.unit, "get_name") or "?"), row.dist, range_limit, cap)
        end
        -- 2.63.0 (user: "Player targeting reaction not quick enough"): the game
        -- target is selected HERE, the moment the chosen enemy is inside the
        -- opener's range band.
        --
        -- It used to happen only at the "fighting" branch below, behind four
        -- conditions at once: in reach AND line of sight AND the combat mover
        -- reporting ready AND navsm.client_busy() false - and client_busy is
        -- S.moving(c), so simply walking suppressed it. In a battleground the bot
        -- is walking most of the time, so the selection waited for a standstill
        -- that often came seconds after the enemy was already in range (and in
        -- the 2026-10-28 log, through every 6 s path-retry window as well).
        --
        -- Selecting is not moving: set_target steers nothing and owns no key, so
        -- it cannot fight Sentinel for the character - the AGENTS movement rules
        -- are about movement keys and travel, not about selection. Nor can it
        -- produce a bad cast: the rotation's own gate (pvp_rot H.ready) checks
        -- range, line of sight, resource and is_valid before anything is sent,
        -- so an early selection only means those checks start passing on the
        -- update the walk brings the enemy into range instead of one or more
        -- updates later. The call below in the fighting branch is left exactly
        -- as it was, for the case where the pick changes while standing still.
        if in_reach and m(me, "is_mounted") ~= true and not mount.in_travel_form(me)
            and not follow.same(m(me, "get_target"), row.unit)
            and H.in_sight(me, row.unit, oid or nuke) == true then              -- 3.22.0: never through a wall
            if select_enemy(row) then
                M.stats.early_targets = (M.stats.early_targets or 0) + 1
                ilog.write("target_" .. tostring(row.guid), 2, "target %s at %.0f yd (in the opener band)",
                    tostring(m(row.unit, "get_name") or "?"), row.dist)
            end
        end
        -- 2.16.0 GHOST WOLF (log 2026-10-24 13:51: "mount: Ghost Wolf" again 0.06 - 0.5 s after
        -- every "engaging X at 96 - 242 yd" - the form was cancelled the moment ANY enemy was
        -- picked, the far one was then passed over as unreachable, and the bot cast Ghost Wolf
        -- again, 2 s standing each time): the travel form / mount is kept while the enemy is
        -- out of reach and farther than the opener's range + DISMOUNT_SLACK_YD - the approach
        -- runs in the form (pvp_rot.H.cast casts nothing in it); it ends in reach.
        -- 3.16.0 (user: "dismounts when within 20 yards of enemy target"): off the mount / out of
        -- the travel form at ENEMY_DISMOUNT_YD, or sooner when a caster's opener already reaches
        if in_reach or row.dist <= ENEMY_DISMOUNT_YD then
            mount.dismount(me)
        end
        local sight = (in_reach and H.in_sight(me, row.unit, oid or nuke) == true) or false
        -- 2.66.0: the handoff waits for both to hold still (see HANDOFF above). `sight`
        -- itself is unchanged, so the approach goal below still closes in on an enemy
        -- in range with no line of sight.
        local hold_here = handoff_ok(row, in_reach, sight, cap, row.dist, strict)
        -- 2.66.0: an "in sight" nothing could actually check is worth knowing about -
        -- it is not held back (the bot must still fight when the rays are off), but it
        -- is the condition behind an approach that ends in "out of reach or sight".
        if hold_here and type(H.sight_sure) == "function" and H.sight_sure(row.unit) == false then
            ilog.write("los_unsure", 60,
                "line of sight to %s could not be verified (no game answer and the rays are off) - assumed clear",
                tostring(m(row.unit, "get_name") or "?"))
        end
        -- Approach five yards inside caster range, but attack as soon as the
        -- current position is in effective range. Without sight, approach closer.
        local goal_d = buffered and position_cap
            or (maxr > 0 and math.max(minr + 1, maxr - 1) or MELEE_APPROACH_YD)
        if enh then goal_d = ENH_APPROACH_YD end
        if in_reach and not sight then goal_d = math.max(minr + 1, math.min(goal_d, row.dist * NO_SIGHT_FACTOR)) end
        -- 3.17.0 KITE (Frost Mage): the target is a melee that is rooted / frozen / slowed within the
        -- rotation's kite band - walk back to max range (the approach point lies behind us, navsm backs
        -- off); the rotation casts instants and Blinks away while walking
        if hold_here and type(rot) == "table" and type(rot.kite) == "function" and m(me, "is_in_combat") == true then
            local okk, from = pcall(rot.kite, me, st.enemies)
            if okk and type(from) == "table" and tostring(from.guid) == tostring(row.guid) then
                hold_here = false
                goal_d = position_cap
                M.stats.kites = (M.stats.kites or 0) + 1
                ilog.write("kite_" .. tostring(row.guid), 3, "%s held / slowed at %.0f yd - back to %.0f yd",
                    tostring(m(row.unit, "get_name") or "?"), row.dist, goal_d)
            end
        end
        -- 2.13.3: no chase that abandons our carrier (an enemy over FC_CHASE yd from it), and
        -- none while we carry the flag ourselves - stay with the carrier / the group instead
        if not hold_here and not st.attack_now then
            local fc = st.fc_any
            local far_from_fc = fc and fc.pos and row.pos
                and math.sqrt((row.pos.x - fc.pos.x) ^ 2 + (row.pos.y - fc.pos.y) ^ 2) > FC_CHASE
            -- 2.25.0: the enemy flag carrier is always chased (it holds our flag)
            if st.efc and tostring(row.guid) == tostring(st.efc.guid) and not st.carrying then far_from_fc = false end
            if st.carrying or far_from_fc then
                if fc and fc.dist > FC_LEASH and not st.carrying then
                    navsm.go_to(fc.pos, "back to the flag carrier", t, fc.unit)
                elseif st.carrying and WT.carry_home(m(me, "get_position"), st.enemies) then
                    -- 2.35.0: the enemy flag home along the safest validated track
                    navsm.route_to(WT.advance(m(me, "get_position")) or row.pos, "carrying the flag home (track)", t)
                elseif st.carrying then
                    local grp = nil
                    for _, a in ipairs(st.allies) do if a.dist > 10 and (a.nearby or 0) >= 1 then grp = a break end end
                    if grp then navsm.go_to(grp.pos, "carrying the flag: to the group", t, grp.unit)
                    else navsm.hold_idle("carrying the flag") end
                else
                    navsm.hold_idle("guarding the flag carrier")
                end
                local cctx = ctx_for(me, row.unit, t, true, false)
                if not H.common(cctx) then rot.tick(cctx) end
                st.note = st.carrying and "Carrying the flag - not chasing" or "Guarding the flag carrier - not chasing"
                return "guarding"
            end
        end
        local aim = (not hold_here) and M.predict(me, row, cap) or nil          -- 3.23.0
        local ready, moving = navsm.combat({ unit = row.unit, pos = aim or row.pos, in_reach = hold_here, sight = hold_here, maxr = maxr,
            melee = maxr <= 0, enemies = st.enemies, dist = row.dist, reach = reach, approach = goal_d,
            cap = cap, strict_range = strict }, t)      -- 2.66.0: the attacking band navsm checks the claim against
        if ready and hold_here then
            -- the rotation starts on THIS update: target, face, cast
            -- 2.11.1: follow.same - a fresh get_target read need not be == (set_target every update)
            if not follow.same(m(me, "get_target"), row.unit) and not navsm.client_busy() then
                select_enemy(row)     -- the enemy, after follow stopped and the client idle
            end
            -- navsm.combat returns moving=false on COMBAT_HOLD. walking() is also
            -- true while a deferred stop, a follow flag, or gate.busy is set, which
            -- starved Elemental hard-casts (Lightning Bolt never left COMBAT_HOLD).
            local ctx = ctx_for(me, row.unit, t, moving, true)
            if not H.common(ctx) then rot.tick(ctx) end
            st.note = string.format("Fighting %s  %.0f yd", tostring(m(row.unit, "get_name") or "?"), row.dist)
            return "fighting"
        end
        local ctx = ctx_for(me, row.unit, t, true, false)
        if not H.common(ctx) then rot.tick(ctx) end
        st.note = string.format("%s %s  %.0f yd", in_reach and "No line of sight to" or "Closing on",
            tostring(m(row.unit, "get_name") or "?"), row.dist)
        return "closing"
    end

    local fighting = m(me, "is_in_combat") == true
    -- 2.35.0: carrying the enemy flag with no one to fight - home along the safest track
    if st.carrying then
        local home = WT.carry_home(m(me, "get_position"), st.enemies)
        if home then
            navsm.route_to(home, "carrying the flag home (track)", t)
            upkeep(me)
            st.note = "Carrying the flag home"
            return "carry_home"
        end
        -- 2.41.0: no validated track home - the mesh routes through the base structure
        local mr = MESH.route_home(m(me, "get_position"))
        if mr and mr[1] then
            navsm.route_to(mr[1], "carrying the flag home (mesh: " .. tostring(mr[1].name) .. ")", t)
            upkeep(me)
            st.note = "Carrying the flag home"
            return "carry_home"
        end
    end
    -- 2.13.3: in combat, our carrier drifting away: walk back to it (follow is out-of-combat only)
    if fighting and st.fc and st.fc.dist > FC_LEASH and not st.carrying then
        navsm.route_to(st.fc.pos, "back to the flag carrier", t, st.fc.unit)      -- 2.30.0: route legs
        upkeep(me)
        st.note = string.format("To the flag carrier %s  %.0f yd", tostring(m(st.fc.unit, "get_name") or "?"), st.fc.dist)
        return "to_fc"
    end
    -- out of combat: heal a hurt party / raid member nearby first
    if not fighting then
        local hctx = ctx_for(me, nil, t, false, false)
        hctx.moving = m(me, "is_moving") == true
        if not hctx.moving and H.heal_party(hctx) then
            st.note = "Healing an ally"
            return "healing"
        end
    end

    if not M.PACK_FOLLOW then return legacy_regroup(me, t, fighting, engage, rot) end
    -- 2.29.0 RAID PACK: no hold for an enemy nearby that is not the target, no Follow
    -- distance - with the pack, moving as it moves; the best target is attacked (above) the
    -- moment there is one
    local pack = pick_pack(t)
    if not pack and not fighting then
        -- 2.35.0: alone at our graveyard - defend the flag room (the corpse-run track)
        local run = WT.corpse_run(m(me, "get_position"))
        if run then
            navsm.route_to(run, "corpse run to the flag room (track)", t)
            upkeep(me)
            st.note = "Back to our flag room"
            return "corpse_run"
        end
        -- 2.41.0: no validated corpse-run track - the mesh routes back to our flag room
        local mr = MESH.route_home(m(me, "get_position"))
        if mr and mr[1] then
            navsm.route_to(mr[1], "back to our flag room (mesh: " .. tostring(mr[1].name) .. ")", t)
            upkeep(me)
            st.note = "Back to our flag room"
            return "corpse_run"
        end
    end
    if pack and WT.walking("corpse") then WT.stop() end      -- 2.35.0: a pack in sight - with it
    if not pack then
        -- 2.32.0: the objective for our side (not at a graveyard - the group resurrects there)
        local mp0 = m(me, "get_position")
        local dest = objective_dest(mp0)
        local prep = H.aura(me, "Preparation")
        if dest and prep then dest = nil end                             -- the gates are still shut
        -- 2.42.0 OFFENCE: no objective listed for this battleground - in Warsong Gulch
        -- go for the enemy flag. The mesh answers only there, and only once its nodes
        -- are converted, bounds-checked and proved against Sentinel.
        if not dest and not prep then
            local ef = MESH.route_enemy_flag(mp0)
            local last = ef and ef[#ef]
            if last then dest = { x = last.x, y = last.y, z = last.z } end
        end
        if dest and mp0 and flat(mp0, dest) > 20 then
            -- 3.16.0: mounting is AXIOM's mount_here on this walk (mount.want_ride)
            -- 2.42.0: walk there through the base's structure (ramp / tunnel / midfield)
            -- instead of straight at it. The objective itself is unchanged: the distance
            -- and mount decisions above still read `dest`, only the next step is the mesh's.
            local step = (MESH.route_to_pos(mp0, dest) or {})[1]
            navsm.route_to(step or dest, step and ("to the objective (mesh: " .. tostring(step.name) .. ")")
                or "nobody in sight: to the objective", t)
            upkeep(me)
            st.note = string.format("No raid member in sight - to the objective (%.0f yd)", flat(mp0, dest))
            return "objective"
        end
        hold(t)
        rot.tick(ctx_for(me, nil, t, false))
        st.note = "No raid member in sight - waiting"
        return "waiting"
    end
    local mp = m(me, "get_position")
    local dc = mp and flat(mp, pack.pos) or 99
    local stop_distance, resume_distance = PACK_IN_YD, PACK_OUT_YD     -- 3.10.0: every pack, not 10 / 13 yd
    -- 3.26.0: an AV leader on the move is never waited for - walk where it will be (av.lua A.aim)
    local av_moving = pack.av_lead and pack.row and (pack.row.moving == true or pack.row.moved_recently == true)
    if av_moving then stop_distance, resume_distance = 2, 2 end
    if dc <= stop_distance or (not st.following and dc <= resume_distance) then
        st.following = false
        navsm.hold_idle("in the raid pack")
        rot.tick(ctx_for(me, nil, t, false))
        st.note = pack.fc and string.format("With the flag carrier %s", tostring(m(pack.unit, "get_name") or "?"))
            or string.format("In the raid pack (%d players)", pack.n)
        return "grouped"
    end
    st.following = true
    if not fighting and dc > (tonumber(opts.mount_over()) or 60) then
        if type(rot.before_travel) == "function" and rot.before_travel(me, t) then return "recall" end
        -- 3.16.0: mounting is AXIOM's mount_here on this walk (mount.want_ride)
    end
    upkeep(me)
    -- (the goal is the member nearest the centre - it moves with them; navsm retargets at
    -- most once a second, Sentinel re-plans without stopping)
    -- 3.0.0: Sentinel move_to the pack (navsm.route_to) - choose() searches the walk for enemies
    if pack.av_lead then
        -- not mounted yet and the trip is long: the walk heads for the objective (the leader's own way)
        -- with mount = true (mount.hint_trip / want_ride), so AXIOM stops at the first outdoor get-on
        -- point (mount_here) and mount.ride_tick casts the chosen / preferred mount - never a walk we stop
        -- (the 3.16.0 rule); mounted, the leader is followed
        local goal = AV.goal()
        if goal and not fighting and AV.want_mount(me, mp, opts.mount_over(), M.enemy_within) then
            mount.hint_trip(flat(mp, goal), t)
            navsm.route_to(goal, "AV objective (mount up, then follow the raid)", t)
            st.note = string.format("Alterac Valley - riding out behind %s", tostring(m(pack.unit, "get_name") or "?"))
            return "av_ride"
        end
        navsm.route_to(av_moving and AV.aim(pack.row) or pack.pos, "AV lead (raid member toward the objective)", t, pack.unit)
        st.note = string.format("Alterac Valley - following %s  %.0f yd", tostring(m(pack.unit, "get_name") or "?"), dc)
        return fighting and "regroup_combat" or "av_follow"
    end
    navsm.route_to(pack.pos, pack.fc and "the flag carrier" or "raid pack", t, pack.unit)
    st.note = pack.fc and string.format("To the flag carrier %s  %.0f yd", tostring(m(pack.unit, "get_name") or "?"), dc)
        or string.format("To the raid pack (%d players)  %.0f yd", pack.n, dc)
    return fighting and "regroup_combat" or "regroup"
end

-- 2.29.0: standing in the pack is where the bot belongs - the never-idle roam only when
-- there is no raid member in sight at all
local IDLE_STATES = { waiting = true }
local LEGACY_IDLE = { holding = true, waiting = true, grouped = true, paused = true }   -- PACK_FOLLOW false

--- 2.3.5: the player to walk to after standing ROAM_S s.
local function roam_target()
    for _, e in ipairs(st.enemies) do
        if not H.immune(e.unit) then return e end
    end
    -- 2.3.6: no walk to an ally while any enemy is in casting range
    if enemy_in_cast_range(st.reach) then return nil end
    for _, a in ipairs(st.allies) do
        -- 2.12.2 (log 2026-10-21 20:59: "standing 6 s - walking to Lagoo (16 yd)" every few
        -- seconds with Follow distance 17): a roam ends inside the Follow distance, so a
        -- target already inside it was a walk that ended at once - only one past it
        local min_yd = math.max(ROAM_MIN_YD, (M.PACK_FOLLOW and PACK_OUT_YD or (tonumber(opts.follow_yd()) or 8)) + FOLLOW_SLACK)   -- 2.29.0: no Follow distance
        if a.dist > min_yd and followable(a) then return a end    -- 2.4.0: a moving party / raid member
    end
    return nil
end

--- One tick inside the battleground. Returns a short state for the status panel.
function M.tick(me, t)
    target_attempted = false
    t = t or now()
    local what = tick_inner(me, t)
    if not (M.PACK_FOLLOW and IDLE_STATES or LEGACY_IDLE)[what] then
        st.idle_since, st.roam = nil, nil
        return what
    end
    local fighting = m(me, "is_in_combat") == true
    -- a roam walk under way: keep after that player (2.3.6: never with an enemy in casting range)
    if st.roam and what == "paused" then st.roam = nil end
    if st.roam then
        local row = find(st.enemies, st.roam.guid) or find(st.allies, st.roam.guid)
        if t >= st.roam.till or not row or row.dist <= (M.PACK_FOLLOW and PACK_IN_YD or (tonumber(opts.follow_yd()) or 8)) then
            st.roam, st.idle_since = nil, t
            return what
        end
        upkeep(me)
        follow_unit(me, row, "roam (never idle)", t, fighting)
        st.note = string.format("Not idle - to %s  %.0f yd", tostring(m(row.unit, "get_name") or "?"), row.dist)
        return "roaming"
    end
    local busy = navsm.own_walk() or m(me, "is_moving") == true or H.casting(me)
    if busy then
        st.idle_since = nil
        return what
    end
    st.idle_since = st.idle_since or t
    if t - st.idle_since < ROAM_S then return what end
    local row = roam_target()
    if not row then return what end
    ilog.info("standing %d s - walking to %s (%.0f yd)", ROAM_S, tostring(m(row.unit, "get_name") or "?"), row.dist)
    st.roam = { guid = row.guid, till = t + ROAM_MAX_S }
    M.stats.roams = (M.stats.roams or 0) + 1
    upkeep(me)
    follow_unit(me, row, "roam (never idle)", t, fighting)
    st.note = string.format("Not idle - to %s  %.0f yd", tostring(m(row.unit, "get_name") or "?"), row.dist)
    return "roaming"
end

function M.note() return st.note end
function M.kills() return st.kills end
function M.target() return st.target end
function M.enemies() return st.enemies end
function M.allies() return st.allies end

function M.reset()
    local elemental = package.loaded["rot_shaman_elemental"]
    if type(elemental) == "table" and type(elemental.reset) == "function" then elemental.reset() end
    st.target, st.target_guid, st.enemies, st.allies, st.prev, st.scan_t = nil, nil, {}, {}, {}, -1e9
    st.pick_t, st.ally_guid, st.ally_pos, st.ally_still_t = -1e9, nil, nil, nil
    st.finish_pick_t = nil
    st.under, st.seen_t, coords_lib = {}, {}, nil                    -- 3.22.0
    st.lead_guid = nil                                               -- 3.24.0
    local av = package.loaded["av"]
    if type(av) == "table" and type(av.reset) == "function" then av.reset() end      -- 3.26.0
    st.pack, st.pack_since = nil, -1e9
    st.fc, st.fc_any, st.fc_threat, st.efc, st.carrying = nil, nil, nil, nil, false
    st.attack_now = false
    st.note = "-"
    st.idle_since, st.roam = nil, nil
    st.following, st.ppos = false, {}
    st.heal_skip_until = nil                                            -- 2.65.0
    hand.guid, hand.since, hand.held = nil, nil, false                  -- 2.66.0: the handoff
end

return M
