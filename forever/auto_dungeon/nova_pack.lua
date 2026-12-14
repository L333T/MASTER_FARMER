-- Auto Dungeon 0.54.0 NOVA PACKS (user 2026-12-06: "Create a GUI checkbox to enable/disable 'Nova Packs' and
-- implement logic that will run up into Frost Nova spell range of an enemy mob pack that the tank has threat on,
-- cast Frost Nova then move the player back performing a jump at the same time; only use this logic when the
-- tank has threat on the enemy targets when enabled").
--
-- One pass, decided here and carried out by the host (main.lua) through ctx:
--   approach  walk (AXIOM, a re-aimed chase walk) toward the pack's centre until MIN_PACK of its enemies stand
--             within NOVA_YD of us - at most APPROACH_S seconds;
--   cast      Frost Nova (instant, no facing) the moment they do;
--   0.56.0 (user: "For Nova Packs mage action use logic similar to the Mage logic in the Zygor Questing and
--   Polestar Questing for moving the player") - their movement/locks.lua backpedal after Frost Nova:
--   settle    our walk is released and seen to stop (AXIOM idle and not moving) - at most SETTLE_S, else the
--             pass ends without a back-off;
--   backpedal the backward key (core.input.move_backward_start, live stub core.lua 4264) for BACKPEDAL_S, one
--             jump JUMP_AT s in (core.input.jump), then move_backward_stop (core.lua 4270). The approach walk
--             left us facing the pack, so backward is away from it. Not started when the spot BACKPEDAL_YD
--             behind us (away from the pack) is unsafe or outside the party leash; ended early when we leave
--             the leash. M.watch() releases the key if the host stops ticking the pass.
-- Travel stays on AXIOM; the back-off is the short local combat step the questing products take after a Nova.
-- The pack is the enemies within PACK_YD of the tank that the tank holds (engagement.tank_attacking: their
-- current victim is the tank, else the tank's threat situation). Any enemy near the pack that the tank does
-- not hold, or one under a crowd control Frost Nova's damage would break, and nothing starts (a pass under way
-- is dropped). A dropped approach waits RETRY_S before the next try. Travel is AXIOM only (ctx.walk); the jump
-- is core.input.jump (live stub core.lua: "Makes the player character jump").
-- 0.80.0 (user 2026-12-13: "do not run away from enemy packs when casting Frost Nova unless health is below 30%"):
-- after the Nova the pass backs away only while ctx.may_retreat() says so (health under 30 %); otherwise it ends
-- right after the cast and the Mage stays and casts. A host without may_retreat keeps the old back-off.
local M = {}

M.NOVA_IDS = { 27088, 10230, 6131, 865, 122 }   -- Frost Nova ranks, highest first (main.lua NOVA_IDS)
M.NOVA_YD = 8          -- an enemy counts as in range within this (Frost Nova's radius is 10 yd: 2 yd margin)
M.PACK_YD = 10         -- the pack: held enemies within this of the tank
M.MIN_PACK = 2         -- a pack is at least this many held enemies
-- 0.67.0 (audit S2): 1 yd (was 4) - AXIOM ends a walk up to 5 yd short of its goal, so a goal 4 yd short of the
-- centre could stop 9 yd out, past NOVA_YD, and the pass timed out after APPROACH_S with nothing cast
M.APPROACH_YD = 1      -- the approach aims this far short of the pack's centre
M.APPROACH_S, M.RETRY_S = 4, 6
M.WALK_WAIT_S = 1.0   -- 0.83.0: the longest an approach waits for its walk to start
-- 0.68.0 (user: "Move player less distance backward"): 1.25 s for 5 yd (was 2.5 s for 10 yd), jump still at 0.75 s
M.SETTLE_S, M.BACKPEDAL_S, M.JUMP_AT = 1.5, 1.25, 0.75   -- 0.56.0: Zygor / Polestar Frost Nova backpedal
M.LINE_WAIT_S = 1.0   -- 0.64.0: how long the wall check of the way back may take before the backpedal is skipped
M.BACKPEDAL_YD = 5     -- the spot this far behind us (away from the pack) must be safe and leashed
-- 0.67.0 (audit T1): the back-off is checked against ctx.back_leash (wider than the 8 yd combat leash, which a spot
-- 14 yd from the pack's centre almost never met) and shortened down to MIN_BACK_YD to fit it
M.MIN_BACK_YD = 3

local state, retry_at = nil, 0

function M.reset() state, retry_at = nil, 0 end
--- True while the backward key is held by us.
function M.backpedaling() return state ~= nil and state.stage == "backpedal" end
--- Ends the pass; `stop_key` releases the backward key when it is held.
function M.halt(stop_key)
    if M.backpedaling() and type(stop_key) == "function" then pcall(stop_key) end
    state = nil
end
--- Watchdog, every frame of the host: the key never outlives BACKPEDAL_S (+0.5 s) when ticks stop.
function M.watch(now, stop_key)
    if M.backpedaling() and now >= state.until_at + 0.5 then M.halt(stop_key) end
end
function M.active() return state ~= nil end
function M.stage() return state and state.stage or nil end

local function d2(a, b) return (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2 end

--- The held pack: { center, members (units), count }, or nil with a reason.
function M.pack(ctx)
    local tank_pos = ctx.unit(ctx.tank, "get_position")
    if type(tank_pos) ~= "table" then return nil, "no tank" end
    local members, sx, sy, sz = {}, 0, 0, 0
    for _, enemy in ipairs(ctx.enemies or {}) do
        local pos = ctx.alive(enemy) and ctx.unit(enemy, "get_position")
        if type(pos) == "table" and d2(pos, tank_pos) <= (M.PACK_YD + M.NOVA_YD) ^ 2 then
            -- near the pack: every one of them must be the tank's and free to be hit
            if ctx.controlled(enemy) then return nil, "crowd control" end
            if not ctx.tank_attacking(ctx.tank, enemy) then return nil, "not held" end
            if d2(pos, tank_pos) <= M.PACK_YD ^ 2 then
                members[#members + 1] = enemy
                sx, sy, sz = sx + pos.x, sy + pos.y, sz + pos.z
            end
        end
    end
    if #members < M.MIN_PACK then return nil, "no pack" end
    local n = #members
    return { center = { x = sx / n, y = sy / n, z = sz / n }, members = members, count = n }
end

--- How many of the pack stand within NOVA_YD of `at`.
function M.in_reach(ctx, pack, at)
    local n = 0
    for _, enemy in ipairs(pack.members) do
        local pos = ctx.unit(enemy, "get_position")
        if type(pos) == "table" and d2(pos, at) <= M.NOVA_YD ^ 2 then n = n + 1 end
    end
    return n
end

--- A point `yards` from `center` toward `from` (the side we stand on), else round the circle; safe and leashed.
local function point_from(ctx, center, from, yards)
    local base = math.atan2(from.y - center.y, from.x - center.x)
    if from.x == center.x and from.y == center.y then base = 0 end
    for _, turn in ipairs({ 0, 0.5, -0.5, 1, -1, 1.5, -1.5, math.pi }) do
        local a = base + turn
        local p = { x = center.x + math.cos(a) * yards, y = center.y + math.sin(a) * yards, z = center.z }
        if ctx.safe_point(p.x, p.y, p.z) and (not ctx.in_leash or ctx.in_leash(p)) then return p end
    end
    return nil
end

local function drop(ctx, now, wait)
    if state and state.walked then ctx.release() end
    if M.backpedaling() then ctx.back_stop() end
    state = nil
    if wait then retry_at = now + M.RETRY_S end
end

--- The spot `yards` (default BACKPEDAL_YD) from `origin`, straight away from `center`.
local function behind(origin, center, yards)
    local dx, dy = origin.x - center.x, origin.y - center.y
    local l = math.sqrt(dx * dx + dy * dy)
    if l < 0.05 then return nil end
    yards = yards or M.BACKPEDAL_YD
    return { x = origin.x + dx / l * yards, y = origin.y + dy / l * yards, z = origin.z }
end
M.behind = behind

--- The farthest safe back-off spot (BACKPEDAL_YD down to MIN_BACK_YD) inside the back-off leash, or nil.
local function back_spot(ctx, origin, center)
    local leash = ctx.back_leash or ctx.in_leash
    for yards = M.BACKPEDAL_YD, M.MIN_BACK_YD, -1 do
        local spot = behind(origin, center, yards)
        if not spot then return nil end
        if ctx.safe_point(spot.x, spot.y, spot.z) and (not leash or leash(spot)) then return spot, yards end
    end
    return nil
end
M.back_spot = back_spot

--- One tick. Returns a status label while Nova Packs acts (the caller does nothing else this tick), else nil.
function M.tick(ctx)
    local now, origin = ctx.now, ctx.origin
    if type(origin) ~= "table" then return nil end
    if state and state.stage == "settle" then
        if ctx.may_retreat and not ctx.may_retreat() then          -- 0.80.0: stand and fight
            drop(ctx, now, false)
            return nil
        end
        if not ctx.idle() then
            if now - state.cast_at > M.SETTLE_S then drop(ctx, now, false) return nil end
            ctx.release()
            return "Nova Packs: stopping to back away"
        end
        local spot, yards = back_spot(ctx, origin, state.center)
        if not spot then
            drop(ctx, now, false)
            return nil
        end
        -- 0.64.0 (user: "avoid running into walls"): the backward key walks a straight line, so it goes only when
        -- AXIOM says the straight line to the spot behind is the walk (no wall, door frame or pillar in the way)
        if ctx.line_clear then
            local clear = ctx.line_clear(spot)
            if clear == false or (clear == nil and now - state.cast_at > M.SETTLE_S + M.LINE_WAIT_S) then
                drop(ctx, now, false)
                return nil
            end
            if clear == nil then return "Nova Packs: checking the way back" end
        end
        ctx.back_start()
        -- a shortened back-off is backed for its share of BACKPEDAL_S
        local seconds = M.BACKPEDAL_S * yards / M.BACKPEDAL_YD
        state = { stage = "backpedal", until_at = now + seconds, jump_at = now + math.min(M.JUMP_AT, seconds / 2), jumped = false }
        return "Nova Packs: backing away"
    end
    if state and state.stage == "backpedal" then
        local leash = ctx.back_leash or ctx.in_leash
        if now >= state.until_at or (leash and not leash(origin)) then
            drop(ctx, now, false)
            return nil
        end
        if not state.jumped and now >= state.jump_at then
            state.jumped = true
            ctx.jump()                                   -- once, while backing away
        end
        return "Nova Packs: backing away"
    end
    local pack, why = M.pack(ctx)
    if not pack then
        if state then drop(ctx, now, true) end
        return nil, why
    end
    if not state then
        if now < retry_at then return nil, "retry" end
        if not ctx.nova() then return nil, "nova not ready" end
        state = { stage = "approach", started = now }
    end
    if now - state.started > M.APPROACH_S then
        drop(ctx, now, true)
        return nil, "approach timed out"
    end
    if M.in_reach(ctx, pack, origin) >= M.MIN_PACK then
        -- 0.67.0 (audit S3): Frost Nova's circle is around US - a sheep or an unpulled mob within its reach (not only
        -- near the tank) would be broken / pulled
        if ctx.nova_clear and not ctx.nova_clear(origin) then
            drop(ctx, now, true)
            return nil, "nova unsafe"
        end
        local spell, id = ctx.nova()
        if spell and ctx.cast(spell, id) then
            if state.walked then ctx.release() end
            if ctx.may_retreat and not ctx.may_retreat() then      -- 0.80.0: no back-off above 30 % health
                state, retry_at = nil, now + M.RETRY_S
                return "Frost Nova on the pack"
            end
            state = { stage = "settle", cast_at = now, center = pack.center }
            return "Frost Nova on the pack"
        end
        drop(ctx, now, true)
        return nil, "cast refused"
    end
    local goal = point_from(ctx, pack.center, origin, M.APPROACH_YD)
    if not goal then drop(ctx, now, true) return nil, "no approach point" end
    if ctx.walk(goal, function() return state ~= nil and state.stage == "approach" end) then
        state.walked, state.refused_since = true, nil
        return "Nova Packs: moving into Frost Nova range"
    end
    -- 0.83.0 (follow audit F1, logs 2026-12-12/13: "moving into Frost Nova range" with moving=false for 2-6 s and
    -- 38-51 walk stops per 5 s): a walk that cannot start is waited for at most WALK_WAIT_S, then the pass is given up
    -- for RETRY_S, and the status says it waits - it no longer claims a walk that is not happening
    state.refused_since = state.refused_since or now
    if now - state.refused_since > M.WALK_WAIT_S then
        drop(ctx, now, true)
        return nil, "walk refused"
    end
    return "Nova Packs: waiting to walk"
end

return M
