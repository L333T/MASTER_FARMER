-- Polestar Party data shim: one lookup surface for quest, npc, object and item data, over the addon folders installed in the WoW
-- client. Nothing is bundled here. Providers are asked in this order and the first that knows the id answers:
--   1. lfd               LibForeverData            (Data/*.lua text files, world-yard spawns)
--   2. polestar_questdb  Polestar_QuestDB          (Quests/Npcs/Objects/Items.lua, map-percent spawns converted to yards)
-- 0.2.59 (user 2026-12-11: "use Polestar Addon's and LibForeverData addon for all data sources"): the live quest database bridge and the
-- bundled quest database reader are no longer providers (their files are gone).
-- Every record carries `source` (the tag above). A missing addon, an unexpected file layout or a throwing provider yields nil for
-- that provider, one log line per cause, never an error. Use: local shim = require("data/shim")
--
--   shim.quest(id)  -> { id, name, level, min_level, side (0 both, 1 Alliance, 2 Horde),
--                        start = { { kind = "npc"|"object"|"item", id } }, finish = { { kind = "npc"|"object", id } },
--                        objectives = { { kind = "kill"|"item"|"object"|"event"|"talk"|"spell", target, count } },
--                        prereqs = { { quest, mode = "all"|"any" } }, flags = { races, classes, zone, repeatable, ... }, source }
--   shim.npc(id)    -> { id, name, role, level_min, level_max, spawns, source }
--   shim.object(id) -> { id, name, spawns, source }
--   shim.item(id)   -> { id, name, quest_item (true|false|nil), sources = { { kind = "npc"|"object"|"item"|"vendor", id, chance } }, source }
--   shim.objective_targets(quest_id, objective) -> { npc_ids, object_ids, item_ids, spawns } | nil    (objective = 1-based position)
--   shim.finish_npc(quest_id) -> { id, name, spawns, source } | nil
--   shim.status() -> { lfd, polestar_questdb }     booleans: is that source usable now
--   shim.reset()    forget every cached file and record and re-arm the one-time log lines
-- spawns: { { map, x, y, z } } in world yards (map = the client Map id, z nil when unknown). objective_targets.spawns lists only
-- points that have world x / y.
local files = require("data/shim/files")

local M = {}

local PROVIDERS = {
    require("data/shim/provider_lfd"),
    require("data/shim/provider_polestar_questdb"),
}

local function call(p, method, ...)
    local fn = p[method]
    if type(fn) ~= "function" then return nil end
    local ok, r = pcall(fn, ...)
    if not ok then
        files.say("err:" .. p.source, p.source .. "." .. method .. " failed: " .. tostring(r))
        return nil
    end
    return r
end

local function first(method, id)
    id = files.int(id)
    if not id then return nil end
    for _, p in ipairs(PROVIDERS) do
        local r = call(p, method, id)
        if r then return r end
    end
    return nil
end

function M.quest(id) return first("quest", id) end
function M.npc(id) return first("npc", id) end
function M.object(id) return first("object", id) end
function M.item(id) return first("item", id) end

--- The provider tags in the order they are asked.
function M.provider_names()
    local out = {}
    for i, p in ipairs(PROVIDERS) do out[i] = p.source end
    return out
end

function M.status()
    local out = {}
    for _, p in ipairs(PROVIDERS) do out[p.source] = call(p, "available") == true end
    return out
end

local function has_drop_source(item)
    for _, s in ipairs(item.sources or {}) do
        if s.kind == "npc" or s.kind == "object" then return true end
    end
    return false
end

--- The item record that can say where the item comes from: the first provider's record that lists an npc or object source, else the
--- first record found. (shim.item keeps first-provider-wins; this is only for resolving objectives.)
local function item_with_sources(id)
    id = files.int(id)
    if not id then return nil end
    local fallback
    for _, p in ipairs(PROVIDERS) do
        local r = call(p, "item", id)
        if r then
            if has_drop_source(r) then return r end
            fallback = fallback or r
        end
    end
    return fallback
end

local function add_unique(list, seen, id)
    if id and not seen[id] then seen[id] = true list[#list + 1] = id end
end

local function add_spawns(out, rec, field)
    for _, s in ipairs(rec and rec.spawns or {}) do
        if type(s.x) == "number" and type(s.y) == "number" then
            out[#out + 1] = { map = s.map, x = s.x, y = s.y, z = s.z, [field] = rec.id }
        end
    end
end

--- What one quest objective points at: the npcs / objects / items it is about and every world spawn of those npcs and objects.
--- An item objective resolves to the npcs and objects the item drops from; when the first provider's item record lists no npc or
--- object source, the later providers are asked (shim.item itself stays first-provider-wins). An event objective has no entity: empty lists.
function M.objective_targets(quest_id, objective)
    objective = files.int(objective)
    if not objective or objective < 1 then return nil end
    local q = M.quest(quest_id)
    local o = q and q.objectives[objective]
    if not o then return nil end
    local out = { npc_ids = {}, object_ids = {}, item_ids = {}, spawns = {} }
    local npc_seen, object_seen, item_seen = {}, {}, {}
    local target = o.target
    if o.kind == "kill" or o.kind == "talk" then
        add_unique(out.npc_ids, npc_seen, target)
        for _, id in ipairs(o.credit_ids or {}) do add_unique(out.npc_ids, npc_seen, id) end
    elseif o.kind == "object" then
        add_unique(out.object_ids, object_seen, target)
    elseif o.kind == "item" then
        add_unique(out.item_ids, item_seen, target)
        local item = target and item_with_sources(target)
        for _, s in ipairs(item and item.sources or {}) do
            if s.kind == "npc" then add_unique(out.npc_ids, npc_seen, s.id)
            elseif s.kind == "object" then add_unique(out.object_ids, object_seen, s.id) end
        end
    end
    for _, id in ipairs(out.npc_ids) do add_spawns(out.spawns, M.npc(id), "npc_id") end
    for _, id in ipairs(out.object_ids) do add_spawns(out.spawns, M.object(id), "object_id") end
    return out
end

--- The first npc that finishes a quest, with its spawns. nil when the quest is unknown or is handed in at an object.
function M.finish_npc(quest_id)
    local q = M.quest(quest_id)
    if not q then return nil end
    for _, e in ipairs(q.finish) do
        if e.kind == "npc" then
            local npc = M.npc(e.id)
            return { id = e.id, name = npc and npc.name or nil, spawns = npc and npc.spawns or {}, source = npc and npc.source or q.source }
        end
    end
    return nil
end

function M.reset()
    files.reset()
    for _, p in ipairs(PROVIDERS) do call(p, "reset") end
end

return M
