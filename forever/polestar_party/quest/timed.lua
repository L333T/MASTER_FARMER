-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared file)
-- quest/timed.lua - timed quests: the clock, the hand-in first, no hearth or teleport while one runs
-- ============================================================================
-- Phase 2 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md (I10; Polestar Quests/Timed.lua). The limit is the guide's
-- accept `limit`, else QuestDB `limit` (data/polestar_quests.lua q[quest].lim). The clock starts when the quest is first seen
-- in the log (no API reads the client's quest timer - docs/API_REQUESTS.md "quest timer"), with M.GRACE s of grace as
-- Polestar allows. While one runs:
--   * its turn-in goal is worked before the step's other goals once its objectives are done (quest/guide compute_goal: rush)
--   * no hearth and no teleport is used (bindhearth.consider, quest/ps_travel teleport / hearth ticks: M.blocks_travel)
--   * warnings at M.WARN (300 s and 60 s left), once each, in the log and the status line
-- Quest log reads: core.quests.get_num_quest_log_entries / get_quest_log_title (keep.log_quests), core.quests.is_quest_complete.
-- ============================================================================

local M = {}

M.GAP = 2
M.GRACE = 30
M.WARN = { 300, 60 }

local S = { t = nil, seen = {}, warned = {}, list = {} }

local function now()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local okn, t = pcall(izi.now)
        if okn and type(t) == "number" then return t end
    end
    return 0
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "quest", fmt, ...) end
end

local function limit_of(q)
    local ok, pq = pcall(require, "quest/psquests")
    local r = ok and type(pq) == "table" and pq.rec(q) or nil
    local lim = type(r) == "table" and tonumber(r.lim) or nil
    return (lim and lim > 0) and lim or nil
end

--- Refresh from the quest log (every M.GAP s). Returns the running timers { { quest, left, limit, complete } }.
function M.tick()
    local t = now()
    if S.t ~= nil and t - S.t < M.GAP and t >= S.t then return S.list end
    S.t = t
    local okk, keep = pcall(require, "keep")
    local log = okk and type(keep) == "table" and type(keep.log_quests) == "function" and keep.log_quests() or {}
    local inlog, list = {}, {}
    for _, q in ipairs(log) do
        inlog[q] = true
        local lim = limit_of(q)
        if lim then
            if not S.seen[q] then
                S.seen[q] = t
                trail("timed quest %d taken: %d s to finish it - no hearth or teleport until it is handed in", q, lim)
            end
            local left = lim + M.GRACE - (t - S.seen[q])
            local complete = false
            if type(core) == "table" and type(core.quests) == "table" then
                local ok, v = pcall(function() return core.quests.is_quest_complete(q) end)
                complete = ok and v == true
            end
            list[#list + 1] = { quest = q, left = left, limit = lim, complete = complete }
            S.warned[q] = S.warned[q] or {}
            for _, w in ipairs(M.WARN) do
                if left <= w and left > 0 and not S.warned[q][w] then
                    S.warned[q][w] = true
                    trail("timed quest %d: %d s left%s", q, math.floor(left), complete and " - handing it in first" or "")
                    local oks, st = pcall(require, "state")
                    if oks and type(st) == "table" and type(st.set_note) == "function" then
                        pcall(st.set_note, "Quest", string.format("Timed quest %d: %d s left", q, math.floor(left)))
                    end
                end
            end
        end
    end
    for q in pairs(S.seen) do
        if not inlog[q] then S.seen[q], S.warned[q] = nil, nil end
    end
    S.list = list
    return list
end

--- A timer runs (taken, in the log, not past its limit): hearth and teleports wait (Polestar: none during a timed quest).
function M.blocks_travel()
    for _, e in ipairs(M.tick()) do
        if e.left > 0 then return true, e.quest end
    end
    return false
end

--- { [quest] = true } running timed quests whose objectives are done: their turn-ins come first.
function M.rush()
    local out, any = {}, false
    for _, e in ipairs(M.tick()) do
        if e.left > 0 and e.complete then out[e.quest], any = true, true end
    end
    return any and out or nil
end

function M.reset() S = { t = nil, seen = {}, warned = {}, list = {} } end

return M
