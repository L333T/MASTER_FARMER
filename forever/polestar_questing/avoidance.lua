-- ============================================================================
-- Master Farmer - Polestar Questing
-- avoidance.lua - keep the walks away from flagged enemy players, enemy towns, hostile neutral towns and elite guards
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 0.1.47 (user 2026-12-08):
--   1. Avoid enemy players flagged for PvP.
--   2. Give elite guards a wider aggro range.
--   3. Avoid enemy-faction towns from the bundled NPC data, using reputation to tell which side is the enemy.
--   4. Avoid neutral towns where the standing is Hostile or worse, re-read when a standing changes.
--
-- HOW. Everything goes to AXIOM as walk options on the walks that already carry the product's avoid zones
-- (movement/axiom S.zone_options: guide, move, gather, route, npc, indoor walks):
--   * avoid_zones (docs walk-options: { x, y, z, radius, cost }, cost 1..1000 per yard inside, keep_away = true fades
--     the cost to the edge so a route that must cross keeps far from the middle):
--       - each visible player that is_player, is_enemy_with(me), is_pvp_flagged and alive, within PLAYER_YD:
--         PLAYER_R yd, PLAYER_COST; a zone moves only after the player moved PLAYER_MOVE yd (stable walk options);
--       - the towns of data/polestar_towns.lua (tools/import_polestar_towns.py: quest database side + LibForeverData
--         spawns) of the OTHER side on this continent (core.get_instance_id), keep_away, TOWN_COST;
--       - the Steamwheedle towns (Booty Bay 21, Gadgetzan 369, Ratchet 470, Everlook 577) when
--         core.reputation.get_faction_info_by_id(rep).standing_id <= HOSTILE (2 Hostile, 1 Hated): their guards attack.
--     The nearest TOWN_MAX towns whose edge is within TOWN_YD, the nearest PLAYER_MAX players.
--   * avoid_ring (docs walk-options: a function(unit, info) -> yards or nil for the built-in rule; info.rule is the
--     built-in ring; more than 58 is cut to 58): an elite guard (data guards) gets info.rule + GUARD_EXTRA.
-- THE SIDE. Reputation with the home cities: Alliance 72 Stormwind, 47 Ironforge, 69 Darnassus, 54 Gnomeregan;
-- Horde 76 Orgrimmar, 68 Undercity, 81 Thunder Bluff, 530 Darkspear. The side with a standing of Neutral or better
-- while the other has none is the player's; otherwise the race (unit:get_race_id) decides.
-- Standings are re-read on UPDATE_FACTION (events.lua) and at most every REREAD_S s otherwise.
-- A new or gone enemy player re-routes our running zoned walk (S.soft_replan), at most every REPLAN_GAP s.
--
-- 0.1.55 GUARD POSTS (debug log 2026-12-08: 4 deaths to level 40 Barrens Guards at Mor'shan Rampart, an outpost the
-- town data does not list). An attacker whose name holds a guard word (GUARD_WORDS, whole words) and that stands
-- GUARD_LEVELS or more above the character marks a guard post around it (POST_R yd; guards within POST_JOIN yd of a
-- post widen it up to POST_MAX). A post counts as an enemy town for the rest of the session: A.towns lists it
-- (kind "guard post"), so the flight leaves at once, walks keep out of it, precomputed routes through it are refused
-- and the ghost revives on its outer side.
-- ============================================================================

local A = {}

A.PLAYER_YD = 100
A.PLAYER_R = 40
A.PLAYER_COST = 300
A.PLAYER_MOVE = 15
A.PLAYER_MAX = 6
A.SCAN_GAP = 0.5
A.TOWN_YD = 2500
A.TOWN_MAX = 6
A.TOWN_COST = 200
A.GUARD_EXTRA = 10
A.RING_MAX = 58
A.HOSTILE = 2
A.REREAD_S = 60
A.REPLAN_GAP = 3
A.GUARD_WORDS = { "guard", "guards", "grunt", "sentinel", "watchman", "watcher", "protector", "defender",
    "peacekeeper", "bruiser", "guardian", "footman", "brave", "deathguard" }
A.GUARD_LEVELS = 5
A.POST_R = 70
A.POST_JOIN = 90
A.POST_MAX = 140

A.ALLIANCE = { 72, 47, 69, 54 }
A.HORDE = { 76, 68, 81, 530 }
A.RACE_SIDE = { [1] = "A", [3] = "A", [4] = "A", [7] = "A", [11] = "A",
                [2] = "H", [5] = "H", [6] = "H", [8] = "H", [10] = "H" }

local st = { side = nil, side_from = nil, standings = {}, read_t = -1e9, players = {}, scan_t = -1e9,
             replan_t = -1e9, said = {}, posts = {} }

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "move", fmt, ...) end
end

local function now_s()
    return core and core.time and (safe(core.time) or 0) or 0
end

local DATA = nil
local function data()
    if DATA == nil then
        local ok, d = pcall(require, "data/polestar_towns")
        DATA = (ok and type(d) == "table") and d or false
    end
    return DATA or nil
end

local function me()
    return core and core.object_manager and safe(core.object_manager.get_local_player) or nil
end

-- ----------------------------------------------------------------------------
-- reputation
-- ----------------------------------------------------------------------------
--- standing_id (1 Hated .. 8 Exalted) of reputation faction `id`, nil when the client does not know it.
function A.standing(id)
    local t = now_s()
    if t - st.read_t > A.REREAD_S then st.standings, st.read_t, st.side = {}, t, nil end
    local hit = st.standings[id]
    if hit ~= nil then return hit or nil end
    local rep = core and core.reputation
    local info = type(rep) == "table" and type(rep.get_faction_info_by_id) == "function"
        and safe(rep.get_faction_info_by_id, id) or nil
    local v = type(info) == "table" and tonumber(info.standing_id) or nil
    st.standings[id] = v or false
    return v
end

--- UPDATE_FACTION (events.lua): read every standing again.
function A.faction_changed()
    st.standings, st.read_t, st.side = {}, now_s(), nil
end

local function best(list)
    local b = nil
    for i = 1, #list do
        local v = A.standing(list[i])
        if v and (b == nil or v > b) then b = v end
    end
    return b
end

--- "A" or "H" (nil when neither reputation nor race tells).
function A.side()
    if st.side then return st.side end
    local a, h = best(A.ALLIANCE), best(A.HORDE)
    local side, from = nil, nil
    if a and a >= 4 and (not h or h < 4) then side, from = "A", "reputation"
    elseif h and h >= 4 and (not a or a < 4) then side, from = "H", "reputation" end
    if not side then
        local p = me()
        local race = p and safe(function() return p:get_race_id() end)
        side = A.RACE_SIDE[tonumber(race) or -1]
        from = side and "race" or nil
    end
    st.side = side
    if side and st.side_from ~= side .. from then
        st.side_from = side .. from
        trail("avoidance: player side %s (from %s)", side, from)
    end
    return side
end

-- ----------------------------------------------------------------------------
-- towns
-- ----------------------------------------------------------------------------
local function d2(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

--- The towns to keep away from around (x, y) on continent `map`: { { x, y, z, r, label, kind } }, nearest first.
--- 0.1.55: does `name` hold a guard word (whole word, any case)?
function A.is_guard_name(name)
    if type(name) ~= "string" or name == "" then return false end
    local padded = " " .. string.lower(name):gsub("[^%a']", " ") .. " "
    for _, w in ipairs(A.GUARD_WORDS) do
        if padded:find(" " .. w .. " ", 1, true) then return true end
    end
    return false
end

--- 0.1.55: learn a guard post at (x, y, z) on continent `map` from a guard named `name`. Returns the post.
function A.add_post(x, y, z, map, name)
    if type(x) ~= "number" or type(y) ~= "number" or map == nil then return nil end
    for _, p in ipairs(st.posts) do
        if p.map == map then
            local d = d2(x, y, p.x, p.y)
            if d <= math.max(p.r, A.POST_JOIN) then
                -- the post covers this guard's reach too
                p.r = math.min(A.POST_MAX, math.max(p.r, d + 30))
                return p
            end
        end
    end
    local p = { x = x, y = y, z = z or 0, r = A.POST_R, map = map, label = tostring(name), kind = "guard post" }
    st.posts[#st.posts + 1] = p
    trail("avoidance: %s attacked - a guard post at (%.0f, %.0f), %d yd, kept out of from now on", tostring(name), x, y,
        A.POST_R)
    return p
end

--- 0.1.55: an attacker of the character; a guard far above its level marks a guard post. Returns the post or nil.
function A.note_attacker(u, player)
    if not u or not player then return nil end
    if safe(function() return u:is_valid() end) ~= true then return nil end
    if safe(function() return u:is_player() end) == true then return nil end
    local name = safe(function() return u:get_name() end)
    if not A.is_guard_name(name) then return nil end
    local lu, lp = tonumber(safe(function() return u:get_level() end)), tonumber(safe(function() return player:get_level() end))
    if not lu or not lp or lu < lp + A.GUARD_LEVELS then return nil end
    local p = safe(function() return u:get_position() end)
    if type(p) ~= "table" or type(p.x) ~= "number" then return nil end
    local map = safe(core.get_instance_id)
    return A.add_post(p.x, p.y, p.z, map, name)
end

function A.posts() return st.posts end

function A.towns(x, y, map)
    local d = data()
    if type(x) ~= "number" or map == nil then return {} end
    local out = {}
    for _, p in ipairs(st.posts) do
        if p.map == map and d2(x, y, p.x, p.y) - p.r <= A.TOWN_YD then
            out[#out + 1] = { x = p.x, y = p.y, z = p.z, r = p.r, label = p.label, kind = p.kind }
        end
    end
    if not d then return out end
    local mine = A.side()
    if mine then
        for _, t in ipairs(d.towns or {}) do
            if t.map == map and t.side ~= mine and d2(x, y, t.x, t.y) - t.r <= A.TOWN_YD then
                out[#out + 1] = { x = t.x, y = t.y, z = t.z, r = t.r, label = t.label, kind = "enemy town" }
            end
        end
    end
    for _, t in ipairs(d.neutral or {}) do
        if t.map == map and d2(x, y, t.x, t.y) - t.r <= A.TOWN_YD then
            local s = A.standing(t.rep)
            if s and s <= A.HOSTILE then
                out[#out + 1] = { x = t.x, y = t.y, z = t.z, r = t.r, label = t.name, kind = "hostile town" }
            end
        end
    end
    table.sort(out, function(a, b) return d2(x, y, a.x, a.y) - a.r < d2(x, y, b.x, b.y) - b.r end)
    while #out > A.TOWN_MAX do out[#out] = nil end
    return out
end

--- 0.1.51 (log 2026-12-08: 4 deaths to Crossroads guards): the enemy / hostile town (x, y) stands in on continent `map`
--- ({ x, y, z, r, label, kind }), or nil. flee.lua runs from any attack there; death.lua revives on its outer side.
function A.inside_town(x, y, map)
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    if map == nil then map = safe(core.get_instance_id) end
    if map == nil then return nil end
    for _, t in ipairs(A.towns(x, y, map)) do
        if d2(x, y, t.x, t.y) <= t.r then return t end
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- enemy players
-- ----------------------------------------------------------------------------
--- An enemy player flagged for PvP and alive.
function A.flagged_enemy(u, player)
    if not u or not player then return false end
    if safe(function() return u:is_valid() end) ~= true then return false end
    if safe(function() return u:is_player() end) ~= true then return false end
    local g, mg = safe(function() return u:get_guid() end), safe(function() return player:get_guid() end)
    if g == nil or g == mg then return false end
    if safe(function() return u:is_enemy_with(player) end) ~= true then return false end
    if safe(function() return u:is_pvp_flagged() end) ~= true then return false end
    if safe(function() return u:is_dead() end) == true or safe(function() return u:is_ghost() end) == true then return false end
    return true
end

--- Rescan the visible players. True when the set of avoided players (or a zone's place) changed.
function A.scan(player, now)
    now = tonumber(now) or now_s()
    if now - st.scan_t < A.SCAN_GAP then return false end
    st.scan_t = now
    if not player then return false end
    local pp = safe(function() return player:get_position() end)
    if type(pp) ~= "table" or type(pp.x) ~= "number" then return false end
    -- 0.1.78 / Party 0.2.58: the shared object scan (targeting.visible_objects falls back to get_all_objects when
    -- get_visible_objects answers nothing); the raw call stays only for a missing targeting module.
    local tg = package.loaded["targeting"]
    local list = (type(tg) == "table" and type(tg.visible_objects) == "function") and safe(tg.visible_objects) or nil
    if type(list) ~= "table" then
        list = core.object_manager and safe(core.object_manager.get_visible_objects) or nil
    end
    local seen, changed = {}, false
    for _, u in ipairs(type(list) == "table" and list or {}) do
        if A.flagged_enemy(u, player) then
            local p = safe(function() return u:get_position() end)
            if type(p) == "table" and type(p.x) == "number" and d2(pp.x, pp.y, p.x, p.y) <= A.PLAYER_YD then
                local g = tostring(safe(function() return u:get_guid() end))
                seen[g] = true
                local z = st.players[g]
                if not z then
                    st.players[g] = { x = p.x, y = p.y, z = p.z or pp.z, name = safe(function() return u:get_name() end) }
                    changed = true
                    trail("avoidance: flagged enemy player %s %.0f yd away - keeping %d yd from them",
                        tostring(st.players[g].name), d2(pp.x, pp.y, p.x, p.y), A.PLAYER_R)
                elseif d2(z.x, z.y, p.x, p.y) >= A.PLAYER_MOVE then
                    z.x, z.y, z.z = p.x, p.y, p.z or z.z
                    changed = true
                end
            end
        end
    end
    for g in pairs(st.players) do
        if not seen[g] then st.players[g] = nil changed = true end
    end
    return changed
end

-- ----------------------------------------------------------------------------
-- AXIOM walk options
-- ----------------------------------------------------------------------------
--- avoid_zones entries for a walk from (x, y) on continent `map`.
function A.zones(x, y, z, map)
    local out = {}
    local ps = {}
    for _, p in pairs(st.players) do ps[#ps + 1] = p end
    table.sort(ps, function(a, b) return d2(x, y, a.x, a.y) < d2(x, y, b.x, b.y) end)
    for i = 1, math.min(A.PLAYER_MAX, #ps) do
        local p = ps[i]
        out[#out + 1] = { x = p.x, y = p.y, z = p.z or z, radius = A.PLAYER_R, cost = A.PLAYER_COST }
    end
    for _, t in ipairs(A.towns(x, y, map)) do
        out[#out + 1] = { x = t.x, y = t.y, z = t.z, radius = t.r, cost = A.TOWN_COST, keep_away = true }
        local key = t.kind .. "|" .. t.label .. "|" .. math.floor(t.x)
        if not st.said[key] then
            st.said[key] = true
            trail("avoidance: %s %s (%.0f yd across) is avoided", t.kind, tostring(t.label), t.r * 2)
        end
    end
    return out
end

--- The zones for the walk being sent now (movement/axiom S.zone_options).
function A.walk_zones()
    local p = me()
    local pos = p and safe(function() return p:get_position() end)
    if type(pos) ~= "table" or type(pos.x) ~= "number" then return {} end
    local map = safe(core.get_instance_id)
    return A.zones(pos.x, pos.y, pos.z or 0, map)
end

-- Polestar Questing 0.1.82 / Party 0.2.62 (user 2026-12-11: "Make this logic compatible with the Axiom navigation enemy
-- target avoidance when called"): AXIOM calls avoid_ring(unit, info) for each red mob its avoid_mobs considers (docs
-- walk-options: <= 0 or false suppresses the ring). The enemy the bot is walking to FIGHT (state.target, kind "kill") gets
-- no ring - avoid_mobs no longer bends the approach walk away from the very mob the 360-degree scan picked. Every other mob
-- keeps the built-in ring (nil), an elite guard the wider one.
function A.is_fight_target(unit)
    local s = package.loaded["state"]
    local tg = type(s) == "table" and type(s.target) == "table" and s.target or nil
    if not tg or tg.guid == nil or tg.kind ~= "kill" then return false end
    local g = safe(function() return unit:get_guid() end)
    return g ~= nil and g == tg.guid
end

--- avoid_ring for every red mob AXIOM considers: our fight target none (0.1.82), an elite guard a wider ring, every other
--- mob the built-in one.
function A.ring(unit, info)
    if A.is_fight_target(unit) then return 0 end
    local d = data()
    local id = type(info) == "table" and tonumber(info.npc_id) or nil
    if d and id and d.guards and d.guards[id] then
        local r = (tonumber(info.rule) or 20) + A.GUARD_EXTRA
        if r > A.RING_MAX then r = A.RING_MAX end
        return r
    end
    return nil
end

--- Per update: rescan the players; a changed set re-routes our running zoned walk.
function A.tick()
    local p = me()
    if not p then return false end
    local now = now_s()
    if not A.scan(p, now) then return false end
    local ok, S = pcall(require, "movement/axiom")
    if not ok or type(S) ~= "table" then return false end
    if type(S.bump_zones) == "function" then S.bump_zones() end
    if now - st.replan_t < A.REPLAN_GAP then return false end
    local c = S.client()
    if c and type(S.zoned_running) == "function" and S.zoned_running(c) then
        st.replan_t = now
        return S.soft_replan(c) == true
    end
    return false
end

function A.reset()
    st.side, st.side_from, st.standings, st.read_t, st.players, st.scan_t, st.replan_t, st.said =
        nil, nil, {}, -1e9, {}, -1e9, -1e9, {}
end
A._st = st

-- hand the zones to the AXIOM adapter
do
    local ok, S = pcall(require, "movement/axiom")
    if ok and type(S) == "table" and type(S.set_extra_zones) == "function" then S.set_extra_zones(A.walk_zones) end
end

return A
