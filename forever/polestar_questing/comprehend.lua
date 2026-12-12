-- ============================================================================
-- Master Farmer - Polestar Questing
-- comprehend.lua - decipher looted scrolls with Comprehend Scroll (1.2.172)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- User: "Comprehend Scroll ability spellid: 1296017 Use this ability on a scroll
-- when looted and in players inventory."
-- The spell (mage, level 6, instant) and the scroll ids / skill needed were
-- read from Wowhead's Forever tooltips (2026-11-29).
--
-- HOW: core.input.cast_target_spell (spellcheck.core_cast) asks the client for
-- an item target; the next tick core.input.use_container_item on the scroll's
-- bag slot is that click (the game's own "/cast, /use bag slot"). The live stub
-- does not say this works for a spell aimed at a bag item: NOT proven in game.
-- A scroll still there after WAIT s counts as a try; TRIES, then left alone for
-- RETRY_AFTER s. With a merchant open a bag click SELLS: nothing is done.
--
-- 1.2.202 (user: "Mage not using Comprehend on scrolls"). The click starts a
-- deciphering cast (log 23:05: spell 1309973) that walking cancels: the logs
-- show "Can't do that while moving" and "Interrupted", never a success, and
-- after 3 tries the scroll was left for the session. Now the walk is stopped
-- and the character stands STILL_S first, the walk stays held until the cast
-- ends, WAIT is counted only while nothing is being cast, and a try broken by a
-- fight does not count.
-- ============================================================================

local M = {}

M.SPELL = 1296017
M.TRIES = 3
M.WAIT = 3.0              -- s for the scroll to leave the bags after the click
M.CLICK_AFTER = 0.2       -- s between the cast and the click
M.REFUSED_GAP = 30.0      -- s after the spell is refused (not learned yet)
M.STILL_S = 0.7           -- s standing before the spell is cast
M.STOP_WAIT = 4.0         -- s to come to a stand, else later
M.CAST_MAX = 20.0         -- s a deciphering cast is waited for
M.RETRY_AFTER = 600.0     -- s a scroll that failed TRIES times is left alone

-- undeciphered scroll item id -> Comprehension skill needed
M.SCROLLS = {
    [211780] = 1, [211785] = 1, [211786] = 1, [211787] = 1,
    [211784] = 15, [211853] = 15, [211854] = 15, [211855] = 15,
    [213543] = 50, [213544] = 50, [213545] = 50, [213546] = 50, [213547] = 50,
    [281015] = 175, [281016] = 175, [281017] = 175, [281018] = 175,
}

local pending = nil       -- { id, bag, slot, count, t, clicked, seen, ended }
local tries = {}          -- item id -> { n, at }: clicks that did not decipher
local blocked_until = -1e9
local stop_from = nil     -- when the walk was stopped for a scroll

local function call(obj, name, ...)
    local f = obj and obj[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, obj, ...)
    if ok then return v end
    return nil
end

local function now()
    local ok, t = pcall(core.time)
    return ok and tonumber(t) or 0
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

local function merchant_open()
    local ok, n = pcall(function() return core.game_ui.get_vendor_item_count() end)
    if ok and (tonumber(n) or 0) > 0 then return true end
    local ok2, r = pcall(function() return core.inventory.can_merchant_repair() end)
    return ok2 and r == true
end

local function movement()
    local ok, mv = pcall(require, "movement")
    return ok and type(mv) == "table" and mv or nil
end

--- Keep the walk held / give it back.
local function hold(seconds)
    local mv = movement()
    if mv and type(mv.prepare_cast) == "function" then pcall(mv.prepare_cast, nil, seconds) end
end

local function release()
    local mv = movement()
    if mv and type(mv.release) == "function" then pcall(mv.release) end
end

local function moving(player)
    if call(player, "is_moving") == true then return true, true end
    local mv = movement()
    if not mv then return false, false end
    if type(mv.is_moving) == "function" and mv.is_moving() == true then return true, true end
    return false, type(mv.recently_moved) == "function" and mv.recently_moved(M.STILL_S) == true
end

local function casting(player)
    return call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true
end

--- May a scroll be handled now?
local function free(player)
    if call(player, "is_dead_or_ghost") == true or call(player, "is_in_combat") == true then return false end
    if call(player, "is_mounted") == true then return false end
    if call(player, "is_casting_spell") == true or call(player, "is_channelling_spell") == true then return false end
    local healing = package.loaded["healing"]
    if type(healing) == "table" and type(healing.is_resting) == "function" and healing.is_resting() == true then
        return false                                    -- a cast would end the meal
    end
    if merchant_open() then return false end
    local ok, held = pcall(function() return core.game_ui.has_cursor_item() end)
    return not (ok and held == true)
end

local function cancel_target()
    pcall(function() core.input.stop_spell_target() end)
end

--- Comprehension rank, or nil when the skill lines do not show it.
local function skill()
    local ok, prof = pcall(require, "professions")
    if not ok or type(prof) ~= "table" or type(prof.known) ~= "function" then return nil end
    local okk, known, rank = pcall(prof.known, "comprehension")
    if okk and known == true then return tonumber(rank) end
    return nil
end

local function next_scroll(bags, player)
    local list = bags.list(player)
    local rank, read = nil, false
    for i = 1, #list do
        local e = list[i]
        local need = e.item_id and M.SCROLLS[e.item_id]
        local failed = tries[e.item_id]
        if failed and failed.n >= M.TRIES and now() - failed.at >= M.RETRY_AFTER then
            tries[e.item_id], failed = nil, nil
        end
        if need and (not failed or failed.n < M.TRIES) then
            if not read then rank, read = skill(), true end
            if not rank or rank >= need then return e end
        end
    end
    return nil
end

--- One update. True while a scroll is being deciphered (the tick is used).
function M.tick(player)
    if not player or call(player, "get_class") ~= 8 then pending = nil return false end
    local okb, bags = pcall(require, "bags")
    if not okb or type(bags) ~= "table" then return false end
    local t = now()

    if pending and not pending.clicked then
        if not free(player) or bags.item_at(player, pending.bag, pending.slot) ~= pending.id then
            cancel_target()                             -- never click a slot that is not that scroll
            pending = nil
            release()
            return false
        end
        if t - pending.t < M.CLICK_AFTER then return true end
        pending.count = bags.count(pending.id)
        pending.clicked, pending.t = true, t
        bags.invalidate()
        local ok = pcall(function() core.input.use_container_item(pending.bag, pending.slot) end)
        if not ok then cancel_target() pending = nil release() return false end
        hold(M.WAIT)
        return true
    end

    if pending then
        bags.invalidate()
        if bags.count(pending.id) < pending.count then
            trail("scroll %d deciphered", pending.id)
            tries[pending.id], pending = nil, nil
            release()
            return true
        end
        -- a fight or death breaks the cast: not the scroll's fault
        if call(player, "is_in_combat") == true or call(player, "is_dead_or_ghost") == true then
            trail("scroll %d: deciphering broken off by a fight", pending.id)
            cancel_target()
            pending = nil
            release()
            return false
        end
        if casting(player) and t - pending.t < M.CAST_MAX then
            pending.seen, pending.ended = true, nil
            hold(1.5)
            return true
        end
        if pending.seen then
            pending.ended = pending.ended or t
            if t - pending.ended < 1.0 then return true end     -- the bags catch up
        elseif t - pending.t < M.WAIT then
            return true
        end
        local failed = tries[pending.id] or { n = 0 }
        failed.n, failed.at = failed.n + 1, t
        tries[pending.id] = failed
        trail("scroll %d not deciphered (try %d of %d%s)", pending.id, failed.n, M.TRIES,
            pending.seen and ", the cast ran" or ", no cast started")
        cancel_target()
        pending = nil
        release()
        return false
    end

    if t < blocked_until or not free(player) then stop_from = nil return false end
    local e = next_scroll(bags, player)
    if not e then stop_from = nil return false end
    local oks, sc = pcall(require, "spellcheck")
    if not oks or type(sc) ~= "table" or type(sc.core_cast) ~= "function" then return false end

    -- stand first: walking cancels the deciphering
    local walking, settling = moving(player)
    if walking or settling then
        stop_from = stop_from or t
        if t - stop_from > M.STOP_WAIT then
            stop_from, blocked_until = nil, t + M.REFUSED_GAP
            trail("scroll %d: could not stand still - later", e.item_id)
            release()
            return false
        end
        if walking then
            local mv = movement()
            if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
        end
        hold(M.STOP_WAIT)
        return true
    end
    stop_from = nil
    hold(M.WAIT)

    local sent, meta = sc.core_cast(M.SPELL, nil)
    if sent ~= true then
        blocked_until = t + M.REFUSED_GAP
        trail("Comprehend Scroll refused (%s)", tostring(type(meta) == "table" and meta.reason or meta))
        release()
        return false
    end
    trail("Comprehend Scroll on item %d", e.item_id)
    pending = { id = e.item_id, bag = e.bag, slot = e.slot, t = t, clicked = false }
    return true
end

function M.reset()
    pending, tries, blocked_until, stop_from = nil, {}, -1e9, nil
end

return M
