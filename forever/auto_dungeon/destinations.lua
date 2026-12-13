-- Auto Dungeon 0.13.0 (user: "a Navigation tab with the same logic as Zygor Forever's").
-- The same choices and trip logic as zygor_forever/movement/destinations.lua, written on
-- Auto Dungeon's own AXIOM adapter (navigation.lua - one adapter per product, AGENTS.md 5):
--   * a capital: one AXIOM travel_to trip to its flight master (nav.travel, AXIOM 1.35+);
--   * Class Trainer: up to TRAINER_PROBES known trainers of this class and faction on this
--     continent (visible by name first, then the catalog), heights from check_spots, the
--     shortest complete find_path route wins, then one move_to walk there.
-- Only a living character out of combat travels. Stop ends only our own trip. The pop-up
-- shows the distance left on the walked route (the current leg on a trip) and AXIOM's ETA
-- (get_travel eta_s), else the distance at WALK_SPEED yd/s.
local data = require("trainer_data")

local M = {
    choices = { { label = "Class Trainer" } },
    status = "Choose a destination.",
    popup = { visible = false },
}
for _, city in ipairs(data.cities) do M.choices[#M.choices + 1] = { label = city.label, city = city } end
M.TRAINER_PROBES, M.LOOKUP_S, M.WALK_SPEED, M.TRAINER_FLOORS = 6, 12, 7, 3

local d                                 -- deps (M.init)
local trip

function M.init(deps) d = deps end

local function finish(status)
    trip = nil
    M.status = status
    M.popup.active = false
    M.popup.distance, M.popup.eta = nil, nil
end

--- A trip of ours is planned or under way.
function M.active() return trip ~= nil end

function M.cancel()
    local current = trip
    if not current then return end
    finish("Navigation stopped.")
    if current.walking then d.nav.release() end           -- our trip: stopped once
end

function M.start(choice)
    M.cancel()
    trip = { choice = choice, started = d.now() }
    M.status = "Planning: " .. choice.label
    M.popup = { visible = true, active = true, title = choice.label }
end

local function depart(current, label, point, city)
    local function done(ok, reason)
        if trip ~= current then return end
        if ok then finish("Arrived: " .. label)
        else finish("Travel failed: " .. tostring(reason or "unknown")) end
    end
    current.walking, current.city = true, city
    M.popup.title = label
    M.status = "Traveling: " .. label
    if not d.nav.travel(point, d.now(), done, not city, d.side(), nil) and trip == current then
        finish(city and not d.nav.can_travel_maps() and "Travel to a capital needs AXIOM 1.35 or newer."
            or "Axiom could not start the trip.")
    end
end

--- This class's trainers of this faction on this continent, nearest first.
function M.trainer_candidates(me, origin)
    local class, side = d.unit(me, "get_class"), d.side_code()
    local names, candidates, seen = {}, {}, {}
    for _, name in ipairs(data.names[class] or {}) do names[name] = true end
    for _, row in ipairs(data.locations) do
        if row.class_id == class and row.faction == side then names[row.name] = true end
    end
    for _, u in ipairs(d.visible() or {}) do
        local name = d.unit(u, "get_name")
        if name and names[name] and not seen[name] and d.unit(u, "is_player") ~= true
            and d.unit(u, "is_dead_or_ghost") ~= true and d.unit(me, "can_attack", u) ~= true then
            local pos = d.unit(u, "get_position")
            if pos then
                seen[name] = true
                candidates[#candidates + 1] = { name = name, pos = { x = pos.x, y = pos.y, z = pos.z },
                    distance = math.sqrt((pos.x - origin.x)^2 + (pos.y - origin.y)^2 + (pos.z - origin.z)^2) }
            end
        end
    end
    local continent = d.continent()
    for _, row in ipairs(data.locations) do
        if row.class_id == class and row.faction == side and not seen[row.name] then
            local point, map
            if row.wx then point, map = { x = row.wx, y = row.wy }, row.instance
            else point, map = d.world_pos(row.map, row.x, row.y) end
            if point and type(continent) == "number" and map == continent then
                local dx, dy = point.x - origin.x, point.y - origin.y
                candidates[#candidates + 1] = { name = row.name, distance = math.sqrt(dx * dx + dy * dy),
                    pos = { x = point.x, y = point.y, z = origin.z }, needs_height = true }
                seen[row.name] = true
            end
        end
    end
    table.sort(candidates, function(a, b) return a.distance < b.distance end)
    return candidates
end

local function trainer_route(current, me, origin)
    local candidates = M.trainer_candidates(me, origin)
    current.pending = math.min(M.TRAINER_PROBES, #candidates)
    if current.pending == 0 then
        finish("No known trainer for your class and faction on this map.")
        return
    end
    local best, shortest
    for i = 1, current.pending do
        local candidate, answered = candidates[i], false
        local function reply(length)
            if trip ~= current or answered then return end
            answered = true
            if length and (not shortest or length < shortest) then best, shortest = candidate, length end
            current.pending = current.pending - 1
            if current.pending == 0 then
                current.pending = nil
                if best then depart(current, best.name, best.pos)
                else finish("No complete route to a class trainer.") end
            end
        end
        local function probe(floors, k)
            if trip ~= current then return end
            if k then candidate.pos.z = floors[k] end
            local ok = d.nav.path_length(origin, candidate.pos, function(length)
                -- a floor with no complete route ending at the trainer: try the next height
                if not length and k and k < math.min(#floors, M.TRAINER_FLOORS) then
                    return probe(floors, k + 1)
                end
                reply(length)
            end)
            if not ok then reply(nil) end
        end
        if candidate.needs_height then
            if not d.nav.floors(candidate.pos, function(floors)
                if not floors[1] then return reply(nil) end
                probe(floors, 1)
            end) then reply(nil) end
        else
            probe()
        end
    end
end

local function refresh_progress(current, now)
    if now < (current.next_progress or 0) then return end
    current.next_progress = now + 0.25
    local popup = M.popup
    popup.distance = d.nav.route_left(d.position())
    popup.distance_label = current.city and "Current leg" or "Distance left"
    local eta = current.city and d.nav.travel_eta()
    if eta then popup.eta = eta
    elseif not current.city and popup.distance then popup.eta = popup.distance / M.WALK_SPEED
    else popup.eta = nil end
end

--- Every update. True while a trip of ours is planned or under way.
function M.tick()
    local current = trip
    if not current then return false end
    local now = d.now()
    if current.walking then
        -- our trip ended without its done (stopped by a release elsewhere)
        if not d.nav.trip_active() then finish("Navigation stopped.") return true end
        refresh_progress(current, now)
        return true
    end
    if current.pending then
        if now - current.started > M.LOOKUP_S then finish("Trainer route lookup timed out.") end
        return true
    end
    local me = d.me()
    local pos = me and d.alive(me) and d.unit(me, "is_in_combat") ~= true and d.unit(me, "get_position")
    if not pos then
        finish("Navigation requires a living player out of combat.")
        return true
    end
    if not d.nav.ready() then
        finish("Axiom Navigation is unavailable.")
        return true
    end
    local city = current.choice.city
    if not city then
        trainer_route(current, me, pos)
        return true
    end
    depart(current, current.choice.label, { x = city.x, y = city.y, z = city.z, map_id = city.map }, true)
    return true
end

return M
