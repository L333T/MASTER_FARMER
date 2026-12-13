-- ============================================================================
-- Auto Dungeon - rotation_options.lua (0.64.0)
-- ============================================================================
-- User: "Remove Mage Engine logic, Move any logic that is not wired to Mage
-- Engine to the Rotation tab." The Mage engine (mage_wire / mage_engine and
-- their modules) is gone. Of its settings, two never needed the engine and
-- stay, under their saved ids, in the Spells tab's Rotation group:
--   threat_delay  every class: no area spell until the pull is this old
--                 (encounter.tune_values / cast_tuning learn on top of it)
--   set_talents   Mage only: buys the recommended talents out of combat
--                 (mage_talents.lua, levels 30-60 table)
-- ============================================================================
local M = {}

M.PREFIX = "auto_dungeon_mage_"          -- the saved ids are kept
-- key, kind, default, min, max, label, tooltip
M.ROWS = {
    {"threat_delay", "slider_int", 10, 0, 40, "Area Spells: Wait After The Pull Starts (0.1 s)",
        "Every class: no area spell until the pull is this old, so the tank builds threat first. "
        .. "Learn From Aggro Taken (Spells tab, Settings) can add to it for the session."},
    {"set_talents", "checkbox", false, nil, nil, "Set Talents",
        "Mage only: buys the recommended talents (levels 30-60 table) while out of combat. Never resets or unlearns a talent. "
        .. "A talent the game does not list for this character is skipped and logged once."},
}
M.TALENT_SECONDS, M.TALENT_RETRY = 2, 30

local opt = nil
local host = {}
local reported = {}
local talent_at, talent_skip, talent_ready = 0, {}, false
local KIND, DEFAULT, RANGE = {}, {}, {}
for _, r in ipairs(M.ROWS) do KIND[r[1]], DEFAULT[r[1]], RANGE[r[1]] = r[2], r[3], r[4] and { r[4], r[5] } end

local function report(msg)
    msg = "[Auto Dungeon] " .. tostring(msg)
    if reported[msg] then return end
    reported[msg] = true
    local fn = host.report or (type(core) == "table" and core.log_error) or nil
    if fn then pcall(fn, msg) end
end

--- The saved elements, created once at file scope.
function M.options(menu_api)
    opt = {}
    for _, r in ipairs(M.ROWS) do
        local id = M.PREFIX .. r[1]
        if r[2] == "checkbox" then opt[r[1]] = menu_api.checkbox(r[3], id)
        else opt[r[1]] = menu_api.slider_int(r[4], r[5], r[3], id) end
    end
    return opt
end

--- The rows on `tab` (Set Talents only for a Mage).
function M.adopt(menu, tab, is_mage)
    for _, r in ipairs(M.ROWS) do
        local o = { tab = tab, label = r[6], tooltip = r[7], min = r[4], max = r[5] }
        if r[1] == "set_talents" then
            o.visible_if = function() local ok, v = pcall(is_mage) return ok and v == true end
        end
        menu:adopt(r[2], M.PREFIX .. r[1], opt[r[1]], o)
    end
end

function M.init(t) host = t or {} end

--- A setting's value (checkbox: boolean; slider: number clamped to its range).
function M.value(key)
    local e = opt and opt[key]
    local v
    if e then
        local ok, got
        if KIND[key] == "checkbox" then ok, got = pcall(e.get_state, e) else ok, got = pcall(e.get, e) end
        if ok then v = got end
    end
    if KIND[key] == "checkbox" then
        if v == nil then return DEFAULT[key] == true end
        return v == true
    end
    v = tonumber(v) or DEFAULT[key]
    local range = RANGE[key]
    if range and v then v = math.max(range[1], math.min(range[2], v)) end
    return v
end

local function class_of(me)
    if me == nil then return nil end
    local ok, valid = pcall(function() return me:is_valid() end)
    if not ok or valid ~= true then return nil end
    local okc, c = pcall(function() return me:get_class() end)
    return okc and c or nil
end

--- Set Talents ticked + Mage + out of combat: one recommended talent point, at most every TALENT_SECONDS.
--- A talent it cannot buy is set aside for TALENT_RETRY seconds and reported once.
function M.learn_talents(me, now)
    if not M.value("set_talents") or class_of(me) ~= 8 then return false end
    now = tonumber(now) or 0
    if now < talent_at then return false end
    talent_at = now + M.TALENT_SECONDS
    local okc, combat = pcall(function() return me:is_in_combat() end)
    if not okc or combat ~= false then return false end
    local okt, talents = pcall(require, "mage_talents")
    if not okt or type(talents) ~= "table" then report("mage_talents: " .. tostring(talents)) return false end
    if not talent_ready then
        talent_ready = true
        if type(talents.set_reporter) == "function" then talents.set_reporter(host.report or report) end
    end
    talents.set_spend(true)
    local api = talents.native()
    local snap = talents.refresh(api)
    if type(snap) ~= "table" or (snap.unspent ~= nil and snap.unspent <= 0) then return false end
    local okl, level = pcall(function() return me:get_level() end)
    level = okl and tonumber(level) or nil
    if not level then return false end
    local exclude = {}
    for key, retry_at in pairs(talent_skip) do
        if now < retry_at then exclude[key] = true else talent_skip[key] = nil end
    end
    local step = talents.recommended(level, snap, exclude)
    if not step then return false end
    if talents.spend(api, step) then
        if host.log then pcall(host.log, "[Auto Dungeon] Set Talents: asked for " .. tostring(step.key) .. " rank "
            .. tostring(snap.rank(step.key) + 1)) end
        return true
    end
    talent_skip[step.key] = now + M.TALENT_RETRY
    report("Set Talents could not buy " .. tostring(step.key) .. " (not in the active talent list, "
        .. "a prerequisite, or the client refused); trying the next talent")
    return false
end

return M
