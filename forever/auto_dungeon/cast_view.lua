-- Auto Dungeon 0.56.0 CAST VIEW (user 2026-12-06: "Edit the player jitter movement when in combat. inspect the
-- logic behind LoS casting, prevent the player from spam casting attempts when enemy is not in LoS, implement
-- better API and logic that ensures player is in range and LoS before stopping navigation to cast").
--
-- What was wrong: a cast-time spell stopped our walk as soon as IZI's is_castable_to_unit said yes for one frame
-- (range and line of sight read once, while walking). The next frame could say no - the player stood still out of
-- range or sight, the positioning walk started again, the next yes stopped it again: the stop-start jitter. A unit
-- out of sight was also tried every tick by every spell of the list.
--
-- Now, per unit (by GUID):
--   read      line of sight from spell_helper:is_spell_in_line_of_sight(spell_id, caster, target) (live stub
--             common/utility/spell_helper.lua 32), at most once per READ_GAP_S per unit (it is a native ray);
--   blocked   a "no" blocks every cast attempt at that unit for BLOCK_S (the line-of-sight walk runs instead);
--   backoff   FAIL_MAX refused sends within FAIL_WINDOW_S stop the attempts for FAIL_BACKOFF_S;
--   stop      a walk is stopped for a cast only when the unit is RANGE_MARGIN_YD inside the spell's range (and
--             outside its minimum) and its sight has been clear for STABLE_S.
-- An unknown answer (no helper, a pcall error) neither blocks nor counts as clear sight.
--
-- 0.57.0 (user 2026-12-06: "Implement this Spell Helper API with the Player navigation to ensure spells are in LoS,
-- castable, and other crucial checks"): before a walk is stopped for a cast, the whole spell_helper sequence of
-- the live stub common/utility/spell_helper.lua runs (colon calls, first failure named - M.spell_ready):
--   has_spell_equipped(id)                          "not_learned"
--   is_spell_on_cooldown(id)                        "cooldown"
--   get_spell_cost(id) + can_afford_spell(me, id, costs)   "cost"
--   is_spell_in_range(id, target, my_pos, target_pos)      "range"
--   is_spell_castable(id, me, target, true, false)  "not_castable" (skip_facing: we turn after the stop, never
--                                                   during a walk; range, usable, learned and sight checked)
-- and for a ground spell (M.point_ready): is_spell_in_line_of_sight_position(id, me, point) "los",
-- is_spell_castable_position(id, me, target, point, true, false) "not_castable".
-- A "range" or "los" failure is kept for NEED_S (M.need / M.needed) so the positioning walk can aim inside the
-- spell's own range, and the line-of-sight walk runs instead of a stop.
local M = {}

M.READ_GAP_S = 0.2
M.READY_GAP_S = 0.2   -- 0.57.0: the spell_helper sequence at most this often per unit and spell
M.NEED_S = 2          -- 0.57.0: a range / sight failure steers the positioning this long
M.BLOCK_S = 1.2
M.STABLE_S = 0.35
M.RANGE_MARGIN_YD = 2
M.FAIL_MAX, M.FAIL_WINDOW_S, M.FAIL_BACKOFF_S = 3, 2, 1.5
M.FORGET_S = 10
-- 0.66.0 (user: "when the party is in combat instantly begin the spell casting logic"; log 19:28: "Attacking" and
-- "Moving for line of sight" alternated every 1 - 3 s): one "no" ray blocked the unit for BLOCK_S and started a
-- sight walk. A "no" now blocks only when CONFIRM_NO reads in a row say so; a cast of ours under way at the unit
-- proves the sight (M.proven).
M.CONFIRM_NO = 2

local units, host = {}, {}

--- host: sight(id, me, target) -> true / false / nil (optional, else the helper's is_spell_in_line_of_sight);
--- helper() -> the spell_helper table (0.57.0), nil when it cannot be loaded.
function M.bind(t) host = t or {} end

local function helper()
    if type(host.helper) ~= "function" then return nil end
    local ok, h = pcall(host.helper)
    return ok and type(h) == "table" and h or nil
end
--- One colon call on the helper: its answer, or nil (missing method, error).
local function ask(h, name, ...)
    local f = h[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, h, ...)
    if ok then return v end
    return nil
end

local function sight_of(id, me, target)
    if type(host.sight) == "function" then return host.sight(id, me, target) end
    local h = helper()
    if not h then return nil end
    return ask(h, "is_spell_in_line_of_sight", id, me, target)
end
function M.reset() units = {} end

local function entry(guid, now)
    local e = units[guid]
    if not e then
        for g, old in pairs(units) do
            if now - (old.seen or now) > M.FORGET_S then units[g] = nil end
        end
        e = {}
        units[guid] = e
    end
    e.seen = now
    return e
end

--- Line of sight to `target` (rate-limited per unit): true, false or nil (unknown).
function M.read(guid, me, target, id, now)
    if guid == nil then return nil end
    local e = entry(guid, now)
    if e.read_at and now >= e.read_at and now - e.read_at < M.READ_GAP_S then return e.clear end
    if e.clear == false and now < (e.blocked_until or 0) then return false end   -- no ray while blocked
    e.read_at = now
    local clear = nil
    local ok, v = pcall(sight_of, id, me, target)
    if ok and (v == true or v == false) then clear = v end
    if clear == false then
        e.noes = (e.noes or 0) + 1
        if e.noes >= M.CONFIRM_NO then
            e.clear, e.clear_since, e.blocked_until = false, nil, now + M.BLOCK_S
        else
            e.clear, e.clear_since = nil, nil      -- one "no": unknown until the next read confirms it
        end
    elseif clear == true then
        e.noes = 0
        if e.clear ~= true then e.clear_since = now end
        e.clear = true
    else
        e.clear, e.clear_since = nil, nil
    end
    return e.clear
end

--- No attempt at this unit now (sight blocked or too many refused sends).
function M.held(guid, now)
    local e = guid ~= nil and units[guid] or nil
    if not e then return false end
    return now < (e.blocked_until or 0) or now < (e.backoff_until or 0)
end

--- A cast at this unit may be tried: sight not known to be blocked, no backoff.
function M.may_try(guid, me, target, id, now)
    if guid == nil then return true end
    local clear = M.read(guid, me, target, id, now)
    return clear ~= false and not M.held(guid, now)
end

--- dist: yards to the unit; max / min: the spell's range (nil max = no range rule).
function M.in_range(dist, max, min)
    if type(dist) ~= "number" then return false end
    if type(max) == "number" and max > 0 and dist > max - M.RANGE_MARGIN_YD then return false end
    if type(min) == "number" and min > 0 and dist < min then return false end
    return true
end

--- 0.57.0: the spell_helper sequence for a unit cast. true; false + reason; nil + "no_helper" (unknown).
--- here / there: our and the target's positions (vec3) for is_spell_in_range.
function M.spell_ready(id, me, target, here, there)
    local h = helper()
    if not h or type(id) ~= "number" then return nil, "no_helper" end
    if ask(h, "has_spell_equipped", id) == false then return false, "not_learned" end
    if ask(h, "is_spell_on_cooldown", id) == true then return false, "cooldown" end
    local costs = ask(h, "get_spell_cost", id)
    if type(costs) == "table" and ask(h, "can_afford_spell", me, id, costs) == false then return false, "cost" end
    if here and there and ask(h, "is_spell_in_range", id, target, here, there) == false then return false, "range" end
    if ask(h, "is_spell_castable", id, me, target, true, false) == false then return false, "not_castable" end
    return true
end

--- 0.57.0: the same for a ground spell at `point` (vec3).
function M.point_ready(id, me, target, point)
    local h = helper()
    if not h or type(id) ~= "number" or not point then return nil, "no_helper" end
    if ask(h, "is_spell_in_line_of_sight_position", id, me, point) == false then return false, "los" end
    if ask(h, "is_spell_castable_position", id, me, target or me, point, true, false) == false then return false, "not_castable" end
    return true
end

--- 0.57.0: remember that a cast at this unit needs us closer (reason "range", `max` = the spell's range) or in sight.
function M.need(guid, reason, max, now)
    if guid == nil then return end
    local e = entry(guid, now)
    e.need, e.need_max, e.need_until = reason, max, now + M.NEED_S
end
--- reason, max range - while a recent need stands, else nil.
function M.needed(guid, now)
    local e = guid ~= nil and units[guid] or nil
    if not e or not e.need or now >= (e.need_until or 0) then return nil end
    return e.need, e.need_max
end

--- A walk may be stopped for a cast at this unit: in range with a margin, steadily in sight, and the spell_helper
--- sequence passes (0.57.0). Returns true, or false + reason.
function M.may_stop(guid, me, target, id, now, dist, max, min, here, there)
    if guid == nil then return true end
    if not M.may_try(guid, me, target, id, now) then M.need(guid, "los", max, now) return false, "los" end
    local e = units[guid]
    if not (e and e.clear == true and e.clear_since and now - e.clear_since >= M.STABLE_S) then return false, "los_settling" end
    if not M.in_range(dist, max, min) then M.need(guid, "range", max, now) return false, "range" end
    local r = e.ready
    if not (r and r.id == id and now >= r.at and now - r.at < M.READY_GAP_S) then
        local ok, why = M.spell_ready(id, me, target, here, there)
        r = { id = id, at = now, ok = ok, why = why }
        e.ready = r
    end
    if r.ok == false then
        if r.why == "range" then M.need(guid, "range", max, now) end
        return false, r.why
    end
    return true
end

--- A send was refused / went out.
function M.failed(guid, now)
    if guid == nil then return end
    local e = entry(guid, now)
    if not e.fail_from or now - e.fail_from > M.FAIL_WINDOW_S then e.fail_from, e.fails = now, 0 end
    e.fails = (e.fails or 0) + 1
    if e.fails >= M.FAIL_MAX then
        e.backoff_until, e.fail_from, e.fails = now + M.FAIL_BACKOFF_S, nil, 0
    end
end
--- 0.66.0: our cast or channel at this unit is under way: its sight is clear (no block, no backoff, settled).
function M.proven(guid, now)
    if guid == nil or type(now) ~= "number" then return end
    local e = entry(guid, now)
    e.noes, e.blocked_until, e.backoff_until = 0, nil, nil
    if e.clear ~= true or not e.clear_since then e.clear_since = now - M.STABLE_S end
    e.clear, e.read_at = true, now
end
--- 0.66.0: the game's own spell line of sight (or a cast of ours) said clear within CLEAR_FRESH_S: no sight walk.
M.CLEAR_FRESH_S = 1.0
function M.clear(guid, now)
    local e = guid ~= nil and units[guid] or nil
    return e ~= nil and e.clear == true and type(now) == "number" and type(e.read_at) == "number"
        and now - e.read_at < M.CLEAR_FRESH_S
end
function M.sent(guid)
    local e = guid ~= nil and units[guid] or nil
    if e then e.fail_from, e.fails, e.backoff_until = nil, 0, nil end
end

return M
