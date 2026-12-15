-- ============================================================================
-- Master Farmer - Polestar Questing
-- escape.lua - where a Mage may walk back after Frost Nova, or Blink to
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 0.1.46 (user 2026-12-08): "ensure the player is not moving toward other enemy targets or will move the player off of a
-- cliff or towards a steep terrain where the player cannot climb and the enemy targets will be in spell casting range
-- after the movement."
--
-- SURVEY. In a fight, every SURVEY_GAP s, one AXIOM check_spots query (docs "Questions": at most 64 places; per place
-- floor, reachable, walk, straight, rings, gave_up; opts rings / from) asks 16 headings x 4 distances (6, 11, 16, 20 yd)
-- around the player, with the aggro circles of the other hostile mobs (not in this fight) as rings. A query only: it moves
-- nothing and cancels no walk. The answer is kept with the place and time it was asked from.
--
-- CHOICE (pure, E.evaluate). A heading is refused when, at any of its checked distances (Frost Nova walk-back: 6 and
-- 11 yd; Blink: 6, 11, 16 and 20 yd):
--   * AXIOM gives no floor, says the place cannot be walked to, or gave up;
--   * the floor falls more than DROP_MAX yd from the one before (a cliff or a drop) or rises more than CLIMB_MAX yd
--     (a slope or ledge the player cannot climb) - the walk-back and Blink both go in a straight line;
--   * the real walk is much longer than the straight distance (something stands in the straight line);
--   * the walk crosses another mob's aggro circle (AXIOM rings), or the straight line / the end point does (geometry);
--   * the end is nearer an attacker than it is now (unless SAFE_YD away), or the line passes one closer than PASS_YD
--     or closer than it already stands;
--   * the target (the enemy being cast at) is farther than the casting range less CAST_PAD at the end.
-- Of what is left, the heading whose end is farthest from the nearest attacker (up to the casting range) wins, then the
-- one with more attackers still in casting range. No survey that fits (too old, asked from elsewhere, no AXIOM): no
-- answer - the caller does not move.
-- ============================================================================

local E = {}

E.HEADINGS = 16
E.DIST = { 6, 11, 16, 20 }       -- yd checked along each heading
E.RUN_STEPS = 2                  -- the Frost Nova walk-back ends at DIST[2] (2.5 s backward ~ 11 yd)
E.BLINK_STEPS = 4                -- Blink ends at DIST[4] (Blink carries the player 20 yd)
E.SURVEY_GAP = 0.5               -- s between two queries
E.FRESH_S = 1.5                  -- s an answer stays usable
E.MOVED_YD = 3                   -- yd the player may have moved since the query
E.QUERY_TTL = 3                  -- s: an unanswered query is dropped
E.DROP_MAX = 4                   -- yd the floor may fall between two checked places
E.CLIMB_MAX = 3                  -- yd the floor may rise between two checked places
E.DETOUR = 1.5                   -- walk / straight above this (+ DETOUR_PAD) = the straight line is blocked
E.DETOUR_PAD = 3
E.PULL_PAD = 3                   -- yd added to another mob's aggro circle
E.PASS_YD = 4                    -- the line passing this close to an attacker runs into it
E.SAFE_YD = 15                   -- an attacker this far after the move is far enough
E.MIN_GAIN = 3                   -- yd the nearest attacker must get farther
E.CAST_PAD = 2                   -- yd inside the casting range the target must end
E.SCAN_YD = 30                   -- no survey unless an attacker is this close (0.1.73: was 20 - the first escape of a
                                 -- fight found "no fresh AXIOM survey" 15 times in the 2026-12-11 logs; 30 asks it early)
E.PANIC_HP = 35                  -- 0.1.73: at or below this % health a heading that pulls another mob or leaves the target
                                 -- out of casting range is taken rather than none (logs 2026-12-11 14:22: ten "no safe
                                 -- heading" in 10 s at 36% health, then the death)
E.LOG_GAP = 5                    -- 0.1.73: s between two identical "no safe heading" lines

local st = { answer = nil, pending = nil, last_t = -1e9, warned = false }

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "move", fmt, ...) end
end

local function d2(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

local function seg_dist(px, py, ax, ay, bx, by)
    local vx, vy = bx - ax, by - ay
    local l2 = vx * vx + vy * vy
    local t = 0
    if l2 > 0 then
        t = ((px - ax) * vx + (py - ay) * vy) / l2
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
    end
    return d2(px, py, ax + vx * t, ay + vy * t)
end

--- The 64 places of a survey from `here`, heading k (1..16) and step j (1..4) at index (k - 1) * 4 + j.
function E.points(here)
    local out = {}
    for k = 1, E.HEADINGS do
        local a = (k - 1) * 2 * math.pi / E.HEADINGS
        for j = 1, #E.DIST do
            out[#out + 1] = { x = here.x + math.cos(a) * E.DIST[j], y = here.y + math.sin(a) * E.DIST[j], z = here.z }
        end
    end
    return out
end

--- Other mobs' circles the player is not already inside, nearest first, at most 64, as AXIOM rings.
function E.rings(here, others)
    local list = {}
    for i = 1, #(others or {}) do
        local m = others[i]
        local r = (tonumber(m.radius) or 20) + E.PULL_PAD
        if d2(here.x, here.y, m.x, m.y) > r then list[#list + 1] = { x = m.x, y = m.y, z = m.z or here.z, r = r } end
    end
    table.sort(list, function(a, b) return d2(here.x, here.y, a.x, a.y) < d2(here.x, here.y, b.x, b.y) end)
    local out = {}
    for i = 1, math.min(64, #list) do out[i] = list[i] end
    return out
end

--- Pure choice. `kind` "run" (Frost Nova walk-back) or "blink"; `results` the check_spots rows of E.points(here);
--- `foes` attackers {x, y}; `others` other mobs {x, y, radius}; `target` {x, y} or nil; `cast_range` yd.
--- Returns the chosen { x, y, z, angle, heading } or nil, and a table of refusal counts by reason.
function E.evaluate(kind, here, results, foes, others, target, cast_range, relax)
    local steps = (kind == "blink") and E.BLINK_STEPS or E.RUN_STEPS
    local why = {}
    local function no(reason) why[reason] = (why[reason] or 0) + 1 end
    if type(results) ~= "table" then no("no survey") return nil, why end
    foes = foes or {}
    cast_range = tonumber(cast_range) or 30
    local tgt = target
    local near_now = math.huge
    for i = 1, #foes do near_now = math.min(near_now, d2(here.x, here.y, foes[i].x, foes[i].y)) end
    if not tgt then
        for i = 1, #foes do
            if d2(here.x, here.y, foes[i].x, foes[i].y) == near_now then tgt = foes[i] break end
        end
    end
    local circles = {}
    for i = 1, #(others or {}) do
        local m = others[i]
        circles[#circles + 1] = { x = m.x, y = m.y, r = (tonumber(m.radius) or 20) + E.PULL_PAD }
    end
    local best, best_score = nil, nil
    for k = 1, E.HEADINGS do
        local ok, reason = true, nil
        local prev_z = here.z or 0
        local last = nil
        for j = 1, steps do
            local r = results[(k - 1) * #E.DIST + j]
            local d = E.DIST[j]
            if type(r) ~= "table" or r.gave_up == true or r.reachable ~= true or type(r.floor) ~= "number" then
                ok, reason = false, "not walkable" break
            end
            local dz = r.floor - prev_z
            if dz < -E.DROP_MAX then ok, reason = false, "cliff or drop" break end
            if dz > E.CLIMB_MAX then ok, reason = false, "too steep" break end
            local straight = tonumber(r.straight) or d
            if type(r.walk) == "number" and r.walk > straight * E.DETOUR + E.DETOUR_PAD then
                ok, reason = false, "blocked straight line" break
            end
            if not relax and type(r.rings) == "table" and #r.rings > 0 then ok, reason = false, "crosses another mob" break end
            prev_z = r.floor
            last = r
        end
        local a = (k - 1) * 2 * math.pi / E.HEADINGS
        local ex, ey = here.x + math.cos(a) * E.DIST[steps], here.y + math.sin(a) * E.DIST[steps]
        if ok and not relax then
            for i = 1, #circles do
                local c = circles[i]
                if d2(here.x, here.y, c.x, c.y) > c.r and seg_dist(c.x, c.y, here.x, here.y, ex, ey) <= c.r then
                    ok, reason = false, "crosses another mob" break
                end
            end
        end
        local near_after, in_range = math.huge, 0
        if ok then
            for i = 1, #foes do
                local f = foes[i]
                local now_d, after = d2(here.x, here.y, f.x, f.y), d2(ex, ey, f.x, f.y)
                if after < now_d and after < E.SAFE_YD then ok, reason = false, "toward an attacker" break end
                -- the line never passes an attacker closer than PASS_YD, nor closer than it already stands
                if seg_dist(f.x, f.y, here.x, here.y, ex, ey) < math.min(now_d, E.PASS_YD) - 0.25 then
                    ok, reason = false, "toward an attacker" break
                end
                near_after = math.min(near_after, after)
                if after <= cast_range - E.CAST_PAD then in_range = in_range + 1 end
            end
        end
        if ok and not relax and #foes > 0 and near_now < math.huge and near_after < near_now + E.MIN_GAIN and near_after < E.SAFE_YD then
            ok, reason = false, "no distance gained"
        end
        if ok and not relax and tgt and d2(ex, ey, tgt.x, tgt.y) > cast_range - E.CAST_PAD then
            ok, reason = false, "target out of casting range"
        end
        if ok then
            local score = math.min(near_after, cast_range) * 10 + in_range
            if not best_score or score > best_score then
                best_score = score
                best = { x = ex, y = ey, z = last and last.floor or here.z, angle = a, heading = k }
            end
        else
            no(reason or "refused")
        end
    end
    return best, why
end

local function axiom()
    local ok, S = pcall(require, "movement/axiom")
    if ok and type(S) == "table" then return S end
end

--- Ask AXIOM about the places around `here` (at most every SURVEY_GAP s, one query at a time).
function E.survey(here, foes, others, now)
    if type(here) ~= "table" or type(here.x) ~= "number" then return false end
    now = tonumber(now) or 0
    if st.pending and now - st.pending.t < E.QUERY_TTL then return false end
    if now - st.last_t < E.SURVEY_GAP then return false end
    local close = false
    for i = 1, #(foes or {}) do
        if d2(here.x, here.y, foes[i].x, foes[i].y) <= E.SCAN_YD then close = true break end
    end
    if not close then return false end
    local S = axiom()
    local c = S and S.client()
    if not c or not (type(S.server_up) == "function" and S.server_up(c)) then return false end
    local origin = { x = here.x, y = here.y, z = here.z or 0 }
    local req = { t = now, origin = origin }
    st.pending, st.last_t = req, now
    local sent = S.check_gather_spots(c, E.points(origin), E.rings(origin, others), origin, function(ok, results)
        if st.pending ~= req then return end
        st.pending = nil
        if ok and type(results) == "table" then
            st.answer = { t = req.t, origin = origin, results = results }
        end
    end)
    if not sent then st.pending = nil return false end
    return true
end

--- The survey answer if it is fresh and was asked from (near) `here`.
function E.answer(here, now)
    local a = st.answer
    if not a or type(here) ~= "table" then return nil end
    if (tonumber(now) or 0) - a.t > E.FRESH_S then return nil end
    if d2(here.x, here.y, a.origin.x, a.origin.y) > E.MOVED_YD then return nil end
    return a
end

--- 0.1.73: my health % (core.object_manager.get_local_player, get_health / get_max_health), or nil.
function E.health_pct()
    local me = safe(function() return core.object_manager.get_local_player() end)
    if not me then return nil end
    local h, mx = safe(function() return me:get_health() end), safe(function() return me:get_max_health() end)
    if type(h) ~= "number" or type(mx) ~= "number" or mx <= 0 then return nil end
    return h / mx * 100
end

--- Where to go now, or nil (the caller does not move). Logs the refusals once per survey when nothing fits.
function E.pick(kind, here, foes, others, target, cast_range, now)
    local a = E.answer(here, now)
    if not a then
        trail("escape %s: no fresh AXIOM survey - not moving", tostring(kind))
        return nil
    end
    local best, why = E.evaluate(kind, a.origin, a.results, foes, others, target, cast_range)
    if not best then
        local hp = E.health_pct()
        if hp and hp <= E.PANIC_HP then
            best = E.evaluate(kind, a.origin, a.results, foes, others, target, cast_range, true)
            if best then
                trail("escape %s: %.0f%% health - no safe heading, taking heading %d anyway (it may pull another mob)",
                    kind, hp, best.heading)
                return best
            end
        end
    end
    if best then
        trail("escape %s: heading %d to (%.0f, %.0f, %.0f)", kind, best.heading, best.x, best.y, best.z)
    elseif a.logged ~= kind then
        a.logged = kind
        local parts = {}
        for r, n in pairs(why) do parts[#parts + 1] = r .. " " .. n end
        table.sort(parts)
        local line = table.concat(parts, ", ")
        local t = tonumber(now) or 0
        if st.said_line ~= kind .. line or t - (st.said_t or -1e9) >= E.LOG_GAP then
            st.said_line, st.said_t = kind .. line, t
            trail("escape %s: no safe heading (%s) - not moving", kind, line)
        end
    end
    return best
end

-- ----------------------------------------------------------------------------
-- THE GAME (flee.lua's attacker / bystander lists, the rotation's casting range)
-- ----------------------------------------------------------------------------
--- here, foes, others, target, cast_range for `player`, or nil.
function E.context(player)
    if not player then return nil end
    local p = safe(function() return player:get_position() end)
    if type(p) ~= "table" or type(p.x) ~= "number" then return nil end
    local here = { x = p.x, y = p.y, z = p.z or 0 }
    local okf, F = pcall(require, "flee")
    if not okf or type(F) ~= "table" or type(F.attackers) ~= "function" then return nil end
    local foes = safe(F.attackers, player) or {}
    local others = (type(F.bystanders) == "function" and safe(F.bystanders, player, here, foes)) or {}
    local target = nil
    local t = safe(function() return player:get_target() end)
    if t and safe(function() return t:is_valid() end) == true then
        local tp = safe(function() return t:get_position() end)
        if type(tp) == "table" and type(tp.x) == "number" then target = { x = tp.x, y = tp.y, z = tp.z } end
    end
    local range = 30
    local okr, rot = pcall(require, "rotation")
    if okr and type(rot) == "table" and type(rot.combat_range) == "function" then
        range = tonumber(safe(rot.combat_range, player)) or range
    end
    return here, foes, others, target, range
end

local function now_s()
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
    if type(izi) == "table" and type(izi.now) == "function" then
        local v = safe(izi.now)
        if type(v) == "number" then return v end
    end
    return core and core.time and (safe(core.time) or 0) or 0
end

--- Per rotation tick (Mage): keep the survey fresh while an attacker is close.
function E.tick(player)
    local here, foes, others = E.context(player)
    if not here then return false end
    return E.survey(here, foes, others, now_s())
end

--- Frost Nova walk-back: backward TO a safe place (the player turned so its back points there), or no move at all.
function E.nova_walk(player, seconds)
    local here, foes, others, target, range = E.context(player)
    if not here then return false end
    local best = E.pick("run", here, foes, others, target, range, now_s())
    if not best then return false end
    local okm, mv = pcall(require, "movement")
    if not okm or type(mv) ~= "table" or type(mv.backpedal) ~= "function" then return false end
    -- facing the mirror point: walking backward then goes to `best`
    local face = { x = here.x + (here.x - best.x), y = here.y + (here.y - best.y), z = here.z }
    return mv.backpedal(seconds or 2.5, nil, face) == true
end

--- Blink landing (20 yd) that passes every check, or nil: no Blink Away.
function E.blink_landing(player)
    local here, foes, others, target, range = E.context(player)
    if not here then return nil end
    return E.pick("blink", here, foes, others, target, range, now_s())
end

--- Flee Blink (flee_guard): the 20 yd ahead along `rot` has floors, no cliff, no steep rise, no blocked line (no casting
--- range rule: the run is away from the fight). True / false, or nil when no fresh survey covers it.
function E.blink_line_ok(here, rot, now)
    local a = E.answer(here, now or now_s())
    if not a or type(rot) ~= "number" then return nil end
    local k = math.floor((rot % (2 * math.pi)) / (2 * math.pi) * E.HEADINGS + 0.5) % E.HEADINGS + 1
    local prev_z = a.origin.z or 0
    for j = 1, E.BLINK_STEPS do
        local r = a.results[(k - 1) * #E.DIST + j]
        if type(r) ~= "table" or r.gave_up == true or r.reachable ~= true or type(r.floor) ~= "number" then return false end
        local dz = r.floor - prev_z
        if dz < -E.DROP_MAX or dz > E.CLIMB_MAX then return false end
        local straight = tonumber(r.straight) or E.DIST[j]
        if type(r.walk) == "number" and r.walk > straight * E.DETOUR + E.DETOUR_PAD then return false end
        prev_z = r.floor
    end
    return true
end

function E.reset() st.answer, st.pending, st.last_t = nil, nil, -1e9 end
E._st = st

return E
