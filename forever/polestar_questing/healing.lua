-- ============================================================================
-- Master Farmer - Polestar Questing
-- Combat potions, and the gate that lets a rotation rest
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- WHAT MOVED, AND WHY THIS FILE STILL EXISTS  (1.8.0)
--   Eating and drinking now belong to the class rotations: each one decides
--   when to sit down and at what percentage, and resting.lua holds the shared
--   machinery. This file kept two jobs.
--
--   1. POTIONS. They are used in combat, which is exactly when resting cannot
--      happen, so they never belonged with the eat/drink code.
--
--   2. THE GATE. "Eat / Drink" on the Resting tab is what lets the loaded
--      rotation's resting run at all. With it off, no class rests.
--
--   healing.is_resting() is kept and forwards to resting.is_resting(), because
--   loot.lua, rotation.lua, grind/engine.lua, quest/engine.lua and main.lua all
--   ask this question and none of them should care where the answer comes from.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

local gui = require("gui")
local resting = require("resting")

local healing = {}
healing.HEAL_FORECAST_S = 1.5      -- 0.1.85: potions also on the health this many s ahead (adapt.health_in)

-- REST PROBE (2.193.0): marks inside u:healing for the PERF / SPIKE lines.
local function hprobe(tag)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.probe) == "function" then
        pcall(el.probe, tag)
    end
end

local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    return nil
end

local function as_percent(value, current, maximum)
    -- 2.306.0 (audit CORE-B-3): health / max first (exact); then
    -- get_health_percentage as is - it is 1..100 (izi_sdk.lua:72), and the old
    -- "0..1.5 is a fraction, x100" read the player at 1% HP as 100% (no potion,
    -- no meal before the next pull)
    if type(current) == "number" and type(maximum) == "number" and maximum > 0 then
        return (current / maximum) * 100
    end
    if type(value) == "number" and value == value then
        return value
    end
    return 100
end

local function health_pct(player)
    local pct = safe(function() return player:get_health_percentage() end)
    local cur = safe(function() return player:get_health() end)
    local maxh = safe(function() return player:max_health() end)
    return as_percent(pct, cur, maxh)
end

local power = require("power")

local function mana_pct(player)
    -- power.lua (2.202.0): izi mana_* first, native get_power / get_max_power (mana 0) when
    -- they read nothing - on WoW Forever a Mage read as having no mana and never drank.
    return power.mana_pct(player)
end

-- ----------------------------------------------------------------------------
-- PUBLIC
-- ----------------------------------------------------------------------------
--- Forwarded so every existing caller keeps working: loot, rotation, the grind
--- and quest engines and main all ask healing whether the bot is sitting down.
function healing.is_resting()
    return resting.is_resting()
end

-- 2026-10-25: the best Healthstone in the bags that is off cooldown
-- (data/consumables HEALTHSTONE_IDS), used at the potion line. True when used.
local stone_t = -1e9
local function healthstone(player)
    local now = safe(function() return core.time() end) or 0
    if now - stone_t < 1.0 then return false end
    stone_t = now
    local okc, cons = pcall(require, "data/consumables")
    local okb, bags = pcall(require, "bags")
    if not okc or type(cons) ~= "table" or type(cons.HEALTHSTONE_IDS) ~= "table" then return false end
    if not okb or type(bags) ~= "table" or type(bags.count) ~= "function" then return false end
    for _, id in ipairs(cons.HEALTHSTONE_IDS) do
        if (tonumber(safe(function() return bags.count(id) end)) or 0) > 0 then
            local cd = safe(function() return player:get_item_cooldown(id) end)
            if type(cd) ~= "number" or cd <= 0 then
                return safe(function() return require("spellcheck").use_item(id, { skip_moving = true }) end) == true
            end
            return false               -- the best one is on cooldown (they share it)
        end
    end
    return false
end

-- 0.1.88 / Party 0.2.70 (log 2026-12-11 02:00:57, Eat / Drink unticked): "alive again - resting to full health and mana",
-- then the XP grind pulled a Bluegill Raider in the same second at HP 53 MP 29 - and died, 73 deaths in the night. With Eat /
-- Drink off nothing waited for health or mana at all. The bot now stands (no food or water used) out of combat while health is
-- under REGEN_START_HP or mana under REGEN_START_MP - or after a resurrect - until both are back to REGEN_DONE, REGEN_MAX_S at most.
healing.REGEN_START_HP, healing.REGEN_START_MP, healing.REGEN_DONE, healing.REGEN_MAX_S = 50, 35, 80, 120
local regen = { on = false, t0 = 0 }
local function htrail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "rest", fmt, ...) end
end
function healing.regen_hold(player, now)
    now = now or izi.now()
    local hp = tonumber(safe(function() return player:get_health_percentage() end))
    if not hp then regen.on = false return false end
    if hp > 0 and hp <= 1.5 then hp = hp * 100 end
    local okp, pw = pcall(require, "power")
    if not okp then pw = nil end
    local has_mana = type(pw) == "table" and type(pw.has_mana) == "function" and safe(function() return pw.has_mana(player) end) == true
    local mp = has_mana and tonumber(safe(function() return pw.mana_pct(player) end)) or 100
    local ok_t, targeting = pcall(require, "targeting")
    if ok_t and type(targeting) == "table" and type(targeting.attackers) == "function"
        and (tonumber(safe(function() return targeting.attackers(player) end)) or 0) > 0 then
        regen.on = false
        return false
    end
    if safe(function() return core.character.is_swimming() end) == true then regen.on = false return false end
    local revived = type(resting.full_requested) == "function" and resting.full_requested() == true
    if not regen.on then
        if hp >= healing.REGEN_START_HP and mp >= healing.REGEN_START_MP and not revived then return false end
        if hp >= healing.REGEN_DONE and mp >= healing.REGEN_DONE then return false end
        regen.on, regen.t0 = true, now
        htrail("Eat / Drink is off: HP %.0f MP %.0f - standing until both are back to %d (%d s at most)", hp, mp, healing.REGEN_DONE, healing.REGEN_MAX_S)
        pcall(function() require("movement").nav_stop() end)
    end
    if hp >= healing.REGEN_DONE and mp >= healing.REGEN_DONE then
        regen.on = false
        htrail("health and mana back (HP %.0f MP %.0f) - questing again", hp, mp)
        return false
    end
    if now - regen.t0 > healing.REGEN_MAX_S then
        regen.on = false
        htrail("waited %d s for health and mana (HP %.0f MP %.0f) - questing again", healing.REGEN_MAX_S, hp, mp)
        return false
    end
    pcall(function() require("state").set_note("Rest", string.format("Eat / Drink off - waiting for health and mana  HP %.0f  MP %.0f", hp, mp)) end)
    return true
end

function healing.tick(player)
    if not player then
        resting.clear()
        return false
    end

    -- In combat: potions only. Resting is impossible here, and the rotation is
    -- busy fighting.
    if safe(function() return player:is_in_combat() end) == true then
        -- Combat ends a rest (2.48.0). resting.tick is the only place that
        -- cleared it, and this branch never reached it: a mob that attacked
        -- mid-meal met a character whose rest lock froze combat movement and
        -- whose rotation stood down (rotation.tick returns while resting) -
        -- the 23:02 log shows a whole fight "closing" at 1-3 yd, then death.
        if resting.is_resting() then
            resting.clear()
        end
        -- audit 1.19.0: use_item SELLS while a merchant window is open - no potion then
        local merchant = (tonumber(safe(function() return core.game_ui.get_vendor_item_count() end)) or 0) > 0
            or safe(function() return core.inventory.can_merchant_repair() end) == true
        if gui.is_on("potions") and not merchant then
            local hp = health_pct(player)
            local mana = mana_pct(player)
            local has_mana = power.has_mana(player)
            -- 2.270.0: the health 1.5 s from now (get_health_percentage_inc,
            -- an IZI forecast of the incoming damage) - the potion goes in
            -- before a big hit lands, not after
            -- 2.315.0: IZI's forecast is fed by izi.on_update (no longer
            -- called) - the health now decides
            -- 0.1.85 (user 2026-12-11, Health Prediction docs): ...or the health
            -- HEAL_FORECAST_S s from now (adapt.health_in: health minus
            -- health_prediction:get_incoming_damage, the defensives' forecast),
            -- so the potion goes in before a big hit lands
            local hp_cut = gui.slider("hp_pot", 35)
            local okA, ad = pcall(require, "adapt")
            local fc = okA and type(ad) == "table" and type(ad.health_in) == "function"
                and safe(function() return ad.health_in(player, healing.HEAL_FORECAST_S) end) or nil
            if hp <= hp_cut or (type(fc) == "number" and fc <= hp_cut) then
                -- 2026-10-25 (items_db food_water.lua): a Healthstone first - its
                -- cooldown is not the potions', so both can go in one fight
                healthstone(player)
            end
            -- PP 0.2.92 (docs/FOREVER_CONSUMABLES_CLAUDE_PROMPT.txt): Polestar Party's party/consumables, loaded only there,
            -- makes the potion decision from the Forever reference potions (one per decision, shared cooldown read live);
            -- "used" / "wait" end it here, nil (no reference potion fits) leaves it to the izi choice below
            local cons = package.loaded["party/consumables"]
            local decided = nil
            if type(cons) == "table" and type(cons.potion) == "function" then
                decided = safe(function() return cons.potion(player, fc) end)
            end
            if decided == nil then
                local function level_fits(id)
                    local okB, bg = pcall(require, "bags")
                    return not (okB and type(bg) == "table" and type(bg.level_ok) == "function") or bg.level_ok(player, id) ~= false
                end
                if hp <= hp_cut or (type(fc) == "number" and fc <= hp_cut) then
                    -- 2.312.0: core.input.use_item, not izi's potion use
                    local pid = safe(function() return izi.best_health_potion_id() end)
                    if pid and level_fits(pid) then safe(function() return require("spellcheck").use_item(pid, { skip_moving = true }) end) end
                end
                if has_mana and mana <= gui.slider("mp_pot", 20) then
                    local mid = safe(function() return izi.best_mana_potion_id() end)
                    if mid and level_fits(mid) then safe(function() return require("spellcheck").use_item(mid, { skip_moving = true }) end) end
                end
            end
        end
        return false
    end

    -- Out of combat: the Resting tab's Eat / Drink checkbox is the gate, and
    -- the loaded rotation decides the rest.
    if gui.is_on("eat_drink") ~= true then
        resting.clear()
        return healing.regen_hold(player)
    end

    -- Nobody may be attacking (2.102.0): until every attacker is dead there
    -- is no rest - and one under way stops, so the character fights back.
    hprobe("heal:attackers")
    local ok_t, targeting = pcall(require, "targeting")
    if ok_t and type(targeting) == "table" and type(targeting.attackers) == "function"
        and targeting.attackers(player) > 0 then
        if resting.is_resting() then
            resting.clear()
        end
        return false
    end

    -- Loot first, then rest (2.101.0): a rest does not START while looting
    -- is still working the corpses close by (or has just finished, or the
    -- fight has only just ended). A rest already under way is not touched.
    hprobe("heal:loot_hold")
    if not resting.is_resting() then
        local ok_l, loot = pcall(require, "loot")
        if ok_l and type(loot) == "table" and type(loot.hold_rest) == "function" and loot.hold_rest(player) then
            -- 2.240.0: under the rest line, hold the tick (loot.tick has already
            -- run above us) instead of falling through to the quest / grind,
            -- which started an AXIOM approach at 1% mana 0.2 s before the rest.
            if type(resting.below_line) == "function" and resting.below_line(player) then
                return true
            end
            return false
        end
    end

    hprobe("heal:rotation.rest")
    local ok, rotation = pcall(require, "rotation")
    if not ok or type(rotation) ~= "table" or type(rotation.rest) ~= "function" then
        return false
    end
    return rotation.rest(player) == true
end

return healing
