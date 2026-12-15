-- ============================================================================
-- Master Farmer - Polestar Party
-- party/consumables: Well Fed food, combat potions, flasks and elixirs (required as "party/consumables")
-- ============================================================================
-- PP 0.2.92 (user 2026-12-15: docs/FOREVER_CONSUMABLES_CLAUDE_PROMPT.txt with docs/FOREVER_CONSUMABLES_REFERENCE.md). The 27
-- items are matched in the bags by item id and their buffs by numeric aura id (the reference's tables, checked 2026-12-15).
--
--   M.hold(player)            early in the update (after flee): a meal that is being eaten holds the update (true) for 15
--                             uninterrupted seconds; combat, movement or death releases it at once. In combat it runs the
--                             urgent potion check and never holds.
--   M.tick(player)            just before the rest (healing.tick): out of combat, stationary, no rest running, no merchant
--                             window: at most one upkeep use - Well Fed food, then the flask slot, then each elixir.
--   M.potion(player, fc)      the combat potion decision (healing.tick delegates to it while this module is loaded):
--                             "used" | "wait" (cooldown / pending - no other potion this decision) | nil (no reference potion
--                             fits: healing may use its own fallback).
--   M.RESERVED[item_id]       the four Well Fed meals: resting.lua never eats them as ordinary rest food.
--   M.reset()                 forget pending / hold / back-off state (product unload).
--
-- ONE USE AT A TIME. A use is recorded as pending BEFORE dispatch; nothing else is used while it is pending. Food is confirmed
-- by its eating aura or a bag-count drop, flasks / elixirs by their own aura, a potion by its item cooldown or a bag-count drop.
-- A failed use backs off (FAIL_BACKOFF, then BAN_S after FAIL_MAX); an item that leaves the bags without its aura is not used
-- again for BAN_S, so a delayed or blocked aura never drains the stack. An unreadable aura list defers every upkeep use; only
-- an ABSENT aura triggers a use (time left is never read, so a buff about to fade is not refreshed early).
-- Host calls (declared in the selected live stubs): game_object:get_buffs (buff.buff_id), :get_item_cooldown, :is_moving,
-- :is_in_combat, :is_dead_or_ghost, :get_level, :get_health, :get_max_health, :is_casting_spell, :is_channelling_spell;
-- core.input.use_item through spellcheck.use_item; bags.count / bags.invalidate; power.lua for mana.
-- ============================================================================

local M = {}

M.WELL_FED = 1249520
M.XP_AURA = 1243969                         -- hidden Well Fed XP Boost: never read for the food decision
M.EATING_AURAS = { 1249513, 1249516 }       -- the meals' "Nutritious Food" eating effects
M.EAT_HOLD_S = 15
M.FOOD = {                                  -- best first; either rank satisfies Well Fed
    { id = 13935, lvl = 45, name = "Baked Salmon" },
    { id = 13933, lvl = 45, name = "Lobster Stew" },
    { id = 13931, lvl = 35, name = "Nightfin Soup" },
    { id = 6887, lvl = 35, name = "Spotted Yellowtail" },
}
M.POTIONS = {
    { id = 929, lvl = 12, hp = 400, name = "Healing Potion" },
    { id = 282011, lvl = 1, hp_pct = 0.30, name = "Restored Healing Potion" },
    { id = 18253, lvl = 50, hp = 2500, mp = 1600, name = "Major Rejuvenation Potion" },   -- 2,000 base heal +25 %
    { id = 3827, lvl = 22, mp = 520, name = "Mana Potion" },
    { id = 6149, lvl = 31, mp = 800, name = "Greater Mana Potion" },
    { id = 13443, lvl = 41, mp = 1200, name = "Superior Mana Potion" },
    { id = 13444, lvl = 49, mp = 1800, name = "Major Mana Potion" },
}
M.FLASKS = {                                -- priority order (a Mage first wants spell damage and mana)
    { id = 13512, aura = 17628, lvl = 50, key = "supreme_power", name = "Flask of Supreme Power", on = true },
    { id = 13511, aura = 17627, lvl = 50, key = "distilled_wisdom", name = "Flask of Distilled Wisdom", on = true },
    { id = 13510, aura = 17626, lvl = 50, key = "titans", name = "Flask of the Titans", on = true },
    { id = 274273, aura = 1293740, lvl = 55, key = "natural_accuracy", name = "Flask of Natural Accuracy", on = true },
    { id = 274274, aura = 1293741, lvl = 55, key = "natural_aggression", name = "Flask of Natural Aggression", on = true },
    { id = 274276, aura = 1293743, lvl = 55, key = "natural_swiftness", name = "Flask of Natural Swiftness", on = true },
    { id = 274275, aura = 1293742, lvl = 55, key = "natural_precision", name = "Flask of Natural Precision", on = false },
    { id = 13513, aura = 17629, lvl = 50, key = "chromatic", name = "Flask of Chromatic Resistance", on = false },
}
M.ELIXIRS = {                               -- group "crit": Mongoose, Owl and Grizzly share the 2 % crit - one at a time
    { id = 13454, aura = 17539, lvl = 47, key = "greater_arcane", name = "Greater Arcane Elixir", on = true },
    { id = 250341, aura = 1250948, lvl = 55, key = "mageblood", name = "Greater Mageblood Elixir", on = true },
    { id = 250337, aura = 1250940, lvl = 55, key = "owl", name = "Elixir of the Owl", on = true, group = "crit" },
    { id = 250329, aura = 1250920, lvl = 55, key = "phalanx", name = "Elixir of the Phalanx", on = true },
    -- PP 0.3.0 (user 2026-12-15): Elixir of the Sages, +18 Intellect and Spirit for 1 hour, requires level 38; item 13447 ->
    -- use effect and player buff 17535 (wowhead Forever item / spell tooltips; Polestar_Codex Items3.lua 13447 level 38)
    { id = 13447, aura = 17535, lvl = 38, key = "sages", name = "Elixir of the Sages", on = true },
    { id = 9264, aura = 11474, lvl = 40, key = "shadow_power", name = "Elixir of Shadow Power", on = false },
    { id = 21546, aura = 1310077, lvl = 40, key = "holy_power", name = "Elixir of Holy Power", on = false },
    { id = 13452, aura = 17538, lvl = 46, key = "mongoose", name = "Elixir of the Mongoose", on = false, group = "crit" },
    { id = 250351, aura = 1250986, lvl = 55, key = "grizzly", name = "Elixir of the Grizzly", on = false, group = "crit" },
}
M.RESERVED = {}
for _, f in ipairs(M.FOOD) do M.RESERVED[f.id] = true end

M.FOOD_CONFIRM_S = 3        -- s for the eating aura / a bag-count drop after a meal use
M.BUFF_CONFIRM_S = 15       -- s a flask / elixir aura may take to show (re-read on every update)
M.POTION_CONFIRM_S = 2      -- s for the potion cooldown / a bag-count drop
M.FAIL_BACKOFF = 30         -- s before an item that did not go out is tried again
M.FAIL_MAX = 3              -- failures in a row before BAN_S
M.BAN_S = 600               -- s an item that failed FAIL_MAX times, or left the bags without its aura, is not used
M.CRITICAL_SHARE = 0.6      -- health at or below this share of the potion line is critical: the biggest heal

-- ----------------------------------------------------------------------------
-- HOST (replaced by tests)
-- ----------------------------------------------------------------------------
local function pc(fn, ...) local ok, r = pcall(fn, ...) if ok then return r end return nil end
local function meth(u, name, ...)
    if not u then return nil end
    local f = pc(function() return u[name] end)
    if type(f) ~= "function" then return nil end
    return pc(f, u, ...)
end

local H = {}
M.host = H
function H.now()
    local ok, izi = pcall(require, "common/izi_sdk")
    local t = ok and type(izi) == "table" and type(izi.now) == "function" and pc(izi.now) or nil
    return type(t) == "number" and t or 0
end
--- set of active buff ids on the player, or nil when the list cannot be read (every upkeep use then waits)
function H.buff_ids(player)
    local rows = meth(player, "get_buffs")
    if type(rows) ~= "table" then return nil end
    local set = {}
    for _, b in pairs(rows) do
        local id = type(b) == "table" and tonumber(pc(function() return b.buff_id end)) or nil
        if id then set[id] = true end
    end
    return set
end
function H.count(id)
    local ok, bags = pcall(require, "bags")
    if not ok or type(bags) ~= "table" then return 0 end
    if type(bags.invalidate) == "function" then pc(bags.invalidate) end
    return tonumber(pc(bags.count, id)) or 0
end
function H.item_cd(player, id) return tonumber(meth(player, "get_item_cooldown", id)) end
function H.use(id, opts)
    local ok, sc = pcall(require, "spellcheck")
    return ok and type(sc) == "table" and pc(sc.use_item, id, opts) == true
end
function H.level(player) return tonumber(meth(player, "get_level")) or 0 end
function H.in_combat(player) return meth(player, "is_in_combat") == true end
function H.moving(player) return meth(player, "is_moving") == true end
function H.dead(player) return meth(player, "is_dead_or_ghost") == true or meth(player, "is_dead") == true end
function H.busy(player) return meth(player, "is_casting_spell") == true or meth(player, "is_channelling_spell") == true end
function H.health(player) return tonumber(meth(player, "get_health")) or 0, tonumber(meth(player, "get_max_health")) or 0 end
function H.mana(player)
    local ok, pw = pcall(require, "power")
    if not ok or type(pw) ~= "table" then return 0, 0, false end
    return tonumber(pc(pw.mana_current, player)) or 0, tonumber(pc(pw.mana_max, player)) or 0, pc(pw.has_mana, player) == true
end
function H.merchant_open()
    return (tonumber(pc(function() return core.game_ui.get_vendor_item_count() end)) or 0) > 0
        or pc(function() return core.inventory.can_merchant_repair() end) == true
end
function H.resting(player)
    local r = package.loaded["resting"]
    return type(r) == "table" and ((type(r.is_resting) == "function" and pc(r.is_resting) == true)
        or (type(r.is_consuming) == "function" and pc(r.is_consuming, player) == true))
end
local function gui() local g = package.loaded["gui"] return type(g) == "table" and g or nil end
--- a checkbox: its saved state, the default while the GUI is not loaded
function H.opt(id, default)
    local g = gui()
    if g and type(g.is_on) == "function" then
        local v = pc(g.is_on, id)
        if type(v) == "boolean" then return v end
    end
    return default
end
function H.slider(key, default)
    local g = gui()
    local v = g and type(g.slider) == "function" and pc(g.slider, key, default) or nil
    return tonumber(v) or default
end
function H.forecast(player)
    local ok, ad = pcall(require, "adapt")
    if not ok or type(ad) ~= "table" or type(ad.health_in) ~= "function" then return nil end
    local h = package.loaded["healing"]
    return tonumber(pc(ad.health_in, player, type(h) == "table" and h.HEAL_FORECAST_S or 1.5))
end
function H.trail(fmt, ...)
    local args = { ... }
    pc(function() require("errorlog").trail("consume", fmt, unpack(args)) end)
end

-- ----------------------------------------------------------------------------
-- STATE
-- ----------------------------------------------------------------------------
local S = { pending = nil, eat = nil, back = {}, fails = {} }
M.state = S

function M.reset()
    S.pending, S.eat = nil, nil
    S.back, S.fails = {}, {}
end

local function backed_off(id, now) local u = S.back[id] return type(u) == "number" and now < u end

local function fail(id, now, why)
    local n = (S.fails[id] or 0) + 1
    S.fails[id] = n
    local secs = n >= M.FAIL_MAX and M.BAN_S or M.FAIL_BACKOFF
    S.back[id] = now + secs
    H.trail("item %d: %s - not used for %d s (failure %d)", id, why, secs, n)
end

local function ban(id, now, why)
    S.back[id] = now + M.BAN_S
    S.fails[id] = M.FAIL_MAX
    H.trail("item %d: %s - not used for %d s", id, why, M.BAN_S)
end

local function ok_item(id)
    S.fails[id] = nil
end

local function any(set, ids)
    for _, a in ipairs(ids) do if set[a] then return true end end
    return false
end

local function release_eat(why)
    if S.eat then
        H.trail("meal hold released after %.1f s: %s", H.now() - S.eat.t, why)
        S.eat = nil
    end
    if S.pending and S.pending.kind == "food" then S.pending = nil end
end

--- a use goes out with its pending record written first
local function dispatch(kind, item, player, now, extra)
    local c0 = H.count(item.id)
    S.pending = { kind = kind, id = item.id, aura = item.aura, t = now, count0 = c0, name = item.name }
    if extra then for k, v in pairs(extra) do S.pending[k] = v end end
    local sent = H.use(item.id, { skip_moving = kind == "potion" })
    if not sent then
        S.pending = nil
        fail(item.id, now, "the use was refused")
        return false
    end
    H.trail("%s: used %s (%d in the bags)", kind, item.name or tostring(item.id), c0)
    return true
end

-- ----------------------------------------------------------------------------
-- PENDING: confirm or give up (read again on every update)
-- ----------------------------------------------------------------------------
local function resolve(player, now, auras)
    local p = S.pending
    if not p then return end
    local age = now - p.t
    if age < 0 then p.t = now age = 0 end
    if p.kind == "potion" then
        local cd = H.item_cd(player, p.id)
        if (cd and cd > 0) or H.count(p.id) < p.count0 then
            ok_item(p.id)
            S.pending = nil
        elseif age > M.POTION_CONFIRM_S then
            S.pending = nil
            fail(p.id, now, "no cooldown and no bag change after the potion use")
        end
        return
    end
    if p.kind == "food" then
        local eating = auras and any(auras, M.EATING_AURAS)
        if eating or H.count(p.id) < p.count0 then
            ok_item(p.id)
            S.pending = nil
            S.eat = { t = now, id = p.id, name = p.name }
            H.trail("eating %s - holding %d s", p.name or tostring(p.id), M.EAT_HOLD_S)
        elseif age > M.FOOD_CONFIRM_S then
            S.pending = nil
            fail(p.id, now, "eating did not start")
        end
        return
    end
    -- flask / elixir: its own aura
    if auras and auras[p.aura] then
        ok_item(p.id)
        S.pending = nil
        H.trail("%s: %s is up", p.kind, p.name or tostring(p.id))
    elseif age > M.BUFF_CONFIRM_S then
        S.pending = nil
        if H.count(p.id) < p.count0 then
            ban(p.id, now, "left the bags without its aura")
        else
            fail(p.id, now, "no aura and no bag change")
        end
    end
end

-- ----------------------------------------------------------------------------
-- POTIONS
-- ----------------------------------------------------------------------------
local function heal_of(p, maxhp)
    if p.hp_pct then return p.hp_pct * maxhp end
    return p.hp or 0
end

--- the potions in the bags that the player can use now: level, back-off, count
local function potion_stock(player, now, level)
    local out = {}
    for _, p in ipairs(M.POTIONS) do
        if level >= p.lvl and not backed_off(p.id, now) and H.count(p.id) > 0 then out[#out + 1] = p end
    end
    return out
end

--- pick the potion for health hp / maxhp and mana mp / maxmp (thresholds in percent); nil = none fits
function M.choose(stock, hp, maxhp, mp, maxmp, has_mana, hp_cut, mp_cut, fc)
    if maxhp <= 0 then return nil end
    local hp_pct = hp * 100 / maxhp
    local hp_low = hp_pct <= hp_cut or (type(fc) == "number" and fc <= hp_cut)
    local mp_low = has_mana and maxmp > 0 and (mp * 100 / maxmp) <= mp_cut
    local critical = hp_pct <= hp_cut * M.CRITICAL_SHARE
    local need_hp = hp_cut * maxhp / 100 - hp           -- health that lifts me back to the potion line
    if hp_low then
        local heals, rejuv = {}, nil
        for _, p in ipairs(stock) do
            if heal_of(p, maxhp) > 0 then heals[#heals + 1] = p end
            if p.mp then rejuv = p end
        end
        if #heals == 0 then return nil end
        -- both low: the rejuvenation when its heal meets the need (and, when critical, no bigger heal is carried)
        if rejuv and mp_low and heal_of(rejuv, maxhp) >= need_hp then
            local bigger = false
            for _, p in ipairs(heals) do if heal_of(p, maxhp) > heal_of(rejuv, maxhp) then bigger = true end end
            if not (critical and bigger) then return rejuv, "health and mana" end
        end
        table.sort(heals, function(a, b) return heal_of(a, maxhp) > heal_of(b, maxhp) end)
        if critical then return heals[1], "critical health" end
        -- not critical: the smallest pure heal that reaches the line, else the biggest pure heal; the rejuvenation (its
        -- mana wasted while mana is fine) only when no pure heal is carried
        local pick, biggest = nil, nil
        for _, p in ipairs(heals) do
            if not p.mp or mp_low then
                if heal_of(p, maxhp) >= need_hp then pick = p end
                biggest = biggest or p
            end
        end
        return pick or biggest or heals[1], "low health"
    end
    if mp_low then
        local deficit = maxmp - mp
        local best_cover, strongest = nil, nil
        for _, p in ipairs(stock) do
            if p.mp and not p.hp then
                if p.mp >= deficit and (not best_cover or p.mp < best_cover.mp) then best_cover = p end
                if not strongest or p.mp > strongest.mp then strongest = p end
            end
        end
        local pick = best_cover or strongest
        if not pick then
            for _, p in ipairs(stock) do if p.mp then pick = p end end    -- only the rejuvenation is left
        end
        return pick, pick and "low mana" or nil
    end
    return nil
end

--- the combat potion decision: "used" | "wait" | nil (see the top of the file)
function M.potion(player, fc)
    if not player or H.dead(player) or not H.in_combat(player) then return nil end
    if H.opt("potions", true) ~= true or H.merchant_open() or H.busy(player) then return "wait" end
    local now = H.now()
    if S.pending then
        resolve(player, now, H.buff_ids(player))
        if S.pending then return "wait" end
    end
    local hp, maxhp = H.health(player)
    local mp, maxmp, has_mana = H.mana(player)
    local stock = potion_stock(player, now, H.level(player))
    if #stock == 0 then return nil end
    local pick, why = M.choose(stock, hp, maxhp, mp, maxmp, has_mana, H.slider("hp_pot", 35), H.slider("mp_pot", 20),
        fc ~= nil and fc or H.forecast(player))
    if not pick then return nil end
    -- the shared two-minute potion cooldown, read live (manual use and reloads included)
    local cd = H.item_cd(player, pick.id)
    if cd and cd > 0 then return "wait" end
    if dispatch("potion", pick, player, now, { why = why }) then return "used" end
    return "wait"
end

-- ----------------------------------------------------------------------------
-- HOLD (early in the update) and UPKEEP (before the rest)
-- ----------------------------------------------------------------------------
function M.hold(player)
    if not player then return false end
    local now = H.now()
    if H.dead(player) then release_eat("death") S.pending = nil return false end
    if H.in_combat(player) then
        release_eat("combat")
        pc(M.potion, player)
        return false
    end
    local auras = S.pending and H.buff_ids(player) or nil
    resolve(player, now, auras)
    if S.pending and S.pending.kind == "food" then
        if H.moving(player) then release_eat("movement") return false end
        return true                                            -- waiting for the meal to start
    end
    local e = S.eat
    if not e then return false end
    if H.moving(player) then release_eat("movement") return false end
    if now - e.t < M.EAT_HOLD_S then return true end           -- 15 uninterrupted seconds, even with Well Fed up early
    S.eat = nil
    local set = H.buff_ids(player)
    if set and not set[M.WELL_FED] then ban(e.id, now, "eaten 15 s without Well Fed") end
    H.trail("meal done after %d s (Well Fed %s)", M.EAT_HOLD_S, set == nil and "unread" or tostring(set[M.WELL_FED] == true))
    return false
end

local function opt_id(kind, key) return "mfz_cons_" .. kind .. "_" .. key end

local function food_pick(now, level)
    for _, f in ipairs(M.FOOD) do
        if level >= f.lvl and not backed_off(f.id, now) and H.count(f.id) > 0 then return f end
    end
    return nil
end

local function flask_pick(now, level)
    for _, f in ipairs(M.FLASKS) do
        if H.opt(opt_id("flask", f.key), f.on) == true and level >= f.lvl and not backed_off(f.id, now)
            and H.count(f.id) > 0 then
            return f
        end
    end
    return nil
end

local function elixir_pick(now, level, auras)
    local crit_up = false
    for _, e in ipairs(M.ELIXIRS) do if e.group == "crit" and auras[e.aura] then crit_up = true end end
    for _, e in ipairs(M.ELIXIRS) do
        if not auras[e.aura] and not (e.group == "crit" and crit_up) and H.opt(opt_id("elixir", e.key), e.on) == true
            and level >= e.lvl and not backed_off(e.id, now) and H.count(e.id) > 0 then
            return e
        end
    end
    return nil
end

--- out-of-combat upkeep: at most one use; true when it used something (the update ends there)
function M.tick(player)
    if not player then return false end
    local now = H.now()
    if S.pending or S.eat then return S.pending ~= nil and S.pending.kind == "food" end
    if H.dead(player) or H.in_combat(player) or H.moving(player) or H.busy(player) then return false end
    if H.merchant_open() or H.resting(player) then return false end
    local auras = H.buff_ids(player)
    if not auras then return false end                      -- an unreadable aura list never refreshes anything
    local level = H.level(player)
    if H.opt("mfz_cons_food", true) == true and not auras[M.WELL_FED] then
        local f = food_pick(now, level)
        if f and dispatch("food", f, player, now) then return true end
    end
    if H.opt("mfz_cons_flasks", true) == true then
        local up = false
        for _, f in ipairs(M.FLASKS) do if auras[f.aura] then up = true end end
        if not up then
            local f = flask_pick(now, level)
            if f and dispatch("flask", f, player, now) then return true end
        end
    end
    if H.opt("mfz_cons_elixirs", true) == true then
        local e = elixir_pick(now, level, auras)
        if e and dispatch("elixir", e, player, now) then return true end
    end
    return false
end

M.opt_id = opt_id
return M
