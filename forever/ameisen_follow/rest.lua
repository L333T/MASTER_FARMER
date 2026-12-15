-- ============================================================================
-- Auto BG - rest.lua
-- Eat / drink between fights (any class).
-- ============================================================================
-- 2.4.0 (user: "If Player Health or Player Mana is below 10% and no enemy
-- targets are within the set range, use resting logic to eat and / or drink
-- until health and / or mana is above 50%"):
--   * starts when health < START_AT % or mana < START_AT % (a class without
--     mana counts as full), out of combat, no enemy within Engage range;
--   * eats while health is under STOP_AT %, drinks while mana is under
--     STOP_AT %: a bag item whose use spell is Food / Drink / Refreshment
--     (core.quests.get_item_spell), standing still, one use per buff;
--   * ends once both are at STOP_AT % or more, or an enemy comes within
--     range / combat starts (pvp.lua fights instead), or nothing to eat or
--     drink is carried (logged once).
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")

local M = {}
local m = follow.m

M.START_AT = 10
M.STOP_AT = 50
M.USE_GAP = 3            -- s between two item uses (the buff appears after the use)
local FOOD_SPELLS = { Food = "eat", Drink = "drink", Refreshment = "both" }

local st = { active = false, use_t = -1e9, items = nil, items_t = -1e9, warned = {} }
M.stats = { sessions = 0, uses = 0 }

local function pct(me, power)
    if power then
        local p, mx = m(me, "get_power", 0), m(me, "get_max_power", 0)
        if type(p) == "number" and type(mx) == "number" and mx > 0 then return p * 100 / mx end
        return 100
    end
    local h, mx = m(me, "get_health"), m(me, "get_max_health")
    if type(h) == "number" and type(mx) == "number" and mx > 0 then return h * 100 / mx end
    return 100
end

local function has_aura(me, name)
    for _, a in ipairs(m(me, "get_buffs") or {}) do
        if type(a) == "table" and require("locale").aura_name(a) == name then return true end
    end
    return false
end

--- The food / drink in the bags: { { id, kind = "eat" | "drink" | "both" } }, rescanned every 5 s.
local function bag_food(t)
    if st.items and t - st.items_t < 5 then return st.items end
    st.items_t, st.items = t, {}
    local ok, ih = pcall(require, "common/utility/inventory_helper")
    if not ok or type(ih) ~= "table" or type(ih.get_character_bag_slots) ~= "function" then return st.items end
    local okb, slots = pcall(function() return ih:get_character_bag_slots() end)
    if not okb or type(slots) ~= "table" then return st.items end
    local seen = {}
    for i = 1, #slots do
        local s = slots[i]
        local id = s and s.item and m(s.item, "get_item_id")
        if type(id) == "number" and id > 0 and not seen[id] then
            seen[id] = true
            local oks, sp = pcall(core.quests.get_item_spell, id)
            -- 3.27.0: the English name by id / alias (a Korean client names it 음식 / 음료)
            local kind = oks and type(sp) == "table" and FOOD_SPELLS[require("locale").name_of(sp.spell_id, sp.spell_name)] or nil
            if kind then st.items[#st.items + 1] = { id = id, kind = kind } end
        end
    end
    return st.items
end

local function usable(me, id)
    local cd = m(me, "get_item_cooldown", id)
    return not (type(cd) == "number" and cd > 0)
end

--- Called every pvp tick while no enemy is in range and the player is out of
--- combat. True while resting (the caller does nothing else this tick).
function M.tick(me, t)
    local hp, mana = pct(me, false), pct(me, true)
    if not st.active then
        if hp >= M.START_AT and mana >= M.START_AT then return false end
        st.active = true
        M.stats.sessions = M.stats.sessions + 1
        ilog.info("resting: health %.0f%%, mana %.0f%% - eat / drink to %d%%", hp, mana, M.STOP_AT)
    end
    local want_eat, want_drink = hp < M.STOP_AT, mana < M.STOP_AT
    if not want_eat and not want_drink then
        st.active = false
        ilog.info("rested: health %.0f%%, mana %.0f%%", hp, mana)
        return false
    end
    local eating, drinking = has_aura(me, "Food"), has_aura(me, "Drink")
    if (t - st.use_t) >= M.USE_GAP and m(me, "is_moving") ~= true then
        local items = bag_food(t)
        local pick = nil
        for _, it in ipairs(items) do
            local needed = (it.kind == "both" and ((want_eat and not eating) or (want_drink and not drinking)))
                or (it.kind == "eat" and want_eat and not eating) or (it.kind == "drink" and want_drink and not drinking)
            if needed and usable(me, it.id) then pick = it break end
        end
        if pick then
            st.use_t = t
            local ok, sent = true, require("actions").send("item", pick.id, core.input.use_item, pick.id)
            if ok and sent ~= false then                               -- 2.14.0: false = refused
                M.stats.uses = M.stats.uses + 1
                ilog.write("rest_use", 5, "resting: item %d (%s)", pick.id, pick.kind)
            end
        elseif #items == 0 and not eating and not drinking then
            if not st.warned.none then
                st.warned.none = true
                ilog.info("resting: no food or drink in the bags - not resting")
            end
            st.active = false
            return false
        end
    end
    return true
end

function M.active() return st.active end

--- 3.10.0: resting is wanted now (started, or due to start) - pvp.lua walks to the raid pack
--- first. False once the bags were found empty of food and drink (nothing to sit down for).
function M.wants(me, t)
    local hp, mana = pct(me, false), pct(me, true)
    if st.active then return hp < M.STOP_AT or mana < M.STOP_AT end
    if hp >= M.START_AT and mana >= M.START_AT then return false end
    if st.warned.none and #bag_food(t or 0) == 0 then return false end
    return true
end

--- 3.10.0: sitting with the Food or Drink buff up.
function M.seated(me) return has_aura(me, "Food") or has_aura(me, "Drink") end

function M.reset() st.active, st.use_t, st.items = false, -1e9, nil end
M._bag_food = bag_food            -- 3.27.0: read by the tests (Korean food names)

return M
