-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared file)
-- castpct.lua - DEFENSIVE SPELL CAST %: the Health or Mana % each spell is cast below
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================
-- 2026-12-10 (user: "Remove the 'Defensives below %' slider and logic, list the Defensive spells known to the player in a
-- category named 'Defensive Spell Cast %'. Create class specific logic to allow spells to be used at a set Health or Mana %.
-- Example: Mana Shield - Health below 20-50%, Evocation - Mana below 10-30%").
--
-- Every Spells-tab row in the Defensive Spell Cast % section has one number: the Health (kind "hp") or Mana (kind
-- "mana") percentage it is cast at or below. RULES gives the class-specific range and default per spell; a defensive
-- spell not in RULES gets GENERIC (Health 10..70, default = the catalog entry's own hp, else 35). The user's value is
-- kept per character in the settings file (key "cast_pct"), and is always clamped to its spell's range.
-- The - / + buttons in the Spells tab (gui.lua) step by the rule's step (5).
-- ============================================================================

local M = {}

M.GENERIC = { kind = "hp", min = 10, max = 70, default = 35, step = 5 }

-- name -> rule. Names are the catalog's (data/class_spells.lua); a name is one class's spell.
M.RULES = {
    -- Mage
    ["Mana Shield"]       = { kind = "hp",   min = 20, max = 50, default = 30, step = 5 },
    ["Ice Block"]         = { kind = "hp",   min = 10, max = 30, default = 15, step = 5 },
    ["Evocation"]         = { kind = "mana", min = 10, max = 30, default = 15, step = 5 },
    -- Paladin
    ["Lay on Hands"]      = { kind = "hp",   min = 10, max = 30, default = 15, step = 5 },
    ["Divine Shield"]     = { kind = "hp",   min = 10, max = 40, default = 20, step = 5 },
    ["Divine Protection"] = { kind = "hp",   min = 10, max = 60, default = 35, step = 5 },
    -- Priest
    ["Desperate Prayer"]  = { kind = "hp",   min = 10, max = 60, default = 30, step = 5 },
    -- Rogue
    ["Evasion"]           = { kind = "hp",   min = 10, max = 70, default = 35, step = 5 },
    -- Warrior
    ["Last Stand"]        = { kind = "hp",   min = 10, max = 50, default = 25, step = 5 },
    ["Shield Wall"]       = { kind = "hp",   min = 10, max = 50, default = 25, step = 5 },
    -- Shaman: mana or health, the lower of its two rules (smart.lua); the slider is the health one
    ["Shamanistic Rage"]  = { kind = "hp",   min = 20, max = 80, default = 55, step = 5 },
}

local values = {}                 -- spell name -> the user's number
local generic_default = {}        -- spell name -> the catalog's own hp (a GENERIC rule's default)

local function dirty()
    local ok, settings = pcall(require, "settings")
    if ok and type(settings) == "table" and type(settings.mark_dirty) == "function" then settings.mark_dirty() end
end

--- Remember a catalog default for a defensive spell that has no rule of its own (smart.lua build).
function M.note_default(name, hp)
    hp = tonumber(hp)
    if type(name) == "string" and hp and hp > 0 and hp < 100 then generic_default[name] = hp end
end

--- The rule of a spell: its own, else the generic Health rule (with the catalog's default when it has one).
function M.rule(name)
    local r = M.RULES[name]
    if r then return r end
    local g = M.GENERIC
    local d = generic_default[name]
    if d then
        if d < g.min then d = g.min elseif d > g.max then d = g.max end
        return { kind = g.kind, min = g.min, max = g.max, default = d, step = g.step }
    end
    return g
end

local function clamp(rule, n)
    n = math.floor((tonumber(n) or rule.default) + 0.5)
    if n < rule.min then return rule.min end
    if n > rule.max then return rule.max end
    return n
end
M.clamp = clamp

--- The % a spell is cast at or below (the user's value, else the rule's default; always inside the range).
function M.value(name)
    local rule = M.rule(name)
    local v = values[name]
    if v == nil then return rule.default end
    return clamp(rule, v)
end

--- "hp" or "mana".
function M.kind(name)
    return M.rule(name).kind
end

function M.is_custom(name) return values[name] ~= nil end

function M.set(name, n)
    if type(name) ~= "string" or name == "" then return end
    values[name] = clamp(M.rule(name), n)
    dirty()
end

--- One - / + click: dir -1 or +1, by the rule's step.
function M.step(name, dir)
    local rule = M.rule(name)
    M.set(name, M.value(name) + (dir < 0 and -rule.step or rule.step))
end

function M.reset_all()
    values = {}
    dirty()
end

--- A character swap (settings.load): the new character's values only - a file without "cast_pct" keeps the defaults.
function M.clear()
    values = {}
end

--- The Spells-tab text: "HP < 30%" / "MP < 15%".
function M.label(name)
    return string.format("%s < %d%%", M.kind(name) == "mana" and "MP" or "HP", M.value(name))
end

--- Is the player at or below this spell's threshold? hp / mana are the player's percentages.
function M.met(name, hp, mana)
    local v = M.value(name)
    if M.kind(name) == "mana" then
        return type(mana) == "number" and mana <= v
    end
    return type(hp) == "number" and hp <= v
end

-- name=number;name=number ("%", "=", ";" escaped)
local function esc(s) return (tostring(s):gsub("[%%=;]", function(ch) return string.format("%%%02X", ch:byte()) end)) end
local function unesc(s) return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)) end

function M.serialise()
    local parts = {}
    for name, n in pairs(values) do parts[#parts + 1] = esc(name) .. "=" .. tostring(n) end
    if #parts == 0 then return nil end
    table.sort(parts)
    return table.concat(parts, ";")
end

function M.deserialise(text)
    values = {}
    if type(text) ~= "string" then return end
    for item in text:gmatch("[^;]+") do
        local k, v = item:match("^(.-)=(%-?%d+)$")
        if k and v then
            local name = unesc(k)
            values[name] = clamp(M.rule(name), v)
        end
    end
end

-- Saved per character with the rest of the Spells-tab picks (settings.lua).
do
    local ok, settings = pcall(require, "settings")
    if ok and type(settings) == "table" and type(settings.register) == "function" then
        settings.register("cast_pct", function() return M.serialise() end, function(v) M.deserialise(v) end)
    end
end

return M
