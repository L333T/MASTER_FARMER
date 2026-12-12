-- ============================================================================
-- Master Farmer - Polestar Questing
-- Flight points (taxi nodes) - positions and faction, from the Polestar addon
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.79 / Party 0.2.59 (user 2026-12-11: "use Polestar Addon's and LibForeverData addon for all data sources"; "DO NOT
-- implement any TBC code"): the nodes are the installed Polestar addon's (Polestar/Nav/TravelData.lua through
-- psdata.lua: Forever's flight points with the ones Forever added, world x / y, faction). The table trimmed from a TBC
-- 2.4.3 TaxiNodes.dbc (Outland and TBC-only nodes) is gone. A node's height (z) is the nearest flight master's spawn
-- height in LibForeverData (lfd.spawns, within ZFM yd), read the first time z is asked; nil when none is that near -
-- every caller has its own fallback.
-- Node: { id, name, map (continent / instance map id), x, y, z (lazy; a z the list already has is kept), alliance, horde,
-- ui_map }.
-- ============================================================================

local M = {}

M.ZFM = 60                    -- yd: the flight master spawn that gives a node its height
M.nodes = {}

local FM = { list = nil }

local function flight_master_spawns()
    if FM.list then return FM.list end
    FM.list = {}
    local okp, ps = pcall(require, "psdata")
    local okl, lfd = pcall(require, "lfd")
    if not (okp and type(ps) == "table" and okl and type(lfd) == "table") then return FM.list end
    local npcs = ps.npcs() or {}
    for id, r in pairs(npcs) do
        if r.roles and r.roles.flightmaster then
            for _, p in ipairs(lfd.spawns("npc", id) or {}) do
                if type(p.z) == "number" then FM.list[#FM.list + 1] = p end
            end
        end
    end
    return FM.list
end

--- The height of the flight master spawn nearest to (map, x, y) within ZFM yd, or nil.
function M.height_at(map, x, y)
    local best, bd = nil, M.ZFM * M.ZFM
    for _, p in ipairs(flight_master_spawns()) do
        if p.map == map then
            local d = (p.x - x) ^ 2 + (p.y - y) ^ 2
            if d <= bd then best, bd = p.z, d end
        end
    end
    return best
end

local NODE = {
    __index = function(n, k)
        if k ~= "z" then return nil end
        local tried = rawget(n, "_z_tried")
        if tried then return nil end
        rawset(n, "_z_tried", true)
        local z = M.height_at(rawget(n, "map"), rawget(n, "x"), rawget(n, "y"))
        if z then rawset(n, "z", z) end
        return z
    end,
}

do
    local okp, ps = pcall(require, "psdata")
    local list = okp and type(ps) == "table" and type(ps.taxi) == "function" and ps.taxi() or {}
    for i = 1, #list do
        local t = list[i]
        M.nodes[#M.nodes + 1] = setmetatable({ id = t.id, name = t.name, map = t.map, x = t.x, y = t.y,
            z = tonumber(t.z), alliance = t.alliance == true, horde = t.horde == true, ui_map = t.ui_map }, NODE)
    end
end

--- Does this flight point exist on the running game version? Polestar's list is Forever's own: every node does.
function M.in_game(n)
    return type(n) == "table"
end

local by_name = nil

--- Catalog entry for a name as the flight map shows it ("Stormwind, Elwynn"),
--- exact first, then by the part before the comma. nil when unknown.
function M.find(name)
    if type(name) ~= "string" or name == "" then return nil end
    if not by_name then
        by_name = { full = {}, head = {} }
        for i = 1, #M.nodes do
            local n = M.nodes[i]
            local low = n.name:lower()
            by_name.full[low] = by_name.full[low] or {}
            table.insert(by_name.full[low], n)
            local head = low:match("^([^,]+)") or low
            by_name.head[head] = by_name.head[head] or {}
            table.insert(by_name.head[head], n)
        end
    end
    local low = name:lower()
    local list = by_name.full[low] or by_name.head[low:match("^([^,]+)") or low]
    if not list then return nil end
    local out = {}
    for i = 1, #list do
        if M.in_game(list[i]) then out[#out + 1] = list[i] end
    end
    return #out > 0 and out or nil
end

return M
