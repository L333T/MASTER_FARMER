-- ============================================================================
-- Master Farmer - Polestar Questing
-- quest/party_assist.lua - a party member's fight (quest.party_tick)
-- ============================================================================
-- 0.1.70 (simplification): moved out of quest/engine.lua unchanged, as the 0.1.62 parts were. Polestar Questing is a
-- solo product with no Leader / Follower roles (those are Polestar Party): in a party it helps a member who is fighting
-- (that member's live target, if it is engaged and attackable), defends itself, and otherwise keeps questing - it never
-- follows or waits for anyone. Each character reads only its own party frames, target and combat state, so one that
-- walks ahead or finishes a step first never holds the other. P.install(E) runs once, where the code stood.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local TK, quest, safe, targeting, movement, state = E.TK, E.quest, E.safe, E.targeting, E.movement, E.state
    local release_combat, engage, fight_unit, fight_back = E.release_combat, E.engage, E.fight_unit, E.fight_back

TK.party = {}

local function party_alive(unit)
    return unit and safe(function() return unit:is_valid() end) == true
        and safe(function() return unit:is_dead_or_ghost() end) == false
end

function quest.party_tick(player)
    local party = TK.party
    local frames = safe(function() return core.object_manager.get_party_frames() end)
    local ally, nearest, target, target_ally_distance
    for _, member in ipairs(type(frames) == "table" and frames or {}) do
        if party_alive(member) then
            local distance = safe(function() return player:distance_to(member) end)
            if type(distance) == "number" then
                if not nearest or distance < nearest then ally, nearest = member, distance end
                if safe(function() return member:is_in_combat() end) == true
                    and (not target_ally_distance or distance < target_ally_distance) then
                    local enemy = safe(function() return member:get_target() end)
                    if party_alive(enemy) and safe(function() return player:can_attack(enemy) end) == true
                        and targeting.engaged(enemy) then
                        target, target_ally_distance = enemy, distance
                    end
                end
            end
        end
    end

    local roster = not ally and safe(function() return core.object_manager.get_party_members() end)
    if not ally and not (type(roster) == "table" and #roster > 0) then
        if party.active then release_combat() end
        party.active, party.following = nil, nil
        return false
    end
    -- 0.1.32 (audit QL-01): a party no longer takes over the quest tick. Polestar Questing is a solo product: it helps a
    -- member who is fighting and defends itself, and otherwise keeps questing. The old follow / "Holding near ally" /
    -- "Waiting for an ally" branch held the guide for as long as anyone was in the party (two bots waited on each other
    -- forever, and a member out of sight held a solo player). Party play is the Polestar Party product.
    local guid = target and safe(function() return target:get_guid() end)
    local defending = not guid and (safe(function() return player:is_in_combat() end) == true
        or (type(targeting.attackers) == "function" and targeting.attackers(player) > 0))
    if not guid and not defending then
        if party.following then movement.nav_stop() end
        if party.active then release_combat() end
        party.active, party.following = nil, nil
        return false
    end
    local gathering = package.loaded["gathering"]
    if gathering then gathering.cancel() end
    if not party.active then
        release_combat()
        party.active = true
    end
    if party.following then movement.nav_stop() end
    party.following = nil
    if guid then
        if guid ~= state.target.guid or state.target.kind ~= "kill" then
            engage(player, target, "Party: assisting")
        else
            fight_unit(player, target, "Party: assisting")
        end
        return true
    end
    fight_back(player, "Party: defending")
    return true
end

    return {}
end

return P
