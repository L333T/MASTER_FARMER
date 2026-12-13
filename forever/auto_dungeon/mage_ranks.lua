-- ============================================================================
-- mage_ranks.lua - Auto Dungeon 0.75.0 (user 2026-12-12: "player class Mage: Use the enabled spells for MAX DPS,
-- enable the use of all spell ranks to help with mana conservation while still doing as much DPS as possible.")
-- ============================================================================
-- Log 2026-12-12 19:45-19:56 (0.74.0, level 37 Frost Mage, Scarlet Monastery): Arcane Explosion was cast 71 times at
-- RANK 1 (40 of them for 2 hits) - the fixed Rank 1 rule of 0.71.0 threw away most of the area damage - while the
-- single-target spells always went at the top rank and mana sank to 7-20 % in several fights.
--
-- One rank per cast, highest DPS first, as cheap as the fight allows:
--   1. kill shot (one target): the cheapest rank whose damage already kills the target (x KILL_MARGIN) - the
--      target dies just the same, the mana of the bigger rank is kept;
--   2. mana budget: the HIGHEST rank whose casts for our SHARE of the pack's remaining health fit the mana above
--      RESERVE - full DPS whenever the mana lasts the fight, a step down only when it would not;
--   3. no damage figures (tooltip unread): mana tiers.
-- Never below FLOOR of the ranks (a rank 1 Frostbolt at level 37 is no DPS), except a kill shot.
-- Pure: main.lua hands in what it reads (update) and the engine wrapper / aoe_dispatch ask pick().
--
-- 0.79.0 (user 2026-12-13: "Keep the use of lower rank spells and cast lower rank spells for mana pool management when
-- player mana pool is =< 25%"): above LOW_PCT mana every cast goes at the TOP rank (the Polestar rotation's full DPS),
-- except the kill shot (a cheaper rank that still kills costs no damage). At or below LOW_PCT the mana budget and the
-- low-mana tiers step the rank down, never below FLOOR of the ranks.
local M = {}

M.SHARE = 0.35          -- our part of the pack's damage in a 5-man group
M.RESERVE = 0.10        -- mana kept back for Frost Nova / Blink / Counterspell / Ice Block
M.KILL_MARGIN = 1.15    -- tooltip damage is an average: a kill shot needs this much over the target's health
M.FLOOR = 0.5           -- never below this part of the learned ranks (rounded up)
M.LOW_PCT = 25          -- 0.79.0: lower ranks only at or below this mana %
M.TIERS = { { 20, 1 }, { 10, 2 }, { 0, 3 } }   -- at or below LOW_PCT: { mana % at or above, ranks below the top }

M.enabled, M.ctx = false, nil

--- ctx = { mana, mana_max, pack_hp (current health of the enemies we fight), target_hp, pack_n,
---         damage = function(id) -> tooltip damage per target or nil, cost = function(id) -> mana or nil }
function M.update(enabled, ctx)
    M.enabled, M.ctx = enabled == true, ctx
end

function M.floor_index(n)
    return math.max(1, math.ceil(n * M.FLOOR))
end

--- ranks: learned rank ids, lowest first. hits: enemies the cast reaches (1 for single target).
--- Returns the id to cast and why: "top" | "kill" | "budget" | "floor" | "tier" | "off".
function M.pick(ranks, hits, ctx)
    ctx = ctx or M.ctx
    local n = type(ranks) == "table" and #ranks or 0
    if n == 0 then return nil, "off" end
    if n == 1 or not M.enabled or type(ctx) ~= "table" then return ranks[n], "off" end
    hits = math.max(1, tonumber(hits) or 1)
    local floor = M.floor_index(n)
    local function dmg(i)
        local d = type(ctx.damage) == "function" and ctx.damage(ranks[i])
        return type(d) == "number" and d > 0 and d * hits or nil
    end
    local function cost(i)
        local c = type(ctx.cost) == "function" and ctx.cost(ranks[i])
        return type(c) == "number" and c > 0 and c or nil
    end
    if hits == 1 and type(ctx.target_hp) == "number" and ctx.target_hp > 0 then
        for i = 1, n do
            local d = dmg(i)
            if d and d >= ctx.target_hp * M.KILL_MARGIN then return ranks[i], i == n and "top" or "kill" end
        end
    end
    local mana, mana_max = tonumber(ctx.mana) or 0, tonumber(ctx.mana_max) or 0
    local pct = mana_max > 0 and mana * 100 / mana_max or 100
    if pct > M.LOW_PCT then return ranks[n], "top" end          -- 0.79.0: full rank above 25 % mana
    local spare = mana - mana_max * M.RESERVE
    if type(ctx.pack_hp) == "number" and ctx.pack_hp > 0 and mana_max > 0 then
        local known = true
        for i = n, floor, -1 do
            local d, c = dmg(i), cost(i)
            if not d or not c then known = false break end
            if spare > 0 and math.ceil(ctx.pack_hp * M.SHARE / d) * c <= spare then
                return ranks[i], i == n and "top" or "budget"
            end
        end
        if known then return ranks[floor], "floor" end
    end
    for _, tier in ipairs(M.TIERS) do
        if pct >= tier[1] then return ranks[math.max(floor, n - tier[2])], tier[2] == 0 and "top" or "tier" end
    end
    return ranks[floor], "tier"
end

return M
