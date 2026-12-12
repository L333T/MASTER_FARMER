local axiom = require("movement/axiom")
local izi = require("common/izi_sdk")
local taxi = require("data/taxi_nodes")

local M = {
    choices = {
        { label = "Class Trainer" },
        { label = "Stormwind", node = 2 },
        { label = "Ironforge", node = 6 },
        { label = "Orgrimmar", node = 23 },
        { label = "Thunder Bluff", node = 22 },
        { label = "Undercity", node = 11 },
        { label = "Silvermoon City", node = 82 },
    },
    status = "Choose a destination.",
    popup = { visible = false },
}
local trip
M.IDLE_END = 3
M.TRAINER_PLANS = 2                 -- 0.1.35 (audit NAV-06)

local function finish(status)
    trip = nil
    M.status = status
    M.popup.active = false
    M.popup.distance, M.popup.eta = nil, nil
end

local function node_of(id)
    for _, node in ipairs(taxi.nodes) do
        if node.id == id then return node end
    end
    return nil
end

--- The choices for `faction` ("alliance" / "horde"; nil = both) whose flight
--- point exists on this game version. The class trainer is always offered.
--- Reads the game version: call from the update tick.
function M.available(faction)
    local out = {}
    for _, choice in ipairs(M.choices) do
        local node = choice.node and node_of(choice.node)
        if not choice.node
            or (node and (type(taxi.in_game) ~= "function" or taxi.in_game(node))
                and (faction == nil or node[faction] == true)) then
            out[#out + 1] = choice
        end
    end
    return out
end

function M.cancel()
    local current = trip
    if not current then return end
    finish("Navigation stopped.")
    if current.walking and axiom.client() == current.client then axiom.stop(current.client) end
end

function M.start(choice)
    M.cancel()
    trip = { choice = choice, started = izi.now() }
    M.status = "Planning: " .. choice.label
    M.popup = { visible = true, active = true, title = choice.label }
end

local function depart(current, label, point, city)
    local c = current.client
    if axiom.client() ~= c or axiom.moving(c) or axiom.travel_active() then
        finish("Axiom is handling another walk.")
        return
    end
    local function done(ok, reason)
        if trip ~= current then return end
        if ok then finish("Arrived: " .. label)
        else finish("Travel failed: " .. tostring(reason or "unknown")) end
    end
    current.walking, current.city = true, city
    M.popup.title = label
    M.status = "Traveling: " .. label
    local accepted
    if city then accepted = axiom.travel_to(c, point, done)
    else accepted = axiom.move_to(c, point, done) end
    if not accepted and trip == current then finish("Axiom could not start the trip.") end
end

local function trainer_route(current, me, origin)
    local candidates = require("trainer").travel_candidates(me, origin)
    -- 0.1.35 (audit NAV-06): travel_candidates sorts by straight distance; only the nearest
    -- TRAINER_PLANS get a full find_path (was 6 continent-length point lists to compare lengths)
    current.pending = math.min(M.TRAINER_PLANS, #candidates)
    if current.pending == 0 then
        finish("No known trainer for your class and faction on this map.")
        return
    end
    local best, distance
    for i = 1, current.pending do
        local candidate, answered = candidates[i], false
        local function reply(_, ok, info)
            if trip ~= current or answered then return end
            answered = true
            -- 0.1.33 (audit NAV-04): a route snapped off the trainer (another floor, the street below a balcony) is not to it
            local length = ok and info and not info.partial and not axiom.end_off(info, candidate.pos) and tonumber(info.distance)
            if length and (not distance or length < distance) then best, distance = candidate, length end
            current.pending = current.pending - 1
            if current.pending == 0 then
                if best then depart(current, best.name, best.pos)
                else finish("No complete route to a class trainer.") end
            end
        end
        local function probe()
            if trip ~= current then return end
            if not axiom.find_path(current.client, origin, candidate.pos, reply, { allow_partial = false }) then
                reply(nil, false)
            end
        end
        if candidate.needs_height then
            if not axiom.floors(current.client, candidate.pos, function(floors)
                if not floors[1] then return reply(nil, false) end
                candidate.pos.z = floors[1]
                probe()
            end) then reply(nil, false) end
        else
            probe()
        end
    end
end

local function distance(a, b)
    return math.sqrt((a.x - b.x)^2 + (a.y - b.y)^2 + (a.z - b.z)^2)
end

local function refresh_progress(current)
    local now = izi.now()
    if now < (current.next_progress or 0) then return end
    current.next_progress = now + 0.25
    local popup, c = M.popup, current.client
    local travel = current.city and axiom.travel_status(c)
    local ok, remaining = pcall(function()
        local me = izi.me()
        if not me or not me:is_valid() then return end
        local route, step = axiom.current_path(c), axiom.path_index(c)
        if type(route) ~= "table" or type(step) ~= "number" or #route == 0 then return end
        local previous, total = me:get_position(), 0
        for i = math.max(1, math.min(math.floor(step), #route)), #route do
            total = total + distance(previous, route[i])
            previous = route[i]
        end
        return total
    end)
    popup.distance = ok and remaining or nil
    popup.distance_label = current.city and "Current leg" or "Distance left"
    local eta = travel and tonumber(travel.eta_s)
    if eta and eta >= 0 and eta < math.huge then
        popup.eta = eta
    elseif not current.city and popup.distance then
        popup.eta = popup.distance / 7
    else
        popup.eta = nil
    end
end

function M.tick()
    local current = trip
    if not current then return false end
    if current.client and axiom.client() ~= current.client then
        finish("Axiom client changed.")
        return true
    end
    if current.walking or current.pending then
        -- 0.1.10 (audit L3): main.lua holds the whole bot tick while a trip runs, so a fight or a death
        -- ends the trip (our own walk only) and hands the tick back - death handling, looting, the fight
        local okp, dead, fighting = pcall(function()
            local player = izi.me()
            if not player or not player:is_valid() then return false, false end
            return player:is_dead_or_ghost() == true, player:is_in_combat() == true
        end)
        if okp and (dead or fighting) then
            M.cancel()
            M.status = dead and "Trip stopped: dead." or "Trip stopped: in combat."
            return false
        end
    end
    if current.walking then
        -- 0.1.33 (audit INT-04): AXIOM calls only the latest walk's callback, so a walk another plugin replaced (or one
        -- that ended without a reply) would hold the tick forever. AXIOM idle (is_moving false, no path pending) or the
        -- walk no longer ours for IDLE_END s ends the trip and hands the tick back; nothing is stopped.
        local c = current.client
        local idle = axiom.motion(c) == "still" and not axiom.path_pending(c)
        if idle or not axiom.owns(c) then
            current.idle_since = current.idle_since or izi.now()
            if izi.now() - current.idle_since >= M.IDLE_END then
                finish("Navigation ended: the walk is no longer running.")
                return false
            end
        else
            current.idle_since = nil
        end
        refresh_progress(current)
        return true
    end
    if current.pending then
        if izi.now() - current.started > 12 then finish("Trainer route lookup timed out.") end
        return true
    end
    local ok, me, pos = pcall(function()
        local player = izi.me()
        if player and player:is_valid() and not player:is_dead_or_ghost() and not player:is_in_combat() then
            return player, player:get_position()
        end
    end)
    if not ok or not pos then
        finish("Navigation requires a living player out of combat.")
        return true
    end
    current.client = axiom.client()
    if not current.client or not axiom.server_up(current.client) then
        finish("Axiom Navigation is unavailable.")
        return true
    end
    if not current.choice.node then
        trainer_route(current, me, pos)
        return true
    end
    for _, node in ipairs(taxi.nodes) do
        if node.id == current.choice.node then
            depart(current, current.choice.label, { x = node.x, y = node.y, z = node.z or pos.z, map_id = node.map }, true)
            return true
        end
    end
    finish("City destination is unavailable.")
    return true
end

return M
