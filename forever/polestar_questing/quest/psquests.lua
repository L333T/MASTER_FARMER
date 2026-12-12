-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared file)
-- quest/psquests.lua - quest facts from Polestar's own files (data/polestar_quests.lua) and the decisions built on them
-- ============================================================================
-- Phase 1 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md. data/polestar_quests.lua is generated per Polestar release by
-- tools/import_polestar_quests.py (user 2026-12-12: "Regenerate per release") from the installed addon: its escort list
-- (Polestar/Core/EscortQuests.lua), the guides' group / escort / "when group" marks, the Codex quest kind, hostile elites,
-- closedBy and XP, and QuestDB's exclusive quests, timers and items handed over.
--
-- USER DECISIONS (2026-12-12):
--   D1 escorts            "Always skip": every escort quest's open goals are held as final, so the step is skipped.
--   D2 group / elite      "Solo skips, party does": Polestar Questing (party size 1) skips them. Polestar Party does them when
--                         the party has at least the guide's group size (else 2) and no hostile elite at an objective is more
--                         than M.ELITE_OVER (2) levels above the leader. Dungeon and raid quests are never done here.
--   D10 choice steps      "Skip after 30 s": a step that waits for a player answer in Polestar's window (when group / way).
--
--   M.rec(q)                         -> the imported record of quest q, or nil
--   M.is_escort(q)                   -> boolean
--   M.group_decide(q, size, level, side) -> "do" | "skip", reason
--   M.choice(guide_id, sig, quest_ids)  -> "group:<q>" | "way:<name>" | nil   (the step waits for the player's answer)
--   M.closes(q)                      -> { quest, ... } the quests accepting q closes for good (QuestDB excl + Codex closedBy)
--   M.signature(goals)               -> the step signature the importer wrote: sorted "<verb>:<quest>" of goals with a quest
-- No API call is made here; the data comes from a require of a generated product file.
-- ============================================================================

local M = {}

M.ELITE_OVER = 2          -- D2: a party does a group quest only when no elite is more than this many levels above the leader
M.MIN_PARTY = 2           -- D2: the group size when the guide names none
M.NEVER = { dungeon = true, raid = true, pvp = true }   -- quests no product can do (inside an instance / pvp)

local data, said, closed_index = nil, false, nil

--- The generated table, read once; an empty one when the file is missing or broken (said once through errorlog).
function M.data()
    if data then return data end
    local ok, t = pcall(require, "data/polestar_quests")
    if ok and type(t) == "table" and type(t.q) == "table" then
        data = t
    else
        data = { q = {}, escort = {}, choice = {} }
        if not said then
            said = true
            local okl, el = pcall(require, "errorlog")
            if okl and type(el) == "table" and type(el.trail) == "function" then
                pcall(el.trail, "quest", "data/polestar_quests.lua could not be read (%s) - escort, group and choice rules off",
                    tostring(t))
            end
        end
    end
    return data
end

function M._set_data(t) data, said, closed_index = t, false, nil end

function M.rec(q)
    q = tonumber(q)
    if not q then return nil end
    return M.data().q[q]
end

function M.is_escort(q)
    q = tonumber(q)
    if not q then return false end
    local d = M.data()
    if type(d.escort) == "table" and d.escort[q] then return true end
    local r = d.q[q]
    return type(r) == "table" and r.esc == true
end

--- The highest level of a hostile elite at any objective for this side ("A" / "H"; nil: either), with the guide's own elite
--- level; nil when none is known.
local function elite_level(r, side)
    local best = nil
    if type(r.g) == "table" and r.g.k == "elite" and tonumber(r.g.l) then best = tonumber(r.g.l) end
    for _, o in ipairs(type(r.ob) == "table" and r.ob or {}) do
        if type(o.e) == "table" then
            for s, v in pairs(o.e) do
                if (side == nil or s == side) and type(v) == "table" and tonumber(v[2]) and tonumber(v[2]) > 0 then
                    if not best or tonumber(v[2]) > best then best = tonumber(v[2]) end
                end
            end
        end
    end
    return best
end

--- Is quest q a group quest, and what does it need? nil when not; else { kind, size, elite (level or nil) }.
function M.group_need(q, side)
    local r = M.rec(q)
    if type(r) ~= "table" then return nil end
    local kind = nil
    if r.k == "group" or M.NEVER[r.k] then kind = r.k end
    if type(r.g) == "table" and type(r.g.k) == "string" then
        kind = kind or (r.g.k == "elite" and "group") or r.g.k
        if M.NEVER[r.g.k] then kind = r.g.k end
    end
    local elite = elite_level(r, side)
    if not kind and elite then kind = "group" end
    if not kind then return nil end
    local size = type(r.g) == "table" and tonumber(r.g.s) or nil
    return { kind = kind, size = size or M.MIN_PARTY, elite = elite }
end

--- D2. "do" | "skip", reason. party_size counts this client (Polestar Questing: 1).
function M.group_decide(q, party_size, level, side)
    local need = M.group_need(q, side)
    if not need then return "do", "not a group quest" end
    if M.NEVER[need.kind] then return "skip", need.kind .. " quest" end
    party_size = tonumber(party_size) or 1
    if party_size < need.size then
        return "skip", string.format("group quest for %d, party of %d", need.size, party_size)
    end
    level = tonumber(level)
    if need.elite and level and need.elite > level + M.ELITE_OVER then
        return "skip", string.format("elite level %d is more than %d above level %d", need.elite, M.ELITE_OVER, level)
    end
    return "do", string.format("group quest for %d, party of %d", need.size, party_size)
end

--- The importer's step signature: sorted, unique "<verb>:<quest>" of the goals that name a quest.
function M.signature(goals)
    local set, list = {}, {}
    for _, g in ipairs(type(goals) == "table" and goals or {}) do
        local verb = type(g) == "table" and (g.type or g.verb or g.t) or nil
        local q = type(g) == "table" and tonumber(g.quest_id or g.quest) or nil
        if type(verb) == "string" and q and q > 0 then
            local k = verb:lower() .. ":" .. tostring(q)
            if not set[k] then set[k] = true list[#list + 1] = k end
        end
    end
    table.sort(list)
    return table.concat(list, ",")
end

--- D10. The question a step waits on: the importer's entry for (guide, signature), else a quest of the step whose guide asks
--- "Do it with a group / Skip it". nil when none.
function M.choice(guide_id, sig, quest_ids)
    local d = M.data()
    local per = type(d.choice) == "table" and d.choice[tostring(guide_id or "")] or nil
    if type(per) == "table" and type(sig) == "string" and sig ~= "" and per[sig] then return per[sig] end
    for _, q in ipairs(type(quest_ids) == "table" and quest_ids or {}) do
        local r = M.rec(q)
        if type(r) == "table" and r.ask == true then return "group:" .. tostring(q) end
    end
    return nil
end

--- The quests that accepting q closes for good: q's QuestDB exclusive set, and every quest whose Codex closedBy names q.
function M.closes(q)
    q = tonumber(q)
    if not q then return {} end
    if not closed_index then
        closed_index = {}
        for id, r in pairs(M.data().q) do
            for _, by in ipairs(type(r.cb) == "table" and r.cb or {}) do
                local t = closed_index[by]
                if not t then t = {} closed_index[by] = t end
                t[#t + 1] = id
            end
        end
    end
    local out, seen = {}, { [q] = true }
    local r = M.rec(q)
    for _, x in ipairs(type(r) == "table" and type(r.ex) == "table" and r.ex or {}) do
        if not seen[x] then seen[x] = true out[#out + 1] = x end
    end
    for _, x in ipairs(closed_index[q] or {}) do
        if not seen[x] then seen[x] = true out[#out + 1] = x end
    end
    table.sort(out)
    return out
end

function M.reset() data, said, closed_index = nil, false, nil end

return M
