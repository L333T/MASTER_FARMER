-- ============================================================================
-- Master Farmer - Polestar Questing
-- kite.lua - a Mage keeps out of melee range (0.1.53)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- User 2026-12-08: "Continually kite and stay out of melee range when player is Mage. Use intelligent spell + movement
-- logic." Called by rotations/mage.escape on every rotation tick, before Blink Away and the spells.
--
-- SPELLS FIRST, THEN THE STEP. Walking away from a mob that moves at full speed gains nothing, so the step is taken
-- only when a spell has made it pay:
--   * the attacker is FROZEN (Frost Nova ranks, Frostbite): the mage steps back while it is closer than KEEP_YD -
--     it cannot follow, every yard counts;
--   * the attacker is SLOWED (Frostbolt, Frostfire Bolt, Cone of Cold, Blizzard's chill - any debuff of those names,
--     every rank): the mage steps back while it is within MELEE_YD;
--   * neither: no step. The rotation acts - Frost Nova when it is ready (smart.lua walks back after it through
--     escape.nova_walk), Cone of Cold / Frostbolt slow the mob, Blink Away (its own option) at 5 yd - and the next
--     tick decides again.
-- THE STEP is escape.nova_walk: backward to a place escape.lua's AXIOM survey checked (no cliff, drop or slope it
-- cannot climb, not toward another mob or attacker, the target still in casting range). No place fits: no step.
-- A CAST WINDOW of CAST_WINDOW s follows every step, so the rotation casts between steps; a mob closer than
-- HARD_YD ends the window early.
-- Never in Rotation Only (the player steers), in the water, while fleeing, while a cast or channel runs, while the
-- backpedal / Blink Away already move the character.
-- 0.1.63 (debug logs 2026-12-09 18:31: a slowed Shadow Panther / Torn Fin Tidehunter kept pace, the mage stepped back
-- every 1.5-2 s with one Ice Lance in 5 s, Frostbolt refused "Can't do that while moving", flee then read the fight as
-- "dealing no damage"): ONE SLOWED STEP PER LANDED CAST - after a step for a slowed attacker the next one waits for a
-- spell the player cast successfully (K.cast_done, from events.lua UNIT_SPELLCAST_SUCCEEDED "player"); a frozen
-- attacker cannot follow, so its step is not held. The CAST WINDOW starts when the backpedal has really ended (it can
-- wait for a deferred walk stop), not when the step was asked.
-- ============================================================================

local K = {}

K.MELEE_YD = 8           -- a slowed attacker this close: step
K.KEEP_YD = 15           -- a frozen attacker closer than this: step
K.HARD_YD = 3.5          -- an attacker this close ends the cast window
K.STEP_S = 1.5           -- s backward for a slowed attacker
K.FROZEN_STEP_S = 2.5    -- s backward for a frozen one
K.CAST_WINDOW = 1.2      -- s after a step the rotation has to cast

K.FROZEN = { ["Frost Nova"] = true, ["Frostbite"] = true }
K.SLOWED = { ["Frostbolt"] = true, ["Frostfire Bolt"] = true, ["Cone of Cold"] = true, ["Chilled"] = true,
             ["Blizzard"] = true }

local st = { step_end = -1e9, cast_since = true, stepping = false }

local function safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "move", fmt, ...) end
end

local function now_s()
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
    if type(izi) == "table" and type(izi.now) == "function" then
        local v = safe(izi.now)
        if type(v) == "number" then return v end
    end
    return core and core.time and (safe(core.time) or 0) or 0
end

--- "frozen", "slowed" or nil, from the unit's debuffs (game_object:get_debuffs, buff.buff_name).
function K.state_of(unit)
    -- 0.1.61 (R9): aura rows through auras.buff_rows / debuff_rows (the IZI buff_manager cache)
    local oka, AU = pcall(require, "auras")
    local list = (oka and type(AU) == "table" and type(AU.debuff_rows) == "function") and AU.debuff_rows(unit) or nil
    if type(list) ~= "table" then return nil end
    local slowed = false
    for i = 1, #list do
        local name = type(list[i]) == "table" and list[i].buff_name or nil
        if name and K.FROZEN[name] then return "frozen" end
        if name and K.SLOWED[name] then slowed = true end
    end
    return slowed and "slowed" or nil
end

--- Pure: given the attackers' { d, state } (nearest first or not), whether to step and for how long.
--- Returns seconds or nil, and why.
function K.decide(foes, now, step_end, cast_since)
    local nearest = nil
    for i = 1, #foes do
        if nearest == nil or foes[i].d < nearest.d then nearest = foes[i] end
    end
    if not nearest then return nil, "no attacker" end
    if now < step_end + K.CAST_WINDOW and nearest.d > K.HARD_YD then return nil, "cast window" end
    -- every attacker within reach must be held, or the step runs from one into another's swing
    local free = false
    local frozen_near = false
    for i = 1, #foes do
        local f = foes[i]
        if f.d <= K.MELEE_YD and f.state == nil then free = true end
        if f.state == "frozen" and f.d < K.KEEP_YD then frozen_near = true end
    end
    if free then return nil, "an attacker in melee range is neither frozen nor slowed - spells first" end
    if nearest.state == "frozen" and nearest.d < K.KEEP_YD then return K.FROZEN_STEP_S, "frozen" end
    if nearest.state == "slowed" and nearest.d <= K.MELEE_YD then
        -- 0.1.63: a slowed mob keeps pace - the next step only after a spell landed
        if cast_since == false then return nil, "slowed - a cast first" end
        return K.STEP_S, "slowed"
    end
    if frozen_near then return K.FROZEN_STEP_S, "frozen" end
    return nil, "out of melee range"
end

local function busy(player, gui)
    if type(gui) == "table" and type(gui.is_on) == "function" and gui.is_on("rotation_only") == true then return true end
    if safe(function() return core.character.is_swimming() end) == true then return true end
    local fl = package.loaded["flee"]
    if type(fl) == "table" and type(fl.active) == "function" and safe(fl.active) == true then return true end
    if safe(function() return player:is_casting_spell() end) == true then return true end
    if safe(function() return player:is_channelling_spell() end) == true then return true end
    local mv = package.loaded["movement"]
    if type(mv) == "table" then
        if type(mv.backpedaling) == "function" and safe(mv.backpedaling) == true then return true end
        if type(mv.blinking) == "function" and safe(mv.blinking) == true then return true end
    end
    return false
end

--- One rotation tick. True when a step started (the rotation does nothing else this tick).
function K.tick(player, gui)
    if not player then return false end
    if busy(player, gui) then
        local mv = package.loaded["movement"]
        if st.stepping and type(mv) == "table" and type(mv.backpedaling) == "function" and safe(mv.backpedaling) == true then
            st.step_end = math.max(st.step_end, now_s())
        end
        return false
    end
    st.stepping = false
    local okE, esc = pcall(require, "escape")
    if not okE or type(esc) ~= "table" or type(esc.context) ~= "function" then return false end
    local here, foes = esc.context(player)
    if not here or type(foes) ~= "table" or #foes == 0 then return false end
    local list = {}
    for i = 1, #foes do
        local f = foes[i]
        local dx, dy = (f.x or 0) - here.x, (f.y or 0) - here.y
        list[#list + 1] = { d = math.sqrt(dx * dx + dy * dy), state = f.unit and K.state_of(f.unit) or nil }
    end
    local now = now_s()
    local secs, why = K.decide(list, now, st.step_end, st.cast_since)
    if not secs then return false end
    if type(esc.nova_walk) ~= "function" or safe(esc.nova_walk, player, secs) ~= true then return false end
    st.step_end = now + secs
    st.stepping, st.cast_since = true, false
    trail("kite: stepping back %.1f s - attacker %s", secs, why)
    local stt = package.loaded["state"]
    if type(stt) == "table" and type(stt.set_note) == "function" then pcall(stt.set_note, "Kite", "Out of melee range") end
    return true
end

--- 0.1.63: the player's cast succeeded (events.lua UNIT_SPELLCAST_SUCCEEDED, unit "player").
function K.cast_done() st.cast_since = true end

function K._reset() st.step_end, st.cast_since, st.stepping = -1e9, true, false end

return K
