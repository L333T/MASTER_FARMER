-- ============================================================================
-- Master Farmer - Polestar Party
-- party/stephint.lua - a member's live step placed in MY plan of the guide, by quest work
-- ============================================================================
-- 0.3.4 (audit 2026-12-15 C): Polestar plans a guide per character (feeder steps put in, goals of quests the character
-- cannot take dropped), so step 23 of one character is not step 23 of another on the same guide id. Polestar's own party
-- code says so and compares steps by key or, across versions, by the step's quest work (Quests/Party.lua EncodeHint /
-- StepByHint, the "2K|<n>|<work>" hint). This module is the same rule on the product's side:
--   * encode(i): the quest work of step i of my plan - "a<quest>" accept, "t<quest>" hand-in, "w<quest>" other work, once
--     each in goal order; a step without quest work hints the next one that has some, up to LOOK steps on, with how far (n);
--   * place(hint, near): the step of MY plan whose quest work is most like the hint (at least half of the larger list in
--     common), nearest to `near` among equals, then back by the hint's n; nil when no step is alike.
-- The G line carries the hint: G|<guide id>|<step>|<n>|<work> (party/wire, MFParty Codec). stepsync compares the member's
-- placed step with mine and never a raw step number.
-- API (selected stub core.lua:10647-10745): core.addons.polestar.get_guide() -> { id, step_count, live_step },
-- get_step(index) -> { num (0: no such step), goals = { { type, quest_id } } }.
-- ============================================================================
local M = {}

M.LOOK = 3            -- Polestar HINT_LOOK
M.MAX_WORK = 40       -- Polestar MAX_QUESTS
M.WORK_BYTES = 150    -- the work list's share of a G line (the guide id takes up to 48 bytes, the line at most 240)
M.CACHE_AGE = 60      -- s a read of my plan's quest work is kept (the plan changes as quests are done)

local VERBS = { accept = "a", turnin = "t" }

local S = { gid = nil, count = nil, at = -1e9, work = nil }

local reported = {}
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.error) == "function" then pcall(el.error, "stephint." .. where, err) end
end

local function api()
    local addons = type(core) == "table" and core.addons or nil
    local ns = type(addons) == "table" and addons.polestar or nil
    if type(ns) ~= "table" or type(ns.get_step) ~= "function" or type(ns.get_guide) ~= "function" then return nil end
    return ns
end

--- The quest work of a step's goals: { "a7", "t7", "w12", ... } (pure).
function M.work_of(goals)
    local list, seen = {}, {}
    for _, goal in ipairs(type(goals) == "table" and goals or {}) do
        local q = type(goal) == "table" and tonumber(goal.quest_id) or nil
        if q and q > 0 and q == math.floor(q) then
            local x = (VERBS[goal.type] or "w") .. q
            if not seen[x] then
                seen[x] = true
                list[#list + 1] = x
            end
        end
    end
    return list
end

--- Step i of my plan: its quest work list, or nil when there is no such step.
local function step_work(ns, i)
    local ok, s = pcall(ns.get_step, i)
    if not ok then report("get_step", s) return nil end
    if type(s) ~= "table" or tonumber(s.num) == nil or tonumber(s.num) < 1 then return nil end
    return M.work_of(s.goals)
end

--- The hint for step i of my plan: n (steps on), work list; nil when no step within LOOK has quest work.
--- `work_at(j)` (optional, for tests) replaces the Polestar read.
function M.encode(i, work_at)
    i = tonumber(i)
    if not i or i < 1 then return nil end
    local ns = work_at == nil and api() or nil
    if work_at == nil and not ns then return nil end
    for n = 0, M.LOOK do
        local list
        if work_at then list = work_at(i + n) else list = step_work(ns, i + n) end
        if list == nil then return nil end
        if #list > 0 then
            local out, size = {}, 0
            for _, x in ipairs(list) do
                local extra = (#out > 0 and 1 or 0) + #x
                if #out >= M.MAX_WORK or size + extra > M.WORK_BYTES then break end
                out[#out + 1], size = x, size + extra
            end
            return n, out
        end
    end
    return nil
end

--- The two G-line fields of a hint: "<n>", "<a7,t7,...>", or nil.
function M.fields(i, work_at)
    local n, list = M.encode(i, work_at)
    if not n then return nil end
    return tostring(n), table.concat(list, ",")
end

--- The step of `plan` (a list: plan[j] = work list of my step j) that `hint` ({ ahead, work }) names, or nil (pure;
--- Polestar's StepByHint).
function M.place_in(plan, hint, near)
    if type(plan) ~= "table" or type(hint) ~= "table" or type(hint.work) ~= "table" or #hint.work == 0 then return nil end
    local want = {}
    for _, x in ipairs(hint.work) do want[x] = true end
    near = tonumber(near)
    local best, best_score, best_dist
    for j, list in ipairs(plan) do
        if type(list) == "table" and #list > 0 then
            local same = 0
            for _, x in ipairs(list) do if want[x] then same = same + 1 end end
            local score = same / math.max(#list, #hint.work)
            if same > 0 and score >= 0.5 then
                local dist = near and math.abs(j - near) or j
                if not best or score > best_score or (score == best_score and dist < best_dist) then
                    best, best_score, best_dist = j, score, dist
                end
            end
        end
    end
    if not best then return nil end
    return math.max(1, best - (tonumber(hint.ahead) or 0))
end

--- My plan's quest work per step (cached for CACHE_AGE s per guide id and step count), or nil.
function M.my_plan(now)
    local ns = api()
    if not ns then return nil end
    local ok, g = pcall(ns.get_guide)
    if not ok then report("get_guide", g) return nil end
    local gid = type(g) == "table" and tostring(g.id or "") or ""
    local count = type(g) == "table" and tonumber(g.step_count) or nil
    if gid == "" or not count or count < 1 then return nil end
    now = tonumber(now) or 0
    if S.work and S.gid == gid and S.count == count and now >= S.at and now - S.at < M.CACHE_AGE then return S.work end
    local plan = {}
    for j = 1, count do plan[j] = step_work(ns, j) or {} end
    S.gid, S.count, S.at, S.work = gid, count, now, plan
    return plan
end

--- The step of MY plan a member's hint names, or nil.
function M.place(hint, near, now)
    local plan = M.my_plan(now)
    if not plan then return nil end
    return M.place_in(plan, hint, near)
end

function M.reset()
    S.gid, S.count, S.at, S.work = nil, nil, -1e9, nil
end

return M
