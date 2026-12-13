-- ============================================================================
-- Master Farmer - Polestar Questing
-- world.lua - Polestar's world data: portal-only areas, walk chains, cave / building entrances, spirit healers
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.93 / Party 0.2.75 (Phase 4, I18 / I19 / D9): data/polestar_world.lua is generated per release by
-- tools/import_polestar_world.py from the installed Polestar addon (Nav/TravelData.lua portals, chains, areas, inns;
-- QoL/Data.lua spirit healers; Polestar_Nav/Nav/Chokepoints.lua lift landings and entrances). This file only reads it:
--   * W.portal_leg(dest)   a goal inside a portal-only area (Rut'theran Village, Wizard's Sanctum, Rohashi Spires) seen
--                          from outside it -> the portal that lands there (its entry point), never a walk into the area;
--   * W.chain_points(dest) a goal at a chain's far end (Undercity lift, barrow dens, Darkcloud Pinnacle ...) -> the
--                          chain's nodes from the one nearest the player to the one nearest the goal, with their heights;
--   * W.entrance(dest)     the nearest cave / building / tunnel / gate entrance near a goal the walk failed to reach;
--   * W.healers(c)         the spirit healers of a continent { { x, y }, ... }.
-- Positions are world yards (x north, y west); c is the continent (core.get_instance_id).
-- ============================================================================

local W = {}

W.CHAIN_NEAR = 15          -- yd beyond a node's radius that still counts as "at" that node
W.CHAIN_Z = 12             -- yd: a node with a height is the goal's only within this
W.ENTRANCE_YD = 70         -- yd: an entrance this close to a goal can be the way in
W.PORTAL_STEP = 8          -- yd: from here the last step into a portal is a straight step

local D = { data = nil, read = false }

local function data()
    if D.read then return D.data end
    D.read = true
    local ok, t = pcall(require, "data/polestar_world")
    if ok and type(t) == "table" then D.data = t end
    return D.data
end
W.data = data

local function d2(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

local function continent()
    local ok, c = pcall(function() return core.get_instance_id() end)
    if ok and type(c) == "number" then return c end
    return nil
end
W.continent = continent

--- The portal-only area (Polestar `areas`) that holds (x, y, z) on continent c, or nil.
function W.area_at(c, x, y, z)
    local t = data()
    if not t or not x then return nil end
    for _, a in ipairs(t.areas or {}) do
        if a.c == c and x <= a.top and x >= a.bottom and y <= a.left and y >= a.right
            and (not a.zmin or (type(z) == "number" and z >= a.zmin and z <= a.zmax)) then
            return a
        end
    end
    return nil
end

--- A portal we can take: no NPC to talk to, no race-only portal, and its item (Gnomeregan's 9173) in the bags.
function W.usable(p)
    if p.npc or p.race then return false end
    if p.item then
        local okb, bags = pcall(require, "bags")
        local n = okb and type(bags) == "table" and type(bags.count) == "function"
            and tonumber((select(2, pcall(bags.count, p.item)))) or 0
        if (n or 0) < 1 then return false end
    end
    return true
end

--- The way into the portal-only area holding `dest`, from outside it: { x, y, z, portal, area } - the portal's entry
--- point (walk there, then step in) - or nil (no area, already inside, another continent, no usable portal).
function W.portal_leg(dest, here)
    local t = data()
    if not t or not dest then return nil end
    local c = continent()
    if not c then return nil end
    local area = W.area_at(c, dest.x, dest.y, dest.z)
    if not area then return nil end
    if here and W.area_at(c, here.x, here.y, here.z) == area then return nil end
    local best, bd = nil, nil
    for _, p in ipairs(t.portals or {}) do
        if p.a.c == c and p.b.c == c and W.area_at(c, p.b.x, p.b.y, p.b.z) == area
            and W.area_at(c, p.a.x, p.a.y, p.a.z) ~= area and W.usable(p) then
            local d = here and d2(here.x, here.y, p.a.x, p.a.y) or 0
            if not bd or d < bd then best, bd = p, d end
        end
    end
    if not best then return nil end
    return { x = best.a.x, y = best.a.y, z = best.a.z, portal = best, area = area }
end

local function node_at(n, x, y, z)
    if d2(n.x, n.y, x, y) > (n.r or 0) + W.CHAIN_NEAR then return false end
    if n.z and type(z) == "number" and math.abs(n.z - z) > W.CHAIN_Z then return false end
    return true
end

--- The chain nodes to walk toward `dest` (a list of { x, y, z }), or nil: `dest` is at a chain node past the first, the
--- player is not at that node already; the walk runs from the node nearest the player (on the chain's own order,
--- either direction for an "open both" chain) to the goal's node, then the goal.
function W.chain_points(dest, here)
    local t = data()
    if not t or not dest or not here then return nil end
    local c = continent()
    for _, ch in ipairs(t.chains or {}) do
        local nodes = ch.nodes or {}
        local gi = nil
        for i = 1, #nodes do
            if nodes[i].c == c and node_at(nodes[i], dest.x, dest.y, dest.z) then gi = i end
        end
        if gi and gi > 1 and not node_at(nodes[gi], here.x, here.y, here.z) then
            local si, sd = nil, nil
            for i = 1, #nodes do
                local d = d2(nodes[i].x, nodes[i].y, here.x, here.y)
                if not sd or d < sd then si, sd = i, d end
            end
            local list, step = {}, (si <= gi) and 1 or -1
            if step < 0 and ch.open ~= "both" then return nil end
            for i = si, gi, step do
                local n = nodes[i]
                list[#list + 1] = { x = n.x, y = n.y, z = n.z or here.z }
            end
            list[#list + 1] = { x = dest.x, y = dest.y, z = dest.z }
            return list, ch
        end
    end
    return nil
end

--- The nearest cave / building / tunnel / gate entrance within ENTRANCE_YD of `dest` that is nearer the goal than the
--- player is, or nil.
function W.entrance(dest, here)
    local t = data()
    if not t or not dest then return nil end
    local c = continent()
    local best, bd = nil, nil
    local mine = here and d2(here.x, here.y, dest.x, dest.y) or 1e9
    for _, e in ipairs(t.entrances or {}) do
        if e.c == c then
            local d = d2(e.x, e.y, dest.x, dest.y)
            if d <= W.ENTRANCE_YD and d < mine and (not bd or d < bd) then
                if not here or d2(here.x, here.y, e.x, e.y) > (e.r or 0) then best, bd = e, d end
            end
        end
    end
    return best
end

--- 0.1.93 / Party 0.2.75 (Phase 4, I19): the lift between the player and `dest` (Polestar_Nav Chokepoints lift
--- landings, Undercity / Thunder Bluff ...): the player stands on one landing's level near the shaft and the goal on
--- the other's -> { from, to } landings, or nil. The two landings of a lift share its name and lie within LIFT_PAIR yd.
W.LIFT_PAIR, W.LIFT_NEAR, W.LIFT_Z = 15, 120, 10
function W.lift_between(dest, here)
    local t = data()
    if not t or not dest or not here or type(dest.z) ~= "number" or type(here.z) ~= "number" then return nil end
    local c = continent()
    local lifts = t.lifts or {}
    for i = 1, #lifts do
        local a = lifts[i]
        if a.c == c and math.abs(here.z - a.z) <= W.LIFT_Z and d2(here.x, here.y, a.x, a.y) <= W.LIFT_NEAR then
            for j = 1, #lifts do
                local b = lifts[j]
                if j ~= i and b.c == c and b.lift == a.lift and d2(a.x, a.y, b.x, b.y) <= W.LIFT_PAIR
                    and math.abs(b.z - a.z) > W.LIFT_Z and math.abs(dest.z - b.z) <= W.LIFT_Z
                    and d2(dest.x, dest.y, b.x, b.y) <= W.LIFT_NEAR then
                    return { from = a, to = b }
                end
            end
        end
    end
    return nil
end

--- The spirit healers of continent c: { { x, y }, ... }.
function W.healers(c)
    local t = data()
    local out = {}
    if not t then return out end
    for _, h in ipairs(t.healers or {}) do
        if h[1] == c then out[#out + 1] = { x = h[2], y = h[3] } end
    end
    return out
end

--- The nearest spirit healer to (x, y) on continent c: { x, y }, yards - or nil.
function W.nearest_healer(c, x, y)
    local best, bd = nil, nil
    for _, h in ipairs(W.healers(c)) do
        local d = d2(h.x, h.y, x, y)
        if not bd or d < bd then best, bd = h, d end
    end
    return best, bd
end

--- The Codex reagent vendors Polestar lists (QoL/Data.lua reagentVendors): { [npc] = true }.
function W.reagent_vendors()
    local t = data()
    local out = {}
    for _, id in ipairs(t and t.reagent_vendors or {}) do out[id] = true end
    return out
end

function W._reset() D.data, D.read = nil, false end

return W
