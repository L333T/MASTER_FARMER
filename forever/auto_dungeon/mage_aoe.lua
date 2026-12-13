-- Auto Dungeon 0.71.0 - Mage area spells: mana-saving ranks and complete Blizzard channels.
-- (user 2026-12-12: "Manage the players Mana Pool by using Rank 1 Blizzard and Arcane Explosion. Check Blizzard casting
-- logic, when Channeling the blizzard spell ensure the player and cast position is in the best location, Ensure the
-- spell casts completely. DO NOT waste mana by casting a partial blizzard spell.")
--
--   * Ranks: with the Spells tab box on (default), Blizzard and Arcane Explosion go out at their LOWEST learned rank
--     (rank ids: mage_data.lua, the same lists the Mage engine uses). The area spells are cast by aoe_dispatch.lua; the
--     shared engine's own copies are held (quest_rotation.set_owned_area) so it never casts a high rank beside them.
--   * Blizzard is paid in full when the channel starts; a channel that is cut short wastes that mana. It is started
--     only when the whole 8 s can run (blizzard_gate): the tank stands still (its pack stays in the circle), no enemy
--     is on the Mage within ESCAPE_YD (the Mage would have to move), the Mage stands outside the circle by CLEAR_YD and
--     inside the tank's leash (no follow / leash walk will start), and at least min_hits covered enemies have health
--     to take the whole channel (MIN_HP). A Mage standing in the circle steps out first (aoe_dispatch).
--   * While it channels: an interrupt of ours does not break it except for a dangerous cast (protects_channel), and a
--     circle that empties for a moment (enemies walking through) is cancelled only after EMPTY_GRACE_S
--     (aoe_dispatch.ground_channel_veto). An unsafe circle (a sheep / unpulled enemy inside) still stops at once.
--   * Every channel is followed to its end and logged: full (>= FULL_S) or partial with the reason.
-- Pure decisions; main.lua / aoe_dispatch.lua pass what they read.
local M = {}

M.FAMILIES = {
    blizzard = { 10, 6141, 8427, 10185, 10186, 10187 },
    arcane_explosion = { 1449, 8437, 8438, 8439, 10201, 10202 },
}
M.NAMES = { blizzard = "Blizzard", arcane_explosion = "Arcane Explosion" }
M.CHANNEL_S = 8.0       -- Blizzard: 8 ticks over 8 s (the engine's CHANNEL_S table says the same)
M.FULL_S = 7.5          -- a channel that ran this long is complete (the last tick lands at the end)
M.CLEAR_YD = 3          -- stand at least radius + this from the circle's centre
M.ESCAPE_YD = 8         -- an enemy on us this close makes the Mage move (Frost Nova / escape): no channel
M.MIN_HP = 0.30         -- an enemy under this health dies before the channel ends
M.EMPTY_GRACE_S = 2.0   -- an empty circle is kept this long (enemies walking through) before it is cancelled

local by_id = {}
for family, ids in pairs(M.FAMILIES) do
    for index, id in ipairs(ids) do by_id[id] = { family = family, rank = index } end
end

--- family name and rank (1-based) of a spell id, nil for anything else
function M.family_of(id)
    local row = by_id[tonumber(id) or -1]
    if row then return row.family, row.rank end
end

--- The id to cast for `id`: with rank1 on, the lowest rank of its family that learned(id) confirms; otherwise (or for
--- any other spell, or when no rank answers) `id` itself.
function M.cast_rank(id, learned, rank1)
    local family = M.family_of(id)
    if not family or rank1 ~= true or type(learned) ~= "function" then return id end
    for _, rank_id in ipairs(M.FAMILIES[family]) do
        if learned(rank_id) == true then return rank_id end
    end
    return id
end

--- May a Blizzard start now so that it channels to the end? g = { tank_moving, attackers_near (enemies targeting us
--- within ESCAPE_YD), center_yd (2D yd from us to the centre), radius, leash_ok, covered_hp = { health fractions of
--- the covered enemies }, min_hits, impaired }. Returns true, or false and a short reason.
function M.blizzard_gate(g)
    if g.impaired then return false, "impaired" end
    if g.tank_moving == true then return false, "tank_moving" end
    if (tonumber(g.attackers_near) or 0) > 0 then return false, "enemy_on_me" end
    if g.leash_ok == false then return false, "outside_leash" end
    if type(g.center_yd) == "number" and type(g.radius) == "number" and g.center_yd < g.radius + M.CLEAR_YD then
        return false, "inside_circle"
    end
    local healthy = 0
    for _, h in ipairs(g.covered_hp or {}) do
        if type(h) == "number" and h >= M.MIN_HP then healthy = healthy + 1 end
    end
    if healthy < (tonumber(g.min_hits) or 2) then return false, "pack_dying" end
    return true
end

-- channel lifecycle ---------------------------------------------------------------------------------------------
local live = nil          -- { id, at, center, hits, seen } while our Blizzard channel is expected / running
local cancel_reason = nil

function M.started(id, now, hits, mana_pct)
    live = { id = id, at = now, hits = hits, mana_pct = mana_pct, seen = false }
    cancel_reason = nil
end

--- our own cancel of the running channel (logged as the reason of a partial channel)
function M.cancelled(reason) cancel_reason = reason end

--- true while a Blizzard of ours channels (an interrupt then waits unless the cast is dangerous)
function M.protects_channel(channelling)
    return live ~= nil and live.seen == true and channelling == true
end

--- Called every update tick. channelling: our channel state; channel_id: the spell we channel (nil when unknown).
--- Returns nil, or once per channel when it ended: { id, elapsed, full, reason, hits, mana_pct } (or
--- { never = true } when the cast never started channelling within 1.5 s).
function M.tick(now, channelling, channel_id)
    if not live then return nil end
    if channelling == true and (channel_id == nil or M.family_of(channel_id) == "blizzard") then
        live.seen = true
        return nil
    end
    if not live.seen then
        if now - live.at > 1.5 then
            local out = { id = live.id, never = true, hits = live.hits, reason = cancel_reason or "never_channelled" }
            live, cancel_reason = nil, nil
            return out
        end
        return nil
    end
    local elapsed = now - live.at
    local full = elapsed >= M.FULL_S
    local out = { id = live.id, elapsed = elapsed, full = full, hits = live.hits, mana_pct = live.mana_pct,
        reason = full and "complete" or (cancel_reason or "ended_early") }
    live, cancel_reason = nil, nil
    return out
end

function M.active() return live ~= nil end
function M.reset() live, cancel_reason = nil, nil end

return M
