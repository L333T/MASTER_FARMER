-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared file)
-- itemsrc.lua - where a quest item comes from (Polestar QuestDB, regenerated per release)
-- ============================================================================
-- Phase 2 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md (I2, I3, I7). data/polestar_items.lua is written by
-- tools/import_polestar_quests.py from the installed Polestar_QuestDB (Items / Npcs / Objects) and the guides:
--   items[item]   = { n name, d { npc, chance %, ... } best first, o { object, chance %, ... }, v { vendor npc, ... } }
--   npcs[npc]     = { w { continent, x, y, radius, ... } world yards (Era frames, Polestar's own MapFrames conversion),
--                     l { uiMap, fx, fy, radius, ... } (live frames: npcdb.world_point, core.game_ui.get_world_pos_from_map_pos) }
--   objs[object]  = the same, with n = the object's name
--   use_on[item]  = { npc, ... } the creatures the guides / Codex use the item on (fromNpcs, Codex a / g)
--   qi[quest]     = { item, ... } the quest's objective items (QuestDB)
--   grind[guide][level] = { npc, map, f, s = { { x, y } percent } } a guide's level goal: the mob and where
--
--   M.item(id) / M.id_of(name)            the record / an item id by its name (case ignored)
--   M.points(kind, id)                    -> { { cont, x, y, r }, ... } world spawns of an "npc" or "object"
--   M.best(item, pos, cont)               -> { kind, id, chance, x, y, cont, dist, name } the source to farm, or nil
--   M.droppers(item) / M.object_names(item)  npc ids / object names that give it
--   M.use_on(item) / M.quest_items(q) / M.grind(guide, level)
-- The source to farm: among the sources whose chance is at least M.CHANCE_SHARE of the best one (unknown chances count as
-- equal), the spawn nearest `pos` on its continent (Polestar's AuctionBuys: count / chance kills is the cost).
-- No game call here except npcdb.world_point for live-frame spawns.
-- ============================================================================

local M = {}

M.CHANCE_SHARE = 0.5
M.MAX_YD = 3000           -- a source farther than this on the continent is not walked to for one item

local data, by_name, pts = nil, nil, {}

function M.data()
    if data then return data end
    local ok, t = pcall(require, "data/polestar_items")
    if ok and type(t) == "table" and type(t.items) == "table" then
        data = t
    else
        data = { items = {}, npcs = {}, objs = {}, use_on = {}, qi = {}, grind = {} }
        local okl, el = pcall(require, "errorlog")
        if okl and type(el) == "table" and type(el.trail) == "function" then
            pcall(el.trail, "quest", "data/polestar_items.lua could not be read (%s) - item sources off", tostring(t))
        end
    end
    return data
end

function M._set_data(t) data, by_name, pts = t, nil, {} end
function M.reset() data, by_name, pts = nil, nil, {} end

function M.item(id)
    id = tonumber(id)
    return id and M.data().items[id] or nil
end

function M.id_of(name)
    if type(name) ~= "string" or name == "" then return nil end
    if not by_name then
        by_name = {}
        for id, r in pairs(M.data().items) do
            if type(r.n) == "string" then by_name[r.n:lower()] = id end
        end
    end
    return by_name[name:lower()]
end

--- World spawns of an npc ("npc") or object ("object"): { { cont, x, y, r }, ... }. Live-frame points are converted once the
--- map is measured (until then they are left out and asked again on the next call).
function M.points(kind, id)
    id = tonumber(id)
    local key = tostring(kind) .. ":" .. tostring(id)
    if pts[key] then return pts[key] end
    local rec = id and (kind == "object" and M.data().objs[id] or M.data().npcs[id]) or nil
    local out, complete = {}, true
    if type(rec) == "table" then
        local w = rec.w or {}
        for i = 1, #w - 3, 4 do
            out[#out + 1] = { cont = w[i], x = w[i + 1], y = w[i + 2], r = w[i + 3] }
        end
        local l = rec.l or {}
        if #l > 0 then
            local okd, db = pcall(require, "npcdb")
            for i = 1, #l - 3, 4 do
                local x, y, c = nil, nil, nil
                if okd and type(db) == "table" and type(db.world_point) == "function" then
                    local ok, a, b, cc = pcall(db.world_point, l[i], l[i + 1], l[i + 2])
                    if ok then x, y, c = a, b, cc end
                end
                if x and y and c then
                    out[#out + 1] = { cont = c, x = x, y = y, r = l[i + 3] }
                else
                    complete = false
                end
            end
        end
    end
    if complete then pts[key] = out end
    return out
end

function M.droppers(item)
    local r, out = M.item(item), {}
    local d = r and r.d or {}
    for i = 1, #d - 1, 2 do out[#out + 1] = d[i] end
    return out
end

function M.object_names(item)
    local r, out = M.item(item), {}
    local o = r and r.o or {}
    for i = 1, #o - 1, 2 do
        local rec = M.data().objs[o[i]]
        if rec and type(rec.n) == "string" then out[#out + 1] = rec.n end
    end
    return out
end

--- The source to farm for `item` from `pos` on continent `cont` (see the header), or nil.
function M.best(item, pos, cont)
    local r = M.item(item)
    if not r or type(pos) ~= "table" or type(pos.x) ~= "number" then return nil end
    local list, top = {}, 0
    local function add(kind, src)
        for i = 1, #src - 1, 2 do
            local ch = tonumber(src[i + 1]) or 0
            list[#list + 1] = { kind = kind, id = src[i], chance = ch }
            if ch > top then top = ch end
        end
    end
    add("npc", r.d or {})
    add("object", r.o or {})
    local best = nil
    for _, s in ipairs(list) do
        if top <= 0 or s.chance <= 0 or s.chance >= top * M.CHANCE_SHARE then
            for _, p in ipairs(M.points(s.kind, s.id)) do
                if cont == nil or p.cont == cont then
                    local d = math.sqrt((p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2)
                    if d <= M.MAX_YD and (not best or d < best.dist) then
                        local name = s.kind == "object" and M.data().objs[s.id] and M.data().objs[s.id].n or nil
                        best = { kind = s.kind, id = s.id, chance = s.chance, x = p.x, y = p.y, cont = p.cont, r = p.r,
                            dist = d, name = name }
                    end
                end
            end
        end
    end
    return best
end

function M.use_on(item)
    item = tonumber(item)
    return item and M.data().use_on[item] or {}
end

function M.quest_items(q)
    q = tonumber(q)
    return q and M.data().qi[q] or {}
end

function M.grind(guide_id, level)
    local g = M.data().grind[tostring(guide_id or "")]
    if type(g) ~= "table" then return nil end
    return g[string.format("%g", tonumber(level) or -1)]
end

return M
