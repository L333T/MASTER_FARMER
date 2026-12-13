-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- wards.lua - when a Mage spends a GCD on Fire Ward or Frost Ward (0.1.98 / PP 0.2.81)
-- ============================================================================
-- User 2026-12-13: Frost Ward / Fire Ward cost a GCD and mana and add no damage, so they are never part of the normal
-- rotation. They are cast only when Fire / Frost damage is about to land on the player:
--   * an enemy within RANGE yd is casting a Fire (Frost) spell AT the player (its spell target is the player; with an
--     unreadable target: my target or an enemy whose target is the player), with at least MIN_CAST_MS left
--   * a Fire (Water / Frost) elemental within ELEMENTAL_YD yd is fighting the player (my target, or its target is the player)
-- and the ward is not up, the player has MIN_MANA % mana or more, and it is a fight. The two wards share their cooldown
-- in the game: the castability check (smart c.can_cast) reads it.
-- Ranks (best learned rank is cast by the spellbook): Fire Ward 543 / 8457 / 8458 / 10223 / 28610 (levels 20-60),
-- Frost Ward 6143 / 8461 / 8462 / 10177 / 28609 (levels 22-60).
-- APIs: combatcheck.cast_of / cast_recipient (unit cast identity and spell target), core.spell_book.get_spell_school with
-- common/enums spell_schools_flags (as combatcheck.school_locked), unit:get_creature_type / get_name / get_target.
-- ============================================================================

local W = {}

W.SPELL = { fire = "Fire Ward", frost = "Frost Ward" }
W.RANGE = 40               -- yd: casters considered
W.ELEMENTAL_YD = 30        -- yd: an elemental of that element fighting the player
W.MIN_CAST_MS = 300        -- ms left on the enemy cast (time for the instant ward to land first)
W.MIN_MANA = 20            -- % mana
W.WORDS = {
    fire = { "fire", "flame", "fiery", "magma", "lava", "ember", "blaze", "infern", "cinder", "pyre", "scorch" },
    frost = { "water", "frost", "ice", "snow", "tide", "glacial", "chill", "frozen", "rime", "sleet" },
}
local ELEMENTAL_FALLBACK = 4   -- creature type id of Elemental when the enum cannot be read

local function call(u, name, ...)
    if not u then return nil end
    local f = u[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, u, ...)
    if ok then return v end
    return nil
end

local function enums()
    local ok, e = pcall(require, "common/enums")
    return ok and type(e) == "table" and e or nil
end

local function guid(u)
    local g = call(u, "get_guid")
    return g
end

local function alive(u)
    return u ~= nil and call(u, "is_valid") == true and call(u, "is_dead") ~= true
end

--- "fire" / "frost" / nil: the school of spell `id`.
function W.school_of(id)
    local e = enums()
    local F = e and e.spell_schools_flags or nil
    if type(F) ~= "table" or type(F.contains) ~= "function" then return nil end
    local okS, sch = pcall(function() return core.spell_book.get_spell_school(id) end)
    sch = okS and tonumber(sch) or nil
    if not sch or sch <= 0 then return nil end
    for key, name in pairs({ fire = "Fire", frost = "Frost" }) do
        local f = F[name]
        if type(f) == "number" then
            local ok, yes = pcall(F.contains, sch, f)
            if ok and yes == true then return key end
        end
    end
    return nil
end

--- Is `u` fighting `me`: my target, or its target is me?
local function on_me(u, me, my_target)
    local gu, gm = guid(u), guid(me)
    if my_target and gu ~= nil and gu == guid(my_target) then return true end
    local tu = call(u, "get_target")
    local gt = tu and guid(tu) or nil
    return gt ~= nil and gt == gm
end

--- An elemental of `school`'s element (by name)?
function W.elemental_of(u, school)
    local e = enums()
    local want = e and type(e.creature_type) == "table" and e.creature_type.ELEMENTAL or ELEMENTAL_FALLBACK
    if call(u, "get_creature_type") ~= want then return false end
    local name = string.lower(tostring(call(u, "get_name") or ""))
    for _, w in ipairs(W.WORDS[school] or {}) do
        if name:find(w, 1, true) then return true end
    end
    return false
end

--- Why `school` damage is about to land on the player ("casting" / "elemental"), or nil.
function W.threat(c, school)
    local me, target = c.player(), c.target()
    if not me then return nil end
    local list, seen = {}, {}
    local function add(u)
        local g = guid(u)
        if alive(u) and g ~= nil and not seen[g] then seen[g] = true list[#list + 1] = u end
    end
    if target then add(target) end
    local area = c.area_units()
    if type(area) == "table" then for i = 1, #area do add(area[i]) end end
    local ck = package.loaded["combatcheck"]
    for _, u in ipairs(list) do
        local d = tonumber(call(me, "distance_to", u)) or 99
        if d <= W.RANGE and type(ck) == "table" and type(ck.cast_of) == "function" then
            local okc, cast = pcall(ck.cast_of, u)
            if okc and type(cast) == "table" and (tonumber(cast.rem) or 0) >= W.MIN_CAST_MS
                and W.school_of(cast.id) == school then
                local rec = type(ck.cast_recipient) == "function" and select(2, pcall(ck.cast_recipient, u)) or nil
                if rec ~= nil and rec ~= false then
                    if guid(rec) == guid(me) then return "casting" end
                elseif on_me(u, me, target) then
                    return "casting"
                end
            end
        end
        if d <= W.ELEMENTAL_YD and W.elemental_of(u, school) and on_me(u, me, target) then return "elemental" end
    end
    return nil
end

--- class_spells "Fire Ward" / "Frost Ward" condition: true only when that damage is about to land.
function W.wanted(c, school)
    local name = W.SPELL[school]
    if not name or not c.in_combat() then return false end
    if c.mana() < W.MIN_MANA then return false end
    if c.buff(name) then return false end
    return W.threat(c, school) ~= nil
end

return W
