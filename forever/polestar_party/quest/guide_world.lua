-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- quest/guide_world.lua - finding things in the world and drop sources from the item name
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of quest/guide.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local GS, MAX_RANGE, call, geometry, guide, indexable = E.GS, E.MAX_RANGE, E.call, E.geometry, E.guide, E.indexable
    local memo, name_wanted, object_wanted, safe, shape_goal, strip_progress = E.memo, E.name_wanted, E.object_wanted, E.safe, E.shape_goal, E.strip_progress
    local visible_objects = E.visible_objects
-- ============================================================================
-- FINDING THINGS IN THE WORLD
-- ============================================================================

--- The nearest visible game object this goal wants, or nil.
---
--- Objects are not units: the mob scan will never return a chest or a herb,
--- so this walks the visible-object list itself.
local kind_logged = {}                       -- 1.7.17
-- 1.2.179 (user: "edit the search range from guide waypoints for quest items and quest
-- targets"): the General-tab sliders, measured from the goal's guide waypoint(s); from the
-- character when the goal has none.
guide.RANGE_DEFAULT = { item = 150, target = 100 }

--- { yards, range (from the player, for the scan), inside(pos) } for "item" / "target".
function guide.search_area(kind, goal, player)
    local yards = guide.RANGE_DEFAULT[kind] or 100
    local ok, gui = pcall(require, "gui")
    if ok and type(gui) == "table" and type(gui.slider) == "function" then
        local key = kind == "item" and "quest_item_range" or "quest_target_range"
        yards = tonumber(gui.slider(key, yards)) or yards
    end
    local points = {}
    local wps = goal and safe(function() return guide.goal_waypoints(goal) end) or nil
    for i = 1, #(type(wps) == "table" and wps or {}) do
        if wps[i].pos then points[#points + 1] = wps[i].pos end
    end
    local me = player and safe(function() return player:get_position() end) or nil
    local function flat(a, c) return math.sqrt((a.x - c.x) ^ 2 + (a.y - c.y) ^ 2) end
    return {
        yards = yards,
        range = #points > 0 and MAX_RANGE or math.min(yards, MAX_RANGE),
        inside = function(pos)
            if not pos then return false end
            if #points == 0 then return me ~= nil and flat(pos, me) <= yards end
            for i = 1, #points do
                if flat(pos, points[i]) <= yards then return true end
            end
            return false
        end,
    }
end

-- 0.1.56 NEAREST GROUND ITEM (logs 2026-12-08, "collect Draenethyst Crystal": 20+ crystals in
-- view, every one ranked by its distance to the goal's first waypoint, and that waypoint moved
-- with the arrow): the bot walked to a different crystal 190 yd away every 2-5 s and never
-- reached one in 40 minutes. A collect goal (many objects of one name, any of them will do)
-- ranks by distance from the PLAYER; a click goal keeps the waypoint ranking (one particular
-- object). `keep` (a guid): the object already being walked to stays chosen unless another is
-- more than KEEP_YD closer.
guide.KEEP_YD = 15
function guide.find_object(player, range, goal, skip, ground_giver, area, keep)
    if not player then
        return nil, nil
    end
    range = math.min(tonumber(range) or 30, MAX_RANGE)

    local ids, names
    if ground_giver then
        ids, names = {}, {}
        for _, field in ipairs({"npc", "target"}) do
            local name = goal and goal[field]
            if type(name) == "string" and name ~= "" then names[name:match("^%s*(.-)%s*$"):lower()] = true end
        end
    else
        ids, names = guide.targets(goal)
    end
    -- Nothing named means nothing to look for. Returning the nearest object
    -- of any kind would have the bot clicking scenery.
    if next(ids) == nil and next(names) == nil then
        return nil, nil
    end

    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end

    local me = safe(function() return player:get_position() end)
    if not me then
        return nil, nil
    end

    -- GUIDE (user, 2026-10-17): a world object is matched by NAME - no
    -- documented game_object call returns its entry id (get_npc_id is
    -- NPC-only), so the click goal's target_id never matches. Kept: basic
    -- objects (not a unit, not an item) the client will use (can_be_used);
    -- several with the name -> the one nearest this goal's own waypoint.
    local anchor = nil
    local gw = goal and guide.goal_waypoints(goal) or nil
    if type(gw) == "table" and gw[1] and gw[1].pos then anchor = gw[1].pos end
    local nearest = not ground_giver and type(goal) == "table" and guide.classify(goal) == "collect"
    local best, best_d, best_key, best_usable
    local kept, kept_d
    for i = 1, #list do
        local o = list[i]
        if indexable(o) and call(o.is_valid, o) == true then
            if call(o.is_basic_object, o) == true and call(o.is_unit, o) ~= true
                and call(o.is_item, o) ~= true
                and not (skip and skip[call(o.get_guid, o) or false]) then
                local name = call(o.get_name, o)
                local usable = call(o.can_be_used, o) == true
                local exact = type(name) == "string" and (ground_giver and names[name:lower()] or names[name])
                if exact or (usable and not ground_giver and object_wanted(name, names)) then
                    local pos = call(o.get_position, o)
                    if pos then
                        local d = call(player.distance_to, player, o)
                        if type(d) ~= "number" then
                            d = geometry.distance(me, pos)
                        end
                        local k = (anchor and not nearest) and geometry.distance(anchor, pos) or d
                        local fits = d <= range and (not area or area.inside(pos))
                        if fits and keep ~= nil and call(o.get_guid, o) == keep then
                            kept, kept_d = o, d
                        end
                        if fits and (best_key == nil or (usable and not best_usable)
                            or (usable == best_usable and k < best_key)) then
                            best, best_d, best_key, best_usable = o, d, k, usable
                        end
                    end
                end
            end
        end
    end
    if kept and best and kept ~= best and type(best_d) == "number" and kept_d <= best_d + guide.KEEP_YD then
        best, best_d = kept, kept_d
    end
    -- 1.7.17 (step 29: the guide's text says "click Portal Kaalez" on the Portal
    -- Grimh step): nothing of that name - a usable object of the same KIND (the
    -- name's first word, "Portal") standing within KIND_YD of this goal's own
    -- waypoint is the one meant (logged once per object)
    if not best and anchor and not ground_giver then
        local kind = nil
        for n in pairs(names) do
            if type(n) == "string" then
                local w = n:match("^(%a+)%s")
                if w and #w >= 4 then kind = string.lower(w) end
            end
        end
        if kind then
            local KIND_YD = 20
            for i = 1, #list do
                local o = list[i]
                if indexable(o) and call(o.is_valid, o) ~= false and call(o.is_basic_object, o) == true
                    and call(o.is_unit, o) ~= true and call(o.is_item, o) ~= true and call(o.can_be_used, o) == true
                    and not (skip and skip[call(o.get_guid, o) or false]) then
                    local on = call(o.get_name, o)
                    local w = type(on) == "string" and on:match("^(%a+)") or nil
                    local pos = call(o.get_position, o)
                    if w and string.lower(w) == kind and pos then
                        local k = geometry.distance(anchor, pos)
                        local d = call(player.distance_to, player, o) or geometry.distance(me, pos)
                        if k <= KIND_YD and d <= range and (not area or area.inside(pos))
                            and (best_key == nil or k < best_key) then
                            best, best_d, best_key = o, d, k
                        end
                    end
                end
            end
            if best then
                local g = call(best.get_guid, best)
                if g and not kind_logged[g] then
                    kind_logged[g] = true
                    local ok_l, log = pcall(require, "errorlog")
                    if ok_l and type(log) == "table" and type(log.trail) == "function" then
                        log.trail("guide", "no object named for this goal at its waypoint - using %s (same kind, %.0f yd from the waypoint)",
                            tostring(call(best.get_name, best)), best_key or -1)
                    end
                end
            end
        end
    end
    return best, best_d
end

local function tap_denied(u)
    local v = call(u.is_tap_denied, u)
    return v == true or (type(v) == "number" and v ~= 0)
end

--- Can the bot fight this unit? Alive, not a player, attackable.
local function fightable(player, u)
    if not (indexable(u) and call(u.is_valid, u) == true
        and call(u.is_unit, u) == true
        and call(u.is_dead_or_ghost, u) ~= true
        and call(u.is_player, u) ~= true
        and not tap_denied(u)                -- audit 2026-10-17: is_tap_denied returns a number
        and call(player.can_attack, player, u) ~= false) then
        return false
    end
    -- 1.2.30: "Avoid other player targets" - a mob another player is fighting
    do
        local okt, tgm = pcall(require, "targeting")
        if okt and type(tgm) == "table" and type(tgm.fought_by_other_player) == "function"
            and tgm.fought_by_other_player(player, u) == true then
            return false
        end
    end
    -- GUIDE avoid lines: never fought
    local aid, aname = guide.avoided()
    local nid = call(u.get_npc_id, u)    -- (u is a unit: checked above)
    if (type(nid) == "number" and aid[nid]) or aname[call(u.get_name, u) or false] then
        return false
    end
    -- Never more than 5 levels above the player (2.95.0).
    local my_lvl = call(player.get_level, player)
    local lvl = call(u.get_level, u)
    if type(my_lvl) == "number" and type(lvl) == "number" and lvl > my_lvl + 5 then
        return false
    end
    -- Not one movement has given up on (2.84.0, the re-pathing ladder).
    local ok_s, st = pcall(require, "state")
    if ok_s and st and type(st.is_unreachable) == "function"
        and st.is_unreachable(call(u.get_guid, u)) then
        return false
    end
    -- Not in an area the player died in repeatedly (deathzones.lua, 2.247.0).
    local ok_t, tg = pcall(require, "targeting")
    if ok_t and type(tg) == "table" and type(tg.in_death_zone) == "function" and tg.in_death_zone(u) then
        return false
    end
    -- Not behind a wall, down a mine under the player or on a ledge overhead
    -- (2.81.0) - targeting.can_see, cached per mob.
    local t = GS.targeting_mod
    if t == nil then
        local ok, m = pcall(require, "targeting")
        t = (ok and type(m) == "table") and m or false
        GS.targeting_mod = t
    end
    if t and type(t.can_see) == "function" then
        return t.can_see(player, u) == true
    end
    return true
end

--- The nearest unit this goal wants to fight, or nil.
---
--- Name-matched against the guide's objective names, because its mob and
--- target steps carry names rather than creature ids. An id is used when the
--- guide happens to supply one.
function guide.find_mob(player, range, goal, primary, area)
    if not player then
        return nil, nil
    end
    local targeting = package.loaded["targeting"]
    local limit = targeting and tonumber(targeting.ENEMY_SCAN) or 50
    range = math.min(tonumber(range) or limit, limit)
    if area then range = area.range end                 -- 1.2.179: the slider, from the waypoint

    local ids, names = guide.targets(goal, primary)
    if next(ids) == nil and next(names) == nil then
        return nil, nil
    end

    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end

    local aid, aname = guide.avoided()
    local best, best_d, best_sc = nil, nil, nil
    local esp = package.loaded["esp"]
    local rotation = package.loaded["rotation"]
    local class = rotation and type(rotation.active) == "function" and rotation.active(player)
    local pull_score = class and class.pull_score
    for i = 1, #list do
        local u = list[i]
        -- Cheap filters first, fightable last (2.145.0): the id / name and the
        -- distance rule out most units without fightable's native calls.
        if indexable(u) and call(u.is_valid, u) == true and call(u.is_unit, u) == true
            and call(u.is_player, u) ~= true then
            -- 1.4.0 (guide spec): get_npc_id (NPCs only) against the goal's ids
            local uid = call(u.get_npc_id, u)
            local want = (type(uid) == "number" and ids[uid] == true)
                or name_wanted(call(u.get_name, u), names)          -- 1.5.1: the goal's own mob names
            if want and not aid[uid] and not aname[call(u.get_name, u)] then
                local d = call(player.distance_to, player, u)
                if type(d) == "number" and d <= range and (not area or area.inside(call(u.get_position, u))) then
                    local pen = (type(esp) == "table" and type(esp.penalty) == "function") and (select(1, call(esp.penalty, u)) or 0) or 0
                    local bonus = pull_score and (call(function() return pull_score(player, u, d) end) or 0) or 0
                    local sc = d + pen - bonus
                    if (best_sc == nil or sc < best_sc) and fightable(player, u) then
                        best, best_d, best_sc = u, d, sc
                    end
                end
            end
        end
    end
    return best, best_d
end

--- 2.287.0: the nearest mob named by ANOTHER unfinished kill goal of the
--- current the old guide step (each by its own targets: line + objectives), or
--- nil. Replaces the step's generic target lines as the kill fallback: in
--- Northshire they listed Young Wolf for a Kobold Vermin step and a wolf was
--- always within reach, so the bot fought wolves instead of the quest.
function guide.find_other_goal_mob(player, range, goal)
    local step = guide.step()
    if not step or type(step.goals) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #step.goals do
        local g = shape_goal(step.goals[i], i)
        -- .target / .unitscan lines only set the guide's target macro: not a
        -- kill directive (.mob / .rare and quest objectives are)
        local act = string.lower(tostring(g and g.action or ""))
        if g and g.is_complete ~= true and (not goal or g.index ~= goal.index)
            and act ~= "target" and act ~= "unitscan"
            and guide.classify(g) == "kill" then
            local u, d = guide.find_mob(player, range, g, true, guide.search_area("target", g, player))
            if u and (best_d == nil or (d or 1e9) < best_d) then best, best_d = u, d or 1e9 end
        end
    end
    return best, best_d
end

--- The nearest level-appropriate hostile near a point, or nil.
---
--- The closest fightable unit with this npc id, within `range` (2.139.0).
--- Returns unit, distance, how many of that id are in range.
-- duplicate (audit D6): NPC by id -> targeting.find_npc is the copy to keep
function guide.find_npc_mob(player, range, npc_id)
    if not player or type(npc_id) ~= "number" or npc_id <= 0 then
        return nil, nil, 0
    end
    range = math.min(tonumber(range) or 40, MAX_RANGE)
    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil, 0
    end
    local best, best_d, n = nil, nil, 0
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true and call(u.is_unit, u) == true
            and call(u.get_npc_id, u) == npc_id then
            local d = call(player.distance_to, player, u)
            if type(d) == "number" and d <= range and fightable(player, u) then
                n = n + 1
                if best_d == nil or d < best_d then
                    best, best_d = u, d
                end
            end
        end
    end
    return best, best_d, n
end

--- For an item objective whose drop source the old guide does not name: its
--- waypoints sit on the camp that drops it, so what stands there is what to
--- fight. Kept to within LEVEL_GAP levels below the player, so critters and
--- grey wildlife around the camp are left alone.
local LEVEL_GAP = 4
-- A camp is judged from its waypoint, but the mob chosen must also be near the
-- PLAYER: one at the far edge of a 45-yard camp could be 90 yards off, which
-- sends the bot on a long pull-in across broken ground for a random mob.
local CAMP_REACH = 40

-- Never a camp target: nothing about these drops quest items.
local NOT_CAMP = nil
local function camp_excluded(u)
    if NOT_CAMP == nil then
        NOT_CAMP = {}
        local ok, enums = pcall(require, "common/enums")
        local ct = ok and type(enums) == "table" and enums.creature_type or nil
        if type(ct) == "table" then
            for _, k in ipairs({ "CRITTER", "NON_COMBAT_PET", "WILD_PET", "TOTEM", "GAS_CLOUD" }) do
                if type(ct[k]) == "number" then
                    NOT_CAMP[ct[k]] = true
                end
            end
        end
    end
    local t = call(u.get_creature_type, u)
    return type(t) == "number" and NOT_CAMP[t] == true
end

function guide.find_camp_mob(player, center, radius)
    if not player or not center then
        return nil, nil
    end
    radius = math.min(tonumber(radius) or 40, MAX_RANGE)
    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end
    local my_level = call(player.get_level, player) or 1
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true then
            local lvl = call(u.get_level, u) or 0
            local pos = call(u.get_position, u)
            if lvl >= my_level - LEVEL_GAP and pos and geometry.distance(center, pos) <= radius then
                local d = call(player.distance_to, player, u)
                if type(d) == "number" and d <= CAMP_REACH and (best_d == nil or d < best_d)
                    and not camp_excluded(u) and fightable(player, u) then
                    best, best_d = u, d
                end
            end
        end
    end
    return best, best_d
end

-- ============================================================================
-- DROP SOURCES FROM THE ITEM NAME (2.24.0)
-- ============================================================================
-- the old guide names the ITEM a collect objective wants - "Tough Wolf Meat" - but
-- not the creature that drops it, and no unit is called "Tough Wolf Meat". The
-- bot used to fall straight back to fighting whatever stood at the waypoint:
-- troggs, boars and rabbits for wolf meat, and the quest never moved.
--
-- Item names almost always carry the dropper's name: Tough WOLF Meat, BOAR
-- Meat, KOBOLD Candle, WENDIGO Mane, Crag BOAR Rib. So the words of the item
-- name, minus the generic ones, are matched against the words of each unit's
-- name. Plurals are folded to one form on both sides (wolves -> wolf).
local GENERIC = {}
for w in ([[
    a an the of and or in on with for from to
    tough small large big young old fresh rotten raw cured fine coarse thick
    thin heavy light broken torn ragged pristine intact whole
    meat flesh flank rib ribs shank chop steak leg legs haunch loin
    hide hides pelt pelts skin skins leather fur scale scales feather feathers
    fang fangs tooth teeth claw claws talon talons tusk tusks horn horns hoof
    hooves paw paws tail tails ear ears eye eyes heart hearts head heads skull
    skulls bone bones blood venom sac sacs gland glands wing wings mane manes
    spine spines stinger stingers carapace shell shells egg eggs gizzard
    tongue brain liver kidney essence dust powder sample samples shard shards
    fragment fragments piece pieces chunk chunks scrap scraps bundle bundles
    sack sacks bag bags crate crates box boxes pouch pouches satchel bottle
    note letter orders package parcel token tokens badge insignia ring charm
    slain killed defeated destroyed collected gathered
]]):gmatch("%a+") do
    GENERIC[w] = true
end

local function fold(w)
    w = string.lower(w)
    if #w > 4 and w:sub(-3) == "ves" then
        return w:sub(1, -4) .. "f"           -- wolves -> wolf
    end
    if #w > 4 and w:sub(-3) == "ies" then
        return w:sub(1, -4) .. "y"
    end
    if #w > 3 and w:sub(-1) == "s" and w:sub(-2) ~= "ss" then
        return w:sub(1, -2)                  -- troggs -> trogg
    end
    return w
end

--- The meaningful words of the goal's objective names, as a set, or nil.
local function source_words(goal)
    local names = guide.objective_names(goal and goal.quest_id)
    local text = goal and strip_progress(goal.text)
    local set, any = {}, false
    local function take(s)
        if type(s) ~= "string" then
            return
        end
        for w in s:gmatch("%a+") do
            local f = fold(w)
            if #f >= 3 and not GENERIC[f] and not GENERIC[string.lower(w)] then
                set[f] = true
                any = true
            end
        end
    end
    for i = 1, #names do
        take(names[i])
    end
    take(text)
    return any and set or nil
end

--- Does the goal's item name give any clue to its drop source?
function guide.has_source_words(goal)
    return memo("srcw:" .. tostring(goal and goal.index or 0), function()
        return source_words(goal) and true or false
    end) == true
end

--- The nearest fightable unit whose name shares a meaningful word with the
--- item the goal collects, or nil.
function guide.find_source_mob(player, range, goal)
    if not player then
        return nil, nil
    end
    local words = memo("srcset:" .. tostring(goal and goal.index or 0), function()
        return source_words(goal)
    end)
    if not words then
        return nil, nil
    end
    range = math.min(tonumber(range) or 50, MAX_RANGE)
    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true then
            local name = call(u.get_name, u)
            if type(name) == "string" then
                local hit = false
                for w in name:gmatch("%a+") do
                    if words[fold(w)] then
                        hit = true
                        break
                    end
                end
                if hit then
                    local d = call(player.distance_to, player, u)
                    if type(d) == "number" and d <= range and (best_d == nil or d < best_d)
                        and not camp_excluded(u) and fightable(player, u) then
                        best, best_d = u, d
                    end
                end
            end
        end
    end
    return best, best_d
end

--- The nearest unit the old guide has marked with a raid-target icon (2.53.0).
---
--- The guide puts raid markers (star ... skull, get_target_marker_index 1-8)
--- on the NPC a step wants spoken to and the mobs it wants killed. `want` is
--- "friendly" (an NPC to talk to - not attackable) or "hostile" (a mob to
--- fight - fightable). `exclude` is a GUID set to skip.
function guide.find_marked(player, range, want, exclude)
    if not player then
        return nil, nil
    end
    range = math.min(tonumber(range) or 60, MAX_RANGE)
    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true and call(u.is_unit, u) == true then
            local mark = call(u.get_target_marker_index, u)
            if type(mark) == "number" and mark >= 1 and mark <= 8
                and call(u.is_player, u) ~= true
                and call(u.is_dead_or_ghost, u) ~= true
                and not (exclude and exclude[call(u.get_guid, u) or ""]) then
                local ok
                if want == "hostile" then
                    ok = fightable(player, u)
                else
                    ok = call(player.can_attack, player, u) == false
                end
                if ok then
                    local d = call(player.distance_to, player, u)
                    if type(d) == "number" and d <= range and (best_d == nil or d < best_d) then
                        best, best_d = u, d
                    end
                end
            end
        end
    end
    return best, best_d
end

--- The best hostile mob to clear on the way to `dest`, or nil (2.51.0).
---
--- Hostile (is_enemy_with the player, or already in combat), fightable -
--- alive, attackable, not a player, not tapped by someone else - not a
--- critter / pet / totem, within `range` of the player, within `cone`
--- degrees of the direction of travel (so the bot does not turn back for
--- mobs behind it), and between `below` levels under and `above` levels over
--- the player (no greys, no dangerous elites). Nearest wins.
function guide.find_path_mob(player, dest, range, cone, below, above)
    if not player or not dest then
        return nil, nil
    end
    local me = call(player.get_position, player)
    if not me then
        return nil, nil
    end
    local hx, hy = dest.x - me.x, dest.y - me.y
    local hlen = math.sqrt(hx * hx + hy * hy)
    if hlen < 1 then
        return nil, nil
    end
    hx, hy = hx / hlen, hy / hlen
    local cos_cone = math.cos(math.rad(cone or 70))
    local my_level = call(player.get_level, player) or 1
    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end
    local best, best_d = nil, nil
    local count = 0              -- 2.119.0: hostiles in range
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true then
            local d = call(player.distance_to, player, u)
            local hostile = type(d) == "number" and d <= (range or 20)
                and (call(u.is_enemy_with, u, player) == true or call(u.is_in_combat, u) == true)
            local lvl = hostile and (call(u.get_level, u) or 0) or 0
            -- 2.268.0: a path pull is never an elite (targeting.too_strong)
            local tg = hostile and GS.targeting_mod or nil
            local strong = tg and type(tg.too_strong) == "function" and tg.too_strong(player, u)
            if hostile and not strong and lvl >= my_level - (below or 4) and lvl <= my_level + (above or 3)
                and not camp_excluded(u) and fightable(player, u) then
                local pos = call(u.get_position, u)
                if pos then
                    local ux, uy = pos.x - me.x, pos.y - me.y
                    local ul = math.sqrt(ux * ux + uy * uy)
                    -- Right beside the player counts whatever the angle.
                    if ul < 5 or (ux * hx + uy * hy) / ul >= cos_cone then
                        count = count + 1
                        if best_d == nil or d < best_d then
                            best, best_d = u, d
                        end
                    end
                end
            end
        end
    end
    return best, best_d, count
end

--- The npc id of whatever is currently targeted, or nil.
---
--- get_target is a UNIT method, not an object_manager one. An id of 0 means
--- "not a creature" - a player, a pet, an object - and is rejected.
---
--- Returns id, unit.
function guide.target_npc_id(player)
    if not player then
        return nil, nil
    end
    local target = safe(function() return player:get_target() end)
    if not target then
        return nil, nil
    end
    if safe(function() return target:is_valid() end) ~= true then
        return nil, nil
    end
    local id = geometry.object_id(target)
    if not id then
        return nil, target
    end
    return id, target
end

    return {
    }
end

return P
