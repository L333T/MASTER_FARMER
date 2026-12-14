-- ============================================================================
-- Auto BG - bgnav.lua
-- The walking calls bg.lua / main.lua use, on top of navsm.lua.
-- ============================================================================
-- 2.7.0: every walk goes through the movement state machine (navsm.lua:
-- FOLLOW / COMBAT_HOLD / COMBAT_MOVE / RETURN and the gate before every move_to);
-- 2.22.0: on Sentinel Navigation (sentinel.lua). This module keeps the names the
-- rest of Auto BG calls:
--   go(pos, why, t)   a gated move_to (battlemaster, roam) - follow stopped first
--   stop(force)       follow off / our walk stopped; force = everything released
--   walking()         the follower, our walk or a gate check is running
--   tick(t)           navsm.tick (settings, map watch, combat edge, sharp turns)
--   claim / release   Start / Stop (2.3.0; 2.22.0: nothing is written to Sentinel)
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")
local navsm = require("navsm")

local M = {}

M.stats = { issued = 0, stops = 0 }

function M.go(pos, why, t)
    if type(pos) ~= "table" or type(pos.x) ~= "number" then return false end
    local ok = navsm.go_to(pos, why, t)
    if ok then M.stats.issued = M.stats.issued + 1 end
    return ok
end

function M.stop(force)
    M.stats.stops = M.stats.stops + 1
    if force then return navsm.stop_all("auto_bg stop") end
    navsm.hold_idle("stop")
end

function M.walking() return navsm.walking() end
function M.tick(t) navsm.tick(t) end

-- 2.22.0: Sentinel has no driver setting and its UI owns avoidance / tuning
-- (port rule 3) - claim only records the Object avoidance box (navsm.set_avoid,
-- no effect on Sentinel), release nothing.
function M.claim(avoid)
    pcall(navsm.set_avoid, avoid ~= false)
    ilog.info("navigation: AXIOM (its own steering and avoidance)")
end

function M.release()
    pcall(follow.release_driver)
end

return M
