-- Auto Dungeon 0.69.0 (user, 2026-12-07): "add check for Whirlwind Aura SpellID: 8989, when enemy target has This Aura
-- pause spell Casting, and keep player position away from the enemy mob by 15 yards".
--   has(target)     the target has aura 8989 (game_object:buff_up(spec), izi live stub izi_sdk.lua) - casts pause
--   spinning(list)  positions of the enemies that have it
--   guard(safe, s)  a safe-point check that also refuses ground within KEEP_YD of a spinner (every walk uses it)
--   inside / away_spot  the player inside KEEP_YD of a spinner, and a safe spot KEEP_YD + MARGIN_YD from all of them
-- Pure: main.lua passes its unit() reader and does the walking (AXIOM, nav.move).
local M = {}

M.AURA_ID = 8989
M.KEEP_YD = 15
M.MARGIN_YD = 2        -- the way out ends this far past KEEP_YD, so a small drift does not start another walk
M.FLOOR_YD = 6         -- a spinner more than this above / below is on another floor (the danger map's own rule)

function M.has(target, unit)
    if target == nil then return false end
    return unit(target, "buff_up", M.AURA_ID) == true
end

function M.spinning(enemies, unit)
    local out = {}
    for _, enemy in ipairs(enemies or {}) do
        if M.has(enemy, unit) then
            local pos = unit(enemy, "get_position")
            if pos and type(pos.x) == "number" then out[#out + 1] = { x = pos.x, y = pos.y, z = pos.z or 0 } end
        end
    end
    return out
end

local function near(spots, x, y, z, yards)
    for _, s in ipairs(spots) do
        if math.abs((s.z or 0) - (z or 0)) < M.FLOOR_YD and (s.x - x) ^ 2 + (s.y - y) ^ 2 < yards * yards then
            return true
        end
    end
    return false
end

function M.guard(safe_point, spots)
    if not spots or #spots == 0 then return safe_point end
    return function(x, y, z)
        if near(spots, x, y, z, M.KEEP_YD) then return false end
        return safe_point(x, y, z)
    end
end

function M.inside(origin, spots)
    return origin ~= nil and spots ~= nil and near(spots, origin.x, origin.y, origin.z, M.KEEP_YD)
end

--- A spot KEEP_YD + MARGIN_YD from the nearest spinner: straight away from it first, then turning by 30 degree steps
--- either way; it must pass `safe_point` and be clear of every spinner. nil when none is.
function M.away_spot(origin, spots, safe_point)
    local nearest, best
    for _, s in ipairs(spots or {}) do
        local d2 = (s.x - origin.x) ^ 2 + (s.y - origin.y) ^ 2
        if math.abs((s.z or 0) - (origin.z or 0)) < M.FLOOR_YD and (not best or d2 < best) then nearest, best = s, d2 end
    end
    if not nearest then return nil end
    local heading = math.atan2(origin.y - nearest.y, origin.x - nearest.x)
    if best < 0.01 then heading = 0 end
    local reach = M.KEEP_YD + M.MARGIN_YD
    for step = 0, 6 do
        for _, sign in ipairs(step == 0 and { 1 } or { 1, -1 }) do
            local theta = heading + sign * step * math.rad(30)
            local x, y, z = nearest.x + reach * math.cos(theta), nearest.y + reach * math.sin(theta), origin.z
            if not near(spots, x, y, z, M.KEEP_YD + 1) and safe_point(x, y, z) then
                return { x = x, y = y, z = z }
            end
        end
    end
    return nil
end

return M
