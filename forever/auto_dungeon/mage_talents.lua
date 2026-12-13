-- Mage talent state and progression (Forever trait trees).
--
-- Natives used (live stub core.lua, core.game_ui, dot calls):
--   get_active_talents()              -> {{node_id, spell_id, name, rank, max_rank}, ...}
--   get_talent_node_info(node_id)     -> {active_rank, ...} | nil
--   get_unspent_talent_points()       -> integer
--   can_purchase_talent_rank(node_id) -> boolean
--   learn_talent(node_id)             -> boolean (request accepted)
-- No reset, rollback, wipe or staged call is used anywhere in this module.
-- Talents are matched to nodes by localized name (data.talents[key].name), falling back to
-- spell_id. A node id is never invented: a talent that is not in get_active_talents has no
-- known node, so it reads as rank 0 and cannot be spent here.
-- Progression evaluation (earlier Arcane Blast, Ice Block, Cold Snap, Ice Barrier): see
-- docs/AUTO_DUNGEON_MAGE_ENGINE_SOURCES.md section 7 (all four remain open).
local data = require("mage_data")

local M = {}

-- Events that mean "read the talents again" (consumed by the main event dispatch).
M.EVENTS = {
    TRAIT_CONFIG_UPDATED = true,
    TRAIT_NODE_CHANGED = true,
    PLAYER_TALENT_UPDATE = true,
    CHARACTER_POINTS_CHANGED = true,
}

local reporter = nil
local reported = {}
local spend_on = false

function M.set_reporter(fn) reporter = fn; reported = {} end
function M.set_spend(on) spend_on = on == true end
function M.spend_enabled() return spend_on end

local function report(tag, err)
    if reported[tag] then return end
    reported[tag] = true
    local msg = "mage_talents: " .. tag .. " failed: " .. tostring(err)
    if reporter then pcall(reporter, msg)
    elseif core and core.log_error then pcall(core.log_error, msg) end
end

-- The real api, built from core.game_ui. Only the calls this module needs; {} without a host.
function M.native()
    local api = {}
    local ui = core and core.game_ui
    if type(ui) ~= "table" then return api end
    for _, name in ipairs({"get_active_talents", "get_talent_node_info", "get_unspent_talent_points",
        "can_purchase_talent_rank", "learn_talent"}) do
        if type(ui[name]) == "function" then api[name] = ui[name] end
    end
    return api
end

local function call(api, name, ...)
    local fn = type(api) == "table" and api[name]
    if type(fn) ~= "function" then return nil end
    local ok, a = pcall(fn, ...)
    if not ok then report(name, a); return nil end
    return a
end

local by_name, by_spell = {}, {}
local function norm(s) return (tostring(s):lower():gsub("^%s+", ""):gsub("%s+$", "")) end
for key, t in pairs(data.talents) do
    by_name[norm(t.name)] = key
    if t.spell_id then by_spell[t.spell_id] = key end
end

local function num(v) return type(v) == "number" and v or nil end

-- snapshot: rank(key), unspent, nodes[key] = node_id, ranks[key], points[tree]
function M.refresh(api)
    local ranks, nodes, points = {}, {}, {}
    local list = call(api, "get_active_talents")
    if type(list) == "table" then
        for _, e in ipairs(list) do
            if type(e) == "table" then
                local key = (type(e.name) == "string" and by_name[norm(e.name)]) or by_spell[e.spell_id]
                if key then
                    local r = num(e.rank) or 0
                    if e.node_id then
                        local info = call(api, "get_talent_node_info", e.node_id)
                        if type(info) == "table" and num(info.active_rank) and info.active_rank > r then r = info.active_rank end
                        nodes[key] = e.node_id
                    end
                    ranks[key] = math.max(ranks[key] or 0, r)
                end
            end
        end
    end
    for key, r in pairs(ranks) do
        local tree = data.talents[key].tree
        points[tree] = (points[tree] or 0) + r
    end
    local unspent = call(api, "get_unspent_talent_points")
    local snap = {ranks = ranks, nodes = nodes, points = points, unspent = num(unspent)}
    snap.rank = function(key) return ranks[key] or 0 end
    return snap
end

function M.changed(a, b)
    if a == nil and b == nil then return false end
    if a == nil or b == nil then return true end
    if a.unspent ~= b.unspent then return true end
    for key in pairs(data.talents) do
        if a.rank(key) ~= b.rank(key) then return true end
    end
    return false
end

-- Why a step cannot be taken now, or nil. Only the prerequisite rule is a hard block: the
-- talent's required talent must be learned. (Tier points are advisory, see tier_note.)
function M.blocked(step, snap)
    local t = step and data.talents[step.key]
    if not t then return "unknown talent" end
    if t.requires and snap.rank(t.requires) < 1 then
        return "requires " .. data.talents[t.requires].name
    end
    return nil
end

-- Advisory only: the tree needs (tier - 1) * 5 points before a tier opens, but the points known
-- here come from data.talents alone (passives are not in it) and the native list carries no tree,
-- so the count can be low. Returns a note string or nil; never blocks.
function M.tier_note(step, snap)
    local t = step and data.talents[step.key]
    if not t or not t.tier or t.tier <= 1 then return nil end
    local need = (t.tier - 1) * 5
    local have = snap.points[t.tree] or 0
    if have < need then
        return "tier " .. t.tier .. " may need " .. need .. " " .. t.tree .. " points; only " .. have
            .. " counted (passives and untracked talents are invisible)"
    end
    return nil
end

-- First unmet, unblocked step of the user's table for `level` (with `note` when the tier count
-- is uncertain); second return lists skipped steps as {key, reason}. Never touches the game.
function M.recommended(level, snap, exclude)
    local skipped, seen = {}, {}
    local found
    for _, e in ipairs(data.progression) do
        local t = data.talents[e.talent]
        local target = math.min(e.rank, t and t.max_rank or e.rank)
        if e.level <= level and snap.rank(e.talent) < target and not seen[e.talent]
            and not (exclude and exclude[e.talent]) then
            local step = {key = e.talent, rank = target}
            local why = M.blocked(step, snap)
            if why then
                seen[e.talent] = true
                skipped[#skipped + 1] = {key = e.talent, reason = why}
            elseif not found then
                step.note = M.tier_note(step, snap)
                found = step
            end
        end
    end
    return found, skipped
end

-- Buys one rank of step.key when spending is switched on and the client says it is allowed.
function M.spend(api, step)
    if not spend_on or type(step) ~= "table" then return false end
    local snap = M.refresh(api)
    if M.blocked(step, snap) then return false end   -- prerequisite only; the client's can_purchase_talent_rank decides tiers
    local node = snap.nodes[step.key]
    if not node then return false end
    local t = data.talents[step.key]
    if snap.rank(step.key) >= math.min(step.rank, t.max_rank) then return false end
    if call(api, "can_purchase_talent_rank", node) ~= true then return false end
    return call(api, "learn_talent", node) == true
end

return M
