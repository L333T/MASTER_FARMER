-- Reputation zones (0.29.0, user: "Ensure player doesnt run into areas where NPC's will attack due to
-- reputation"). Towns whose guards attack this character are handed to AXIOM as `avoid_zones` (walk option,
-- docs.axiombot.net walk-options: a list of { x, y, z, radius, cost, keep_away }; a cost input, so a route that
-- has no other way still goes through, but keeps as far from the middle as the ground allows).
-- Standing comes from core.reputation.get_faction_info_by_id (live stub: standing_id 1 Hated .. 8 Exalted,
-- at_war_with); it never expands or collapses the player's reputation panel. A town is hostile when
--   - the faction's standing is Hostile or Hated (standing_id <= 2) or the player is at war with it, or
--   - the faction reports nothing and the town is a capital of the other side.
-- Centers are the town's flight master positions from travel_data (world x, y in yards).
local M = {}

M.HOSTILE = 2          -- standing_id at or below which guards attack (Hated 1, Hostile 2)
M.COST = 60            -- AXIOM cost multiplier per yard inside (1 to 1000)
M.TTL = 30             -- s a reading of the reputation stays valid

-- faction = Faction.dbc id; side = "A"/"H" for a capital of one side, nil for a neutral town
M.TOWNS = {
    { faction = 72,  side = "A", map = 0, x = -8840.6,  y = 489.7,   radius = 220, name = "Stormwind" },
    { faction = 47,  side = "A", map = 0, x = -4821.8,  y = -1155.4, radius = 200, name = "Ironforge" },
    { faction = 68,  side = "H", map = 0, x = 1568.6,   y = 268.0,   radius = 200, name = "Undercity" },
    { faction = 76,  side = "H", map = 1, x = 1677.6,   y = -4315.7, radius = 220, name = "Orgrimmar" },
    { faction = 81,  side = "H", map = 1, x = -1197.2,  y = 29.7,    radius = 180, name = "Thunder Bluff" },
    { faction = 169, map = 0, x = -14444.3, y = 509.6,   radius = 170, name = "Booty Bay" },
    { faction = 169, map = 1, x = -7223.97, y = -3734.6, radius = 170, name = "Gadgetzan" },
    { faction = 169, map = 1, x = 6796.8,   y = -4742.4, radius = 150, name = "Everlook" },
    { faction = 169, map = 1, x = -894.6,   y = -3773.0, radius = 150, name = "Ratchet" },
}

local cache, cache_at = {}, -1e9

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < 1e6 end

--- true when the town's guards attack the character. api.info(faction_id) -> faction_info or nil.
function M.hostile(town, side, info)
    if type(info) == "table" and type(info.standing_id) == "number" then
        if info.standing_id <= M.HOSTILE or info.at_war_with == true then return true end
        return false
    end
    return town.side ~= nil and (side == "A" or side == "H") and town.side ~= side
end

local function read(id)
    local ok, info = pcall(function() return core.reputation.get_faction_info_by_id(id) end)
    if ok then return info end
end

--- The hostile towns on `maps` (a set { [map_id] = true }) as AXIOM avoid_zones; z is the player's height
--- (the town table has no ground height), `now` the time in s. nil when there is none.
function M.zones(side, maps, z, now)
    if not finite(z) then z = 0 end
    if now - cache_at >= M.TTL then
        cache, cache_at = {}, now
        local seen = {}
        for _, town in ipairs(M.TOWNS) do
            if seen[town.faction] == nil then seen[town.faction] = read(town.faction) or false end
            cache[town] = M.hostile(town, side, seen[town.faction] or nil)
        end
    end
    local list
    for _, town in ipairs(M.TOWNS) do
        if cache[town] and maps[town.map] then
            list = list or {}
            list[#list + 1] = { x = town.x, y = town.y, z = z, radius = town.radius, cost = M.COST, keep_away = true }
        end
    end
    return list
end

--- Forget the readings (a new character or side).
function M.reset() cache, cache_at = {}, -1e9 end

return M
