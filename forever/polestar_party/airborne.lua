-- ============================================================================
-- Master Farmer - Polestar Questing
-- airborne.lua - is the character in the air?
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 1.2.194: a flight path is game_object:is_on_taxi (UnitOnTaxi, core 2.186+).
-- is_flying is the client's IsFlying (flying mount / flight form) and does not
-- say a flight path. A core without is_on_taxi answers false here, and
-- quest/travel keeps tracking the bot's own flights by their movement.
-- ============================================================================

local M = {}

--- On a flight path (taxi)?
function M.on_taxi(unit)
    if not unit then return false end
    local ok, v = pcall(function()
        local fn = unit.is_on_taxi
        return type(fn) == "function" and fn(unit) == true
    end)
    return ok and v == true
end

--- On a flight path, or flying?
function M.any(unit)
    if M.on_taxi(unit) then return true end
    if not unit then return false end
    local ok, v = pcall(function() return unit:is_flying() end)
    return ok and v == true
end

return M
