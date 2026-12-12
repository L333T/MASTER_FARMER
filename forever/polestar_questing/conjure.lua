-- ============================================================================
-- Master Farmer - Polestar Questing
-- Conjured food and water, for mages
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- A mage never has to buy food or water, and until now the bot made it do
-- exactly that: supplies.lua walked it to a vendor to spend copper on
-- Refreshing Spring Water while Conjure Water sat unused on the bar. Worse,
-- on a route with no vendor in its README the mage simply ran out and then
-- sat in the rest state with nothing to drink.
--
-- WHEN IT RUNS
--   Out of combat, after total usable food or water drops below five; it
--   continues until the matching Vendor-tab target is reached. Never while
--   the player is actually eating or drinking. That last one is
--   not a nicety: conjuring is a cast, and a cast cancels the sit, so a
--   conjure fired mid-drink would throw away the mana it just started to
--   regain and then loop.
--
-- WHICH RANK
--   The highest the character actually knows. The rank tables in
--   data/consumables run highest first, so this walks them in order and casts
--   the first one the spellbook confirms - no level table to keep in step
--   with the game, and a mage that has not trained the newest rank still
--   conjures the one it has.
--
-- WHY IT SITS AHEAD OF RESTING
--   main.lua calls this before healing.tick. A mage with no water needs to
--   conjure BEFORE the rest logic looks in the bags, or the rest finds
--   nothing, reports empty bags, and the bot stands there at low mana.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")
local spellcheck = require("spellcheck")   -- 2.246.0: spell_helper gate on every cast

---@type enums
local enums = require("common/enums")

local consumables = require("data/consumables")
local auras = require("auras")
local state = require("state")
local bags = require("bags")
local LOW_STOCK = 5
local DEFAULT_TARGET = 20

local conjure = {}

-- A low-stock trigger stays active until its configured total is reached,
-- including when the first conjured stack has already lifted stock above 5.
local refill_water = false
local refill_food = false

local CAST_GAP = 2.5         -- seconds between conjure attempts
local FAIL_GAP = 15.0        -- back-off after one that did not land
local FAIL_MAX_GAP = 300.0   -- the longest back-off after several in a row
local SETTLE_MAX = 4.0       -- s waited to stand still before giving up

local last_cast = -1e9
local started_wait = nil       -- 2.240.0: time a conjure was sent, until it is seen casting
local START_WAIT = 1.0
local fail_until = 0
-- 1.2.201: a conjure that keeps failing backs off further each time, so it does
-- not stop the walk every FAIL_GAP s (log 2026-11-30 23:03: eleven stops)
local failures = 0
local settle_from = nil        -- when the stop for a conjure began

-- NOT EVERY FRAME (2.114.0). Counting water and food means one item lookup
-- per id - conjured AND bought, a few hundred - and since 2.103.0 that ran on
-- every frame: u:conjure cost 1.2-1.3 ms/frame in the 02:03 log, more than the
-- whole rest of the bot, and frame rate fell from ~245 to ~160. When a check
-- finds nothing to do (bags stocked, nothing trained) the next one waits
-- IDLE_RECHECK seconds. A stop-to-conjure or a cast in progress still runs
-- every frame, and a combat / rest / attacker interruption is not delayed.
local IDLE_RECHECK = 2.0
local idle_until = 0

local function target_amount(kind)
    local gui = package.loaded["gui"]
    if type(gui) ~= "table" or type(gui.slider) ~= "function" then
        return DEFAULT_TARGET
    end
    local value = gui.slider("conjure_" .. kind, DEFAULT_TARGET)
    if type(value) ~= "number" then value = DEFAULT_TARGET end
    value = math.floor(value)
    if value < LOW_STOCK then return LOW_STOCK end
    if value > 60 then return 60 end
    return value
end

local function safe(fn)
    local ok, res = pcall(fn)
    if ok then
        return res
    end
    return nil
end

--- Is this character a mage? Everything here is a no-op otherwise.
function conjure.is_mage(player)
    if not player then
        return false
    end
    local want = (enums and enums.class_id and enums.class_id.MAGE) or 8
    local got = safe(function() return player:get_class() end)
    return got == want
end

--- The highest rank of `spell_ids` the character actually knows.
--- The tables are ordered highest first, so the first one in the spellbook
--- is the best. has_spell and is_spell_known are both accepted: a learned
--- rank is in the book either way.
-- duplicate (audit D1): spell known -> spellbook.id_in_book is the copy to keep
local function best_known(spell_ids)
    if type(spell_ids) ~= "table" then
        return nil
    end
    for i = 1, #spell_ids do
        local id = spell_ids[i]
        local known = safe(function() return core.spell_book.has_spell(id) end) == true
            or safe(function() return core.spell_book.is_spell_known(id) end) == true
        if known then
            return id
        end
    end
    return nil
end

--- Is the player mid meal? Casting now would cancel it.
local function consuming(player)
    if auras.aura_up(player, consumables.FOOD_AURA_IDS) then
        return true
    end
    return auras.aura_up(player, consumables.DRINK_AURA_IDS)
end

local function cast(spell_id, label)
    local spell = safe(function() return izi.spell(spell_id) end)
    if not spell then
        return false
    end
    local ok = safe(function() return spellcheck.cast_safe(spell, nil, label) end)
    if ok ~= true then
        ok = safe(function() return spellcheck.cast(spell, nil, label) end)
    end
    return ok == true
end

-- ----------------------------------------------------------------------------
-- TICK
-- ----------------------------------------------------------------------------
--- Top up food and water with conjured supplies. Returns true when it cast something, so
--- the caller holds the rest of its tick.
-- PAUSE TO CONJURE (2.103.0) ------------------------------------------------
-- Conjuring is a 3 s cast and was fired while the bot walked (quest travel,
-- grind routes): the cast failed, the 15 s back-off started, and the mage went
-- on with empty bags. Now, when a mage needs water or food and nothing else is
-- going on - not in combat, nobody attacking, not resting / eating /
-- drinking, not mounted - movement is stopped first, a cast lock holds the
-- walker for the cast, and the tick is held until the conjure is done. Then
-- movement resumes on its own. A kind enters refill mode below LOW_STOCK
-- and stays there until its total usable inventory reaches the Vendor slider.
local CAST_HOLD = 5.0        -- seconds the cascade is held for a conjure in progress
local movement_mod = nil

local function get_movement()
    if movement_mod == nil then
        local ok, m = pcall(require, "movement")
        movement_mod = (ok and type(m) == "table") and m or false
    end
    return movement_mod or nil
end

--- Combat, an attacker, mounted, resting or mid-meal: not now.
local function busy_elsewhere(player)
    if safe(function() return player:is_in_combat() end) == true then return true end
    if safe(function() return player:is_mounted() end) == true then return true end
    local ok_t, targeting = pcall(require, "targeting")
    if ok_t and type(targeting) == "table" and type(targeting.attackers) == "function"
        and targeting.attackers(player) > 0 then
        return true
    end
    local ok_h, healing = pcall(require, "healing")
    if ok_h and type(healing) == "table" and type(healing.is_resting) == "function" and healing.is_resting() then
        return true
    end
    -- Mid meal. Conjuring would cancel the sit and waste the rest.
    return consuming(player)
end

--- 15 s, then 60, 240, 300.
local function back_off(now)
    failures = failures + 1
    fail_until = now + math.min(FAIL_MAX_GAP, FAIL_GAP * 4 ^ (failures - 1))
end

function conjure.tick(player)
    if not player or not conjure.is_mage(player) then
        return false
    end
    if busy_elsewhere(player) then
        return false
    end

    local now = izi.now()
    -- Our conjure is being cast: hold everything else until it lands.
    if safe(function() return player:is_channeling_or_casting() end) == true then
        started_wait, failures = nil, 0
        return (now - last_cast) < CAST_HOLD
    end
    -- SENT BUT NOT STARTED (2.240.0): a cast that was only queued answered
    -- true, the next tick returned false, the quest walked on and the cast was
    -- dropped - stop, "cast", walk, every CAST_GAP. Hold up to START_WAIT s
    -- for the cast to show; if it never does, it failed: back off FAIL_GAP.
    if started_wait then
        if now - started_wait < START_WAIT then return true end
        started_wait = nil
        local mv0 = get_movement()
        if mv0 and type(mv0.release) == "function" then pcall(mv0.release) end
        back_off(now)
        state.set_note("Conjure", "Conjure did not start - retrying later")
        return false
    end
    if (now - last_cast) < CAST_GAP then
        return false
    end
    if now < fail_until then
        return false
    end
    if now < idle_until then
        return false
    end

    -- Water first. Trigger on low usable inventory, then keep conjuring until
    -- the total reaches the slider target. Select the highest rank in the book.
    local water_spell = best_known(consumables.CONJURE_WATER_SPELL_IDS)
    local food_spell = best_known(consumables.CONJURE_FOOD_SPELL_IDS)
    local food_count, water_count = bags.food_water_count(player)
    if type(food_count) ~= "number" or type(water_count) ~= "number" then
        return false
    end
    local food_target = target_amount("food")
    local water_target = target_amount("water")
    if food_count < LOW_STOCK then refill_food = true end
    if water_count < LOW_STOCK then refill_water = true end
    if food_count >= food_target then refill_food = false end
    if water_count >= water_target then refill_water = false end
    local want_water = water_spell ~= nil and refill_water and water_count < water_target
    local want_food = food_spell ~= nil and refill_food and food_count < food_target

    if not want_water and not want_food then
        idle_until = now + IDLE_RECHECK
        return false
    end

    local spell_id, label
    if want_water then
        spell_id = water_spell
        label = "Conjure Water"
    elseif want_food then
        spell_id = food_spell
        label = "Conjure Food"
    end
    if not spell_id then
        -- Nothing trained yet. A level 1 mage has neither, and backing off
        -- stops this re-checking the whole spellbook every frame.
        fail_until = now + FAIL_GAP
        return false
    end

    -- Stop first: a conjure cannot be cast on the move.
    -- ENOUGH MANA FIRST (2.139.0). With too little mana the cast failed and
    -- the 15 s back-off started; the resting code now waits for mana when
    -- there is nothing to drink, so the conjure just waits for the moment
    -- the spell is castable (core.spell_book.is_usable_spell covers mana).
    if safe(function() return core.spell_book.is_usable_spell(spell_id) end) == false then
        state.set_note("Conjure", "Waiting for mana to " .. label)
        idle_until = now + 1.0
        return false
    end
    local mv = get_movement()
    local moving = safe(function() return player:is_moving() end) == true
        or (mv and type(mv.is_moving) == "function" and mv.is_moving() == true)
    -- 1.2.201: standing for a moment too. spellcheck refuses a cast-time spell
    -- STILL_S after anything moved the player; casting at once was refused every
    -- time, so the walk stopped, resumed, and stopped again FAIL_GAP s later
    local still = tonumber(spellcheck.STILL_S) or 0.3
    local settling = moving or (mv and type(mv.recently_moved) == "function" and mv.recently_moved(still) == true)
    if settling then
        settle_from = settle_from or now
        if now - settle_from > SETTLE_MAX then
            settle_from = nil
            back_off(now)
            return false
        end
        if moving and mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
        state.set_note("Conjure", "Stopping to " .. label)
        return true
    end
    settle_from = nil
    -- Hold the walker for the cast (conjure cast time + margin).
    local ct = 3.0
    local sp = safe(function() return izi.spell(spell_id) end)
    local ms = sp and safe(function() return sp:cast_time_ms() end)
    if type(ms) == "number" and ms > 0 then ct = ms / 1000 end
    if mv and type(mv.prepare_cast) == "function" then
        pcall(mv.prepare_cast, nil, ct + 0.3)
    end

    last_cast = now
    if cast(spell_id, label) then
        state.set_note("Conjure", label)
        started_wait = now
        return true
    end

    -- Out of mana, or the client refused. Let the walker go and back off.
    if mv and type(mv.release) == "function" then pcall(mv.release) end
    back_off(now)
    return false
end

--- Forget the back-off timers. Called when the bot stops.
--- Does this mage know Conjure Water ("water") / Conjure Food ("food")?
--- supplies.lua asks, so a mage who conjures it is not sent to a vendor.
function conjure.knows(kind)
    local ok_p, me = pcall(function() return izi.me() end)
    if not ok_p or not me or not conjure.is_mage(me) then return false end
    if kind == "water" then
        return best_known(consumables.CONJURE_WATER_SPELL_IDS) ~= nil
    end
    return best_known(consumables.CONJURE_FOOD_SPELL_IDS) ~= nil
end

function conjure.reset()
    last_cast = -1e9
    started_wait = nil
    fail_until = 0
    failures, settle_from = 0, nil
    refill_water = false
    refill_food = false
end

return conjure
