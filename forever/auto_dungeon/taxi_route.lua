local data = require("travel_data")
local M = {}
local nodes = {}
for map,x,y,side,name in data.taxi:gmatch("(%d+)|([%d.-]+)|([%d.-]+)|([AHB])|([^\r\n]+)") do
    nodes[#nodes+1] = {map=tonumber(map),x=tonumber(x),y=tonumber(y),side=side,name=name}
end

-- 0.9.0: travel times for choosing between walking and flying. Straight-line estimates
-- (yd/s): on foot or mounted, a flight's speed and the time at the flight master.
M.RUN, M.MOUNTED, M.FLIGHT, M.AT_MASTER = 7, 11, 32, 10
local function yards(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end

--- The faction's flight point nearest `point` on its map: { name, x, y, map_id } or nil.
function M.nearest(point, side)
    if side ~= "A" and side ~= "H" then return nil end      -- 0.28.0: faction unknown - no flight point is safe
    local best, best_d
    for _, node in ipairs(nodes) do
        if node.map == point.map_id and (not side or node.side == side or node.side == "B") then
            local d = yards(node, point)
            if not best_d or d < best_d then best, best_d = node, d end
        end
    end
    if best then return { name = best.name, x = best.x, y = best.y, map_id = best.map } end
end

--- The nearest flight point we know we have (known[name] == true).
function M.nearest_known(point, side, known)
    if side ~= "A" and side ~= "H" then return nil end
    local best, best_d
    for _, node in ipairs(nodes) do
        if known[node.name] == true and node.map == point.map_id and (not side or node.side == side or node.side == "B") then
            local d = yards(node, point)
            if not best_d or d < best_d then best, best_d = node, d end
        end
    end
    if best then return { name = best.name, x = best.x, y = best.y, map_id = best.map } end
end

--- Flight points of `side` on `map` that are not known yet (known[name] ~= true): { name, x, y, map_id }.
function M.unknown(map, side, known)
    local result = {}
    if side ~= "A" and side ~= "H" then return result end
    for _, node in ipairs(nodes) do
        if node.map == map and (not side or node.side == side or node.side == "B") and known[node.name] ~= true then
            result[#result + 1] = { name = node.name, x = node.x, y = node.y, map_id = node.map }
        end
    end
    return result
end

--- Seconds to walk (or ride) from origin to entrance, and to fly there by way of the flight
--- master at `source`, landing at `dest`.
function M.times(origin, source, dest, entrance, mounted)
    local run = mounted and M.MOUNTED or M.RUN
    local walk = yards(origin, entrance) / run
    local fly = yards(origin, source) / run + M.AT_MASTER + yards(source, dest) / M.FLIGHT + yards(dest, entrance) / run
    return walk, fly
end

-- Taxi-map fractions are not world coordinates. Match the live reachable
-- labels to the product's TaxiNodes world data, on this continent only.
function M.destination(entrance, side, origin, api, preferred)
    local best, score
    local baseline = (origin.x-entrance.x)^2 + (origin.y-entrance.y)^2
    for index = 1, api.count() or 0 do
        if api.kind(index) == "REACHABLE" then
            local name = api.name(index)
            for _,node in ipairs(nodes) do
                if type(name)=="string" and node.name==name:lower() and node.map==entrance.map_id
                    and (node.side==side or node.side=="B") then
                    local distance = (node.x-entrance.x)^2 + (node.y-entrance.y)^2
                    if distance < baseline and (not score or distance < score) then
                        best,score = {index=index,name=name},distance
                    end
                    if distance < baseline and preferred and preferred~="" and name==preferred then
                        return {index=index,name=name}
                    end
                end
            end
        end
    end
    return best
end
return M
