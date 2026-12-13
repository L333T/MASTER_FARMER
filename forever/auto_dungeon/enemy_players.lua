-- Avoid Enemy Faction Players (0.31.0, Settings tab box: "When enabled avoid players of the opposite faction,
-- if disabled then ignore players of the opposite faction").
-- Players of the other faction that the client lists become AXIOM `avoid_zones` for the walk being sent
-- (walk option, docs.axiombot.net walk-options: { x, y, z, radius, cost, keep_away }): a cost, so a route that
-- must pass still goes, but keeps as far from them as the ground allows. Zones are fixed when the walk is
-- requested; a player who moves afterwards is not followed.
-- Opposite faction: game_object:get_faction_id() differs from ours (Alliance 1, Horde 0); a client that gives no
-- usable faction id falls back to game_object:can_attack(unit).
local M = {}

M.RADIUS = 45          -- yd kept clear around each player
M.COST = 80            -- AXIOM cost multiplier per yard inside (1 to 1000)
M.RANGE = 300          -- yd: only players this near the character are considered
M.MAX = 12             -- zones sent at most (the nearest)

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < 1e6 end

--- me / others: game objects; returns a list of avoid_zones, nil when there is none.
--- get(unit, method, ...) -> value or nil (a protected call).
function M.zones(me, others, get)
    local mine = get(me, "get_faction_id")
    local pos = get(me, "get_position")
    if not pos or not finite(pos.x) or not finite(pos.y) then return nil end
    local found = {}
    for _, unit in ipairs(others or {}) do
        if get(unit, "is_valid") == true and get(unit, "is_player") == true and get(unit, "is_dead") ~= true
            and get(unit, "get_guid") ~= get(me, "get_guid") then
            local theirs = get(unit, "get_faction_id")
            local enemy
            if (mine == 0 or mine == 1) and (theirs == 0 or theirs == 1) then enemy = theirs ~= mine
            else enemy = get(me, "can_attack", unit) == true end
            local p = enemy and get(unit, "get_position") or nil
            if p and finite(p.x) and finite(p.y) then
                local d = math.sqrt((p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2)
                if d <= M.RANGE then
                    found[#found + 1] = { d = d, zone = { x = p.x, y = p.y, z = finite(p.z) and p.z or (pos.z or 0),
                        radius = M.RADIUS, cost = M.COST, keep_away = true } }
                end
            end
        end
    end
    if #found == 0 then return nil end
    table.sort(found, function(a, b) return a.d < b.d end)
    local list = {}
    for i = 1, math.min(#found, M.MAX) do list[i] = found[i].zone end
    return list
end

return M
