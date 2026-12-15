-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared, byte-identical)
-- lootroll: answers group-loot rolls (logs 2026-12-11 20:46: "That item is still being rolled for." 16 times - the product never
-- rolled, so every roll ran to its timeout while the bot kept looting the corpse).
--
--   lootroll.on_event(event, args)  START_LOOT_ROLL (args[1] roll id) / CONFIRM_LOOT_ROLL (args[1] roll id, args[2] type): QUEUED only
--   lootroll.tick()                 called from loot.tick (the update): answers what is queued, at most one call per tick
--   lootroll.choose(info, tier)     PURE: roll type 0 pass / 1 need / 2 greed and the reason
--
-- Live stub core.lua: core.game_ui.get_loot_roll_item_info(roll_id) -> { name, quality, bind_on_pickup, can_need, can_greed, ... }
-- | nil; core.game_ui.get_loot_roll_item_link(roll_id) -> link | nil; core.input.roll_on_loot(roll_id, type) (0 pass, 1 need,
-- 2 greed, 3 disenchant); core.input.confirm_loot_roll(roll_id, type) answers CONFIRM_LOOT_ROLL (core 2.241+, checked to exist).
-- NEED only for an item equip.rate calls an upgrade for this character (tier 3) and the roll allows need; else GREED when allowed;
-- else PASS. A bind-on-pickup confirm for a roll this module sent is confirmed with the event's own two arguments.
-- ============================================================================
local M = { queue = {}, sent = {} }
M.MAX_AGE = 50            -- s: a queued roll older than this is dropped (the client's timer is 60 s)

local function now()
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
    if type(izi) == "table" and type(izi.now) == "function" then
        local ok, t = pcall(izi.now)
        if ok and type(t) == "number" then return t end
    end
    local ok, t = pcall(function() return core.time() end)
    return ok and type(t) == "number" and t or 0
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "loot", fmt, ...) end
end

function M.choose(info, tier)
    if type(info) ~= "table" then return 0, "the roll is gone" end
    if tier == 3 and info.can_need == true then return 1, "an upgrade for this character" end
    if info.can_greed ~= false then return 2, tier == 3 and "an upgrade, but need is not allowed" or "not an upgrade" end
    return 0, "greed not allowed"
end

function M.on_event(event, args)
    args = type(args) == "table" and args or {}
    local id = tonumber(args[1])
    if not id then return end
    if event == "START_LOOT_ROLL" then
        M.queue[#M.queue + 1] = { kind = "roll", id = id, at = now() }
    elseif event == "CONFIRM_LOOT_ROLL" then
        M.queue[#M.queue + 1] = { kind = "confirm", id = id, rt = tonumber(args[2]), at = now() }
    end
end

local function tier_of(id)
    local eq = package.loaded["equip"]
    if type(eq) ~= "table" or type(eq.info_of) ~= "function" or type(eq.rate) ~= "function" then return nil end
    local okl, link = pcall(function() return core.game_ui.get_loot_roll_item_link(id) end)
    if not okl or type(link) ~= "string" then return nil end
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
    local me = type(izi) == "table" and type(izi.me) == "function" and select(2, pcall(izi.me)) or nil
    local okr, rating = pcall(function() return eq.rate(me, eq.info_of(link), link) end)
    return okr and type(rating) == "table" and rating.tier or nil
end

function M.tick()
    local e = M.queue[1]
    if not e then return end
    table.remove(M.queue, 1)
    if now() - e.at > M.MAX_AGE then return end
    if e.kind == "roll" then
        local oki, info = pcall(function() return core.game_ui.get_loot_roll_item_info(e.id) end)
        info = oki and info or nil
        local rt, why = M.choose(info, info and tier_of(e.id) or nil)
        if type(info) ~= "table" then return end
        local ok, sent = pcall(function() return core.input.roll_on_loot(e.id, rt) end)
        M.sent[e.id] = rt
        trail("loot roll %d %s: %s (%s)%s", e.id, tostring(info.name), rt == 1 and "need" or (rt == 2 and "greed" or "pass"), why,
            (ok and sent ~= false) and "" or " - roll_on_loot refused")
    elseif e.kind == "confirm" then
        if M.sent[e.id] == nil then return end                 -- not a roll of ours
        if type(core.input.confirm_loot_roll) ~= "function" then return end
        local ok = pcall(function() return core.input.confirm_loot_roll(e.id, e.rt or M.sent[e.id]) end)
        trail("loot roll %d: bind-on-pickup confirmed%s", e.id, ok and "" or " - failed")
    end
end

function M.reset()
    M.queue, M.sent = {}, {}
end

return M
