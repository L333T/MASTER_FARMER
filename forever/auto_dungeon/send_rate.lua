-- Auto Dungeon 0.59.0 SEND GUARD (user 2026-12-06: "Mage engine causing disconnection").
-- The game server drops a client that floods it. Four of our calls could go out on EVERY frame (60+ a second) while a
-- condition did not settle, and the Mage engine reaches all four:
--   look_at      encounter.face_position: after 0.6 s of turning, core.input.look_at each frame until the heading was
--                within 35 deg - a point under the player (no heading), a stun or a lagging rotation never got there;
--   turn         movement_handler:look_at_position, the same loop before 0.6 s;
--   nav_stop     navigation.release: the AXIOM client's stop on every call until the walk read idle (the engine
--                releases every tick while it holds for a cast) - spaced per walk in navigation.lua, counted here;
--   cancel       mage_engine stop_channel: core.input.cancel_spells;
--   cast         every engine send (spell queue / izi cast).
-- M.allow(kind, now) answers whether one may go now: at most one per GAP[kind] seconds. A refusal is not an error -
-- the caller simply tries again on a later tick. Every answer is counted into the session log's rate line.
local M = {}

M.GAP = {look_at = 0.3, turn = 0.15, nav_stop = 0.25, cancel = 1.0, cast = 0.2}

local last, counter = {}, nil

--- counter(kind, held): session_log.count, optional.
function M.bind(fn) counter = fn end

function M.allow(kind, now)
    now = tonumber(now) or 0
    local gap = M.GAP[kind] or 0
    local at = last[kind]
    if at and now >= at and now - at < gap then
        if counter then pcall(counter, kind, true) end
        return false
    end
    last[kind] = now
    if counter then pcall(counter, kind, false) end
    return true
end

--- Counts a send that is spaced elsewhere (navigation's per-walk stop gap) for the session log's rate line.
function M.note(kind)
    if counter then pcall(counter, kind, false) end
end

--- Seconds until `kind` may go again (0 = now).
function M.wait(kind, now)
    local at = last[kind]
    if not at then return 0 end
    local left = (M.GAP[kind] or 0) - ((tonumber(now) or 0) - at)
    return left > 0 and left or 0
end

function M.reset() last = {} end

return M
