-- 0.18.0 (user: "follow the set player inside and outside of a dungeon ... from any
-- location, using flight paths if needed"): the outdoor half. Close by, one re-aimed AXIOM
-- walk follows the player; far away or out of sight, a follow trip (dungeon_travel: mount,
-- flight paths, transports) brings us there. Inside a dungeon main.lua follows as before.
local M = {}
M.STOP_YD, M.START_YD, M.TRAVEL_YD, M.RETRY_S = 8, 12, 80, 10

--- d: nav, travel (dungeon_travel), field, unit, names(), transfer(), defend(me, now)
function M.new(d)
    local api = {}
    local last, next_trip, trip_for, walking = nil, 0, nil, false

    local function stop()
        if walking and d.nav.release() then walking = false end
    end

    local function trip(now, start)
        if not d.nav.release() then return false end
        walking, next_trip = false, now + M.RETRY_S
        start()
        return true
    end

    --- Called while a trip runs too: the last place the set player was seen is where we go
    --- when the game stops telling (they entered an instance on our way).
    function api.observe()
        local member = d.travel.follow_target(d.names())
        if not member then return end
        local name = member.name or "the party member"
        if trip_for ~= name then trip_for, last, next_trip = name, nil, 0 end
        local point = d.travel.member_point(member, d.travel.continent())
        if point then last = point end
    end

    --- The status line when this tick is ours; nil when there is nobody to follow.
    function api.tick(me, now)
        local member, named = d.travel.follow_target(d.names())
        -- no name set and "Travel to the dungeon" on: that trip stays in charge
        if not member or (not named and d.transfer()) then stop() return nil end
        local name = member.name or "the party member"
        if trip_for ~= name then trip_for, last, next_trip = name, nil, 0 end
        if d.unit(me, "is_on_taxi") == true then return "On a flight" end
        if d.unit(me, "is_in_combat") == true and d.defend(me, now) then return "Fighting back" end
        local origin = d.unit(me, "get_position")
        if not origin then stop() return nil end
        local map = d.travel.continent()
        local point = d.travel.member_point(member, map)
        if point then last = point end
        local d2 = point and point.map_id == map and (point.x - origin.x) ^ 2 + (point.y - origin.y) ^ 2
        if point and point.live and d2 and d2 <= M.TRAVEL_YD ^ 2 then
            local reach = walking and M.STOP_YD or M.START_YD
            if math.abs(point.z - origin.z) <= 6 and d2 <= reach * reach then stop() return "With " .. name end
            local safe_point = d.field.make_safe({}, origin, false)
            if not d.nav.audit(safe_point, origin) then walking = false return "Route blocked - stopping" end
            local goal = { x = point.x, y = point.y, z = point.z }
            if d.nav.follow(origin, goal, safe_point, now, function() return true end) then walking = true end
            return "Following " .. name
        end
        if point and d2 and d2 <= M.START_YD ^ 2 then stop() return "With " .. name end
        if point then
            if now < next_trip or not trip(now, function() d.travel.follow_party(d.names()) end) then
                return "Waiting to travel to " .. name
            end
            return "Traveling to " .. name
        end
        -- no position: the game hides it (they are inside an instance). Go to where they were
        -- last seen, else leave it to the Entrance field's trip.
        if last and (last.map_id ~= map or (last.x - origin.x) ^ 2 + (last.y - origin.y) ^ 2 > M.START_YD ^ 2) then
            local spot = { x = last.x, y = last.y, z = last.z, map_id = last.map_id,
                label = name .. "'s last position" }
            local pin = not last.live
            if now < next_trip or not trip(now, function()
                d.travel.start_point(spot, d.unit(me, "get_race_id"), nil, pin)
            end) then return "Waiting to travel to " .. spot.label end
            return "Traveling to " .. spot.label
        end
        stop()
        if d.transfer() then return nil end
        return "Waiting: " .. name .. "'s position is hidden (inside an instance?)"
    end

    return api
end

return M
