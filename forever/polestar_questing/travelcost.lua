-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared file)
-- travelcost.lua - Polestar's travel time margins (hearth, teleport)
-- ============================================================================
-- Phase 2 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md (I20; Polestar Nav/Travel.lua): yards become seconds at
-- M.WALK yd/s, times M.MOUNT while mounted (unit:is_mounted). A hearth is worth it only on a trip of at least M.HEARTH_MIN s
-- that it shortens by at least M.HEARTH_SAVE s (the hearth itself costs M.HEARTH_COST s); a teleport must save
-- max(M.TP_SAVE s, M.TP_SHARE of the walk); within M.WALK_ONLY yd of the target only walking is considered.
-- No game call except unit:is_mounted on the player passed in.
-- ============================================================================

local M = {}

M.WALK = 7
M.MOUNT = 1.6
M.HEARTH_MIN = 180
M.HEARTH_SAVE = 120
M.HEARTH_COST = 15
M.TP_COST = 15
M.TP_SAVE = 60
M.TP_SHARE = 0.2
M.WALK_ONLY = 100

function M.speed(player)
    local mounted = false
    if player then
        local ok, v = pcall(function() return player:is_mounted() end)
        mounted = ok and v == true
    end
    return M.WALK * (mounted and M.MOUNT or 1)
end

function M.seconds(yd, player)
    return (tonumber(yd) or 0) / M.speed(player)
end

--- Is a hearth worth it: the goal `d_here` yd from the player, `d_bind` yd from the bind? true, or false and why.
function M.hearth_worth(d_here, d_bind, player)
    if (tonumber(d_here) or 0) <= M.WALK_ONLY then return false, "within the walk-only distance" end
    local walk = M.seconds(d_here, player)
    if walk < M.HEARTH_MIN then return false, string.format("a %.0f s walk (hearth only from %d s)", walk, M.HEARTH_MIN) end
    local by_hearth = M.HEARTH_COST + M.seconds(d_bind, player)
    if walk - by_hearth < M.HEARTH_SAVE then
        return false, string.format("saves %.0f s (needs %d s)", walk - by_hearth, M.HEARTH_SAVE)
    end
    return true, string.format("saves %.0f s of a %.0f s walk", walk - by_hearth, walk)
end

--- Is a teleport worth it: the goal `d_here` yd away, `d_land` yd from the landing? true, or false and why.
function M.teleport_worth(d_here, d_land, player)
    if (tonumber(d_here) or 0) <= M.WALK_ONLY then return false, "within the walk-only distance" end
    local walk = M.seconds(d_here, player)
    local by_tp = M.TP_COST + M.seconds(d_land, player)
    local need = math.max(M.TP_SAVE, M.TP_SHARE * walk)
    if walk - by_tp < need then
        return false, string.format("saves %.0f s (needs %.0f s)", walk - by_tp, need)
    end
    return true, string.format("saves %.0f s of a %.0f s walk", walk - by_tp, walk)
end

return M
