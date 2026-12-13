-- A selectable combat catalog, separate from the full book used for heal estimates.
local M = {}
local offensive = {damage=true, execute=true, opener=true, finisher=true, filler=true,
    debuff=true, aoe=true, control=true, interrupt=true, purge=true,
    cooldown=true, resource=true, defensive=true, cbuff=true, seal=true}
local self_roles={resource=true,defensive=true,cbuff=true,seal=true,cooldown=true}
-- 0.67.0 (audit C2): area geometry the shared class catalog leaves out. Flamestrike had no `r`, so the area
-- dispatcher skipped it and it was never cast. 8 yd (the Classic ground circle, as Blizzard): an 8 yd veto
-- circle also keeps a sheep / unpulled mob safe if the client's real circle is smaller (mage_data says 5).
M.GEOMETRY = { ["Flamestrike"] = { r = 8, n = 3 } }

function M.build(book, definitions, ranks, inspect, healing)
    local rules, rank_by_id, families = {}, {}, {}
    for _, row in ipairs(definitions) do
        local role = row[2]
        if offensive[role] or role == "heal" or role == "totem" then
            local prior = rules[row[1]]
            if prior then
                -- The same spell name can appear under two roles (e.g. Whirlwind as
                -- both "aoe" and "damage"); keep this later row's role/self/slot but
                -- don't let it silently discard geometry only the earlier row defined
                -- (audit 2026-12-01, item 2).
                if row.ground == nil then row.ground = prior.ground end
                if row.center == nil then row.center = prior.center end
                if row.r == nil then row.r = prior.r end
                if row.n == nil then row.n = prior.n end
                if row.cone == nil then row.cone = prior.cone end
            end
            rules[row[1]] = row
        end
    end
    for _, row in ipairs(ranks) do rank_by_id[row[1]] = row[3] end
    for _, row in ipairs(book) do
        local rule = rules[row.name]
        if healing[row.id] then rule = {row.name, "heal"} end
        local extra = rule and M.GEOMETRY[row.name]
        if rule then
            local blocked, tooltip_rank, base = inspect(row.id)
            if not blocked then
                local rank = tooltip_rank or rank_by_id[row.id] or rank_by_id[base] or 0
                local family = families[row.name]
                if not family then family = {}; families[row.name] = family end
                family[#family+1] = {id=row.id, name=row.name, rank=rank,
                    section=rule[2] == "heal" and "healing" or rule[2] == "totem" and "totems" or "damage",
                    slot=rule.slot, self=rule.self == true or self_roles[rule[2]] == true and not rule.enemy,
                    -- geometry metadata carried through from data/class_spells.lua, for
                    -- M.footprint below (ground circle / player-centered circle only -
                    -- cones, melee cleaves and totem-centered effects are unsupported)
                    ground=rule.ground == true, center=rule.center, radius=rule.r or (extra and extra.r),
                    min_hits=rule.n or (extra and extra.n), cone=rule.cone == true}
            end
        end
    end
    local list, selected, replacement = {}, {}, {}
    for _, family in pairs(families) do
        table.sort(family, function(a,b)
            return a.rank > b.rank or a.rank == b.rank and a.id > b.id
        end)
        local highest = family[1]
        local first_rank
        if highest.rank ~= 1 then
            for _, row in ipairs(family) do if row.rank == 1 then first_rank = row end end
        end
        for _, row in ipairs(family) do
            local keep = row == highest or row == first_rank
            -- Rank 1 that is also the highest learned rank needs only one entry.
            if keep then
                row.label = row.name .. (row ~= highest and " (Rank 1)" or "")
                list[#list+1], selected[row.id] = row, row
            end
            replacement[row.id] = keep and row.id or highest.id
        end
    end
    table.sort(list, function(a,b)
        return a.name < b.name or a.name == b.name and a.rank > b.rank
    end)
    return list, selected, replacement
end

--- The spell's verified AoE footprint, or nil for anything not yet supported
--- (a cone, a melee cleave/next-swing hit, a totem-centered burn, or a plain
--- single-target spell). A catalog `role` of "aoe" alone is not evidence of
--- how a spell lands - only `ground` (ground circle) or `center == "self"`
--- (player-centered circle), from data/class_spells.lua, are.
function M.footprint(row)
    if not row or row.cone then return nil end
    if row.ground then return "ground_circle" end
    if row.center == "self" then return "player_circle" end
    return nil
end

local FRIENDLY_BUFF = {
    ["Arcane Intellect"] = true, ["Power Word: Fortitude"] = true, ["Divine Spirit"] = true,
    ["Shadow Protection"] = true, ["Fear Ward"] = true, ["Mark of the Wild"] = true, ["Thorns"] = true,
}

function M.buffs(book, definitions, ranks)
    local wanted, best, families, rank_by_id = {}, {}, {}, {}
    for _, rule in ipairs(definitions) do
        if rule[2] == "buff" then wanted[rule[1]] = rule end
    end
    for _, row in ipairs(ranks) do rank_by_id[row[1]] = row[3] end
    for _, row in ipairs(book) do
        local rule = wanted[row.name]
        if rule then
            local family = families[row.name] or {}
            family[#family + 1] = row.id
            families[row.name] = family
            local rank = rank_by_id[row.id] or 0
            local previous = best[row.name]
            if not previous or rank > previous.rank or (rank == previous.rank and row.id > previous.id) then
                best[row.name] = { id = row.id, name = row.name, rank = rank, auras = family,
                    party = FRIENDLY_BUFF[row.name] == true or rule.g == "blessing", group = rule.g }
            end
        end
    end
    -- 0.72.0: every rank of the class (not only the learned ones), so buff_rank.covered can read a party member's
    -- higher rank from a higher-level caster
    local result = { list = {}, ranks = {}, rank_of = rank_by_id }
    for _, row in pairs(best) do
        result[row.id] = row
        result.list[#result.list + 1] = row
        for _, id in ipairs(row.auras) do result.ranks[id] = row.id end
    end
    table.sort(result.list, function(a, b) return a.name < b.name end)
    return result
end

-- There can only be one deployed totem per element. Preserve priority order.
function M.totems(order, slots)
    local result, seen = {}, {}
    for _, id in ipairs(order or {}) do
        local slot = slots[id]
        if slot and not seen[slot] then result[#result+1], seen[slot] = id, true end
    end
    return result
end

return M
