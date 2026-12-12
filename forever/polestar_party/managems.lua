-- ============================================================================
-- Master Farmer - Polestar Questing
-- managems.lua - Mage mana gems: conjure between pulls, use in combat
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 1.8.2 (user, hard-coded). Every call checked in Core_Api
-- Generated_Lua_API_Database (lua/izi/izi_spell.lua, izi_item.lua,
-- izi_game_object_extensions.lua, izi_sdk.lua, core.lua, enums.lua):
--   izi.get_player, izi.spell(id), izi.item(id), spell:is_learned,
--   spell:is_castable (conjures are SENT through spellcheck.cast_safe),
--   item:in_inventory, item:count, item:cooldown_up,
--   item:use_self_safe(message, opts), player:get_class, is_dead_or_ghost,
--   is_in_combat, is_casting, is_channeling, mana_pct (1-100),
--   enums.class_id.MAGE. Eating/drinking uses the existing resting module.
--
-- GATE  a Mage, alive. 1.8.3 (user: "remove gate for gem logic"): no
--       game-version gate - it runs on every client.
-- ITEMS Mana Ruby item 8008 / spell 10054, Mana Citrine item 8007 / spell
--       10053 (3864 is the crafting reagent Citrine - never this).
-- CONJURE  alive, out of combat, not eating/drinking, not casting or
--       channelling. Maintain Citrine first when learned and absent;
--       then maintain Ruby when learned and absent.
--       The walk is held for the cast: movement/nav N.pause("conjure") (on
--       AXIOM a stop, the destination kept) before cast_safe (a "moving" /
--       "casting" / "cooldown" refusal is sent again for HOLD_MAX s),
--       N.resume("conjure") when the cast ends, fails, or combat starts. A walking player is held first
--       (pause) and the cast goes out once standing (is_castable checks
--       movement); no movement keys, no simple_movement.
-- USE   in combat, alive, not casting or channelling. Citrine is preferred
--       at <= 50%; Ruby remains a fallback at <= 35%. Requires the gem in
--       bags and its cooldown ready -> use_self_safe. Never out of combat;
--       no core.input use for the same item.
-- One action per update: tick() returns true when it acted (main.lua then
-- ends the tick - the quest step does not advance on it).
--
-- Polestar Questing 0.1.72 / Polestar Party 0.2.50 (user 2026-12-11) replace
-- the ITEMS / CONJURE / USE rules above:
-- ITEMS    all four ranks, best first (M.GEMS): Mana Ruby 8008 / 10054,
--          Mana Citrine 8007 / 10053, Mana Jade 5513 / 3552, Mana Agate
--          5514 / 759.
-- CONJURE  "check for best known Conjure mana gem spell ... if no mana gem is
--          in inventory then Cast best mana gem spell": the best LEARNED
--          rank is cast only when NO mana gem of any rank is in the bags
--          (same out-of-combat / not eating / walk-hold rules as before).
-- USE      "in combat and Enemy target health is >= 50% and player mana is
--          =< 40% then use mana gem": my target exists, is alive, is an
--          enemy (player:can_attack) at USE_TARGET_HP % health or more
--          (get_health_percentage, 1-100; else health / max health), my
--          mana_pct <= USE_MANA -> the best gem in the bags whose cooldown is
--          up, use_self_safe.
--
-- Polestar Questing 0.1.80 / Polestar Party 0.2.60 (user 2026-12-11: "Fix player class Mage mana gem logic, Ensure the
-- mage uses the conjured mana gems when mana drops below 40%", Mana Agate 5514) replace the USE rule above:
-- USE      mana_pct <= USE_MANA (40) -> the best gem in the bags whose cooldown is up, in OR out of combat (not while eating
--          / drinking, casting or channelling). No target condition any more: the logs of 2026-12-11 (3tjHoGzeObY 19:07,
--          2JBa1IJo7QZ 19:15) show Mages fighting at 20-36% mana with a Mana Agate in the bags and managems run every update
--          without a use - the target was under 50% health, or use_self_safe refused silently while the Mage moved or the
--          global cooldown ran. A mana gem is used off the global cooldown and on the move, so use_self_safe is asked with
--          USE_OPTS { skip_moving, skip_gcd } (item_use_opts, izi_sdk.lua:644). A refusal is logged (once per DIAG_GAP s)
--          with what was seen: in the bags, cooldown_up, cooldown_remains.
-- ============================================================================

local M = {}

M.RUBY_ITEM, M.RUBY_SPELL = 8008, 10054
M.CITRINE_ITEM, M.CITRINE_SPELL = 8007, 10053
M.JADE_ITEM, M.JADE_SPELL = 5513, 3552
M.AGATE_ITEM, M.AGATE_SPELL = 5514, 759
-- best first (user table 2026-12-11: Ruby 1000-1200, Citrine 775-925, Jade 550-650, Agate 375-425 mana)
M.GEMS = {
    { key = "ruby", name = "Mana Ruby", item = M.RUBY_ITEM, spell = M.RUBY_SPELL },
    { key = "citrine", name = "Mana Citrine", item = M.CITRINE_ITEM, spell = M.CITRINE_SPELL },
    { key = "jade", name = "Mana Jade", item = M.JADE_ITEM, spell = M.JADE_SPELL },
    { key = "agate", name = "Mana Agate", item = M.AGATE_ITEM, spell = M.AGATE_SPELL },
}
M.USE_GAP = 3.0           -- s: no second gem use after one (0.1.73: the bags lag a use - "The item was not found.")
M.BAG_SETTLE = 3.0        -- s: no conjure decision right after a conjure (0.1.73: "You have too many of that item already")
M.USE_MANA = 40           -- %: a gem is used at this mana or less (0.1.80: in or out of combat, no target condition)
-- 0.1.80: a mana gem is off the global cooldown and usable on the move (item_use_opts, izi_sdk.lua:644)
M.USE_OPTS = { skip_moving = true, skip_gcd = true }
M.HOLD_MAX = 3.0          -- s: a pause waiting for the player to stand still
M.CAST_MAX = 6.0          -- s: a conjure cast (3 s) and its start
M.RETRY_GAP = 10.0        -- s: after a refused conjure, before the next try
M.REASON = "conjure"
-- refusals of spellcheck.cast_safe that pass by themselves
local PASSING = { ["core: moving"] = true, ["core: casting"] = true, ["core: cooldown"] = true }

local izi_mod, enums_mod = nil, nil
local obj = nil           -- the izi spell / item objects of every rank, created once
local st = { paused = false, phase = nil, t = 0, cast_seen = false, block_until = -1e9 }

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

local function izi()
    if izi_mod == nil then
        local ok, m = pcall(require, "common/izi_sdk")
        izi_mod = (ok and type(m) == "table") and m or false
    end
    return izi_mod or nil
end

local function objects()
    if obj == nil then
        local z = izi()
        if not z then return nil end
        obj = {}
        for _, g in ipairs(M.GEMS) do
            obj[g.key .. "_spell"] = z.spell(g.spell)
            obj[g.key .. "_item"] = z.item(g.item)
        end
    end
    return obj
end

local function mage(player)
    if enums_mod == nil then
        local ok, m = pcall(require, "common/enums")
        enums_mod = (ok and type(m) == "table") and m or false
    end
    local want = enums_mod and enums_mod.class_id and enums_mod.class_id.MAGE or 8
    return safe(function() return player:get_class() end) == want
end

-- 1.8.4 (user: "gems not casting"; log 18:50, v1.8.3: the block ran every
-- tick and never conjured, no trail at all): izi's spell:is_learned answered
-- no - conjure.lua (which conjures food / water fine on this client) reads
-- learned through core.spell_book.has_spell / is_spell_known because one of
-- them answers wrong here. Each check now also asks the core call conjure.lua
-- uses. 1.2.165: the cast itself goes out through spellcheck.cast_safe only
-- (core API, the path conjure.lua casts with) - izi's cast_safe queued it and
-- traced two line-of-sight rays. Why nothing was conjured is logged every
-- DIAG_GAP s.
local function in_bags(item, id)
    if item ~= nil and safe(function() return item:in_inventory() end) == true
        and (safe(function() return item:count() end) or 0) > 0 then
        return true
    end
    local okb, bags = pcall(require, "bags")
    return okb and type(bags) == "table" and type(bags.count) == "function" and (safe(function() return bags.count(id) end) or 0) > 0
end

-- duplicate (audit D1): spell known -> spellbook.id_in_book is the copy to keep
local function learned(spell, id)
    if safe(function() return spell:is_learned() end) == true then return true end
    return safe(function() return core.spell_book.has_spell(id) end) == true
        or safe(function() return core.spell_book.is_spell_known(id) end) == true
        or safe(function() return core.spell_book.is_spell_learned(id) end) == true
end

local function castable(spell, id, player)
    if safe(function() return spell:is_castable() end) == true then return true end
    if safe(function() return player:is_moving() end) == true then return false end
    local ok_s, sc = pcall(require, "spellcheck")
    return ok_s and type(sc) == "table" and type(sc.core_castable) == "function"
        and safe(function() return sc.core_castable(id, nil) end) == true
end

M.DIAG_GAP = 30
local diag_t = -1e9
local function diag(now, fmt, ...)
    if now - diag_t < M.DIAG_GAP then return end
    diag_t = now
    trail("mana gem: " .. fmt, ...)
end

local function busy_casting(player)
    return safe(function() return player:is_casting() end) == true
        or safe(function() return player:is_channeling() end) == true
end

local function nav()
    local ok, n = pcall(require, "movement/nav")
    return (ok and type(n) == "table") and n or nil
end

local function release(why)
    local paused = st.paused
    st.paused, st.phase, st.refused_t, st.cast_seen = false, nil, nil, false
    if not paused then return end
    local N = nav()
    if N then pcall(N.resume, M.REASON) end
    st.paused, st.phase = false, nil
    trail("mana gem: walk resumed (%s)", tostring(why))
end

local function hold(now)
    if st.paused then return end
    local N = nav()
    if N and type(N.busy) == "function" and N.busy() then
        pcall(N.pause, M.REASON)
        st.paused = true
    end
    -- Polestar Party 0.2.51 / Questing 0.1.73 (logs 2026-12-11: six conjures given up "moving true"): the party follow walk is
    -- not a nav walk - Polestar Party stops its own one (party.stop_follow; absent in Polestar Questing)
    local okp, party = pcall(require, "party")
    if okp and type(party) == "table" and type(party.stop_follow) == "function" then
        local oks, stopped = pcall(party.stop_follow)
        if oks and stopped == true then trail("mana gem: party follow walk stopped for the conjure") end
    end
    st.t = now
end

--- The best learned conjure rank (an M.GEMS row), or nil.
function M.best_known(o)
    for _, g in ipairs(M.GEMS) do
        if learned(o[g.key .. "_spell"], g.spell) then return g end
    end
    return nil
end

--- A mana gem of any rank in the bags?
function M.any_in_bags(o)
    for _, g in ipairs(M.GEMS) do
        if in_bags(o[g.key .. "_item"], g.item) then return true end
    end
    return false
end

--- My target's health % (1-100) when it is a live enemy, else nil.
function M.enemy_target_hp(player)
    local t = safe(function() return player:get_target() end)
    if t == nil or safe(function() return t:is_valid() end) ~= true then return nil end
    if safe(function() return t:is_dead() end) == true then return nil end
    if safe(function() return player:can_attack(t) end) ~= true then return nil end
    local hp = tonumber(safe(function() return t:get_health_percentage() end))
    if not hp then
        local h, mx = tonumber(safe(function() return t:get_health() end)), tonumber(safe(function() return t:get_max_health() end))
        if h and mx and mx > 0 then hp = h / mx * 100 end
    end
    return hp
end

--- USE: my mana at USE_MANA % or less -> the best gem in the bags whose cooldown is up (use_self_safe with USE_OPTS).
--- true: used; false: mana low but nothing could be used now (the caller goes on); nil: mana is not low (or unreadable).
function M.use(player, o, now)
    local mana = tonumber(safe(function() return player:mana_pct() end))
    if not mana or mana > M.USE_MANA then return nil end
    if busy_casting(player) then return false end
    if now < (st.use_block_until or -1e9) then return false end
    local seen = {}
    for _, g in ipairs(M.GEMS) do
        local item = o[g.key .. "_item"]
        if in_bags(item, g.item) then
            local up = safe(function() return item:cooldown_up() end)
            if up == true then
                if safe(function() return item:use_self_safe(g.name, M.USE_OPTS) end) == true then
                    st.use_block_until = now + M.USE_GAP
                    trail("mana gem: %s used at %.0f%% mana", g.name, mana)
                    return true
                end
                seen[#seen + 1] = g.name .. " refused by use_self_safe"
            else
                seen[#seen + 1] = string.format("%s cooldown %s (%.0f s left)", g.name, tostring(up),
                    tonumber(safe(function() return item:cooldown_remains() end)) or -1)
            end
        end
    end
    if #seen > 0 then diag(now, "%.0f%% mana, no gem used: %s", mana, table.concat(seen, "; ")) end
    return false
end

--- One update. True when it acted (conjured, used a gem, or holds the walk for a conjure).
function M.tick(player)
    local z = izi()
    if not z then return false end
    player = player or safe(function() return z.get_player() end)
    if not player or not mage(player) then release("not a mage") return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then release("dead") return false end
    local o = objects()
    if not o then return false end
    local now = safe(function() return z.now() end) or safe(function() return core.time() end) or 0
    local fighting = safe(function() return player:is_in_combat() end) == true

    if not fighting then
        local ok, rest = pcall(require,"resting")
        if ok and type(rest)=="table" and (safe(function() return rest.is_resting() end)==true
            or safe(function() return rest.is_consuming(player) end)==true) then
            release("eating or drinking")
            return false
        end
    end

    -- a conjure under way: hold until the cast ends, fails, or combat starts
    if st.phase then
        if fighting then release("combat") st.block_until = now + 1
        elseif st.phase == "cast" then
            if busy_casting(player) then st.cast_seen = true return true end
            if st.cast_seen or now - st.t > M.CAST_MAX then
                release(st.cast_seen and "cast ended" or "cast never started")
                st.block_until = now + M.BAG_SETTLE     -- 0.1.73: the bags show the new gem a moment later
                return false
            end
            return true
        end
    end

    -- USE (0.1.80: in or out of combat): my mana at USE_MANA % or less -> the best gem in the bags whose cooldown is up
    -- (a use ends the update; otherwise in combat nothing else is done here, out of combat the conjure below may run)
    if M.use(player, o, now) == true then return true end
    if fighting then return false end

    -- CONJURE (out of combat, not eating/drinking or casting)
    if now < st.block_until then return false end
    if busy_casting(player) then return false end
    local spell, sid, name = nil, nil, nil
    local best, have = M.best_known(o), M.any_in_bags(o)
    if best and not have then
        spell, sid, name = o[best.key .. "_spell"], best.spell, "Conjure " .. best.name
    end
    if not spell then
        st.block_until = now + 5             -- audit P5: no book / bag scan every tick
        release("no gem to conjure")
        -- 0.1.68 (B5, logs 2026-12-10: 559 lines, the same answer every 30 s): said once per answer - a new rank learned
        -- or a gem used up changes the key and says it again
        local key = tostring(best and best.key) .. tostring(have)
        if st.none_said ~= key then
            st.none_said = key
            diag_t = -1e9
            diag(now, "nothing to conjure - best learned gem spell %s, a mana gem in the bags %s",
                best and ("Conjure " .. best.name) or "none", tostring(have))
        end
        return false
    end
    if not castable(spell, sid, player) then
        -- moving (is_castable checks it): the walk is held, the cast goes out once standing
        local moving = safe(function() return player:is_moving() end) == true
        if moving and not st.phase then
            hold(now)
            st.phase = "stop"
            return true
        end
        if st.phase == "stop" and moving and now - st.t <= M.HOLD_MAX then return true end
        release("not castable")
        diag(now, "%s not castable now (mana %s%%, moving %s)", name,
            tostring(safe(function() return math.floor(player:mana_pct()) end)), tostring(safe(function() return player:is_moving() end)))
        st.block_until = now + M.RETRY_GAP
        return false
    end
    hold(now)
    -- audit R4: one send per tick
    local ok, why
    local ok_s, sc = pcall(require, "spellcheck")
    if ok_s and type(sc) == "table" and type(sc.cast_safe) == "function" then
        local okc, sent, meta = pcall(sc.cast_safe, spell, nil, name)
        ok = okc and sent == true
        why = okc and type(meta) == "table" and meta.reason or (not okc and sent) or nil
    end
    if ok then
        st.phase, st.t, st.cast_seen, st.refused_t = "cast", now, false, nil
        trail("mana gem: %s", name)
    elseif PASSING[why] and now - (st.refused_t or now) <= M.HOLD_MAX then
        -- the walk has only just stopped / the global cooldown: still held, sent again
        st.refused_t = st.refused_t or now
        st.block_until = now + 0.2
        st.phase = "retry"
    else
        trail("mana gem: %s refused (%s)", name, tostring(why or "no reason given"))
        release("cast refused")
        st.block_until = now + M.RETRY_GAP
    end
    return true
end

--- Stop / reload: give the walk back.
function M.reset()
    release("reset")
    st.block_until = -1e9
    st.use_block_until = -1e9
end

M._st = st
M._reset_objects = function() obj, izi_mod, enums_mod = nil, nil, nil end
return M
