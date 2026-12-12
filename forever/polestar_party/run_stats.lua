local M = { running = false, elapsed = 0, copper = 0, kills = 0, quests = 0, deaths = 0 }
local started, elapsed_before, player_guid, pet_guid, pending, last_death
local paused, kills_seen, quests_seen = false, {}, {}

local function read(fn, ...)
    local ok, value = pcall(fn, ...)
    if ok then return value end
end

local function guid(value)
    if value == nil then return nil end
    return read(tostring, value)
end

local function settle_gold(now)
    if not pending or now < pending.check_at then return end
    local balance = read(core.inventory.get_gold)
    if type(balance) == "number" and balance > pending.balance then
        M.copper = M.copper + balance - pending.balance
        pending = nil
    elseif now >= pending.expires then
        pending = nil
    end
end

function M.update(now, running, player)
    settle_gold(now)
    if running and not M.running then
        if not paused then
            M.elapsed, M.copper, M.kills, M.quests, M.deaths = 0, 0, 0, 0, 0
            elapsed_before, last_death, pending = 0, nil, nil
            player_guid, pet_guid = nil, nil
            kills_seen, quests_seen = {}, {}
        end
        paused, started = false, now
    end
    if M.running or running then M.elapsed = elapsed_before + math.max(0, now - started) end
    M.running = running == true
    if M.running and player then
        player_guid = guid(read(player.get_guid, player)) or player_guid
        local pet = read(player.get_pet, player)
        pet_guid = pet and read(pet.is_valid, pet) == true and guid(read(pet.get_guid, pet)) or nil
    end
end

function M.pause(now)
    if not M.running then return end
    M.update(now, false)
    paused, elapsed_before = true, M.elapsed
end

function M.stop(now)
    M.update(now, false)
    paused = false
end

function M.note_kill(value, now)
    if not M.running then return end
    local key = guid(value)
    if not key or not key:match("^Creature%-") then return end
    if kills_seen[key] and now - kills_seen[key] < 45 then return end
    kills_seen[key] = now
    M.kills = M.kills + 1
    for id, t in pairs(kills_seen) do if now - t >= 45 then kills_seen[id] = nil end end
end

function M.event(name, args, now)
    if not M.running then return end
    if name == "QUEST_TURNED_IN" then
        local id = type(args) == "table" and tonumber(args[1])
        if id and quests_seen[id] and now - quests_seen[id] < 5 then return end
        if id then quests_seen[id] = now end
        M.quests = M.quests + 1
    elseif name == "PLAYER_DEAD" then
        if not last_death or now - last_death > 1 then M.deaths = M.deaths + 1 end
        last_death = now
    elseif name == "COMBAT_LOG_EVENT_UNFILTERED" and type(args) == "table" and args[2] == "PARTY_KILL" then
        local source = guid(args[4])
        if source and (source == player_guid or source == pet_guid) then M.note_kill(args[8], now) end
    end
end

function M.expect_loot(now)
    if not M.running then return end
    settle_gold(now)
    if pending then return end
    local balance = read(core.inventory.get_gold)
    if type(balance) == "number" then
        pending = {balance = balance, check_at = now + 0.1, expires = now + 2}
    end
end

function M.loot_item(slot)
    if M.running and read(core.game_ui.get_loot_is_gold, slot) == true then
        M.expect_loot(require("common/izi_sdk").now())
    end
    return core.input.loot_item(slot)
end

return M
