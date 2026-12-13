-- ============================================================================
-- buff_rank.lua - Auto Dungeon 0.72.0 (user 2026-12-12: "If a player has a more powerful buff of the same type then
-- do not attempt to cast a lower rank buff on self or a party member.")
-- ============================================================================
-- main.lua's support() used to ask only buff_up(<the ranks WE know>). A party member carrying a higher rank (from a
-- higher-level caster) or the group version (Arcane Brilliance, Prayer of Fortitude, Gift of the Wild, Greater
-- Blessing ...) answered false, so our lower rank was sent and refused by the game ("A more powerful spell is already
-- active") - every 3 s. This reads the member's auras once (game_object:get_buffs(): buff_name, buff_id) and decides.
-- Pure: the caller hands in the aura rows and the rank table (data/tbc_spells: { id, level, rank }).
local M = {}

--- 0.74.0: a party buff of ours with fewer seconds than this left is renewed out of combat (main.lua support())
M.REFRESH_S = 60

--- the group / greater version of a single-target buff: it holds the same stat, at least as strong
M.STRONGER = {
    ["Arcane Intellect"] = { "Arcane Brilliance" },
    ["Power Word: Fortitude"] = { "Prayer of Fortitude" },
    ["Divine Spirit"] = { "Prayer of Spirit" },
    ["Shadow Protection"] = { "Prayer of Shadow Protection" },
    ["Mark of the Wild"] = { "Gift of the Wild" },
    ["Blessing of Might"] = { "Greater Blessing of Might" },
    ["Blessing of Wisdom"] = { "Greater Blessing of Wisdom" },
    ["Blessing of Kings"] = { "Greater Blessing of Kings" },
    ["Blessing of Sanctuary"] = { "Greater Blessing of Sanctuary" },
    ["Blessing of Light"] = { "Greater Blessing of Light" },
    ["Blessing of Salvation"] = { "Greater Blessing of Salvation" },
}

--- 0.74.0 (user 2026-12-12: "Correct the issue player attempting to cast lower rank of ANY buff"; log 19:00-19:16:
--- "Fleeing: frost_armor" sent 20+ times while Ice Armor was up - flee.lua asked only for its own Frost Armor ids):
--- one-at-a-time self buffs, weakest first. A member at the same place or later in its group on the unit counts
--- as that type being up (Ice Armor up: no Frost Armor); an earlier one does not (Frost Armor up: Ice Armor is cast).
M.GROUPS = {
    armor = { "Frost Armor", "Ice Armor", "Mage Armor", "Molten Armor" },
    warlock_armor = { "Demon Skin", "Demon Armor", "Fel Armor" },
}
M.GROUP_OF, M.GROUP_AT = {}, {}
for _, names in pairs(M.GROUPS) do
    for at, name in ipairs(names) do M.GROUP_OF[name], M.GROUP_AT[name] = names, at end
end

--- does a buff of the same type, at least as strong as rank `rank` of `name`, already sit on the unit?
--- auras: get_buffs() rows; rank_of: spell id -> rank. Returns covered, reason, held id, held rank.
--- Same name with a LOWER known rank is not covered (ours replaces it). Same name with an unknown rank counts as
--- covered: its strength cannot be read, and a refused cast every 3 s is the defect this prevents.
function M.covered(auras, name, rank, rank_of)
    if type(auras) ~= "table" or type(name) ~= "string" then return false end
    local group, sibling = {}, {}
    for _, other in ipairs(M.STRONGER[name] or {}) do group[other] = true end
    for at, other in ipairs(M.GROUP_OF[name] or {}) do
        if other ~= name and at >= M.GROUP_AT[name] then sibling[other] = true end
    end
    rank = tonumber(rank) or 0
    for _, aura in ipairs(auras) do
        local held = type(aura) == "table" and aura.buff_name
        if held == name then
            local held_rank = type(rank_of) == "table" and rank_of[aura.buff_id] or nil
            if held_rank == nil then return true, "same_unknown_rank", aura.buff_id end
            if held_rank >= rank then
                return true, held_rank > rank and "stronger_rank" or "same_rank", aura.buff_id, held_rank
            end
        elseif held and group[held] then
            return true, "group_version", aura.buff_id
        elseif held and sibling[held] then
            return true, "same_group:" .. held, aura.buff_id
        end
    end
    return false
end

--- main.lua's support(): is a same-type buff at least as strong already on `ally`? Reads get_buffs() through main's
--- guarded unit() call; writes one buff.skip line per member, spell and reason a minute (log = session_log.event).
M.skips = {}
function M.held(unit, ally, name, rank, rank_of, now, log)
    if type(name) ~= "string" then return false end
    local covered, why, held_id, held_rank = M.covered(unit(ally, "get_buffs"), name, rank, rank_of)
    if not covered then return false end
    local key = tostring(unit(ally, "get_guid")) .. "|" .. name .. "|" .. why
    if type(log) == "function" and (not M.skips[key] or now - M.skips[key] >= 60) then
        M.skips[key] = now
        pcall(log, "buff.skip", { spell = name, rank = rank, target = unit(ally, "get_name"), reason = why,
            held = held_id, held_rank = held_rank })
    end
    return true
end

return M
