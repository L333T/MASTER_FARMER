-- ============================================================================
-- Master Farmer - Polestar Questing
-- aggro_ahead.lua - enemies a walk will pull, found before they are reached
-- ============================================================================
-- 0.1.15 (user 2026-12-05, "detect targets further ahead ... preemptively attack targets that the player will aggro when
-- navigating to a position or in casting range of a specific enemy target"):
--   * LOOK-AHEAD BY SPEED: the travel check (quest/engine IS.path_threat) reads AA.ahead_yards of the walk's path -
--     AHEAD_S seconds at the player's own movement speed (game_object:get_movement_speed), AHEAD_MIN..AHEAD_MAX yd - so
--     a mounted or sprinting character sees a camp as early, in seconds, as a walking one.
--   * THE APPROACH TO A TARGET: while the bot walks up to a quest target (out of combat, not yet in casting range) the
--     quest engine's fight_back owns the tick and the travel check never ran, so an idle mob beside the approach or
--     beside the spot the pull is cast from joined the fight mid-cast. AA.approach_add finds it: the line the player
--     walks (the AXIOM path ahead when it heads at the target, else straight) up to the stand point `reach` yd short of
--     the target, checked by targeting.path_threats (level band, guide avoid list, tap owner, estimated aggro radius,
--     same floor). An add nearer to the player than the target is pulled first, from range.
-- Why not izi.enemies / enemies_if / pick_enemy: the stub says game_object:get_enemies_in_range (which they read)
-- "includes combat filter for non-player controlled units" - an idle mob, the very one this looks for, is not in it.
-- targeting.find_mobs reads the shared visible-object list instead.
-- ============================================================================

local AA = {}

AA.GAP = 0.5               -- s between approach checks
AA.AHEAD_S = 6             -- s of travel looked ahead
AA.AHEAD_MIN, AA.AHEAD_MAX = 40, 70
AA.RUN_SPEED = 7           -- yd/s when the speed cannot be read
AA.HEADED_YD = 15          -- the walk counts as headed at the target within this many yd

local last_t = -1e9

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function now()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local t = safe(izi.now)
        if type(t) == "number" then return t end
    end
    return 0
end

local function mod(name)
    local m = package.loaded[name]
    if type(m) == "table" then return m end
    return nil
end

--- Yards of path to look ahead: AHEAD_S s at the player's movement speed, clamped.
function AA.ahead_yards(player)
    local sp = player and tonumber(safe(function() return player:get_movement_speed() end)) or nil
    if not sp or sp ~= sp or sp < 1 or sp > 60 then sp = AA.RUN_SPEED end
    local y = sp * AA.AHEAD_S
    if y < AA.AHEAD_MIN then y = AA.AHEAD_MIN end
    if y > AA.AHEAD_MAX then y = AA.AHEAD_MAX end
    return y
end

--- The point `reach` yd short of `up` on the line from `pp` (pp itself when already within reach).
function AA.stand_point(pp, up, reach)
    local dx, dy = up.x - pp.x, up.y - pp.y
    local d = math.sqrt(dx * dx + dy * dy)
    if d <= reach or d <= 0 then return { x = pp.x, y = pp.y, z = pp.z } end
    local f = (d - reach) / d
    local z = pp.z
    if type(pp.z) == "number" and type(up.z) == "number" then z = pp.z + (up.z - pp.z) * f end
    return { x = pp.x + dx * f, y = pp.y + dy * f, z = z }
end

--- The approach polyline: the points of `ahead` (the walk's path) still outside `reach` of `up`, then the stand point.
function AA.approach_line(pp, up, reach, ahead)
    local out = {}
    local r2 = reach * reach
    if type(ahead) == "table" then
        for i = 1, #ahead do
            local p = ahead[i]
            if type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" then
                if (p.x - up.x) ^ 2 + (p.y - up.y) ^ 2 <= r2 then break end
                out[#out + 1] = p
            end
        end
    end
    out[#out + 1] = AA.stand_point(out[#out] or pp, up, reach)
    return out
end

--- An idle enemy that walking to within `reach` yd of `target` would pull, nearer to the player than the target, or
--- nil. At most one check per GAP s; never in combat. opts.targeting / opts.movement replace the loaded modules (tests).
function AA.approach_add(player, target, reach, opts)
    local t = now()
    if t - last_t < AA.GAP then return nil end
    last_t = t
    if not player or not target then return nil end
    if safe(function() return player:is_in_combat() end) == true then return nil end
    local o = type(opts) == "table" and opts or {}
    local tg = o.targeting or mod("targeting")
    local mv = o.movement or mod("movement")
    if type(tg) ~= "table" or type(tg.path_threats) ~= "function" then return nil end
    local pp = safe(function() return player:get_position() end)
    local up = safe(function() return target:get_position() end)
    if type(pp) ~= "table" or type(up) ~= "table" or type(pp.x) ~= "number" or type(up.x) ~= "number" then return nil end
    reach = tonumber(reach) or 30
    local d2t = (up.x - pp.x) ^ 2 + (up.y - pp.y) ^ 2
    if d2t <= reach * reach then return nil end
    local ahead = nil
    if type(mv) == "table" and type(mv.path_ahead) == "function" and type(mv.headed_to) == "function"
        and safe(function() return mv.headed_to(up, AA.HEADED_YD) end) == true then
        ahead = safe(function() return mv.path_ahead(math.sqrt(d2t)) end)
    end
    local line = AA.approach_line(pp, up, reach, ahead)
    local ok, list = pcall(tg.path_threats, player, line)
    if not ok or type(list) ~= "table" then return nil end
    local tguid = safe(function() return target:get_guid() end)
    for i = 1, #list do
        local u = list[i]
        local g = safe(function() return u:get_guid() end)
        if g ~= nil and g ~= tguid then
            local ap = safe(function() return u:get_position() end)
            if type(ap) == "table" and type(ap.x) == "number" and (ap.x - pp.x) ^ 2 + (ap.y - pp.y) ^ 2 < d2t then
                return u
            end
        end
    end
    return nil
end

function AA._reset() last_t = -1e9 end

return AA
