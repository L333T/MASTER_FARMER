-- ============================================================================
-- Auto Dungeon - engagement.lua: who the tank is actually fighting, and who
-- the party is actually fighting - stricter than field.lua's broad "engaged"
-- (used for the pack, the interrupt scan and the assist target, which keep
-- their existing, looser semantics; see field.observe_enemies). DPS rotation
-- prompt, 2026-12-01.
-- ============================================================================
local M = {}
local function safe(fn, ...)
    if type(fn) ~= "function" then return end
    local ok, value = pcall(fn, ...)
    if ok then return value end
end
local function unit(u, method, ...)
    if u and safe(u.is_valid, u) == true then return safe(u[method], u, ...) end
end
local function alive(u)
    return unit(u, "is_dead_or_ghost") == false
end

--- The tank currently holds this enemy's aggro. Prefers the enemy's current victim; when
--- that is unavailable, corroborates with get_threat_situation (is_tanking, or a documented
--- status of 2 or 3). A current victim known to be someone else is decisive either way - the
--- tank having selected the enemy, a nonzero threat percentage, or a spell aimed at the tank
--- are none of them, by themselves, enough.
function M.tank_attacking(tank, enemy)
    if not alive(enemy) or unit(enemy, "is_in_combat") ~= true then return false end
    local tank_id = unit(tank, "get_guid")
    if not tank_id then return false end
    local victim = unit(unit(enemy, "get_target"), "get_guid")
    if victim ~= nil then return victim == tank_id end
    local threat = unit(tank, "get_threat_situation", enemy)
    if type(threat) ~= "table" then return false end
    return threat.is_tanking == true or threat.status == 2 or threat.status == 3
end

--- The enemy is fighting a party member right now: its current victim or active spell
--- target is in the roster (`member_ids`, a set of GUIDs). A known victim outside the roster
--- is decisive - no fallback to threat against some other member - and a generic combat
--- flag or a nil victim is not evidence by itself.
function M.party_engaged(enemy, member_ids)
    if not alive(enemy) or unit(enemy, "is_in_combat") ~= true then return false end
    local victim = unit(unit(enemy, "get_target"), "get_guid")
    if victim ~= nil then return member_ids[victim] == true end
    local cast_victim = unit(unit(enemy, "get_active_spell_target"), "get_guid")
    return cast_victim ~= nil and member_ids[cast_victim] == true
end

--- How many currently confirmed hostiles are attacking the tank. Deduplicated by GUID -
--- the same enemy can appear twice in a caller's snapshot (e.g. field.observe_enemies'
--- pack rebuilt mid-list), and counting it twice would push a 2-attacker pull over a
--- threshold it never actually reached (audit 2026-12-01, item 3).
function M.tank_attacker_count(tank, enemies)
    local n, seen = 0, {}
    for _, enemy in ipairs(enemies or {}) do
        local guid = unit(enemy, "get_guid")
        if guid and not seen[guid] and M.tank_attacking(tank, enemy) then
            seen[guid] = true
            n = n + 1
        end
    end
    return n
end

--- The DPS mode a tank-attacker count selects: 0 or unknown -> "none" (existing combat
--- only - no configured AoE, no new pull); 1 -> "single"; 2 -> "multi" (an eligible area
--- spell needs at least 2 safe hits); 3+ -> "multi3" (as "multi", and an AXIOM reposition
--- for a player-centered spell that would reach at least 3 may be worth it).
function M.mode(count)
    count = tonumber(count) or 0
    if count <= 0 then return "none" end
    if count == 1 then return "single" end
    if count == 2 then return "multi" end
    return "multi3"
end

return M
