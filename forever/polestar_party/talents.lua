-- ============================================================================
-- Master Farmer - Polestar Questing
-- talents.lua - spend talent points on Polestar's recommended build (1.2.177; Polestar builds 0.1.79)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- User: "Use the following API for setting talents, use guide recommended talents."
-- Builds: the installed Polestar addon's (Polestar/Talents/Builds.lua through psdata.lua; 0.1.79 / Party 0.2.59, user
-- 2026-12-11 "use Polestar Addon's and LibForeverData addon for all data sources" - data/an older data import is gone).
-- Each point is a node with its entry id, so a talent not owned yet is bought by its node (no staging needed);
-- the staging read below stays for a node the data does not name.
-- WoW Forever uses trait trees (core.game_ui, live stub):
--   get_active_talents          what is owned, with names and ranks
--   get_talent_tree_ids / _nodes, get_talent_node_info, can_purchase_talent_rank
--   learn_talent(node[, entry]) buys one rank and applies it (no refund)
-- A node that is not owned has NO name in this API. Its name is read by staging it
-- (stage_talent, nothing is spent), reading get_active_talents, then rollback_talents.
-- NOT proven in game that a staged talent shows there: if it does not, no name is found
-- and nothing is bought.
--
-- Safety: off unless "Auto Talents" is ticked; only out of combat, with a point to
-- spend, can_change_talents true and NO staged changes (a talent window with unapplied
-- changes is the player's own - and learn_talent would apply them). A point is bought
-- only for the exact next name of the build; if that cannot be bought, nothing is.
-- ============================================================================

local M = {}

M.GAP, M.IDLE_GAP, M.WAIT_GAP = 2.0, 10.0, 60.0
M.TRIES = 3

local next_t, pending, stopped, fails = -1e9, nil, false, 0
local known = {}          -- "node:entry" -> talent name read by staging
local said = {}

local function call(obj, name, ...)
    local f = obj and obj[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, obj, ...)
    if ok then return v end
    return nil
end

--- core.game_ui.<name>(...), nil when missing or it errors.
local function ui(name, ...)
    local f = core.game_ui and core.game_ui[name]
    if type(f) ~= "function" then return nil end
    local ok, a, b = pcall(f, ...)
    if ok then return a, b end
    return nil
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "talent", fmt, ...) end
end

local function once(key, fmt, ...)
    if said[key] then return end
    said[key] = true
    trail(fmt, ...)
end

--- name -> { rank, node } of the talents owned (or staged).
local function owned()
    local out, by_node = {}, {}
    local list = ui("get_active_talents")
    for _, t in ipairs(type(list) == "table" and list or {}) do
        if type(t) == "table" and type(t.name) == "string" then
            out[t.name] = { rank = tonumber(t.rank) or 0, node = t.node_id }
            if t.node_id then by_node[t.node_id] = t.name end
        end
    end
    return out, by_node
end

local function names_of(data, build)
    local out = {}
    for i, index in ipairs(build.order) do out[i] = data.names[index] end
    return out
end

--- The build to follow. The builds share their early talents, so the ORDER counts: first
--- how many owned ranks lie within the build's first N points (N = points owned), then how
--- many the build holds at all; the guide's suggested one on a tie (and with nothing spent).
function M.pick(data, have)
    if type(data) ~= "table" or type(data.builds) ~= "table" then return nil end
    local total = 0
    for _, t in pairs(have) do total = total + t.rank end
    local best, best_score = nil, -1
    for _, build in ipairs(data.builds) do
        local count, early, all, prefix = {}, {}, 0, 0
        for i, n in ipairs(names_of(data, build)) do
            count[n] = (count[n] or 0) + 1
            if i <= total then early[n] = (early[n] or 0) + 1 end
        end
        for n, t in pairs(have) do
            prefix = prefix + math.min(t.rank, early[n] or 0)
            all = all + math.min(t.rank, count[n] or 0)
        end
        local score = prefix * 1000 + all
        if score > best_score or (score == best_score and build.suggested) then best, best_score = build, score end
    end
    return best
end

--- The next talent name of `build`: the first point whose name is owned fewer times than
--- the build has asked for by then (the guide's own rule). nil when the build is filled.
function M.next_name(data, build, have)
    local count = {}
    for _, n in ipairs(names_of(data, build)) do
        count[n] = (count[n] or 0) + 1
        if count[n] > (have[n] and have[n].rank or 0) then return n end
    end
    return nil
end

--- Drop whatever is staged. False when something stays staged.
local function unstage()
    ui("rollback_talents")
    return ui("has_staged_talent_changes") ~= true
end

--- The name of the unowned node (entry for a choice node), read by staging it.
local function probe(node, entry)
    local key = tostring(node) .. ":" .. tostring(entry or 0)
    if known[key] then return known[key] end
    local staged = ui("stage_talent", node, entry)
    local name = nil
    if staged == true then
        local _, by_node = owned()
        name = by_node[node]
    end
    if not unstage() then
        stopped = true
        trail("stopped: a staged talent could not be rolled back - check the talent window")
        return nil
    end
    known[key] = name
    return name
end

--- node, entry of the buyable talent called `name`, or nil.
local function find_node(name, by_node)
    local trees = ui("get_talent_tree_ids")
    for _, tree in ipairs(type(trees) == "table" and trees or {}) do
        local nodes = ui("get_talent_tree_nodes", tree)
        for _, node in ipairs(type(nodes) == "table" and nodes or {}) do
            local info = by_node[node] == nil and ui("get_talent_node_info", node) or nil
            if type(info) == "table" and info.is_visible ~= false then
                local choices = info.node_type == 2 and info.entry_ids or { false }
                for _, e in ipairs(choices or {}) do
                    local entry = e or nil
                    if ui("can_purchase_talent_rank", node, entry) == true then
                        if probe(node, entry) == name then return node, entry end
                        if stopped then return nil end
                    end
                end
            end
        end
    end
    return nil
end

local function enabled()
    local ok, gui = pcall(require, "gui")
    return ok and type(gui) == "table" and type(gui.is_on) == "function" and gui.is_on("auto_talents") == true
end

--- One update. True when a point was spent this tick.
function M.tick(player)
    if stopped or not player or not enabled() then return false end
    local ok_t, t = pcall(core.time)
    t = ok_t and tonumber(t) or 0
    if t < next_t then return false end
    next_t = t + M.GAP
    if call(player, "is_dead_or_ghost") == true or call(player, "is_in_combat") == true
        or call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true then
        return false
    end
    local have, by_node = owned()
    if pending then
        local now_rank = have[pending.name] and have[pending.name].rank or 0
        if now_rank > pending.rank then
            trail("learned %s (rank %d)", pending.name, now_rank)
            fails = 0
        else
            fails = fails + 1
            trail("%s did not land (try %d of %d)", pending.name, fails, M.TRIES)
            if fails >= M.TRIES then stopped = true trail("stopped for this session") end
        end
        pending = nil
        if stopped then return false end
    end
    if (tonumber((ui("get_unspent_talent_points"))) or 0) <= 0 then
        next_t = t + M.IDLE_GAP
        return false
    end
    if ui("can_change_talents") ~= true then return false end
    if ui("has_staged_talent_changes") == true then
        once("staged", "waiting: the talent window has changes that are not applied")
        return false
    end
    local okp, ps = pcall(require, "psdata")
    local data = okp and type(ps) == "table" and type(ps.talent_builds) == "function"
        and ps.talent_builds(call(player, "get_class")) or nil
    local build = data and M.pick(data, have)
    if not build then return false end
    once("build", "following Polestar's %s build", tostring(build.name))
    local name = M.next_name(data, build, have)
    if not name then
        once("done", "the %s build is filled", tostring(build.name))
        next_t = t + M.WAIT_GAP
        return false
    end
    local node, entry = have[name] and have[name].node, nil
    local known_node = type(data.node_of) == "table" and data.node_of[name] or nil
    if not node and known_node then node, entry = known_node.node, known_node.entry end
    if not node then node, entry = find_node(name, by_node) end
    if stopped then return false end
    if not node or ui("can_purchase_talent_rank", node, entry) ~= true then
        once("wait:" .. name, "next in the build is %s - not found or not buyable yet, nothing spent", name)
        next_t = t + M.WAIT_GAP
        return false
    end
    if ui("has_staged_talent_changes") == true then return false end
    pending = { name = name, rank = have[name] and have[name].rank or 0 }
    trail("buying %s (node %s)", name, tostring(node))
    if entry then ui("learn_talent", node, entry) else ui("learn_talent", node) end
    return true
end

function M.reset()
    next_t, pending, stopped, fails = -1e9, nil, false, 0
    known, said = {}, {}
end

return M
