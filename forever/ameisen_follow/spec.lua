-- ============================================================================
-- Auto BG - spec.lua
-- The player's class and talent spec.
-- ============================================================================
-- TBC (and every talent-tree client): the spec is the talent tab with the most
-- points spent (core.game_ui.get_num_talent_tabs / get_talent_tab_info), in the
-- client's own tab order (Shaman: 1 Elemental, 2 Enhancement, 3 Restoration).
-- Retail-style clients: core.game_ui.get_specialization() (the same 1-based
-- index). No points spent anywhere -> spec 0 ("no spec": the generic rotation).
-- Read again every READ_S (talents can change between battles).
-- The tab reads answer on the live TBC client (the 10-23 / 10-24 logs show
-- rot_shaman_elemental running, spec 1), so they stay first.
-- 3.11.1 (API audit 2026-12-10, live core.lua): WoW Forever has no talent tabs
-- (get_num_talent_tabs "0 on Retail and Forever"), get_specialization is "nil on the
-- tree clients" and get_talent_info points Forever to trait trees - all three came back
-- empty there, so Forever always ran the generic rotation. Next comes the local
-- player's game_object:get_specialization_id(): since core_lua 2026-12-03 it answers
-- (spec index 1..4, state) on Classic Era, TBC Anniversary and Forever from your own
-- talents - the tree holding most points; state 3 confirmed, 0 unknown (the native
-- value, not the spec there). Only a state of 1 or more is taken. Last, the
-- documented get_talent_info(tab, index).rank is summed per tab.
-- ============================================================================

local follow = require("follow")

local M = {}

local READ_S = 10

M.CLASS = {
    [1] = "Warrior", [2] = "Paladin", [3] = "Hunter", [4] = "Rogue", [5] = "Priest",
    [6] = "Death Knight", [7] = "Shaman", [8] = "Mage", [9] = "Warlock", [11] = "Druid",
}
M.SPECS = {
    [1] = { "Arms", "Fury", "Protection" },
    [2] = { "Holy", "Protection", "Retribution" },
    [3] = { "Beast Mastery", "Marksmanship", "Survival" },
    [4] = { "Assassination", "Combat", "Subtlety" },
    [5] = { "Discipline", "Holy", "Shadow" },
    [7] = { "Elemental", "Enhancement", "Restoration" },
    [8] = { "Arcane", "Fire", "Frost" },
    [9] = { "Affliction", "Demonology", "Destruction" },
    [11] = { "Balance", "Feral Combat", "Restoration" },
}

local cache = { t = -1e9, class_id = nil, spec = 0, points = nil }

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function read_spec()
    local okn, tabs = pcall(core.game_ui.get_num_talent_tabs)
    if okn and type(tabs) == "number" and tabs > 0 then
        local best, best_pts, pts = 0, 0, {}
        for i = 1, tabs do
            local ok, info = pcall(core.game_ui.get_talent_tab_info, i)
            local p = (ok and type(info) == "table") and tonumber(info.points_spent) or 0
            pts[i] = p
            if p > best_pts then best, best_pts = i, p end
        end
        return best, pts
    end
    local idx = M.read_unit_spec(follow.me())
    if idx then return idx, nil end
    local oks, gidx = pcall(core.game_ui.get_specialization)
    if oks and type(gidx) == "number" and gidx > 0 then return gidx, nil end
    return M.read_talent_ranks()
end

--- 3.11.1: game_object:get_specialization_id() -> spec index (1..4), state. The index
--- when the state says it was read from the talents (1 or more), else nil.
function M.read_unit_spec(me)
    if not me then return nil end
    local ok, idx, state = pcall(function() return me:get_specialization_id() end)
    if not ok or type(idx) ~= "number" or type(state) ~= "number" then return nil end
    if state < 1 or idx < 1 or idx > 4 or idx ~= math.floor(idx) then return nil end
    return idx
end

local MAX_TABS, MAX_TALENTS = 3, 40

--- 2.14.0: the spec from core.game_ui.get_talent_info(tab, index).rank (classic talent
--- trees): the tab with the most points, or 0 when nothing reads.
function M.read_talent_ranks()
    local get = core.game_ui and core.game_ui.get_talent_info
    if type(get) ~= "function" then return 0, nil end
    local best, best_pts, pts = 0, 0, {}
    for tab = 1, MAX_TABS do
        local p = 0
        for i = 1, MAX_TALENTS do
            local ok, info = pcall(get, tab, i)
            if not ok or type(info) ~= "table" or info.name == nil and info.rank == nil then break end
            p = p + (tonumber(info.rank) or 0)
        end
        pts[tab] = p
        if p > best_pts then best, best_pts = tab, p end
    end
    if best_pts == 0 then return 0, nil end
    return best, pts
end

--- class_id, spec index (0 = none), class name, spec name, points per tab.
function M.get(me, t)
    t = t or now()
    me = me or follow.me()
    local cid = me and follow.m(me, "get_class") or nil
    if cid ~= cache.class_id or (t - cache.t) >= READ_S then
        cache.t, cache.class_id = t, cid
        cache.spec, cache.points = read_spec()
    end
    local cname = M.CLASS[cid] or ("class " .. tostring(cid))
    local sname = (M.SPECS[cid] or {})[cache.spec] or "no spec"
    return cid, cache.spec, cname, sname, cache.points
end

--- "Elemental Shaman (41/0/20)" style label for the Spells tab.
function M.label(me)
    local _, _, cname, sname, pts = M.get(me)
    local p = type(pts) == "table" and #pts > 0 and (" (" .. table.concat(pts, "/") .. ")") or ""
    return sname .. " " .. cname .. p
end

function M.reset() cache.t = -1e9 end

return M
