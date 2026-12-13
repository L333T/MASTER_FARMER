-- Enemy count around the player for AoE casting (0.37.0, user: "determine the number of enemy targets in casting
-- range of player x, y, z position for AoE spell casting"). The object manager's own helper
-- (common/utility/unit_helper:get_enemy_list_around(point, range, include_out_of_combat, include_blacklist),
-- live docs "Lua Object Manager") lists the enemies around a point; they are merged by GUID into the
-- hostiles the AoE dispatcher already judges. Out-of-combat units and blacklisted ones are never asked for
-- (an AoE must not pull), and the dispatcher's own eligibility veto still applies to every unit.
local M = {}

M.RANGE = 40      -- yd around the player: far enough for any Mage AoE's cast range

--- hostiles: the list the caller already holds; list: what the helper returned (or nil);
--- guid(unit) -> string or nil. Returns a new list: the hostiles first, then the helper's units not in it.
function M.merge(hostiles, list, guid)
    local out, seen = {}, {}
    for _, u in ipairs(hostiles or {}) do
        out[#out + 1] = u
        local g = guid(u)
        if g then seen[g] = true end
    end
    for _, u in ipairs(list or {}) do
        local g = guid(u)
        if g and not seen[g] then seen[g] = true out[#out + 1] = u end
    end
    return out
end

--- The unit_helper module, or nil on a client without it (loaded quietly: a missing module is not an error).
function M.helper()
    local ok, helper = pcall(require, "common/utility/unit_helper")
    if ok and type(helper) == "table" then return helper end
    return nil
end

--- The enemies of the helper around `point` (x, y, z of the player). helper is the unit_helper module; nil
--- or a failing helper answers an empty list.
function M.around(helper, point, range)
    if type(helper) ~= "table" or type(helper.get_enemy_list_around) ~= "function" then return {} end
    local ok, list = pcall(helper.get_enemy_list_around, helper, point, range or M.RANGE, false, false)
    if ok and type(list) == "table" then return list end
    return {}
end

--- How many of `list` stand within `radius` yd (own 2D check, height within radius + 1) of x, y, z.
function M.count(list, x, y, z, radius, pos)
    local n = 0
    for _, u in ipairs(list or {}) do
        local p = pos(u)
        if p and math.abs((p.z or 0) - z) <= radius + 1
            and (p.x - x) ^ 2 + (p.y - y) ^ 2 <= radius ^ 2 then n = n + 1 end
    end
    return n
end

return M
