-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- gearscore.lua - Polestar's own gear score, for the auto-equip
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- PQ 0.1.101 / PP 0.2.90 (user 2026-12-14: "Edit the Auto-Equip logic to equip the Polestar Questing addon suggestions").
-- Polestar marks an item an upgrade (Polestar/Gear/Gear.lua CompareToEquipped, QoL/Equip.lua placement) when its score under
-- the player's spec weights beats the worn item's by gear.minUpgrade % (1 by default). No Sylvanas API returns Polestar's
-- answer, so the same score is worked out here from the same data:
--   * the weights: Polestar/Gear/SpecData.lua (Gear.QUESTING_BANDS - leveling, the bot quests - then Gear.WEIGHT_BANDS) and
--     Polestar/Gear/Weights.lua (Gear.WEIGHTS, Gear.CLASSES' levelling defaults, INT_PER_SPELL_CRIT, HEALTH_PER_STA,
--     MANA_PER_INT), read as TEXT with core.read_file through psdata (no addon code is run) and parsed by a Lua table-literal
--     reader below; the band whose upTo covers the level, plus Polestar's formula stats (health, mana) and its melee-DPS
--     tie-breaker (Gear.WeightsFor);
--   * the spec: the talent tab with the most points (core.game_ui.get_talent_tab_info(i).points_spent, matched by tab name,
--     else position), else the class's levelling default (Gear.DetectSpec);
--   * the item stats: the game's own (core.inventory.get_item_stats / get_inventory_item_stats: ITEM_MOD_* keys with the
--     prefix and _SHORT stripped and lowercased), mapped to Polestar's keys as Gear.lua's CLIENT_STATS / RATINGS do (ratings
--     divided by the rating per 1%: crit 14, hit 10, ...); combined spell power counts as damage and healing;
--   * the score: Gear.lua scoreWith - weapon DPS by slot (an off hand at half), spell-school bonuses capped at the largest one.
-- Left out: Polestar's racial weapon bonus, Pawn / custom scales, its Adjust weights, Forever Leveling BiS (not installed).
--   M.weights(class_file, level) -> weights, spec | nil
--   M.stats(api_stats) -> Polestar stats | nil
--   M.score(stats, equip_loc, weights, as_offhand) -> number
--   M.upgrade(cand, cur) -> ok, pct    cand / cur = scores; cur nil = empty slot
-- ============================================================================
local M = {}

M.MIN_UPGRADE_PCT = 1          -- Polestar's gear.minUpgrade default (Gear.lua: minUpgrade = 1, percent)
M.MODE = "questing"            -- the bands used first: the bot levels by questing
M.FILES = { spec = "Polestar/Gear/SpecData.lua", weights = "Polestar/Gear/Weights.lua" }

local S = { data = nil, said = {} }

local function say(key, msg)
    if S.said[key] then return end
    S.said[key] = true
    if type(core) == "table" and type(core.log) == "function" then pcall(core.log, "[mfpq] gear score: " .. msg) end
end

-- ---- a Lua table-literal reader (no code is run) ------------------------------------------------------------------------
local find, sub, match = string.find, string.sub, string.match

local function skip(s, p)
    while true do
        local q = find(s, "[^%s]", p)
        if not q then return #s + 1 end
        if sub(s, q, q + 1) == "--" then
            local lvl = match(s, "^%[(=*)%[", q + 2)
            if lvl then
                local e = find(s, "]" .. lvl .. "]", q + 4 + #lvl, true)
                p = e and (e + #lvl + 2) or #s + 1
            else
                local e = find(s, "\n", q, true)
                p = e and (e + 1) or #s + 1
            end
        else
            return q
        end
    end
end

local function read_string(s, p)
    local q = sub(s, p, p)
    local i, out = p + 1, {}
    while i <= #s do
        local c = sub(s, i, i)
        if c == q then return table.concat(out), i + 1 end
        if c == "\\" then
            local n = sub(s, i + 1, i + 1)
            out[#out + 1] = (n == "n" and "\n") or (n == "t" and "\t") or n
            i = i + 2
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return nil
end

local read_value

local function read_table(s, p)               -- s[p] == "{"
    local t, n = {}, 0
    p = p + 1
    while true do
        p = skip(s, p)
        local c = sub(s, p, p)
        if c == "" then return nil end
        if c == "}" then return t, p + 1 end
        if c == "," or c == ";" then
            p = p + 1
        else
            local key
            if c == "[" then
                local k, np = read_value(s, skip(s, p + 1))
                if np == nil then return nil end
                np = skip(s, np)
                if sub(s, np, np) ~= "]" then return nil end
                np = skip(s, np + 1)
                if sub(s, np, np) ~= "=" then return nil end
                key, p = k, np + 1
            else
                local id, e = match(s, "^([%a_][%w_]*)()", p)
                if id then
                    local np = skip(s, e)
                    if sub(s, np, np) == "=" and sub(s, np + 1, np + 1) ~= "=" then key, p = id, np + 1 end
                end
            end
            local v, np = read_value(s, skip(s, p))
            if np == nil then return nil end
            if key ~= nil then
                if v ~= nil then t[key] = v end
            else
                n = n + 1
                t[n] = v
            end
            p = np
        end
    end
end

function read_value(s, p)
    local c = sub(s, p, p)
    if c == "{" then return read_table(s, p) end
    if c == '"' or c == "'" then return read_string(s, p) end
    local num, e = match(s, "^(%-?%d+%.?%d*[eE]?[%-+]?%d*)()", p)
    if num then return tonumber(num), e end
    num, e = match(s, "^(%-?%.%d+)()", p)
    if num then return tonumber(num), e end
    local id, ie = match(s, "^([%a_][%w_%.:]*)()", p)
    if id == "true" then return true, ie end
    if id == "false" then return false, ie end
    if id then
        -- an identifier (a local label like L_QUEST) or a call: skip a call's argument list, the value is unknown
        local np = skip(s, ie)
        if sub(s, np, np) == "(" then
            local depth, i = 0, np
            while i <= #s do
                local ch = sub(s, i, i)
                if ch == "(" then depth = depth + 1 elseif ch == ")" then depth = depth - 1 if depth == 0 then return nil, i + 1 end end
                i = i + 1
            end
            return nil
        end
        return nil, ie
    end
    return nil
end

--- The table literal assigned to `name` in `text` ("Gear.QUESTING_BANDS"), or nil.
function M.literal(text, name)
    if type(text) ~= "string" then return nil end
    local a = find(text, name .. "%s*=%s*{")
    if not a then return nil end
    local b = find(text, "{", a, true)
    local t = read_table(text, b)
    return t
end

--- PP 0.2.93: the table literal whose "{" is at position p of text (party/useplan reads guide steps with it), or nil.
function M.table_at(text, p)
    if type(text) ~= "string" or type(p) ~= "number" or text:sub(p, p) ~= "{" then return nil end
    return (read_table(text, p))
end

local function number_after(text, name)
    if type(text) ~= "string" then return nil end
    return tonumber(match(text, name .. "%s*=%s*([%d%.]+)"))
end

-- ---- Polestar's data ----------------------------------------------------------------------------------------------------
--- { questing, dungeon, authored, classes, int_per_crit, health_per_sta, mana_per_int } or nil (Polestar not installed).
function M.data()
    if S.data ~= nil then return S.data or nil end
    local ok, ps = pcall(require, "psdata")
    if not ok or type(ps) ~= "table" or type(ps.read) ~= "function" then S.data = false return nil end
    local spec, w = ps.read(M.FILES.spec), ps.read(M.FILES.weights)
    local d = {
        questing = M.literal(spec, "Gear.QUESTING_BANDS") or {},
        dungeon = M.literal(spec, "Gear.WEIGHT_BANDS") or {},
        authored = M.literal(w, "Gear.WEIGHTS") or {},
        classes = M.literal(w, "Gear.CLASSES") or {},
        int_per_crit = M.literal(w, "INT_PER_SPELL_CRIT") or {},
        health_per_sta = number_after(w, "Gear.HEALTH_PER_STA") or 15,
        mana_per_int = number_after(w, "Gear.MANA_PER_INT") or 15,
    }
    if next(d.questing) == nil and next(d.dungeon) == nil and next(d.authored) == nil then
        if spec == nil and w == nil and type(ps.root) == "function" and ps.root() then
            -- Polestar 0.5 removed Gear/SpecData.lua and Gear/Weights.lua (its Gear.lua: weights come from ForeverLevelingBiS)
            say("data", "this Polestar has no Gear/SpecData.lua or Gear/Weights.lua (0.5+ ships no stat weights) - the item-level rule decides")
        else
            say("data", "no stat weights read from Polestar/Gear - the item-level rule decides")
        end
        S.data = false
        return nil
    end
    S.data = d
    return d
end

-- ---- spec -------------------------------------------------------------------------------------------------------------
local function normalized(name)
    if type(name) ~= "string" then return nil end
    return (name:lower():gsub("[^%a]", ""))
end

--- The spec key: the talent tab with the most points (name, else position), else the class default.
function M.spec(class_file)
    local d = M.data()
    local meta = d and d.classes[class_file]
    if type(meta) ~= "table" or type(meta.specs) ~= "table" then return nil end
    local gui = type(core) == "table" and core.game_ui or nil
    local best, best_pts
    if type(gui) == "table" and type(gui.get_talent_tab_info) == "function" then
        local trees = tonumber(meta.trees) or #meta.specs
        for i = 1, trees do
            local okt, info = pcall(gui.get_talent_tab_info, i)
            local pts = okt and type(info) == "table" and tonumber(info.points_spent) or 0
            if pts > 0 and (best_pts == nil or pts > best_pts) then
                local key
                local n = normalized(info.name)
                for _, sp in ipairs(meta.specs) do
                    for _, alias in ipairs(type(sp.names) == "table" and sp.names or {}) do
                        if n == alias then key = sp.key end
                    end
                end
                key = key or (meta.specs[i] and meta.specs[i].key)
                if key then best, best_pts = key, pts end
            end
        end
    end
    return best or meta.default
end

local MELEE_DPS, AP_PER_DPS = 0.01, 14

--- The weights for the class at `level`: the questing band, else the dungeon band, else the authored table; with health /
--- mana from Stamina / Intellect and a melee-DPS weight where the spec has none (Gear.WeightsFor). -> weights, spec | nil
function M.weights(class_file, level, spec)
    local d = M.data()
    if not d or type(class_file) ~= "string" then return nil end
    spec = spec or M.spec(class_file)
    if not spec then return nil end
    level = math.max(1, math.min(60, tonumber(level) or 60))
    local bands = d.questing[class_file] and d.questing[class_file][spec]
    if type(bands) ~= "table" or #bands == 0 then bands = d.dungeon[class_file] and d.dungeon[class_file][spec] end
    local w
    if type(bands) == "table" and #bands > 0 then
        local pick = bands[#bands]
        for i = 1, #bands do
            if type(bands[i]) == "table" and level <= (tonumber(bands[i].upTo) or 60) then pick = bands[i] break end
        end
        w = type(pick) == "table" and pick.weights or nil
    end
    if type(w) ~= "table" then w = d.authored[class_file] and d.authored[class_file][spec] end
    if type(w) ~= "table" then return nil end
    local c = {}
    for k, v in pairs(w) do if type(v) == "number" then c[k] = v end end
    if (c.sta or 0) > 0 then c.health = c.sta / d.health_per_sta end
    local r = tonumber(d.int_per_crit[class_file])
    if r and (c.int or 0) > 0 then
        local per = r * (0.2 + 0.8 * (level - 1) / 59)
        c.mana = math.max(0, c.int - (c.spellCrit or 0) / per) / d.mana_per_int
    end
    if c.dps == nil then
        c.dps = (class_file == "DRUID" and (spec == "feral" or spec == "feral_tank") and c.ap) and AP_PER_DPS * c.ap or MELEE_DPS
    end
    return c, spec
end

-- ---- stats --------------------------------------------------------------------------------------------------------------
-- the API's keys (ITEM_MOD_X_SHORT -> x) -> Polestar's keys (Gear.lua CLIENT_STATS)
M.KEYS = {
    strength = "str", agility = "agi", stamina = "sta", intellect = "int", spirit = "spi", armor = "armor",
    health = "health", mana = "mana", damage_per_second = "dps", attack_power = "ap", ranged_attack_power = "rap",
    spell_damage_done = "sp", spell_healing_done = "heal", mana_regeneration = "mp5", power_regen0 = "mp5",
    health_regen = "hp5", health_regeneration = "hp5", defense_skill_rating = "defense", block_value = "blockValue",
    spell_penetration = "spellPen",
}
for school, key in pairs({ arcane = "spArcane", fire = "spFire", frost = "spFrost", holy = "spHoly", nature = "spNature",
    shadow = "spShadow" }) do
    M.KEYS[school .. "_spell_damage_done"] = key
    M.KEYS[school .. "_damage"] = key
    M.KEYS[school .. "_damage_done"] = key
end
-- ratings -> { keys, rating per 1% } (Gear.lua RATINGS)
M.RATINGS = {
    crit_rating = { { "crit", "spellCrit" }, 14 }, crit_melee_rating = { { "crit" }, 14 },
    crit_ranged_rating = { { "crit" }, 14 }, crit_spell_rating = { { "spellCrit" }, 14 },
    hit_rating = { { "hit", "spellHit" }, 10 }, hit_melee_rating = { { "hit" }, 10 }, hit_ranged_rating = { { "hit" }, 10 },
    hit_spell_rating = { { "spellHit" }, 10 }, haste_rating = { { "haste" }, 10 }, expertise_rating = { { "expertise" }, 10 },
    armor_penetration_rating = { { "armorPen" }, 10 }, dodge_rating = { { "dodge" }, 12 }, parry_rating = { { "parry" }, 15 },
    block_rating = { { "block" }, 5 },
}

--- The API's stat table as Polestar's stats, or nil when there is none.
function M.stats(t)
    if type(t) ~= "table" then return nil end
    local out, schools = {}, {}
    for k, v in pairs(t) do
        if type(k) == "string" and type(v) == "number" then
            local key, rating = M.KEYS[k], M.RATINGS[k]
            if key and find(key, "^sp%u") then
                if v > (schools[key] or 0) then schools[key] = v end       -- one spelling per school
            elseif key then
                out[key] = (out[key] or 0) + v
            elseif rating then
                for _, to in ipairs(rating[1]) do out[to] = (out[to] or 0) + v / rating[2] end
            end
        end
    end
    for k, v in pairs(schools) do out[k] = v end
    if type(t.spell_power) == "number" then
        out.sp = (out.sp or 0) + t.spell_power
        out.heal = (out.heal or 0) + t.spell_power
    end
    return out
end

-- ---- score --------------------------------------------------------------------------------------------------------------
M.RANGED_LOC = { INVTYPE_RANGED = true, INVTYPE_THROWN = true, INVTYPE_RANGEDRIGHT = true }
M.MELEE_LOC = { INVTYPE_WEAPON = true, INVTYPE_2HWEAPON = true, INVTYPE_WEAPONMAINHAND = true, INVTYPE_WEAPONOFFHAND = true }
local SCHOOLS = { spArcane = true, spFire = true, spFrost = true, spHoly = true, spNature = true, spShadow = true }
local OFFHAND_DPS = 0.5

--- Gear.lua scoreWith (without the racial bonus).
function M.score(stats, loc, w, as_offhand)
    if type(stats) ~= "table" or type(w) ~= "table" then return nil end
    local s, school, top = 0, 0, 0
    for k, v in pairs(stats) do
        if k == "dps" then
            if M.RANGED_LOC[loc] then
                s = s + (w.rdps or 0) * v
            elseif M.MELEE_LOC[loc] then
                s = s + (as_offhand and (w.ohDps or (w.dps or 0) * OFFHAND_DPS) or (w.dps or 0)) * v
            end
        elseif SCHOOLS[k] then
            school = school + (w[k] or 0) * v
            if v > top then top = v end
        else
            s = s + (w[k] or 0) * v
        end
    end
    if school > 0 then
        local wtop = w.sp or 0
        for k in pairs(SCHOOLS) do if (w[k] or 0) > wtop then wtop = w[k] end end
        if school > wtop * top then school = wtop * top end
    end
    return s + school
end

--- Polestar's upgrade test: an empty slot takes any score >= 0; otherwise a gain of at least MIN_UPGRADE_PCT % of the worn
--- item's score (any gain when the worn item scores 0). -> ok, pct
function M.upgrade(cand, cur)
    if type(cand) ~= "number" then return false end
    if cur == nil then return cand >= 0, nil end
    local gain = cand - cur
    if gain <= 0 then return false end
    if cur <= 0 then return true, nil end
    local pct = gain / cur * 100
    return pct >= M.MIN_UPGRADE_PCT, pct
end

function M.reset() S.data, S.said = nil, {} end

return M
