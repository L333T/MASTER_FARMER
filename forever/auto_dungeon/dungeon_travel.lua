local data = require("travel_data")
local navigation = require("navigation")
local vec2 = require("common/geometry/vector_2")
local speed = require("travel_speed")
local taxi_route = require("taxi_route")
local rep_zones = require("rep_zones")
local enemy_players = require("enemy_players")
local M = {status = ""}
local job
-- 0.28.0 (corpse run): the request of the running entrance trip, kept so a death can put it back
local last_request, interrupted
local services = {}
local reported = {}
-- a follow trip ends this close to a player whose object we see (main follows it directly)
M.CAUGHT_UP = 60
local sides = {[1]="A",[3]="A",[4]="A",[7]="A",[11]="A",[95]="A",
    [2]="H",[5]="H",[6]="H",[8]="H",[10]="H",[96]="H"}
-- 0.6.6: a dungeon inside a faction capital (by its UI map) is only for that faction:
-- Stormwind (The Stockade), Ironforge (Hall of Thanes), Darnassus - Orgrimmar
-- (Ragefire Chasm), Thunder Bluff, Undercity (Ruins of Lordaeron).
local CAPITAL_SIDE = {[1453]="A",[1455]="A",[1457]="A",[1454]="H",[1456]="H",[1458]="H"}
-- AXIOM walk option `side` (documented: "alliance" or "horde"): whose towns count as road
local AXIOM_SIDE = {A="alliance", H="horde"}
local player_side = nil
M.sides, M.CAPITAL_SIDE = sides, CAPITAL_SIDE

-- 0.28.0 (user: "Check Player faction to ensure player doesnt attempt to run to wrong faction Flight Path"):
-- the character's own faction (game_object:get_faction_id, live stub: Alliance 1, Horde 0) decides which
-- flight points it may use; the race is only the fallback. Any other value is not trusted.
local function faction_side()
    local ok, id = pcall(function()
        local me = core.object_manager.get_local_player()
        if me and me:is_valid() then return me:get_faction_id() end
    end)
    if ok then
        if id == 1 then return "A" elseif id == 0 then return "H" end
    end
end
M.faction_side = faction_side

--- The player's race id (get_race_id): sets the faction the list and travel use.
function M.set_race(race) player_side = faction_side() or sides[race] end
--- "A", "H" or nil (faction and race unknown: nothing is filtered by faction, and no flight is used).
function M.side() return faction_side() or player_side end
local function safe(fn, ...)
    if type(fn) ~= "function" then return end
    local ok, a, b = pcall(fn, ...)
    if ok then return a, b end
    if not reported[a] then
        reported[a] = true
        if core.log_error then core.log_error("[Auto Dungeon travel] " .. tostring(a)) end
    end
end

local function world_point(ui_map, x, y, expected_map)
    local pos, map = safe(core.game_ui.get_world_pos_from_map_pos, ui_map, vec2.new(x / 100, y / 100))
    if not pos or type(pos.x) ~= "number" or type(pos.y) ~= "number" or pos.x ~= pos.x or pos.y ~= pos.y then return end
    if expected_map ~= nil and map ~= nil and map ~= 0 and map ~= expected_map then return end
    map = expected_map or map
    if map == 0 or map == 1 then return {x=pos.x, y=pos.y, z=0, map_id=map} end
end

--- `side` ("A" / "H", default: the side set_race gave) hides the other faction's capital dungeons,
--- also with show_all - their entrances are inside an enemy city.
function M.for_level(level, show_all, side)
    side = side or player_side
    local list = {}
    for _, row in ipairs(data.dungeons) do
        local owner = CAPITAL_SIDE[row[4]]
        if (show_all or (type(level) == "number" and level >= row[2] and level <= row[3]))
            and not (side and owner and owner ~= side) then
            list[#list + 1] = row
        end
    end
    return list
end

-- 0.9.0: flight points this character knows, learnt from every flight map opened (the map is
-- the only place the client says so: REACHABLE / CURRENT / DISTANT known, NONE not).
local known, known_file, known_loaded = {}, nil, nil
M.known = known
local FLIGHT_DIR = "master_farmer/products/auto_dungeon"
local function load_known(me)
    local ok, id = pcall(function() return me:get_guid() end)
    local file = FLIGHT_DIR .. "/flightpaths_" .. tostring(ok and id or "character"):gsub("[^%w%-]", "") .. ".txt"
    if known_loaded == file then return end
    known_loaded, known_file = file, file
    for k in pairs(known) do known[k] = nil end
    local text = safe(core.read_data_file, file)
    if type(text) == "string" then
        for state, name in text:gmatch("([01]) ([^\n]+)") do known[name] = state == "1" end
    end
end

local function save_known()
    if not known_file then return end
    local rows = {}
    for name, state in pairs(known) do rows[#rows + 1] = (state and "1 " or "0 ") .. name end
    table.sort(rows)
    safe(core.create_data_folder, "master_farmer")
    safe(core.create_data_folder, "master_farmer/products")
    safe(core.create_data_folder, FLIGHT_DIR)
    -- write_data_file appends: only write into a file create_data_file has just emptied
    if safe(core.create_data_file, known_file) == true then
        safe(core.write_data_file, known_file, table.concat(rows, "\n") .. "\n")
    elseif not reported["save " .. known_file] then
        reported["save " .. known_file] = true
        if core.log_error then
            pcall(core.log_error, "[Auto Dungeon travel] flight paths not saved: could not create " .. known_file)
        end
    end
end

--- The open flight map, recorded.
local function observe(api)
    local changed = false
    for i = 1, safe(api.num_nodes) or 0 do
        local name, kind = safe(api.node_name, i), safe(api.node_type, i)
        if type(name) == "string" and name ~= "" and name ~= "INVALID" and type(kind) == "string" and kind ~= "" then
            local state = kind ~= "NONE"
            name = name:lower()
            if known[name] ~= state then known[name], changed = state, true end
        end
    end
    if changed then save_known() end
end

-- 0.9.2: the world map we are on (0 Eastern Kingdoms, 1 Kalimdor, 530 Outland; inside an
-- instance its own map id). core.get_map_id() answers the ZONE's map in game (Wetlands
-- 1437), so every trip looked cross-continent and went by the faction dock again and again.
-- The live stub: get_instance_id is "also in the open world, where it is the continent".
function M.continent()
    local instance = safe(core.get_instance_id)
    if type(instance) == "number" then return instance end
    return safe(core.get_map_id)
end

-- 0.29.0: towns whose guards attack this character (reputation, or the other side's capital) on the maps of
-- this walk, for AXIOM's avoid_zones; nil when none
local function trip_zones(me, goal, now)
    local ok, zones = pcall(function()
        local maps = {}
        local here = M.continent()
        if type(here) == "number" then maps[here] = true end
        if type(goal) == "table" and type(goal.map_id) == "number" then maps[goal.map_id] = true end
        local pos = me and me.get_position and me:get_position()
        local list = rep_zones.zones(M.side(), maps, pos and pos.z, now)
        -- 0.31.0: Settings box "Avoid Enemy Faction Players"; off = the other faction's players are ignored
        if M.avoid_players == true and me then
            local near = enemy_players.zones(me, core.object_manager.get_all_objects(), function(u, name, ...)
                local f = u and u[name]
                if type(f) ~= "function" then return nil end
                local good, v = pcall(f, u, ...)
                if good then return v end
            end)
            if near then
                list = list or {}
                for _, z in ipairs(near) do list[#list + 1] = z end
            end
        end
        return list
    end)
    if ok then return zones end
end

local function service_candidates(kind, entrance, side)
    if not side then return {} end
    if not services[kind] then
        services[kind] = {}
        for id, faction, map, x, y in data[kind]:gmatch("(%d+) ([AHB]) (%d+) ([%d.]+) ([%d.]+)") do
            services[kind][#services[kind] + 1] = {tonumber(id), faction, tonumber(map), tonumber(x), tonumber(y)}
        end
    end
    local result = {}
    for _, row in ipairs(services[kind]) do
        if row[2] == side or row[2] == "B" then
            local p = world_point(row[3], row[4], row[5])
            if p and p.map_id == entrance.map_id then
                p.npc_id = row[1]
                p.distance = (p.x-entrance.x)^2 + (p.y-entrance.y)^2
                p.label = (kind == "repair" and "Repair vendor" or "Flight master") .. " #" .. row[1]
                result[#result + 1] = p
            end
        end
    end
    table.sort(result, function(a,b) return a.distance < b.distance end)
    while #result > 4 do result[#result] = nil end
    return result
end

local function position(unit)
    local ok, result = pcall(function()
        if unit:is_valid() then return unit:get_position() end
    end)
    if ok then return result end
end

local function gap(a,b)
    return (a.x-b.x)^2 + (a.y-b.y)^2
end

function M.cancel(message)
    local active = job
    job = nil
    if active then navigation.release() end
    if active and active.taxi_opened then safe(core.taxi and core.taxi.close) end
    speed.reset()
    if message then M.status = message end
end

function M.active() return job ~= nil end

--- The point the trip is heading for now (the entrance, a flight master...), or nil.
function M.goal() return job and job.points[job.index] or nil end

--- The character died on an entrance trip: stop it but remember it for resume_after_death.
function M.suspend_for_death(message)
    interrupted = (job and job.entrance and not job.party) and last_request or nil
    M.cancel(message)
end

--- Alive again after a corpse run: send the interrupted entrance trip again. True when it was started.
function M.resume_after_death()
    local request = interrupted
    interrupted = nil
    if not request or job then return false end
    if request[1] == "start" then M.start(request[2], request[3], request[4])
    else M.start_point(request[2], request[3], request[4], request[5]) end
    return job ~= nil
end

function M.forget_interrupted() interrupted = nil end
function M.party_active() return job ~= nil and job.party == true end

local function entrance_point(row)
    local world = data.entrances[row[1]]
    if world then
        return {map_id=world[1], x=world[2], y=world[3], z=world[4], known_height=true}
    end
    return world_point(row[4], row[6], row[7], row[5])
end

function M.has_world_entrance(row)
    return data.entrances[row[1]] ~= nil
end

function M.start(row, action, race)
    last_request, interrupted = action == "entrance" and { "start", row, action, race } or nil, nil
    M.cancel()
    local entrance = entrance_point(row)
    if not entrance then M.status = "Dungeon map coordinates unavailable." return end
    entrance.label = row[1] .. " entrance"
    local side = faction_side() or sides[race]
    local owner = CAPITAL_SIDE[row[4]]
    if side and owner and owner ~= side then
        M.status = row[1] .. " is inside an enemy capital."
        return
    end
    local points = action == "entrance" and {entrance} or service_candidates(action, entrance, side)
    if #points == 0 then M.status = "No matching destination for your faction." return end
    job = {points=points, index=1, side=side or player_side, phase="prepare",
        entrance=action == "entrance" and entrance or nil}
    M.status = "Preparing route to " .. points[1].label
end

--- map_pin: the point came from the world map (no height): it is asked for before the walk.
function M.start_point(point, race, preferred_flight, map_pin)
    last_request, interrupted = { "start_point", point, race, preferred_flight, map_pin }, nil
    M.cancel()
    point.label = point.label or "Dungeon entrance"
    point.known_height = not map_pin
    job = {points={point},index=1,side=faction_side() or sides[race] or player_side,phase="prepare",entrance=point,preferred_flight=preferred_flight}
    M.status = "Preparing route to " .. point.label
end

local function parse_names(names)
    local priorities, count = {}, 0
    for name in (names or ""):gmatch("[^,;\n]+") do
        local key = name:match("^%s*(.-)%s*$"):lower()
        if key ~= "" and not priorities[key] then count = count + 1 priorities[key] = count end
    end
    return priorities
end

--- 0.18.0: the set player - the first Follow priority name that is in the party and online,
--- or (no name set) the party's assigned tank. Returns the roster entry and whether it was
--- named; nil when there is nobody to follow.
function M.follow_target(names)
    local priorities = parse_names(names)
    local named = next(priorities) ~= nil
    local chosen, rank
    for _, member in ipairs(safe(core.object_manager.get_party_members) or {}) do
        if member.is_online ~= false then
            if named then
                local priority = type(member.name) == "string" and priorities[member.name:lower()]
                if priority and (not rank or priority < rank) then chosen, rank = member, priority end
            elseif member.role == "TANK" then
                chosen = chosen or member
            end
        end
    end
    return chosen, named
end

--- The world position of a roster entry: its object when in range, else the world map's
--- party dot (any range; hidden inside instances). nil when neither is given.
function M.member_point(member, map)
    local live = member.object and position(member.object)
    if live and map ~= nil then
        return {x=live.x,y=live.y,z=live.z,map_id=map,label=member.name or "party member",live=true}
    end
    if type(member.map_x) == "number" and type(member.map_y) == "number" and member.map_id
        and (member.map_x ~= 0 or member.map_y ~= 0) then
        local point = world_point(member.map_id, member.map_x * 100, member.map_y * 100)
        if point then point.label = member.name or "party member" return point end
    end
end

local function party_point(current, map)
    local roster = safe(core.object_manager.get_party_members) or {}
    local chosen, rank, tank, first_online
    for _, member in ipairs(roster) do
        if member.is_online ~= false then
            first_online = first_online or member
            if member.role == "TANK" then tank = tank or member end
            local priority = type(member.name) == "string" and current.names[member.name:lower()]
            if priority and (not rank or priority < rank) then chosen, rank = member, priority end
        end
    end
    if not chosen and next(current.names) then return nil, "No selected party member is online." end
    chosen = chosen or tank or first_online
    if not chosen then return nil, "No online party member is available." end
    local point = M.member_point(chosen, map)
    if point then return point end
    return nil, "Party location unavailable. The game may hide instance positions."
end

function M.goto_party(names)
    if M.party_active() then return end
    M.cancel()
    local priorities = parse_names(names)
    job = {party=true, names=priorities, phase="locate", index=1, points={}, side=player_side}
    M.status = "Locating party member"
end

--- 0.18.0: a Goto Party trip the run started by itself: it ends once the player is close
--- enough to be followed directly, or inside an instance.
function M.follow_party(names)
    M.goto_party(names)
    if job and job.party then job.follow = true end
end

--- 0.9.0: the flight point nearest the dungeon is not known - its flight master, to visit
--- on the way and learn it. nil when it is known, already visited this trip or has no
--- flight master in our data.
-- 0.26.0 (user: learn unknown flight paths on the way to the dungeon): besides the flight point
-- nearest the entrance, any unknown flight point whose master lies within DETOUR_YD of the straight
-- walk to the entrance is visited first; at most MAX_LEARN a trip.
local DETOUR_YD, MAX_LEARN = 100, 3
-- 0.32.0 (user: "Only navigate to flight paths that are on the way to the dungeon ... continue navigating to
-- dungeon unless a flight path on the way is less than 100 yards from the players position"): a flight master
-- is visited (to fly or to learn its path) only when it is within NEAR_FLIGHT_YD of the player AND on the way:
-- nearer the entrance than the player is, and a detour of at most DETOUR_YD over the straight walk.
local NEAR_FLIGHT_YD = 100
local function on_the_way(origin, master, entrance)
    -- (the entrance nearer than the master: walk on, the earlier 0.31.0 rule)
    return gap(origin, master) <= NEAR_FLIGHT_YD ^ 2 and gap(origin, master) <= gap(origin, entrance)
        and gap(master, entrance) <= gap(origin, entrance)
        and math.sqrt(gap(origin, master)) + math.sqrt(gap(master, entrance)) - math.sqrt(gap(origin, entrance)) <= DETOUR_YD
end
M.on_the_way = on_the_way
local function mark_learned(current)
    if not current.learning then return end
    current.tried = current.tried or {}
    current.tried[current.learning] = true
end

-- 0.73.0 (user 2026-12-12: "ALWAYS pick-up closest flight path to the dungeon if not known."): the faction's flight
-- point nearest the entrance is learnt on every trip it is still unknown, wherever the player starts - no 100 yd /
-- on-the-way limit and not counted in MAX_LEARN. Once per trip (current.tried), so a master that never shows the
-- map does not hold the trip.
local function dungeon_stop(current)
    local node = taxi_route.nearest(current.entrance, current.side)
    if not node or known[node.name] == true or (current.tried or {})[node.name] then return nil end
    local master = service_candidates("flight", node, current.side)[1]
    if not master or master.distance > 200 ^ 2 then return nil end
    master.label = "Flight master at " .. node.name .. " (learn the flight path nearest the dungeon)"
    master.learn = node.name
    return master
end
M.dungeon_stop = dungeon_stop

local function learn_stop(current, origin)
    if not current.entrance or not origin then return nil end
    if M.continent() ~= current.entrance.map_id then return nil end
    local tried, count = current.tried or {}, 0
    for _ in pairs(tried) do count = count + 1 end
    if count >= MAX_LEARN then return dungeon_stop(current) end
    local to = current.entrance
    local best, best_d
    for _, node in ipairs(taxi_route.unknown(current.entrance.map_id, current.side, known)) do
        if not tried[node.name] then
            local master = service_candidates("flight", node, current.side)[1]
            if master and master.distance <= 200 ^ 2 and on_the_way(origin, master, to) then
                -- the stop nearest the player first, so the route is learnt in the order it is walked
                local d = gap(origin, master)
                if not best_d or d < best_d then
                    best, best_d = {master = master, name = node.name}, d
                end
            end
        end
    end
    if not best then return dungeon_stop(current) end
    local master = best.master
    master.label = "Flight master at " .. best.name .. " (learn the flight path)"
    master.learn = best.name
    return master
end

--- The rest of the trip on foot: by way of the flight master still to be learnt.
local function onward(current, origin)
    local stop = learn_stop(current, origin)
    current.points = stop and { stop, current.entrance } or { current.entrance }
    current.index, current.phase = 1, "prepare"
    current.wait_until, current.deadline = nil, nil
end

local function party_tick(current, now, map, instance, me, taxi)
    if taxi then return true end
    local indoors = instance == "party" or instance == "raid"
    if current.follow and indoors then M.cancel("Inside the instance.") return true end
    if current.phase == "walking" and now >= (current.refresh_at or 0) then
        current.refresh_at = now + 3
        local latest = party_point(current, map)
        local previous = current.target or current.points[1]
        local change = latest and (latest.live and 28 or 70) or 70
        -- 0.18.0: on the way to a flight master a few yards of theirs change nothing
        if current.flight_source and current.points[current.index] == current.flight_source then change = 300 end
        local here = position(me)
        if current.follow and latest and latest.live and here and latest.map_id == map
            and gap(here, latest) <= M.CAUGHT_UP ^ 2 then M.cancel("Caught up with " .. latest.label) return true end
        if latest and (latest.map_id ~= previous.map_id or gap(latest, previous) > change^2
            or (latest.live and previous.live and math.abs(latest.z - previous.z) > 8)) then
            current.phase, current.wait_until = "locate", nil
            navigation.release()
        end
    end
    if current.phase ~= "locate" then return false end
    local point, reason = party_point(current, map)
    if not point then M.cancel(reason) return true end
    if indoors and not point.live then M.cancel("Leave the instance to reach the party.") return true end
    if current.target and current.target.map_id ~= point.map_id then current.flight_done = nil end
    current.target, current.flight_source = point, nil
    current.flight_checked = current.flight_done      -- 0.18.0: fly to a far party member too
    current.points, current.phase, current.wait_until = {point}, "prepare", nil
    current.index, current.port_used = 1, nil          -- 0.6.7: the faction dock again for this plan
    local origin = position(me)
    if current.follow and point.live and origin and map == point.map_id
        and gap(origin, point) <= M.CAUGHT_UP ^ 2 then
        M.cancel("Caught up with " .. point.label)
        return true
    end
    if origin and map == point.map_id and gap(origin, point) <= 8^2
        and (not point.live or math.abs(origin.z - point.z) <= 6) then
        M.cancel("Arrived near " .. point.label)
        return true
    end
    return false
end

--- 0.6.6: before a cross-continent trip, the faction's arrival dock on the destination
--- continent (travel_data.ports) is put in front of the destination: AXIOM then takes this
--- faction's ship or zeppelin, not the other faction's (it plans transports by time only).
local function port_first(current, p, map)
    if p.port or current.port_used or not current.side or map == nil or map == p.map_id then return nil end
    local row = data.ports and data.ports[current.side] and data.ports[current.side][p.map_id]
    if not row then return nil end
    current.port_used = true
    local via = {x=row[1], y=row[2], z=row[3], map_id=p.map_id, label=row[4], port=true, known_height=true}
    table.insert(current.points, current.index, via)
    return via
end
M.port_first = port_first

local function next_point(current, reason)
    current.index = current.index + 1
    if current.points[current.index] then
        current.phase, current.deadline, current.wait_until = "prepare", nil, nil
    else
        M.cancel("No route: " .. tostring(reason or "destination unavailable"))
    end
end

local function finish_flight(current, message, origin)
    if current.taxi_opened then safe(core.taxi and core.taxi.close) end
    current.taxi_opened = nil
    mark_learned(current)
    current.learning = nil
    local quests = core.quests or {}
    if safe(quests.is_gossip_frame_shown) == true then safe(quests.close_gossip) end
    current.flight_source, current.approaches, current.gossip_misses, current.gossip_at = nil, nil, nil, nil
    if current.party then
        -- 0.18.0: look for the player again from where we are; one flight per continent
        current.flight_done, current.points, current.index, current.phase = true, {}, 1, "locate"
        current.wait_until, current.deadline = nil, nil
    else
        onward(current, origin)
    end
    speed.reset()
    M.status = message or "Continuing to " .. ((current.entrance or current.target or {}).label or "the destination")
end

-- 0.18.0 (user: "correct the flight path logic to interact with the flight master"): a
-- flight master that talks first shows a gossip window, not the map. The taxi option is
-- matched by type, by the gossip icon this client reports (file id 132057, seen in a
-- Zygor Forever log) or by its wording (live stub core.quests.get_gossip_options).
local TAXI_ICON, TAXI_WORDS = 132057, {"fly", "flight", "ride", "taxi"}
local function taxi_option()
    for index, option in ipairs(safe(core.quests.get_gossip_options) or {}) do
        local kind = type(option.gossip_type) == "string" and option.gossip_type:lower() or ""
        local wanted = kind == "taxi" or option.icon == TAXI_ICON
        local name = type(option.name) == "string" and option.name:lower() or ""
        for _, word in ipairs(TAXI_WORDS) do
            if name:find("%f[%a]" .. word) then wanted = true end
        end
        if wanted then
            local id = option.gossip_option_id
            return type(id) == "number" and id ~= 0 and id or index
        end
    end
end

local FLIGHT_MASTER_FLAG, INTERACT_YD = 0x2000, 5
local function is_flight_master(npc)
    local flags = safe(npc.get_npc_flags, npc)
    return type(flags) == "number" and math.floor(flags / FLIGHT_MASTER_FLAG) % 2 == 1
end

--- The flight master of this stop: the NPC with its id, else the nearest one the client
--- flags as a flight master within 60 yd of the stop.
-- an NPC the character can attack belongs to the other faction: never run to its flight path
local function hostile(npc)
    local ok, attackable = pcall(function()
        local me = core.object_manager.get_local_player()
        return me and me:is_valid() and me:can_attack(npc)
    end)
    return ok and attackable == true
end

local function find_master(source, origin)
    local flagged, flagged_at, best
    for _, npc in ipairs(safe(core.object_manager.get_all_objects) or {}) do
        if safe(npc.is_valid, npc) == true and not hostile(npc) then
            local p = position(npc)
            if p and safe(npc.get_npc_id, npc) == source.npc_id then return npc, p end
            if p and is_flight_master(npc) and gap(p, source) <= 60 ^ 2 then
                local d = gap(origin, p)
                if not best or d < best then flagged, flagged_at, best = npc, p, d end
            end
        end
    end
    return flagged, flagged_at
end

local function flight_tick(current, now, me, taxi)
    if current.phase == "boarding" or current.phase == "flying" then
        if taxi then
            current.phase,current.taxi_opened = "flying",nil
            M.status = "Flying to " .. (current.flight_name or "the destination")
        elseif current.phase == "flying" then finish_flight(current, nil, position(me))
        elseif now >= current.deadline then finish_flight(current,"Taxi did not depart; walking to the entrance.", position(me)) end
        return true
    end
    if current.phase ~= "taxi" then return false end
    local goal = current.entrance or current.target
    if now >= current.deadline then
        mark_learned(current)                                      -- not twice on one trip
        finish_flight(current,"Flight master unavailable; walking to the entrance.", position(me))
        return true
    end
    if not speed.interact_ready(me,now) then return true end
    local api = core.taxi or {}
    if (safe(api.num_nodes) or 0) > 0 then
        current.taxi_opened = true
        observe(api)
        local origin = position(me)
        if current.learning then
            local name = current.learning
            finish_flight(current, "Learned the flight path at " .. name .. ".", origin)
            return true
        end
        local destination = origin and goal and taxi_route.destination(goal,current.side,origin,{
            count=function() return safe(api.num_nodes) end,
            kind=function(i) return safe(api.node_type,i) end,
            name=function(i) return safe(api.node_name,i) end,
        },current.preferred_flight)
        local node = destination and taxi_route.nearest_known(goal, current.side,
            { [destination.name:lower()] = true })
        if not destination then finish_flight(current,"No known flight point nearer the entrance; walking.", origin) return true end
        current.flight_name,current.phase,current.deadline = destination.name,"boarding",now+12
        safe(api.take_node,destination.index)
        return true
    end
    local quests = core.quests or {}
    if safe(quests.is_gossip_frame_shown) == true then
        if now < (current.gossip_at or 0) then return true end
        current.gossip_at = now + 1.5
        local id = taxi_option()
        if id then
            current.taxi_opened = true
            current.deadline = math.max(current.deadline, now + 8)
            M.status = "Asking the flight master for a flight"
            safe(quests.select_gossip_option, id)
        else
            -- a quest greeting or another window: close it and talk again
            safe(quests.close_gossip)
            current.gossip_misses = (current.gossip_misses or 0) + 1
            if current.gossip_misses >= 3 then
                mark_learned(current)
                finish_flight(current, "The flight master offers no flight; walking.", position(me))
            end
        end
        return true
    end
    if now < (current.interact_at or 0) then return true end
    current.interact_at = now + 2
    local origin = position(me)
    if not origin or not current.flight_source then return true end
    local npc, p = find_master(current.flight_source, origin)
    if not npc then return true end
    if gap(origin,p) <= INTERACT_YD^2 and math.abs(origin.z-p.z) <= 8 then
        current.taxi_opened = true
        safe(core.input.interact_with_object,npc)
    elseif (current.approaches or 0) < 3 then
        -- 0.18.0: the data's spot was not close enough to talk: walk to the NPC itself
        current.approaches = (current.approaches or 0) + 1
        local old = current.flight_source
        local at = {x=p.x,y=p.y,z=p.z,map_id=old.map_id,npc_id=safe(npc.get_npc_id,npc) or old.npc_id,
            label=old.label,learn=old.learn,known_height=true}
        current.points[current.index], current.flight_source = at, at
        current.phase, current.deadline, current.wait_until = "prepare", nil, nil
    end
    return true
end

--- 0.6.7: hold the trip (pause, or a fight main.lua handles itself). The walk is released
--- once, when the hold starts - not on every call, so a fight's own chase walk is left
--- alone. The next tick without combat resumes it. False on a flight (nothing to hold).
function M.hold(message)
    local current = job
    if not current or current.phase == "boarding" or current.phase == "flying" then return false end
    if not current.paused then
        current.paused = true
        current.resume = current.party and "locate" or "prepare"
        current.phase, current.wait_until = "paused", nil
        navigation.release()
    end
    M.status = message or "Travel paused"
    return true
end

function M.tick(now, map, instance, combat, taxi, me)
    local current = job
    if not current then return false end
    current.side = faction_side() or current.side
    if current.phase == "boarding" or current.phase == "flying" then
        return flight_tick(current,now,me,taxi)
    end
    if combat then
        if not current.paused then
            current.paused = true
            current.resume = current.party and "locate" or "prepare"
            current.phase, current.wait_until = "paused", nil
            M.status = "Travel paused for combat"
        end
        navigation.release()
        return true
    elseif current.paused then
        if not navigation.release() then return true end
        current.phase, current.paused = current.resume, nil
    end
    if current.party and party_tick(current, now, map, instance, me, taxi) then return true end
    if taxi then return true end
    -- 0.6.7: already across (a fight, a pause or a reload of the trip after the crossing) - the
    -- dock is no longer a destination; walking to it would also be reported as arriving.
    local via = current.points[current.index]
    if via and via.port and current.phase == "prepare" and map == via.map_id then
        table.remove(current.points, current.index)
        current.wait_until = nil
    end
    if not current.party and (instance == "party" or instance == "raid") then
        if current.entrance and current.phase == "walking" and not speed.interact_ready(me,now) then return true end
        M.cancel(current.entrance and current.phase == "walking" and "Entered the dungeon."
            or "Leave the instance before starting outdoor travel.")
        return true
    end
    if current.phase == "arriving" then
        if speed.interact_ready(me,now) then M.cancel("Arrived at " .. current.entrance.label) end
        return true
    end
    if flight_tick(current,now,me,taxi) then return true end
    local origin = position(me)
    local goal = current.entrance or current.target
    if goal and not current.flight_checked and origin and map == goal.map_id then
        current.flight_checked = true
        load_known(me)
        local start = {x=origin.x,y=origin.y,map_id=map}
        local source = service_candidates("flight",start,current.side)[1]
        -- 0.26.0 (user): always go to the flight master nearest the player and take the known flight
        -- landing nearest the entrance; walk only when the entrance is close or the master is farther
        -- away than the entrance itself
        local fly_there = source ~= nil and gap(origin, goal) > 200 ^ 2 and on_the_way(origin, source, goal)
        if fly_there then
            -- the nearest master is also the nearest unknown flight point on this leg: nothing lies between
            current.flight_source = source
            current.points,current.index,current.phase = {source,goal},1,"prepare"
            current.wait_until = nil
            M.status = "Going to the nearest flight master"
        elseif current.entrance then
            onward(current, origin)
        end
    end
    local point = current.points[current.index]
    if origin and point
        and (current.phase == "prepare" or current.phase == "ready" or current.phase == "walking")
        and speed.tick(me,now,map == point.map_id and math.sqrt(gap(origin,point)) or math.huge,
            current.phase == "walking") then
        if current.phase == "walking" then current.phase = "prepare" end
        current.wait_until = nil
        return true
    end
    if current.phase == "crossing" or current.phase == "walking" then
        if not navigation.trip_active() then M.cancel("Axiom travel ended before arrival.") return true end
        -- AXIOM waits at a get-off point for us (dismount_needed); the event does it, this is the poll
        if navigation.dismount_needed() and now >= (current.dismount_at or 0) then
            current.dismount_at = now + 1
            safe(core.input and core.input.dismount)
        end
        return true
    end
    if map == nil then return true end
    if current.phase == "height" then
        if now >= current.deadline then next_point(current, "no height reply") end
        return true
    end
    if not current.wait_until then current.wait_until = now + 25 end
    if now > current.wait_until then M.cancel("Axiom did not start travel.") return true end
    if current.phase == "prepare" then
        if not navigation.release() then return true end
        local p = current.points[current.index]
        p = port_first(current, p, map) or p
        if map ~= p.map_id then
            if not navigation.can_travel_maps() then
                M.cancel("Cross-continent travel needs AXIOM 1.35 or newer.")
                return true
            end
            current.phase = "crossing"
            M.status = "Traveling to " .. p.label
            if not navigation.travel(p, now, function(ok, reason)
                if job ~= current or current.phase ~= "crossing" then return end
                -- The remote map pin only has X/Y. Resolve ground height after crossing.
                if ok or M.continent() == p.map_id then
                    -- across at the faction's dock: on to the destination itself
                    if p.port and current.points[current.index] == p then table.remove(current.points, current.index) end
                    current.phase, current.wait_until = current.party and "locate" or "prepare", nil
                else
                    M.cancel("Intercontinental travel failed: " .. tostring(reason))
                end
            end, false, AXIOM_SIDE[current.side], speed.can_mount(me), current.entrance and navigation.ENTRANCE_ROADS or nil,
                trip_zones(me, p, now)) then current.phase = "prepare" end
            return true
        end
        if p.live or p.known_height then current.phase = "ready" return true end
        current.phase, current.deadline = "height", now + 8
        M.status = "Checking ground for " .. p.label
        if not navigation.destination_height(p, now, function(height)
            if job ~= current or current.phase ~= "height" or current.points[current.index] ~= p then return end
            if type(height) == "number" and height == height then
                p.z, current.phase, current.wait_until = height, "ready", nil
            else
                next_point(current, "no ground height for " .. p.label)
            end
        end) then current.phase = "prepare" end
        return true
    end
    local p = current.points[current.index]
    current.phase = "walking"
    M.status = "Traveling to " .. p.label
    if not navigation.travel(p, now, function(ok, reason)
        if job ~= current or current.phase ~= "walking" or current.points[current.index] ~= p then return end
        if ok and (p == current.flight_source or p.learn) then
            if p.learn then current.flight_source, current.learning = p, p.learn end
            current.phase,current.deadline,current.interact_at = "taxi",(safe(core.time) or now)+15,nil
            current.wait_until = nil
            M.status = "Opening flight map"
        elseif ok and current.party then
            local latest = party_point(current, M.continent())
            local origin = position(me)
            local close = latest and origin and latest.map_id == M.continent()
                and gap(latest, origin) <= 12^2 and (not latest.live or math.abs(latest.z - origin.z) <= 6)
            if latest and not close and (latest.map_id ~= p.map_id or gap(latest, p) > 8^2
                or (latest.live and math.abs(latest.z - p.z) > 6)) then
                current.phase, current.wait_until = "locate", nil
            else
                M.cancel((latest and "Arrived near " or "Reached last known position of ") .. p.label)
            end
        elseif ok and current.entrance then
            current.phase = "arriving"
            M.status = "Arrived at " .. p.label
        elseif ok then M.cancel("Arrived at " .. p.label)
        else next_point(current, reason) end
    end, true, AXIOM_SIDE[current.side], speed.can_mount(me), current.entrance and navigation.ENTRANCE_ROADS or nil,
        trip_zones(me, p, now)) then current.phase = "ready" end
    return true
end

return M
