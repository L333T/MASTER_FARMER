-- ============================================================================
-- Auto BG - crumbs.lua
-- The followed unit's own path: its x, y, z saved as it moves (breadcrumbs).
-- ============================================================================
-- 2.1.0, user: "When following an Ally or an enemy target, save their x, y, z
-- positions and follow by moving through those waypoints." One trail per
-- followed unit (ally or enemy, by GUID): a point every STEP yd it moves, at
-- most MAX points; a jump of JUMP yd (teleport, resurrection) starts it over.
-- crumbs.path(me_pos) is the rest of the trail from the point nearest the
-- player (the ones behind are dropped), ending where the unit stands now.
-- Travel is Sentinel move_to (navsm); this module only records positions.
-- ============================================================================

local M = {}

M.STEP = 5.0          -- 2.4.0 (user): a waypoint every 5 yd of the followed player's position
M.WINDOW = 20.0       -- 2.4.0 (user): routes in 20 yd windows (a fresh window is issued as it is walked)
M.MAX = 120
M.JUMP = 40.0
M.REACH = 2.5
-- 2.6.0 (user: "use height ... to not path into walls or steep cliffs"): a
-- crumb whose height changed more than STEEP_PER_YD per yard (+ STEEP_PAD) from
-- the one before is a drop / climb the followed player made (a ledge, a cliff
-- jump) - a trail through it is not walked; the caller paths on the navmesh.
M.STEEP_PER_YD, M.STEEP_PAD = 1.2, 0.5
M.stats_steep = 0

local function steep(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    local flat = math.sqrt(dx * dx + dy * dy)
    return math.abs((a.z or 0) - (b.z or 0)) > flat * M.STEEP_PER_YD + M.STEEP_PAD
end
M.steep = steep

local trails = {}            -- key -> { pts = { {x,y,z}, ... }, t = last seen }
M.stats = { points = 0, resets = 0 }

local function d3(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- Record `pos` for the unit `key` (call every scan).
function M.track(key, pos, t)
    if key == nil or type(pos) ~= "table" or type(pos.x) ~= "number" then return end
    key = tostring(key)
    local tr = trails[key]
    if not tr then
        tr = { pts = {}, t = t }
        trails[key] = tr
    end
    tr.t = t
    local last = tr.pts[#tr.pts]
    local p = { x = pos.x, y = pos.y, z = pos.z or 0 }
    if not last then
        tr.pts[1] = p
        return
    end
    local moved = d3(last, p)
    if moved > M.JUMP then
        tr.pts = { p }
        M.stats.resets = M.stats.resets + 1
    elseif moved >= M.STEP then
        p.steep = steep(last, p)
        tr.pts[#tr.pts + 1] = p
        M.stats.points = M.stats.points + 1
        if #tr.pts > M.MAX then table.remove(tr.pts, 1) end
    end
end

--- The trail still ahead of the player, ending at `unit_pos` (or nil).
function M.path(key, me_pos, unit_pos)
    local tr = key ~= nil and trails[tostring(key)] or nil
    if not tr or #tr.pts == 0 or type(me_pos) ~= "table" then return nil end
    -- drop what is behind: everything before the nearest point
    local best_i, best_d = 1, nil
    for i = 1, #tr.pts do
        local d = d3(me_pos, tr.pts[i])
        if not best_d or d < best_d then best_i, best_d = i, d end
    end
    if best_d and best_d <= M.REACH then best_i = best_i + 1 end
    for _ = 1, best_i - 1 do
        if #tr.pts > 1 then table.remove(tr.pts, 1) end
    end
    -- 2.4.0: one WINDOW of the trail, measured from the player along the points
    local out, run, prev, cut = {}, 0, me_pos, false
    for i = 1, #tr.pts do
        local p = tr.pts[i]
        -- 2.6.0: a drop / climb on the way (or from the player to the trail): no trail
        if p.steep or (i == 1 and steep(me_pos, p) and d3(me_pos, p) > M.REACH) then
            M.stats_steep = M.stats_steep + 1
            return nil, best_d
        end
        run = run + d3(prev, p)
        if run > M.WINDOW and #out > 0 then cut = true break end
        out[#out + 1] = p
        prev = p
    end
    if not cut and unit_pos and (not out[#out] or d3(out[#out], unit_pos) >= 1.0) then
        out[#out + 1] = { x = unit_pos.x, y = unit_pos.y, z = unit_pos.z or 0 }
    end
    return out, best_d
end

--- Trails not seen for `age` s are dropped.
function M.prune(t, age)
    for k, tr in pairs(trails) do
        if t - (tr.t or 0) > (age or 60) then trails[k] = nil end
    end
end

function M.reset() trails = {} end

return M
