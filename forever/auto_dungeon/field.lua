-- ============================================================================
-- Auto Dungeon - field.lua: the party, the enemies around it and where to
-- stand while following. Split out of main.lua (audit S1, 2026-11-28) so the
-- update loop stays well inside Lua 5.1's 60-upvalue / 200-local limits.
-- main.lua calls M.init once with its helpers; nothing here moves the player.
-- ============================================================================
local M = {}
local safe, unit, alive, distance, hp
local izi, evade, vec3
local follow_names, heal_limit
local has_interrupts, interruptible
local trails = {}

--- d: safe, unit, alive, distance, hp, izi, evade, vec3, follow_names,
--- heal_limit, has_interrupts(), interruptible(enemy)
function M.init(d)
    safe, unit, alive, distance, hp = d.safe, d.unit, d.alive, d.distance, d.hp
    izi, evade, vec3 = d.izi, d.evade, d.vec3
    follow_names, heal_limit = d.follow_names, d.heal_limit
    has_interrupts, interruptible = d.has_interrupts, d.interruptible
end

--- Forget the allies' trails (a new map / instance, or the run stopped).
function M.reset_trails() trails = {} end
--- The trails table (tests).
function M.trails() return trails end

local raid_cache = { at = -1, objects = {} }
function M.party(me, raid)
    local list, known = {me}, {}
    local assigned_tank
    local id = unit(me, "get_guid")
    if id then known[id] = true end
    local function add(u)
        if not alive(u) then return end
        local guid = unit(u, "get_guid")
        if guid and not known[guid] then
            known[guid] = true
            list[#list+1] = u
        end
    end
    for _, u in ipairs(safe(izi.party, 75) or {}) do add(u) end
    for _, entry in ipairs(safe(core.object_manager.get_party_members) or {}) do
        if entry.is_online ~= false then
            local object = entry.object or (entry.unit_token and safe(core.object_manager.get_object_from_guid, entry.unit_token))
            add(object)
            if entry.role == "TANK" and not assigned_tank then
                -- 0.67.0: the GUID too, compared whenever both sides have one (AGENTS.md section 4); the name stays
                -- the identity while the tank is out of sight (no unit)
                assigned_tank = { name = entry.name, unit = alive(object) and object or nil,
                    guid = alive(object) and unit(object, "get_guid") or nil }
            end
        end
    end
    if raid then
        local now = safe(core.time) or 0
        if now >= raid_cache.at then
            raid_cache.at, raid_cache.objects = now + 1, {}
            for i = 1, 40 do
                local object = safe(core.object_manager.get_object_from_guid, "raid" .. i)
                if object then raid_cache.objects[#raid_cache.objects + 1] = object end
            end
        end
        for _, object in ipairs(raid_cache.objects) do add(object) end
    end
    return list, known, assigned_tank
end

--- 0.10.16: follow_tank (user: "auto set the tank to follow") - the party's tank is the
--- follow target everywhere, ahead of the Follow priority names.
function M.priorities(members, origin, in_instance, follow_tank)
    local leader, leader_score, injured, injury = nil, -math.huge, nil, 1
    local preferred, order = {}, 0
    for name in (follow_names:get_text() or ""):gmatch("[^,;\n]+") do
        local key = name:match("^%s*(.-)%s*$"):lower()
        if key ~= "" and not preferred[key] then
            order = order + 1
            preferred[key] = order
        end
    end
    local preferred_rank, tank_leader, tank_score = nil, nil, -math.huge
    for i, ally in ipairs(members) do
        local pos, guid = unit(ally, "get_position"), unit(ally, "get_guid")
        local in_fight = unit(ally, "is_in_combat") == true
        local assigned_role = unit(ally, "get_group_role")
        local assigned_tank = assigned_role == 0
        local tank = assigned_tank or ((assigned_role == nil or assigned_role == -1) and unit(ally, "is_tank") == true)
        local target = in_fight and unit(ally, "get_target")
        local enemy_guid = i > 1 and alive(target) and unit(target, "get_guid")
        if pos and distance(origin, pos) <= 1600 then
            local fraction = hp(ally)
            local score = fraction - (tank and 0.07 or 0)
            if fraction * 100 < heal_limit:get() and score < injury then injured, injury = ally, score end
        end
        if i > 1 and guid and pos then
            local score = (assigned_tank and 300 or tank and 150 or 0) + (in_fight and 35 or 0)
                + (enemy_guid and 10 or 0) - math.sqrt(distance(origin, pos))
            local name = unit(ally, "get_name")
            local rank = type(name) == "string" and preferred[name:lower()]
            if (in_instance or follow_tank) and tank and score > tank_score then
                tank_leader, tank_score = ally, score
            end
            if rank and (not preferred_rank or rank < preferred_rank) then
                leader, preferred_rank = ally, rank
            elseif not preferred_rank and score > leader_score then
                leader, leader_score = ally, score
            end
        end
    end
    -- A name the user put in the follow priority wins over the tank guess
    -- for FOLLOWING; the tank guess is returned too, for the enemy to attack.
    if follow_tank and tank_leader then return tank_leader, injured, false, tank_leader end
    if preferred_rank then return leader, injured, true, tank_leader end
    return tank_leader or leader, injured, false, tank_leader
end

function M.observe_enemies(member_ids, origin, assist_guid, player_guid)
    local danger = {}
    local caster, caster_distance
    local pack, attacking_player, threats, hostiles = {}, 0, {}, {}
    for _, enemy in ipairs(safe(izi.enemies, 60) or {}) do
        if alive(enemy) then
            hostiles[#hostiles + 1] = enemy
            local pos = unit(enemy, "get_position")
            local id = unit(enemy, "get_guid")
            local victim = unit(unit(enemy, "get_target"), "get_guid")
            local cast_victim = unit(unit(enemy, "get_active_spell_target"), "get_guid")
            local engaged = unit(enemy, "is_in_combat") == true
                and ((victim and member_ids[victim]) or (cast_victim and member_ids[cast_victim]) or id == assist_guid or not victim)
            if engaged then
                pack[#pack + 1] = enemy
                if victim == player_guid then attacking_player = attacking_player + 1 end
                local on = (victim and member_ids[victim] and victim)
                    or (cast_victim and member_ids[cast_victim] and cast_victim) or nil
                threats[#threats + 1] = { unit = enemy, victim = on }
            end
            if pos and engaged and has_interrupts() then
                local d2 = distance(origin, pos)
                if d2 <= 1600 and (not caster_distance or d2 < caster_distance) and interruptible(enemy) then
                    caster, caster_distance = enemy, d2
                end
            end
            if pos and not engaged and (not assist_guid or id ~= assist_guid) then
                danger[#danger + 1] = pos
            end
        end
    end
    return danger, caster, pack, attacking_player, threats, hostiles
end

local function area_safe(x, y, z)
    return safe(function() return evade:is_point_safe(vec3.new(x, y, z)) end) == true
end

local UNPULLED_YD = 10
local function make_safe(danger, origin, escaping)
    return function(x, y, z)
        if not area_safe(x,y,z) and (not escaping or (x-origin.x)^2 + (y-origin.y)^2 > 25) then return false end
        -- 10 yd around an enemy that is not fighting yet (about its aggro
        -- range); 20 yd made the tank's own spot unsafe beside the next pack.
        for _, hostile in ipairs(danger) do
            if math.abs(hostile.z-z) < 6 and (hostile.x-x)^2 + (hostile.y-y)^2 < UNPULLED_YD * UNPULLED_YD then
                return false
            end
        end
        return true
    end
end

-- 0.14.0 LEADER TRAILS (user: "continuity around obstacles, floor changes, supported jumps and
-- safe drops"). Per ally GUID, at most TRAIL_MAX timestamped ground samples (copies, never the
-- unit's own vector), newest last:
--   * a sample every TRAIL_STEP yd, or sooner at a corner (heading turned CORNER_DEG or more
--     after CORNER_YD), so a hairpin keeps its bend;
--   * never an airborne one: game_object:is_falling (live stub game_object.lua:345, "including
--     the airborne part of a jump"), else movement flag 0x800 (:360, nil when unreadable -
--     unknown is not airborne). While airborne the last ground sample is marked `takeoff`;
--     the first ground sample after it is `landing`, whatever its distance. is_falling does
--     not tell a jump from a step off an edge: both are recorded the same way;
--   * flying or on a taxi (is_flying :344, is_on_taxi :355): not a walk, nothing recorded;
--   * a jump faster than TELEPORT_SPEED yd/s between two samples (a portal, Blink, a
--     summon) cuts the trail: everything before it is dropped, the new sample is `gap`;
--   * invalid positions (nil, NaN, infinite) are ignored; trails of allies gone TRAIL_TTL s
--     are forgotten. main.lua drops them all on a map / instance change (reset_trails).
M.TRAIL_MAX, M.TRAIL_STEP, M.TRAIL_TTL = 16, 3, 15
M.CORNER_YD, M.CORNER_DEG, M.TELEPORT_SPEED = 1.5, 40, 30
local FALLING_FLAG = 0x800

local function finite(p)
    if type(p) ~= "table" and type(p) ~= "userdata" then return false end
    local x, y, z = p.x, p.y, p.z
    return type(x) == "number" and type(y) == "number" and type(z) == "number"
        and x == x and y == y and z == z and math.abs(x) < 1e6 and math.abs(y) < 1e6 and math.abs(z) < 1e6
end

--- true / false, or nil when the client tells nothing (unknown is not "airborne").
function M.airborne(ally)
    local falling = unit(ally, "is_falling")
    if falling ~= nil then return falling == true end
    local flags = unit(ally, "get_movement_flags")
    if type(flags) == "number" then return math.floor(flags / FALLING_FLAG) % 2 == 1 end
    return nil
end

local function flat(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
end

local function turned(a, b, c)
    local ux, uy, vx, vy = b.x - a.x, b.y - a.y, c.x - b.x, c.y - b.y
    local lu, lv = math.sqrt(ux * ux + uy * uy), math.sqrt(vx * vx + vy * vy)
    if lu < 0.5 or lv < 0.5 then return false end
    local cos = (ux * vx + uy * vy) / (lu * lv)
    return cos <= math.cos(math.rad(M.CORNER_DEG))
end

local function remember(roster, safe_point, now)
    local seen = {}
    for i = 2, #roster do
        local ally = roster[i]
        local guid, p = unit(ally, "get_guid"), unit(ally, "get_position")
        if guid and finite(p) then
            seen[guid] = true
            local list = trails[guid] or {}
            trails[guid] = list
            local last = list[#list]
            local point = { x = p.x, y = p.y, z = p.z }
            local air = M.airborne(ally)
            if unit(ally, "is_flying") == true or unit(ally, "is_on_taxi") == true then
                if last then last.time = now end
            elseif air == true then
                if not list.air_since then
                    list.air_since = now
                    if last then last.takeoff = true end
                end
                if last then last.time = now end
            elseif list.air_since then
                -- a fall is fast and mostly down: the landing is never taken for a teleport
                list.air_since = nil
                list[#list + 1] = { point = point, time = now, landing = true }
            elseif last and flat(last.point, point) / math.max(now - last.time, 0.15) > M.TELEPORT_SPEED
                and flat(last.point, point) > 10 then
                -- a portal / Blink / summon: the old trail no longer leads to it
                for k = #list, 1, -1 do list[k] = nil end
                list[1] = { point = point, time = now, gap = true }
            elseif safe_point(p.x, p.y, p.z) then
                local moved = last and math.sqrt(distance(last.point, point)) or math.huge
                local prev = list[#list - 1]
                if not last or moved > M.TRAIL_STEP
                    or (moved >= M.CORNER_YD and prev and turned(prev.point, last.point, point)) then
                    list[#list + 1] = { point = point, time = now }
                else
                    last.time = now
                end
            end
            while #list > M.TRAIL_MAX do table.remove(list, 1) end
        end
    end
    for guid, list in pairs(trails) do
        local last = list[#list]
        if not seen[guid] and (not last or now - last.time > M.TRAIL_TTL) then trails[guid] = nil end
    end
end

-- spread: yards added to the spacing (audit I7). danger: unpulled enemies -
-- a trail point nearer to them than the leader is avoided (audit I6: casters
-- wait on the far side of the tank before a pull).
local function nearest(list, p)
    local best
    for _, d in ipairs(list or {}) do
        local g = distance(d, p)
        if not best or g < best then best = g end
    end
    return best
end
-- 0.14.0 FOLLOW POINT. Returns point, why (why "wait": keep any walk of ours going, start
-- none; nil: nothing to do, the caller may stop our walk).
--   * near = within `maximum` AND on our floor (|dz| <= FLOOR_DZ): a leader on the floor above
--     or below is never "near", however close it stands horizontally;
--   * the trail is read in ORDER, back from the leader: the goal is the sample `spacing` yd
--     of TRAIL (not straight line) behind it, and never one at or behind our own place on the
--     trail - a hairpin's other leg, though nearer, is never skipped to;
--   * the leader in the air (a jump or a drop): its takeoff spot while we are short of it,
--     else wait for the landing sample; its landing then becomes the goal like any sample,
--     and AXIOM decides with the walk's own jump / drop options whether we can follow;
--   * no usable trail: on our floor a point `spacing` yd short of the leader on the line to
--     us, else the leader's own (ground) position - never a height between two floors.
M.FLOOR_DZ, M.MINE_YD, M.LOOKAHEAD = 3, 4, 20
M.ROUTE_STEP_YD, M.ROUTE_MAX = 2, 40       -- 0.43.0: waypoint spacing and count of the tank-trail route
local function on_trail_index(list, origin)
    local best, best_d
    for i, sample in ipairs(list) do
        local p = sample.point
        if math.abs(p.z - origin.z) <= M.FLOOR_DZ then
            local d = distance(origin, p)
            if d <= 6 * 6 and (not best_d or d <= best_d) then best, best_d = i, d end
        end
    end
    return best or 0
end

--- 0.14.0: is the ally close enough to stay put? Within `yards` straight, on our floor, and -
--- when we stand on its trail - not more than twice that along the trail (a hairpin's other
--- leg, across a wall, is near only as the crow flies).
function M.near(ally, origin, yards, now)
    local pos, guid = unit(ally, "get_position"), unit(ally, "get_guid")
    if not finite(pos) or not finite(origin) then return false end
    if math.abs(pos.z - origin.z) > M.FLOOR_DZ or distance(origin, pos) > yards * yards then return false end
    local list = guid and trails[guid] or {}
    local mine = on_trail_index(list, origin)
    if mine == 0 then return true end
    local along, previous = 0, list[mine].point
    for i = mine + 1, #list do
        if now - list[i].time <= M.TRAIL_TTL then
            along = along + math.sqrt(distance(previous, list[i].point))
            previous = list[i].point
        end
    end
    along = along + math.sqrt(distance(previous, pos))
    return along <= 2 * math.max(yards, 1)
end

-- 0.84.0 (follow audit Phase 2, M1 "lead the tank"): `lead` = yards the WALKING leader covers in the next LEAD_S
-- (caller: encounter.catch_up). The goal is `spacing` behind where the leader will be, so along the trail it sits
-- `lead` yd nearer the leader (never past its newest sample), and a walking leader is never "near" here - the caller
-- keeps the walk going and AXIOM's re-aimed move_to never stops (walk-commands: "A new place does not stop the walk").
-- Logs 2026-12-12/13: a follow walk aimed at a stale spot behind a running tank arrived, stopped, and the gap grew.
M.LEAD_S, M.LEAD_MAX_YD = 0.75, 6
--- 0.87.0 (M5): the stand spots tried round a standing leader, radians off its back; M.spot_check is set by main.lua
M.SPOT_TURNS = { 0, math.pi / 3, -math.pi / 3 }
M.spot_check = nil
function M.lead_yd(speed)
    if type(speed) ~= "number" or speed ~= speed or speed <= 0 then return 0 end
    return math.min(M.LEAD_MAX_YD, speed * M.LEAD_S)
end
-- 0.87.0 (M6): `walled` = AXIOM's walk to the leader is much longer than the straight line: never "near"
local function follow_point(ally, origin, minimum, maximum, safe_point, now, spread, danger, hold, lead, walled)
    local pos, guid = unit(ally, "get_position"), unit(ally, "get_guid")
    if not finite(pos) or not guid then return end
    lead = (type(lead) == "number" and lead > 0) and lead or 0
    local same_floor = math.abs(pos.z - origin.z) <= M.FLOOR_DZ
    local separation = math.sqrt(distance(origin, pos))
    -- 0.50.0: `hold` (encounter.follow_hold): we are close enough within `hold` yd and the goal is
    -- between `minimum` and `hold` (plus the spread), so one walk covers the band instead of 2 yd of it
    if maximum > 0 and lead == 0 and not walled and M.near(ally, origin, hold or maximum, now) then return end
    local spacing = math.max(minimum, math.min(maximum, ((hold and minimum + hold or minimum + maximum) / 2) + (spread or 0)))
    -- 0.84.0: measured from where the leader will be
    local trail_min, trail_spacing = math.max(0, minimum - lead), math.max(0, spacing - lead)
    local list = trails[guid] or {}
    local fresh = {}
    for _, sample in ipairs(list) do
        if now - sample.time <= M.TRAIL_TTL then fresh[#fresh + 1] = sample end
    end
    local mine = on_trail_index(fresh, origin)
    local leader_gap = danger and nearest(danger, pos)
    local function usable(sample)
        local p = sample.point
        return distance(origin, p) > M.MINE_YD * M.MINE_YD and safe_point(p.x, p.y, p.z)
            and not (leader_gap and (nearest(danger, p) or math.huge) < leader_gap)
    end
    -- the leader in the air
    if list.air_since then
        for i = #fresh, mine + 1, -1 do
            if fresh[i].takeoff and usable(fresh[i]) then return fresh[i].point end
        end
        return nil, "wait"
    end
    if maximum == 0 then                   -- the hazard escape: the nearest usable trail sample
        -- 0.67.0 (audit N5): the NEAREST one (it returned the newest - where the tank stands, often through the hazard)
        local best, best_d
        for i = #fresh, 1, -1 do
            if usable(fresh[i]) then
                local d = distance(origin, fresh[i].point)
                if not best_d or d < best_d then best, best_d = fresh[i].point, d end
            end
        end
        return best
    end
    -- on the trail ourselves: the goal at most LOOKAHEAD yd of trail ahead of our place, so we
    -- walk the leader's corridor bend by bend (a hairpin's far leg is not the goal)
    local ahead, limit = {}, math.max(M.LOOKAHEAD, 2 * maximum)
    if mine > 0 then
        local run, from = 0, fresh[mine].point
        for i = mine + 1, #fresh do
            run = run + math.sqrt(distance(from, fresh[i].point))
            from = fresh[i].point
            ahead[i] = run
        end
    end
    -- in trail order, back from the leader
    local along, previous, chosen, chosen_i = 0, pos, nil, nil
    for i = #fresh, mine + 1, -1 do
        local p = fresh[i].point
        along = along + math.sqrt(distance(previous, p))
        previous = p
        -- never closer to the leader than `minimum` yd of trail (not onto the tank's own spot)
        if along >= trail_min and (ahead[i] or 0) <= limit and usable(fresh[i]) then
            chosen, chosen_i = fresh[i].point, i
            if along >= trail_spacing then break end
        end
    end
    if chosen then
        -- 0.43.0 (user: "follow the tank's exact path"): the samples between our place on the trail and
        -- the goal, in order, so the walk goes where the tank went and not straight across
        -- 0.85.0 (follow audit Phase 3, M4): a landing sample (the tank dropped or jumped) is always kept, and its
        -- index in the route is returned 4th, so nav.follow walks the takeoff -> landing leg with move_to's drop options
        local route, landing_at = {}, nil
        if mine > 0 and chosen_i then
            local from = fresh[mine].point
            for i = mine + 1, chosen_i do
                local p = fresh[i].point
                local landing = fresh[i].landing == true
                if math.abs(p.z - origin.z) <= 40
                    and (distance(from, p) >= M.ROUTE_STEP_YD ^ 2 or i == chosen_i or landing)
                    and safe_point(p.x, p.y, p.z) then
                    route[#route + 1] = p
                    if landing and not landing_at then landing_at = #route end
                    from = p
                end
            end
            while #route > M.ROUTE_MAX do
                table.remove(route, 1)
                if landing_at then landing_at = landing_at > 1 and landing_at - 1 or nil end
            end
        end
        if #route < 2 then return chosen, nil, nil, nil end
        return chosen, nil, route, landing_at
    end
    -- on the trail with nothing usable within the lookahead: the next usable sample ahead of
    -- us, never a straight line to the leader (that may cross a wall or a gap)
    if mine > 0 then
        for i = mine + 1, #fresh do
            if usable(fresh[i]) then return fresh[i].point end
        end
    end
    if same_floor then
        -- 0.21.0: a leader standing still faces the fight: the spot `spacing` yd BEHIND it
        -- (away from where it faces), not the point on the line to wherever we stand now
        local facing = unit(ally, "get_rotation")
        if type(facing) == "number" and facing == facing and math.abs(facing) < 1e4 then
            -- 0.87.0 (follow audit Phase 4, M5): behind, then 60 degrees to either side of the back; a spot AXIOM
            -- says is unreachable or on another floor (M.spot_check -> nav.spot_ok: false) is skipped, an unknown
            -- answer (nil) keeps the old choice
            for _, turn in ipairs(M.SPOT_TURNS) do
                local a = facing + turn
                local bx, by = pos.x - math.cos(a) * spacing, pos.y - math.sin(a) * spacing
                if safe_point(bx, by, pos.z)
                    and not (M.spot_check and M.spot_check({ x = bx, y = by, z = pos.z }, pos.z) == false) then
                    return vec3.new(bx, by, pos.z)
                end
            end
        end
        local fraction = spacing / math.max(separation, 0.01)
        local x = pos.x + (origin.x - pos.x) * fraction
        local y = pos.y + (origin.y - pos.y) * fraction
        if safe_point(x, y, pos.z) then return vec3.new(x, y, pos.z) end
    end
    if M.airborne(ally) ~= true and safe_point(pos.x, pos.y, pos.z) then return vec3.new(pos.x, pos.y, pos.z) end
    return nil, "wait"
end

M.area_safe, M.make_safe, M.remember, M.follow_point = area_safe, make_safe, remember, follow_point

return M
