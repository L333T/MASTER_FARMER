-- ============================================================================
-- Master Farmer - Polestar Party / Polestar Questing (shared, identical in both)
-- quest/pstarget.lua - Polestar's target button, run automatically once a second
-- ============================================================================
-- PP 0.2.97 / PQ 0.1.106 (user 2026-12-15: "automatically use the Polestar Addon targeting, that targets and adds a Skull icon
-- to enemy targets needed for the current quest within range of the player ... search for these targets once every second and
-- navigate to the skull target and attack ... Keep navigating through the waypoints until the target or targets are found").
--
-- Polestar's target button (Interface/AddOns/Polestar/QoL/Buttons.lua: PolestarTargetButton / PolestarTargetRow<n>, Buttons
-- .TargetNames + Buttons.TargetMacro) is a secure macro: /cleartarget, /targetexact <name> for each open kill / collect goal's
-- mob of the live step, then /tm (a skull). A plugin cannot press a secure button, so its choice is made here from the same
-- goals (core.addons.polestar.get_current_step via quest/guide): every open kill or collect goal of the step whose quest is in
-- the log and not finished names its mobs (guide.find_mob: the goal's npc ids / names; guide.find_source_mob: the creatures that
-- drop a collect goal's item). Unlike the engine's own goal search (TK.area: around the goal's waypoint), this one is around the
-- PLAYER, RANGE yd, so a needed mob passed on the way to the waypoint is fought. Like Polestar it skips the mobs of a quest not
-- taken yet (Buttons.lua #5222).
--
-- Once a GAP s, out of combat, with no live kill target and no NPC dialog: the nearest such mob gets the skull
-- (game_object:set_target_marker_index(8), game_object.lua:184; only when it does not wear one) and the engine's own engage
-- (target, walk into range, the class rotation; loot follows). Between scans and when nothing is found the engine goes on with
-- the goal and its waypoints as before.
local M = {}
M.GAP = 1.0          -- s between searches (the user's "once every second")
M.RANGE = 50         -- yd around the player (the /targetexact reach of the button, roughly)
M.SKULL = 8          -- raid target icon 8 = skull
-- goal kinds the search never interrupts: travel legs, the hearth, a confirmation, a step only the player can do
M.SKIP_KINDS = { fly = true, fpath = true, hearth = true, confirm = true, manual = true }

local S = { at = -1e9, said = nil }

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

--- true when the goal's quest is in the log with an objective still open (a quest not in the log: its accept is still to come)
local function quest_open(guide, goal)
    local q = tonumber(goal.quest_id)
    if not q or q <= 0 then return true end                  -- a kill / collect goal without a quest (a guide grind) counts
    if type(guide.objectives) ~= "function" then return true end
    local objs = guide.objectives(q)
    if type(objs) ~= "table" or #objs == 0 then return false end
    for i = 1, #objs do
        if type(objs[i]) == "table" and not objs[i].finished then return true end
    end
    return false
end

--- The step's open kill / collect goals, in guide order: { goal, kind }.
function M.goals(guide)
    local out = {}
    if type(guide) ~= "table" or type(guide.goals) ~= "function" then return out end
    local list = safe(guide.goals) or {}
    for _, g in ipairs(list) do
        local held = type(g) == "table" and type(guide.goal_held) == "function"
            and safe(function() return guide.goal_held(g.index, g) end) == true
        if type(g) == "table" and g.is_complete ~= true and not held then
            local kind = type(guide.classify) == "function" and safe(function() return guide.classify(g) end) or nil
            if (kind == "kill" or kind == "collect") and quest_open(guide, g) then out[#out + 1] = { goal = g, kind = kind } end
        end
    end
    return out
end

--- The nearest mob any of those goals wants, within RANGE of the player: unit, distance, goal.
function M.find(player, guide, goals)
    local best, best_d, best_g = nil, nil, nil
    for _, e in ipairs(goals) do
        local g = e.goal
        local own_only = g.target_id == nil and (g.target == nil or g.target == "")
        local u, d = nil, nil
        if type(guide.find_mob) == "function" then
            u, d = guide.find_mob(player, M.RANGE, g, own_only)
        end
        if not u and e.kind == "collect" and type(guide.find_source_mob) == "function" then
            u, d = guide.find_source_mob(player, M.RANGE, g)
        end
        if u and type(d) == "number" and d <= M.RANGE and (best_d == nil or d < best_d) then best, best_d, best_g = u, d, g end
    end
    return best, best_d, best_g
end

--- Polestar's mark: the skull, unless the unit already wears an icon.
function M.mark(unit)
    local cur = safe(function() return unit:get_target_marker_index() end)
    if type(cur) == "number" and cur ~= 0 then return false end
    local ok = pcall(function() unit:set_target_marker_index(M.SKULL) end)
    return ok
end

--- The engine's tick, before the goal's own work. ctx = { kind, label, in_dialog, engage(player, unit, note) }.
--- Returns true when it engaged a target this tick (the engine returns then).
function M.tick(player, ctx)
    if not player or type(ctx) ~= "table" or type(ctx.engage) ~= "function" then return false end
    if M.SKIP_KINDS[ctx.kind] or ctx.in_dialog then return false end
    local izi = safe(function() return require("common/izi_sdk") end)
    local now = izi and type(izi.now) == "function" and safe(izi.now) or nil
    if type(now) ~= "number" then return false end
    if now >= S.at and now - S.at < M.GAP then return false end
    S.at = now
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end
    local st = package.loaded["state"]
    local cur = type(st) == "table" and type(st.target) == "table" and st.target or nil
    if cur and cur.kind == "kill" and cur.unit and safe(function() return cur.unit:is_valid() end) == true
        and safe(function() return cur.unit:is_dead() end) ~= true then
        return false                                          -- a kill target lives: the engine's fight goes on with it
    end
    local okg, guide = pcall(require, "quest/guide")
    if not okg or type(guide) ~= "table" then return false end
    local goals = M.goals(guide)
    if #goals == 0 then S.said = nil return false end
    local unit, d, goal = M.find(player, guide, goals)
    if not unit then return false end
    local name = tostring(safe(function() return unit:get_name() end))
    local marked = M.mark(unit)
    local text = tostring(goal.line or goal.text or goal.target or ("goal " .. tostring(goal.index)))
    local key = name .. "|" .. tostring(goal.index)
    if S.said ~= key then
        S.said = key
        trail("polestar target: %s at %.0f yd for '%s'%s - attacking (while on '%s')", name, d or -1, text,
            marked and ", skull marked" or "", tostring(ctx.label))
    end
    ctx.engage(player, unit, "Polestar target: " .. text)
    return true
end

function M.reset() S.at, S.said = -1e9, nil end
M._S = S

return M
