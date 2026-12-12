-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared file)
-- keep.lua - items a quest in the log or the guide ahead still needs (never sold, never deleted)
-- ============================================================================
-- Phase 2 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md (I12; Polestar Quests/BagMarks.lua: an item is needed when a quest
-- in the log asks for it, a quest in the log handed it over, or a guide step ahead needs it). The set holds:
--   * the QuestDB objective items of every quest in the log          (itemsrc.quest_items, data/polestar_items.lua)
--   * the items those quests handed over and their reagents first     (psquests rec.it, rec.ob[].j - data/polestar_quests.lua)
--   * the item of every open goal in the guide's next M.AHEAD steps   (quest/polestar items_ahead, core.addons.polestar get_step)
-- It is rebuilt at most every M.GAP s (the quest log is read with core.quests.get_num_quest_log_entries /
-- get_quest_log_title, the reads quest/npc.lua already makes). vendor.quest_related asks it, so the sale, the junk deleter and
-- the 2-slot grey delete all keep these items.
--   M.why(item) -> reason string or nil        M.set() -> { [item] = reason }
-- ============================================================================

local M = {}

M.GAP = 10
M.LOG_MAX = 80

local S = { t = nil, set = {} }

local function now()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local okn, t = pcall(izi.now)
        if okn and type(t) == "number" then return t end
    end
    return 0
end

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

--- The quest ids in the log (headers left out).
function M.log_quests()
    local out = {}
    if type(core) ~= "table" or type(core.quests) ~= "table" then return out end
    local n = tonumber(safe(function() return core.quests.get_num_quest_log_entries() end)) or 0
    for i = 1, math.min(n, M.LOG_MAX) do
        local e = safe(function() return core.quests.get_quest_log_title(i) end)
        if type(e) == "table" and e.is_header ~= true and tonumber(e.quest_id) and tonumber(e.quest_id) > 0 then
            out[#out + 1] = tonumber(e.quest_id)
        end
    end
    return out
end

function M.build()
    local set = {}
    local oki, isrc = pcall(require, "itemsrc")
    local okq, pq = pcall(require, "quest/psquests")
    for _, q in ipairs(M.log_quests()) do
        if oki and type(isrc) == "table" then
            for _, it in ipairs(isrc.quest_items(q)) do set[it] = set[it] or ("quest " .. q .. " asks for it") end
        end
        local r = okq and type(pq) == "table" and pq.rec(q) or nil
        if type(r) == "table" then
            for _, it in ipairs(type(r.it) == "table" and r.it or {}) do set[it] = set[it] or ("quest " .. q .. " uses it") end
            for _, o in ipairs(type(r.ob) == "table" and r.ob or {}) do
                if type(o.j) == "table" and tonumber(o.j[1]) then set[o.j[1]] = set[o.j[1]] or ("reagent for quest " .. q) end
                if tonumber(o.a) then set[o.a] = set[o.a] or ("quest " .. q .. " uses it") end
                if tonumber(o.m) then set[o.m] = set[o.m] or ("quest " .. q .. " uses it") end
            end
        end
    end
    local okp, ps = pcall(require, "quest/polestar")
    if okp and type(ps) == "table" and type(ps.items_ahead) == "function" then
        for it, step in pairs(ps.items_ahead() or {}) do set[it] = set[it] or ("the guide needs it at step " .. step) end
    end
    return set
end

function M.set()
    local t = now()
    if S.t == nil or t - S.t >= M.GAP or t < S.t then
        S.t = t
        local ok, set = pcall(M.build)
        S.set = ok and set or S.set
    end
    return S.set
end

function M.why(item)
    item = tonumber(item)
    if not item then return nil end
    return M.set()[item]
end

function M.reset() S = { t = nil, set = {} } end

return M
