-- ============================================================================
-- Master Farmer - Polestar Party
-- dampen.lua - Mage Dampen Magic upkeep (Polestar Party only)
-- ============================================================================
-- Polestar Party 0.2.83 (user 2026-12-14: "Add the Dampen Magic", as Auto Dungeon 0.82.0: "if player class is Mage and
-- Dampen Mage spell is known then always keep the highest rank active on player").
-- Ranks, highest first: 10174 (lvl 60), 10173 (48), 8451 (36), 8450 (24), 604 (12).
-- RULE   a Mage, alive, out of combat, not mounted, not casting / channelling, not eating or drinking: the highest
--        LEARNED rank is cast on the player when its aura is missing or has under REFRESH_S left. Only that rank counts
--        as up, so a lower rank still running after a new rank is learned is replaced at once. Instant: no walk is held.
-- Own file, not a smart.lua buff row: smart.lua / data/class_spells.lua are shared byte-identical with Polestar Questing
-- (tests/test_polestar_party_fork_sync.lua), and their buff upkeep counts ANY rank as up and only recasts once it drops.
-- API (live stubs): izi.get_player / izi.spell(id) / spell:is_learned, game_object:get_class, is_dead_or_ghost,
-- is_in_combat, is_mounted, is_casting, is_channeling, buff_up(spec), buff_remains(spec) (seconds, >= 0); the cast goes
-- through spellcheck.cast_safe (the core API path managems.lua conjures with).
-- 0.2.84 (user 2026-12-14, as Auto Dungeon 0.84.0: "Check if players or self has better rank of the buff ... if a better
-- rank exists then do not attempt to cast buff"): a HIGHER rank than our best learned one (from another Mage), or a
-- Dampen Magic aura whose id is not one of RANKS (strength unreadable), counts as up - the game would refuse our lower
-- rank ("A more powerful spell is already active"). Aura rows: auras.buff_rows (buff_manager cache / get_buffs).
-- One action per update: tick() returns true when it cast (main.lua then ends the update).
-- ============================================================================

local M = {}

M.RANKS = { 10174, 10173, 8451, 8450, 604 }   -- highest first
M.NAME = "Dampen Magic"
M.REFRESH_S = 60        -- s: renew with less than this left (the buff lasts 10 min)
M.CHECK_GAP = 0.5       -- s: between two checks
M.CAST_GAP = 3.0        -- s: after a cast was sent (the aura shows a moment later)
M.RETRY_GAP = 10.0      -- s: after a refused cast

local st = { next_t = -1e9 }
local izi_mod = nil

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "buff", fmt, ...) end
end

local function izi()
    if izi_mod == nil then
        local ok, m = pcall(require, "common/izi_sdk")
        izi_mod = (ok and type(m) == "table") and m or false
    end
    return izi_mod or nil
end

M.RANK_AT = {}
for at, id in ipairs(M.RANKS) do M.RANK_AT[id] = at end

--- 0.2.84: is a Dampen Magic at least as strong as RANKS[at] on the player? rows: buff rows { buff_name, buff_id }.
--- A higher listed rank, or the name with an id outside RANKS (unknown strength), covers it.
function M.better_held(rows, at)
    if type(rows) ~= "table" then return false end
    for _, row in ipairs(rows) do
        if type(row) == "table" and row.buff_name == M.NAME then
            local held = M.RANK_AT[row.buff_id]
            if held == nil or held < at then return true end
        end
    end
    return false
end

--- The rank to cast, or nil. api.learned(id) -> bool, api.remains(id) -> seconds of that aura on the player (0 = absent,
--- nil = unreadable), api.rows() -> the player's buff rows (optional). busy: never cast.
function M.plan(api, busy)
    if busy then return nil end
    for at, id in ipairs(M.RANKS) do
        if api.learned(id) == true then
            if api.rows and M.better_held(api.rows(), at) then return nil end   -- 0.2.84
            local left = api.remains(id)
            if type(left) ~= "number" then return nil end      -- unreadable: never spam the cast
            if left < M.REFRESH_S then return id end
            return nil
        end
    end
    return nil
end

local function learned(id)
    local z = izi()
    local sp = z and safe(function() return z.spell(id) end)
    if sp and safe(function() return sp:is_learned() end) == true then return true end
    return safe(function() return core.spell_book.has_spell(id) end) == true
end

local function consuming(player)
    local ok, rest = pcall(require, "resting")
    return ok and type(rest) == "table" and (safe(function() return rest.is_resting() end) == true
        or safe(function() return rest.is_consuming(player) end) == true)
end

--- One update. True when Dampen Magic was sent.
function M.tick(player)
    local z = izi()
    if not z then return false end
    player = player or safe(function() return z.get_player() end)
    if not player then return false end
    local now = safe(function() return z.now() end) or safe(function() return core.time() end) or 0
    if now < st.next_t then return false end
    st.next_t = now + M.CHECK_GAP
    if safe(function() return player:get_class() end) ~= 8 then return false end
    local busy = safe(function() return player:is_dead_or_ghost() end) ~= false
        or safe(function() return player:is_in_combat() end) ~= false
        or safe(function() return player:is_mounted() end) == true
        or safe(function() return player:is_casting() end) == true
        or safe(function() return player:is_channeling() end) == true
        or consuming(player)
    local id = M.plan({
        learned = learned,
        remains = function(rank)
            if safe(function() return player:buff_up(rank) end) ~= true then return 0 end
            return tonumber(safe(function() return player:buff_remains(rank) end))
        end,
        rows = function()                                                         -- 0.2.84
            local ok, au = pcall(require, "auras")
            if not ok or type(au) ~= "table" or type(au.buff_rows) ~= "function" then return nil end
            return safe(function() return au.buff_rows(player) end)
        end,
    }, busy)
    if not id then return false end
    local sp = safe(function() return z.spell(id) end)
    local ok_s, sc = pcall(require, "spellcheck")
    if not sp or not ok_s or type(sc) ~= "table" or type(sc.cast_safe) ~= "function" then return false end
    local okc, sent, meta = pcall(sc.cast_safe, sp, nil, M.NAME)
    if okc and sent == true then
        st.next_t = now + M.CAST_GAP
        trail("Dampen Magic (%d) cast", id)
        return true
    end
    st.next_t = now + M.RETRY_GAP
    trail("Dampen Magic (%d) refused (%s)", id, tostring(okc and type(meta) == "table" and meta.reason or sent or "no reason given"))
    return false
end

function M.reset() st.next_t = -1e9 end

M._st = st
M._reset_izi = function() izi_mod = nil end
return M
