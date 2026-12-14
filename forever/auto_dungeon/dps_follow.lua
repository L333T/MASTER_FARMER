-- ============================================================================
-- Auto Dungeon - dps_follow.lua (0.86.0)
-- User 2026-12-14: "Edit following logic to follow a DPS, If your class is a casting class then follow a casting DPS,
-- if class is a melee class then follow a melee DPS."
-- ============================================================================
-- Pure: the caller (main.lua) hands in the party, our own kind and a guarded unit() reader.
--   * our kind: "melee" for a melee / hybrid profile (Warrior, Rogue, Retribution, Feral, Enhancement ...), "caster"
--     for every other damage or healing profile; a tank profile follows nobody here (main.lua keeps its own rules).
--   * a party member is a DPS when the game gave it the DAMAGER role (game_object:get_group_role() == 2), or no
--     role at all (-1 / nil) and it is neither a tank nor a healer (is_tank / is_healer, IZI unit extensions).
--   * its kind: by class (get_class: 1 Warrior, 4 Rogue, 2 Paladin = melee; 3 Hunter, 5 Priest, 8 Mage, 9 Warlock =
--     caster/ranged). Shaman (7) and Druid (11) can be either: their kind is SEEN in fights - standing within
--     MELEE_SEEN_YD of their target = melee, RANGED_SEEN_YD or farther = caster - and kept per GUID. Not seen yet:
--     not chosen.
--   * the chosen DPS: same kind as ours, alive, within MAX_YD; the one followed last stays while it qualifies
--     (no switching back and forth), else the nearest.
-- Nothing matches: nil - main.lua follows the tank as before.
local M = {}

M.MAX_YD = 120
M.MELEE_SEEN_YD, M.RANGED_SEEN_YD = 6, 12
M.CLASS_KIND = { [1] = "melee", [2] = "melee", [4] = "melee", [3] = "caster", [5] = "caster", [8] = "caster",
    [9] = "caster" }
M.HYBRID = { [7] = true, [11] = true }

local seen = {}          -- guid -> "melee" / "caster" (hybrids, from fights)
local current = nil      -- guid of the DPS followed last

function M.reset() seen, current = {}, nil end

--- our own kind from the profile role (profiles.select): nil for a tank (no DPS following)
function M.own_kind(role)
    if role == nil then return nil end
    if role == "melee" or role == "hybrid" then return "melee" end
    return "caster"
end

local function d2(a, b) return (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2 end

--- is `ally` a damage dealer? unit(u, method) is the caller's guarded reader
function M.is_dps(unit, ally)
    local role = unit(ally, "get_group_role")
    if role == 2 then return true end
    if role == 0 or role == 1 then return false end
    return unit(ally, "is_tank") ~= true and unit(ally, "is_healer") ~= true
end

--- record what a hybrid is doing in a fight (called for every member each update)
function M.observe(unit, alive, ally)
    local guid = unit(ally, "get_guid")
    if not guid or not M.HYBRID[unit(ally, "get_class")] then return end
    if unit(ally, "is_in_combat") ~= true then return end
    local target = unit(ally, "get_target")
    if not (alive and alive(target)) then return end
    local a, b = unit(ally, "get_position"), unit(target, "get_position")
    if type(a) ~= "table" or type(b) ~= "table" then return end
    local yd = math.sqrt(d2(a, b))
    if yd <= M.MELEE_SEEN_YD then seen[guid] = "melee"
    elseif yd >= M.RANGED_SEEN_YD then seen[guid] = "caster" end
end

--- the kind of a party member, or nil while unknown
function M.kind_of(unit, ally)
    local class = unit(ally, "get_class")
    if M.CLASS_KIND[class] then return M.CLASS_KIND[class] end
    if M.HYBRID[class] then return seen[unit(ally, "get_guid")] end
    return nil
end

--- The DPS to follow, or nil. members: party units (index 1 may be us; `me_guid` is skipped).
function M.pick(unit, alive, members, origin, kind, me_guid)
    if not kind or type(origin) ~= "table" then current = nil return nil end
    local best, best_d, kept = nil, nil, nil
    for _, ally in ipairs(members or {}) do
        local guid = unit(ally, "get_guid")
        local pos = unit(ally, "get_position")
        if guid and guid ~= me_guid and type(pos) == "table" and (not alive or alive(ally))
            and M.is_dps(unit, ally) and M.kind_of(unit, ally) == kind then
            local d = d2(origin, pos)
            if d <= M.MAX_YD ^ 2 then
                if guid == current then kept = ally end
                if not best_d or d < best_d then best, best_d = ally, d end
            end
        end
    end
    local chosen = kept or best
    current = chosen and unit(chosen, "get_guid") or nil
    return chosen
end

M._seen = function() return seen end
return M
