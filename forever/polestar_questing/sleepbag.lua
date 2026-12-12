-- ============================================================================
-- Master Farmer - Polestar Questing
-- sleepbag.lua - the Cozy Sleeping Bag (item 211527) for the Well-Rested buff
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- RULE (user request, 0.1.2 / corrected 0.1.3, "Use Cozy Bag" in the Settings tab, on by default)
--   The character carries the Cozy Sleeping Bag (item 211527), does NOT have the
--   Well-Rested aura (spell 429959), is out of combat with no enemy near, and
--   stands where a bag can be put down (not in a town / rest area, not indoors,
--   not swimming or mounted): the bag is used, and used again, until
--   Well-Rested is on the character.
--
-- WHERE THE BAG GOES
--   On the player's own x, y, z (core.input.use_item_position with the player's
--   position), never at a target. Once it is down the character gets the
--   Resting aura (1331671); the bot then does NOTHING for HOLD_S (3 minutes) so
--   the Well-Rested aura can build up in full, and only then resumes.
--
-- THE SESSION HOLDS EVERYTHING
--   From the first use until the aura shows (or the session ends below), tick()
--   returns true on EVERY update, between the uses too, so no quest step, walk,
--   loot or vendor trip runs. The walk is stopped and the movement lock is held
--   for the whole session.
--
-- WHEN IT ENDS WITHOUT THE AURA
--   * a fight starts, an enemy comes close, the player dies, or the setting is
--     switched off: the cast is cancelled and the bot carries on at once. The
--     bag is tried again later (nothing was wrong with the place).
--   * the bag could not be placed - TRIES uses in a row were refused or did not
--     answer, or SESSION_MAX seconds passed: the bot carries on questing, and the
--     bag is tried again only when the player is NOT in a town / rest area AND
--     has moved FAIL_MOVE_YD yards from the spot where it failed.
--
-- WHAT IT NEVER DOES
--   start in a town (core.character.is_resting), indoors, mounted, swimming,
--   casting something else, eating or drinking (a use would end the meal), with a
--   merchant window open (a bag click SELLS) or an item on the cursor.
-- ============================================================================

local M = {}

M.ITEM_ID = 211527          -- Cozy Sleeping Bag
M.AURA_ID = 429959          -- Well-Rested
M.RESTING_AURA_ID = 1331671 -- Resting: on the character once the bag is down
M.HOLD_S = 180              -- seconds with NO action after Resting appears (the full Well-Rested)
M.ENEMY_YARDS = 40          -- an enemy this close and the bag stays in the pack
M.START_WAIT = 3.0          -- seconds after a use before it counts as unanswered
M.AFTER_CAST = 1.5          -- seconds the aura may take after the cast ends
M.STOP_WAIT = 2.0           -- seconds to wait for the character to stand still
M.RETRY_GAP = 1.0           -- seconds between one use and the next
M.TRIES = 5                 -- unanswered uses in a session before it counts as "cannot place"
M.SESSION_MAX = 90          -- seconds a session may try before the Resting aura shows
M.FAIL_MOVE_YD = 40         -- after a failure: the bag waits until the player is this far away
M.DISMOUNT_GAP = 1.0
M.INTERRUPT_BACKOFF = 10    -- after a fight / enemy ended a session the bag waits this long before a new one
M.COOLDOWN_MIN = 30         -- a bag on cooldown is looked at again after at least this long

local session = nil        -- { t0, tries, pending = {t, cast_seen}, stop_t, last_use, dismount_t }
local cd_until = 0         -- the bag is on its cooldown until then (log 2026-12-04: ~1 hour; 28 sessions held the bot meanwhile)
local fail = nil           -- { x, y } where the bag could not be placed
local locked = false       -- movement.prepare_cast was taken for this session

local function call(obj, name, ...)
    local f = obj and obj[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, obj, ...)
    if ok then return v end
    return nil
end

local function get(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function mod(name)
    local ok, m = pcall(require, name)
    if ok and type(m) == "table" then return m end
    return nil
end

local function now()
    return tonumber(get(function() return core.time() end)) or 0
end

local function trail(fmt, ...)
    local el = mod("errorlog")
    if el and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

local function enabled()
    local gui = mod("gui")
    if not gui or type(gui.is_on) ~= "function" then return false end
    local ok, v = pcall(gui.is_on, "cozy_bag")
    return ok and v == true
end

local function merchant_open()
    if (tonumber(get(function() return core.game_ui.get_vendor_item_count() end)) or 0) > 0 then return true end
    return get(function() return core.inventory.can_merchant_repair() end) == true
end

local function casting(player)
    return call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true
end

local function resting_aura(player)
    local auras = mod("auras")
    if auras and type(auras.buff_up) == "function" then
        local ok, up = pcall(auras.buff_up, player, { M.RESTING_AURA_ID })
        if ok then return up == true end
    end
    return call(player, "has_buff", { M.RESTING_AURA_ID }) == true
end

local function well_rested(player)
    local auras = mod("auras")
    if auras and type(auras.buff_up) == "function" then
        local ok, up = pcall(auras.buff_up, player, { M.AURA_ID })
        if ok then return up == true end
    end
    return call(player, "has_buff", { M.AURA_ID }) == true
end

local function enemy_near(player)
    local tg = mod("targeting")
    if not tg or type(tg.threat_nearby) ~= "function" then return true end   -- unknown = not safe
    local ok, near = pcall(tg.threat_nearby, player, M.ENEMY_YARDS)
    if not ok then return true end
    return near == true
end

local function resting()
    local healing = package.loaded["healing"]
    return type(healing) == "table" and type(healing.is_resting) == "function"
        and healing.is_resting() == true
end

local function in_bags()
    local bags = mod("bags")
    if not bags or type(bags.count) ~= "function" then return false end
    local ok, n = pcall(bags.count, M.ITEM_ID)
    return ok and (tonumber(n) or 0) > 0
end

local function release()
    if not locked then return end
    locked = false
    local mv = package.loaded["movement"]
    if type(mv) == "table" and type(mv.release) == "function" then pcall(mv.release) end
end

local function cancel_cast(player)
    if casting(player) then
        get(function() return core.input.stop_spell_target() end)
    end
end

--- Is this a place where the bag can be put down? Not in a town / rest area, not indoors.
local function place_ok(player)
    if get(function() return core.character.is_resting() end) == true then return false end
    if call(player, "is_indoors") == true then return false end
    return true
end

--- 2026-12-10 (Polestar Party audit G2): the client hands positions out as USERDATA, not Lua tables. The old table-only test
--- answered nil in game, so every failure was stored at (0, 0) and near_failure() said "too near" for good - after one failed
--- placement the bag was never tried again. Any indexable answer with numeric x / y counts.
local function position(player)
    local p = call(player, "get_position")
    local t = type(p)
    if t ~= "table" and t ~= "userdata" then return nil end
    local ok, x, y = pcall(function() return p.x, p.y end)
    if ok and tonumber(x) and tonumber(y) then return p end
    return nil
end

--- The place of the last failure is too near: the bag is left alone until the player is further away.
local function near_failure(player)
    if not fail then return false end
    local p = position(player)
    if not p then return true end
    local dx, dy = p.x - fail.x, p.y - fail.y
    if (dx * dx + dy * dy) >= (M.FAIL_MOVE_YD * M.FAIL_MOVE_YD) then
        fail = nil
        return false
    end
    return true
end

--- Not now, whatever the aura says (the session is not touched by this).
local function unsafe(player)
    if call(player, "is_dead_or_ghost") ~= false then return true end
    if call(player, "is_in_combat") == true then return true end
    if resting() then return true end
    if merchant_open() then return true end
    if get(function() return core.game_ui.has_cursor_item() end) == true then return true end
    return enemy_near(player)
end

local function finish(player, cancel)
    if cancel then cancel_cast(player) end
    session = nil
    release()
end

--- The bag could not be placed here: carry on questing, try again away from this spot.
local function give_up(player, why)
    local p = position(player)
    fail = p and { x = p.x, y = p.y } or { x = 0, y = 0 }
    trail("Cozy Sleeping Bag: %s - questing on, trying again away from here (not in a town)", why)
    finish(player, true)
end

local function start_session(t)
    session = { t0 = t, tries = 0, pending = nil, stop_t = nil, last_use = -1e9, dismount_t = -1e9 }
    trail("Cozy Sleeping Bag: session started")
end

--- One update of a running session. Always true while it runs: everything else waits.
local function run_session(player, t)
    local s = session
    -- THE 3 MINUTE HOLD: the bag is down (Resting aura on). No action of any kind until HOLD_S is over.
    if s.hold_t0 then
        if (t - s.hold_t0) >= M.HOLD_S then
            if well_rested(player) then
                fail = nil
                trail("Cozy Sleeping Bag: %d s held, Well-Rested is up - resuming", M.HOLD_S)
            else
                local p = position(player)
                fail = p and { x = p.x, y = p.y } or nil
                trail("Cozy Sleeping Bag: %d s held but no Well-Rested - resuming, bag tried again 40 yd away", M.HOLD_S)
            end
            finish(player, false)
            return false
        end
        if unsafe(player) then
            trail("Cozy Sleeping Bag: hold interrupted (combat, enemy near or other business)")
            cd_until = t + M.INTERRUPT_BACKOFF
            finish(player, true)
            return false
        end
        if not resting_aura(player) then
            trail("Cozy Sleeping Bag: the Resting aura ended after %d s - resuming", math.floor(t - s.hold_t0))
            if not well_rested(player) then
                local p = position(player)
                fail = p and { x = p.x, y = p.y } or nil
            end
            finish(player, false)
            return false
        end
        local st = mod("state")
        if st and type(st.set_note) == "function" then
            pcall(st.set_note, "Rest", string.format("Cozy Sleeping Bag - Well-Rested in %d s", math.ceil(M.HOLD_S - (t - s.hold_t0))))
        end
        local mv = mod("movement")
        if mv and type(mv.nav_stop) == "function" and call(player, "is_moving") == true then pcall(mv.nav_stop) end
        return true
    end
    if resting_aura(player) then
        s.hold_t0, s.pending = t, nil
        trail("Cozy Sleeping Bag: Resting aura on - no action for %d s", M.HOLD_S)
        return true
    end
    if well_rested(player) then
        trail("Well-Rested already up - the bag is not needed")
        fail = nil
        finish(player, false)
        return false
    end
    -- a fight, an enemy coming close, death: the bot must act - the bag is tried again later
    if unsafe(player) then
        trail("Cozy Sleeping Bag: interrupted (combat, enemy near or other business)")
        cd_until = t + M.INTERRUPT_BACKOFF
        finish(player, true)
        return false
    end
    -- the place turned out wrong (walked into a town, indoors): the same as a failure to place
    if not place_ok(player) then
        give_up(player, "not a place to put the bag down")
        return false
    end
    if call(player, "is_swimming") == true then
        give_up(player, "swimming")
        return false
    end
    if (t - s.t0) > M.SESSION_MAX then
        give_up(player, string.format("no Resting aura after %d s", M.SESSION_MAX))
        return false
    end
    local st = mod("state")
    if st and type(st.set_note) == "function" then pcall(st.set_note, "Rest", "Cozy Sleeping Bag - waiting for Well-Rested") end

    if casting(player) then
        if s.pending then s.pending.cast_seen, s.pending.t = true, t end
        return true                                   -- the cast runs; nothing else may start
    end
    if s.pending then
        if t - s.pending.t < (s.pending.cast_seen and M.AFTER_CAST or M.START_WAIT) then return true end
        s.pending = nil                               -- answered by nothing
        s.tries = s.tries + 1
        if s.tries >= M.TRIES then
            give_up(player, string.format("%d uses without Well-Rested", M.TRIES))
            return false
        end
    end
    if (t - s.last_use) < M.RETRY_GAP then return true end
    local cd = call(player, "get_item_cooldown", M.ITEM_ID)
    if type(cd) == "number" and cd > 0 then
        -- 0.1.5: the bag is on its cooldown. NEVER hold the bot for that (the cooldown is about an hour): a bag
        -- that was just used and gave no Resting aura is "cannot place"; one that was not used is left alone
        cd_until = t + math.max(M.COOLDOWN_MIN, cd)
        if s.used then
            give_up(player, string.format("used, no Resting aura, bag on cooldown (%d s)", math.floor(cd)))
        else
            trail("Cozy Sleeping Bag: on cooldown (%d s) - not held", math.floor(cd))
            finish(player, false)
        end
        return false
    end

    -- mounted: down first; moving: stand still first (a step would cancel the cast)
    local mv = mod("movement")
    if call(player, "is_mounted") == true then
        if t - s.dismount_t >= M.DISMOUNT_GAP then
            s.dismount_t = t
            get(function() return core.input.dismount() end)
        end
        return true
    end
    local moving = call(player, "is_moving") == true
        or (mv and type(mv.is_moving) == "function" and mv.is_moving() == true)
    if moving then
        s.stop_t = s.stop_t or t
        if (t - s.stop_t) > M.STOP_WAIT * 3 then
            give_up(player, "the character would not stand still")
            return false
        end
        if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
        return true
    end
    s.stop_t = nil
    if not locked and mv and type(mv.prepare_cast) == "function" then
        locked = true
        pcall(mv.prepare_cast, nil, M.SESSION_MAX + M.HOLD_S)
    end

    local bags = mod("bags")
    if bags and type(bags.invalidate) == "function" then pcall(bags.invalidate) end
    local fr = package.loaded["actlog"]
    if fr and type(fr.note) == "function" then pcall(fr.note, "use_item", M.ITEM_ID) end
    -- the bag goes down on the player's own x, y, z
    local pos = call(player, "get_position")
    local ok = false
    if pos then
        ok = get(function() return core.input.use_item_position(M.ITEM_ID, pos) end) == true
    end
    s.last_use = t
    if ok then
        s.used = true
        s.pending = { t = t, cast_seen = false }
    else
        s.tries = s.tries + 1
        trail("Cozy Sleeping Bag not used (try %d of %d)", s.tries, M.TRIES)
        if s.tries >= M.TRIES then
            give_up(player, "the client refused the bag")
            return false
        end
    end
    return true
end

--- One update. True while the bag session holds the bot (nothing else may run).
function M.tick(player)
    if not player then return false end
    if not enabled() then
        if session then finish(player, true) end
        return false
    end
    local t = now()
    if session then return run_session(player, t) end
    if casting(player) then return false end                -- something else is being cast
    if not in_bags() then return false end
    if well_rested(player) or resting_aura(player) then
        if well_rested(player) then fail = nil end
        return false
    end
    if t < cd_until then return false end                   -- on its cooldown: not even a session
    local cd0 = call(player, "get_item_cooldown", M.ITEM_ID)
    if type(cd0) == "number" and cd0 > 0 then
        cd_until = t + math.max(M.COOLDOWN_MIN, cd0)
        trail("Cozy Sleeping Bag: on cooldown (%d s) - not started", math.floor(cd0))
        return false
    end
    if unsafe(player) then return false end
    if call(player, "is_mounted") == true or call(player, "is_swimming") == true then return false end
    if not place_ok(player) then return false end           -- a town / rest area, or indoors: not here
    if near_failure(player) then return false end           -- failed near here: move on first
    start_session(t)
    return run_session(player, t)
end

--- 2026-12-10 (Polestar Party audit G3): end a running session from outside (a party member is attacked and this character
--- has to fight): the cast is cancelled, the hold ends and the bag waits INTERRUPT_BACKOFF s, as for an enemy coming close.
--- true when a session was running.
function M.interrupt(player, why)
    if not session then return false end
    trail("Cozy Sleeping Bag: interrupted (%s)", tostring(why or "outside request"))
    cd_until = now() + M.INTERRUPT_BACKOFF
    finish(player, true)
    return true
end

--- Forget everything. Called when the bot stops or the product unloads.
function M.reset()
    session, fail, cd_until = nil, nil, 0
    release()
end

--- Test hook: is a session running?
function M.active() return session ~= nil end

return M
