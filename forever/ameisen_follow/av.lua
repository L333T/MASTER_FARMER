-- ============================================================================
-- Auto BG - av.lua
-- 3.26.0 (user 2026-12-15): Alterac Valley movement.
--   "In Alterac Valley make the first goal getting outside the cave as quickly as
--    possible then using the selected mount to follow a raid member that is in
--    front of the player moving toward a Alterac Valley Goal."
-- ============================================================================
--   CAVE: the side's start cave (battleground start point, CAVE_YD around it).
--     Gates open (no Preparation) and still in the cave (indoors, or within
--     CAVE_NEAR_YD of the start) -> pvp.lua walks to the AV goal through AXIOM
--     (the walk out of the cave is the first leg of that route); nothing else
--     (rest, healing others, following) runs before the player is out.
--   GOAL: the enemy base for our side (get_battlefield_arena_faction 1 Alliance,
--     0 Horde) - the push every raid member is heading for.
--   LEAD: a living raid member IN FRONT (nearer the goal than us by AHEAD_MIN_YD)
--     that is MOVING TOWARD the goal (its velocity points at the goal within
--     TOWARD_MIN, or it moved within the scan's moving window). Scored by allies
--     around it, then nearness to us. Kept LEAD_KEEP_S while it stays in front
--     and does not turn back for longer than TURN_S.
--   MOUNT: out of the cave, outdoors, out of combat, no enemy within MOUNT_CLEAR_YD,
--     the trip to the goal over "Mount over (yd)" and not mounted yet: pvp.lua walks
--     toward the goal (the leader's own way) with the trip length (mount.hint_trip),
--     so the walk carries mount = true - AXIOM stops at its first outdoor get-on
--     point (mount_here) and mount.ride_tick casts the chosen / preferred mount
--     (never a walk Auto BG stops: the 3.16.0 rule). Mounted, the leader is followed.
-- Everything here reads positions the scan already has; the only game calls are
-- core.get_map_id and core.game_ui.get_battlefield_arena_faction (both declared,
-- already used by pvp.lua / bg.lua). Movement stays in navsm (AXIOM).
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")

local A = {}
local m = follow.m

A.MAP_ID = 30
-- the battleground start points (AV template: Alliance start / Horde start)
A.START = {
    [1] = { x = 873.0, y = -491.3, z = 96.5 },      -- Alliance: Stormpike cave
    [0] = { x = -1437.7, y = -610.1, z = 51.2 },    -- Horde: Frostwolf cave
}
-- the goal for each side: the enemy base (the same points as pvp.lua BG_DEST[30])
A.GOAL = {
    [1] = { x = -1432.88, y = -316.0, z = 89.6 },   -- Alliance -> Frostwolf Keep
    [0] = { x = 837.30, y = -370.1, z = 29.78 },    -- Horde -> Dun Baldar
}
A.CAVE_YD = 150          -- indoors within this of the start = still in the cave
A.CAVE_NEAR_YD = 40      -- within this of the start = still in the cave (indoors or not)
A.CAVE_MAX_S = 150       -- a cave run that never ends (no way out found) gives up
A.AHEAD_MIN_YD = 5
A.TOWARD_MIN = 0.5       -- cos of the angle between its velocity and the way to the goal
A.MOVE_MIN = 1.5         -- yd/s: moving
A.LEAD_MAX_YD = 150
A.LEAD_KEEP_S = 15
A.TURN_S = 4
A.MOUNT_CLEAR_YD = 30

local st = { cave_since = nil, cave_done = false, match = nil, lead_guid = nil, lead_since = -1e9,
    turn_t = nil, out_logged = false }
A._st = st

local function flat(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end
A.flat = flat

--- In Alterac Valley now?
function A.active()
    local ok, map = pcall(core.get_map_id)
    return ok and tonumber(map) == A.MAP_ID
end

--- Our side: 1 Alliance, 0 Horde, nil unknown.
function A.side()
    local ok, f = pcall(core.game_ui.get_battlefield_arena_faction)
    if ok and (f == 0 or f == 1) then return f end
    return nil
end

function A.goal() local s = A.side() return s ~= nil and A.GOAL[s] or nil end
function A.start() local s = A.side() return s ~= nil and A.START[s] or nil end

--- A new match (bg.match_no changed) starts the cave run again.
function A.match(key)
    if key ~= st.match then
        st.match, st.cave_since, st.cave_done, st.lead_guid, st.turn_t, st.out_logged = key, nil, false, nil, nil, false
    end
end

--- True while the player should be walking out of the start cave.
--- `prep` = the Preparation aura is on (gates shut: nothing to do yet).
function A.in_cave(me, t, prep)
    if st.cave_done or prep or not me then return false end
    if m(me, "is_dead") == true or m(me, "is_ghost") == true then return false end
    local p, s = m(me, "get_position"), A.start()
    if not p or not s then return false end
    local d = flat(p, s)
    local indoors = m(me, "is_indoors") == true or m(me, "is_outdoors") == false
    local inside = d <= A.CAVE_NEAR_YD or (indoors and d <= A.CAVE_YD)
    if not inside then
        if st.cave_since and not st.out_logged then
            st.out_logged = true
            ilog.info("AV: out of the cave after %.0f s - following the raid toward the objective", t - st.cave_since)
        end
        st.cave_done = st.cave_since ~= nil
        return false
    end
    st.cave_since = st.cave_since or t
    if t - st.cave_since > A.CAVE_MAX_S then
        st.cave_done = true
        ilog.info("AV: still in the cave after %d s - back to the usual raid following", A.CAVE_MAX_S)
        return false
    end
    return true
end

--- How strongly `a` (a scan row: pos, vx / vy, moving) heads for `goal`: cos of the angle, or nil.
local function toward(a, goal)
    if type(a.vx) ~= "number" or type(a.vy) ~= "number" then return nil end
    local speed = math.sqrt(a.vx * a.vx + a.vy * a.vy)
    if speed < A.MOVE_MIN then return nil end
    local gx, gy = goal.x - a.pos.x, goal.y - a.pos.y
    local gl = math.sqrt(gx * gx + gy * gy)
    if gl <= 0 then return nil end
    return (a.vx * gx + a.vy * gy) / (speed * gl)
end
A._toward = toward

--- The raid member to follow: in front of `mp` and moving toward the goal, or nil.
--- `allies` = pvp's scan rows; `alive` = its alive test.
function A.lead(allies, mp, t, alive)
    local goal = A.goal()
    if not goal or not mp then st.lead_guid = nil return nil end
    local my_left = flat(mp, goal)
    local best, bs, cur = nil, nil, nil
    for _, a in ipairs(allies or {}) do
        if a.party == true and a.pos and (not alive or alive(a.unit)) and (a.dist or 999) <= A.LEAD_MAX_YD then
            local ahead = my_left - flat(a.pos, goal)
            local tw = toward(a, goal)
            local heading = (tw ~= nil and tw >= A.TOWARD_MIN) or (tw == nil and a.moved_recently == true and a.moving == true)
            local key = tostring(a.guid)
            if key == st.lead_guid then
                cur = { row = a, ahead = ahead, tw = tw, ok = ahead >= A.AHEAD_MIN_YD and heading }
            end
            if ahead >= A.AHEAD_MIN_YD and heading then
                local sc = 10 * math.min(a.nearby or 0, 6) + math.min(ahead, 60) * 0.2 - (a.dist or 0) * 0.5
                    + (a.combat and 5 or 0)
                if not bs or sc > bs then best, bs = a, sc end
            end
        end
    end
    -- the followed member is kept while it is still in front and heading for the goal (sticky);
    -- for LEAD_KEEP_S after the pick also through a pause, unless it turned back for TURN_S
    if cur and cur.ok then
        st.turn_t, st.lead_since = nil, t
        return cur.row
    end
    if cur and cur.ahead >= 0 and t - st.lead_since < A.LEAD_KEEP_S then
        if cur.tw ~= nil and cur.tw < 0 then st.turn_t = st.turn_t or t else st.turn_t = nil end
        if not st.turn_t or t - st.turn_t < A.TURN_S then return cur.row end
    end
    st.turn_t = nil
    if best and tostring(best.guid) ~= st.lead_guid then
        st.lead_guid, st.lead_since = tostring(best.guid), t
        ilog.write("av_lead", 3, "AV: following %s (%.0f yd, %.0f yd closer to the objective, %d allies with it)",
            tostring(m(best.unit, "get_name") or "?"), best.dist or 0, my_left - flat(best.pos, goal), best.nearby or 0)
    elseif not best then
        st.lead_guid = nil
    end
    return best
end

--- Where to walk to stay with `row`: its position, led by its velocity (up to 1.5 s).
function A.aim(row)
    if not row or not row.pos then return nil end
    if type(row.vx) ~= "number" or type(row.vy) ~= "number" then return row.pos end
    return { x = row.pos.x + row.vx * 1.5, y = row.pos.y + row.vy * 1.5, z = row.pos.z }
end

--- Should the player mount before following (outdoors, out of combat, clear, a long trip)?
function A.want_mount(me, mp, over_yd, enemy_within)
    if not me or not mp then return false end
    if m(me, "is_mounted") == true or m(me, "is_in_combat") == true then return false end
    if m(me, "is_indoors") == true or m(me, "is_outdoors") == false then return false end
    if type(enemy_within) == "function" and enemy_within(me, A.MOUNT_CLEAR_YD) then return false end
    local goal = A.goal()
    return goal ~= nil and flat(mp, goal) > (tonumber(over_yd) or 60)
end

function A.reset()
    st.cave_since, st.cave_done, st.lead_guid, st.turn_t, st.out_logged = nil, false, nil, nil, false
    st.lead_since = -1e9
end

return A
