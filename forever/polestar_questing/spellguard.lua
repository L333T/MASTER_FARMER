-- ============================================================================
-- Master Farmer - spellguard.lua
-- An enemy casting at the player: interrupt it when the player can, else put up the ward / aura for the
-- spell's school (user 2026-12-05).
-- ============================================================================
-- Every class. Runs in rotation.tick before the class AoE and crowd control hooks, ahead of smart.combat.
--   caster      a living enemy (the target or one of the fight's pack) whose cast or channel is aimed at the player
--               (its target's GUID is the player's): izi game_object extensions is_channeling_or_casting,
--               get_active_cast_or_channel_id, get_channeling_or_casting_remaining_ms (common/izi_sdk.lua).
--   interrupt   the cast is interruptible (unit:is_active_spell_interruptable) -> smart.interrupt_unit tries the
--               ticked Spells-tab interrupts (Counterspell, Kick, Pummel, Earth Shock ...) through smart's own gates
--               (learned, cooldown, range, form). Sent: done.
--   protect     no interrupt went out (none learned, on cooldown, out of range, or the cast cannot be interrupted)
--               and at least MIN_MS of the cast is left: the spell's school (core.spell_book.get_spell_school, a
--               schools_flag tested with enums.spell_schools_flags.contains) picks the protection the character
--               knows (spellbook scan, highest rank): Fire / Frost Ward (Mage), Shadow Ward (Warlock), Shadow
--               Protection (Priest), Fire / Frost / Shadow Resistance Aura (Paladin). Not when one of them for that
--               school is already up. A Paladin aura switch holds the Spells tab's aura upkeep for the rest of the
--               cast plus HOLD_PAD s (smart.hold_aura_group), then the ticked aura comes back.
-- One answer per cast: a cast that was interrupted or warded is not acted on again.
-- 0.1.77 (plan 2026-12-11 section 3.4): the cast is identified by combatcheck.cast_of (GUID, spell id, cast / channel,
-- start time) and its recipient by the native get_active_spell_target (GUIDs compared). A caster may have the leader
-- selected while it casts at a follower: the recipient decides. Casts at the player OR another party member (Polestar
-- Party: party.member_units) are interrupted; a ward / aura only for a cast whose recipient is KNOWN to be the player
-- (the wards protect their caster). An unknown recipient falls back to the caster's selected target for the interrupt
-- only.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")
---@type enums
local enums = require("common/enums")
local spellbook = require("spellbook")
local auras = require("auras")

local M = {}

M.MIN_MS = 250          -- a cast landing sooner cannot be met by a ward (the GCD and the client's delay)
M.HOLD_PAD = 3.0        -- seconds a Paladin resistance aura is kept after the cast should have landed
-- School -> what protects against it, first known wins. `aura` = a Paladin aura (one at a time, upkeep held).
M.WARDS = {
    { school = "Fire",   list = { { name = "Fire Ward" }, { name = "Fire Resistance Aura", aura = true } } },
    { school = "Frost",  list = { { name = "Frost Ward" }, { name = "Frost Resistance Aura", aura = true } } },
    { school = "Shadow", list = { { name = "Shadow Ward" }, { name = "Shadow Protection" },
        { name = "Shadow Resistance Aura", aura = true } } },
}

local answered = {}     -- caster guid -> { id = spell id, what = "interrupt" | "ward" | "none" }

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function guid(u)
    return u ~= nil and safe(function() return u:get_guid() end) or nil
end

local function alive(u)
    return u ~= nil and safe(function() return u:is_valid() == true and u:is_dead_or_ghost() ~= true end) == true
end

local function trail(fmt, ...)
    local ok, elog = pcall(require, "errorlog")
    if ok and type(elog) == "table" and type(elog.trail) == "function" then pcall(elog.trail, "act", fmt, ...) end
end

local function name_of(u)
    return tostring(safe(function() return u:get_name() end) or "?")
end

--- The school's protection entries that the character knows, best first: { name, id, ranks, aura }.
function M.protections(school)
    local flags = type(enums.spell_schools_flags) == "table" and enums.spell_schools_flags or nil
    local out = {}
    if not flags or type(flags.contains) ~= "function" or type(school) ~= "number" or school <= 0 then return out end
    for _, w in ipairs(M.WARDS) do
        local flag = flags[w.school]
        if type(flag) == "number" and safe(flags.contains, school, flag) == true then
            for _, p in ipairs(w.list) do
                local fam = spellbook.family(p.name)
                if type(fam) == "table" and type(fam.id) == "number" then
                    out[#out + 1] = { name = p.name, id = fam.id, ranks = fam.ranks or { fam.id }, aura = p.aura == true }
                end
            end
        end
    end
    return out
end

--- GUIDs of the other party members (Polestar Party), empty in Questing.
local function party_guids()
    local out = {}
    local pm = package.loaded["party"]
    if type(pm) ~= "table" or type(pm.member_units) ~= "function" then return out end
    local ok, list = pcall(pm.member_units)
    for _, u in ipairs(ok and type(list) == "table" and list or {}) do
        local g = guid(u)
        if g then out[g] = true end
    end
    return out
end

--- The enemies casting at the player (or a party member) now: { unit, guid, id, left_ms, key, mine, known },
--- soonest landing first. mine = the recipient is known to be the player.
function M.casters(player, target, pack)
    local me = guid(player)
    local out, seen = {}, {}
    local ck = select(2, pcall(require, "combatcheck"))
    local mates = nil
    local function consider(u)
        local g = guid(u)
        if not g or seen[g] or not alive(u) then return end
        seen[g] = true
        local obs = type(ck) == "table" and type(ck.cast_of) == "function" and ck.cast_of(u) or nil
        if obs == nil then
            if safe(function() return u:is_channeling_or_casting() end) ~= true then answered[g] = nil end
            return
        end
        if not me then return end
        local rec = type(ck.cast_recipient) == "function" and ck.cast_recipient(u) or nil
        local rg = rec and guid(rec) or nil
        local known = rg ~= nil
        if not known then rg = guid(safe(function() return u:get_target() end)) end
        if rg == nil then return end
        if rg ~= me then
            mates = mates or party_guids()
            if not mates[rg] then return end
        end
        out[#out + 1] = { unit = u, guid = g, id = obs.id, left_ms = obs.rem, key = obs.key or (g .. ":" .. obs.id),
            obs = obs, mine = known and rg == me, known = known }
    end
    consider(target)
    for i = 1, #(type(pack) == "table" and pack or {}) do consider(pack[i]) end
    table.sort(out, function(a, b) return a.left_ms < b.left_ms end)
    return out
end

function M.tick(player, target, pack)
    if not player then return false end
    if safe(function() return player:is_channeling_or_casting() end) == true then return false end
    local list = M.casters(player, target, pack)
    if #list == 0 then return false end
    local ok_sm, smart = pcall(require, "smart")
    local ok_s, spellcheck = pcall(require, "spellcheck")
    for _, c in ipairs(list) do
        local done = answered[c.guid]
        if not (done and done.key == c.key) then
            -- 1. interrupt it when the player can
            local can_stop = c.obs and c.obs.interruptible == true and c.left_ms > 0
            if can_stop and ok_sm and type(smart) == "table" and type(smart.interrupt_unit) == "function"
                and smart.interrupt_unit(player, c.unit, pack) == true then
                answered[c.guid] = { id = c.id, key = c.key, what = "interrupt" }
                trail("spell guard: interrupt queued on %s casting %d (%s)", name_of(c.unit), c.id, c.mine and "at me" or "at a party member")
                return true
            end
            -- 2. else the ward / aura for its school - only for a cast known to be aimed at the player
            if c.mine and c.left_ms >= M.MIN_MS and ok_s and type(spellcheck) == "table" and type(spellcheck.core_cast) == "function" then
                local school = tonumber(safe(function() return core.spell_book.get_spell_school(c.id) end))
                local prots = M.protections(school)
                local up = false
                for _, p in ipairs(prots) do
                    if auras.buff_up(player, p.ranks) == true then up = true break end
                end
                if up then
                    answered[c.guid] = { id = c.id, key = c.key, what = "none" }
                else
                    for _, p in ipairs(prots) do
                        local on = p.aura or not (ok_sm and type(smart) == "table" and type(smart.is_enabled) == "function")
                            or smart.is_enabled(p.name, true)
                        if on and spellcheck.core_cast(p.id, player) == true then
                            answered[c.guid] = { id = c.id, key = c.key, what = "ward" }
                            if p.aura and ok_sm and type(smart.hold_aura_group) == "function" then
                                smart.hold_aura_group(c.left_ms / 1000 + M.HOLD_PAD)
                            end
                            trail("spell guard: %s (%d) against %s casting %d (school %s, %d ms left%s)", p.name, p.id,
                                name_of(c.unit), c.id, tostring(school), c.left_ms, can_stop and ", no interrupt ready" or "")
                            return true
                        end
                    end
                    if #prots == 0 then answered[c.guid] = { id = c.id, key = c.key, what = "none" } end
                end
            end
        end
    end
    return false
end

function M._reset() answered = {} end

return M
