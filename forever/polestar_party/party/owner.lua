-- ============================================================================
-- Master Farmer - Polestar Party
-- owner: the single claim on "who may move the player right now" (required as "party/owner")
-- ============================================================================
-- Pure logic. No core calls; the only clock is the `now` argument. Each behaviour that wants to move the player (run from danger,
-- fight, talk to an NPC, regroup with the leader, walk the quest route) claims the owner under its tag and must renew the claim
-- while it keeps moving; a claim that is not renewed lapses by itself, so a behaviour that stops asking never blocks the rest.
--
--   owner.PRIORITY = { flee = 1, combat = 2, interact = 3, regroup = 4, quest = 5 }
--       LOWER NUMBER = HIGHER PRIORITY: flee (1) beats everything, quest (5) yields to everything.
--   owner.CLAIM_TTL = 2          seconds a claim lives without renewal
--   owner.claim(tag, now)        -> boolean
--       true  : the owner is free or lapsed, the caller is the holder (renewal), or the caller's priority is higher than the
--               holder's (preemption: the previous holder is dropped and finds out when its next claim is refused).
--       false : another tag of equal or higher priority holds a live claim (the holder's timer is NOT renewed by the refusal),
--               or the tag is not in PRIORITY, or `now` is not a number. A false answer changes nothing.
--   owner.release(tag)           frees the owner only when `tag` is the holder; anyone else is ignored
--   owner.current([now])         -> tag | nil. Without `now`, the last accepted holder (a lapsed claim is only known to have
--                                   lapsed once a clock is supplied). With `now`, nil when that claim has lapsed.
--   owner.reset()
-- ============================================================================

local owner = {}

owner.PRIORITY = { flee = 1, combat = 2, interact = 3, regroup = 4, quest = 5 }
owner.CLAIM_TTL = 2

local holder = nil          -- tag of the current holder
local renewed_at = nil      -- `now` of the holder's last accepted claim

local function lapsed(now)
    return holder ~= nil and (renewed_at == nil or now - renewed_at >= owner.CLAIM_TTL)
end

function owner.claim(tag, now)
    if type(tag) ~= "string" or owner.PRIORITY[tag] == nil or type(now) ~= "number" then return false end
    if holder ~= nil and lapsed(now) then holder, renewed_at = nil, nil end
    if holder == nil or holder == tag or owner.PRIORITY[tag] < owner.PRIORITY[holder] then
        holder, renewed_at = tag, now
        return true
    end
    return false
end

function owner.release(tag)
    if holder ~= nil and tag == holder then holder, renewed_at = nil, nil end
end

function owner.current(now)
    if holder ~= nil and type(now) == "number" and lapsed(now) then return nil end
    return holder
end

function owner.reset()
    holder, renewed_at = nil, nil
end

return owner
