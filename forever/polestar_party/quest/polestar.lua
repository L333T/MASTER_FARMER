-- ============================================================================
-- Master Farmer - Polestar Questing
-- quest/polestar.lua - the Polestar guide reader (core.addons.polestar)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Folder: Polestar_Questing
-- ============================================================================
-- Polestar Guides (the Forever leveling guide) is read through the documented
-- core.addons.polestar namespace (core 2.196+):
--   is_loaded, has_current_step, get_guide, get_current_step, get_step,
--   get_along_goals, get_current_waypoint, skip_current_step, toggle_goal.
-- This module answers the questions quest/guide.lua asks (the "seven reads":
-- is_loaded, has_current_step, get_current_step, get_current_stickies,
-- get_objectives, get_current_waypoint, get_step_waypoints, skip_current_step)
-- from Polestar, so the quest engine, NPC, travel, vendor and combat layers
-- shared with Polestar Questing work unchanged. quest/guide.lua asks for it through
-- M.namespace().
--
-- GOAL SHAPE handed to the engine: { action, quest_id, npc_id, target_id,
-- target, npc, is_complete }. One entry per Polestar goal, in Polestar order,
-- so the position in the list is the goal's engine index (M.polestar_index maps
-- it back to Polestar's own goal index for toggle_goal).
--
-- COMPLETION: Polestar's status decides. "done", "skipped" and "na" (not for this
-- character) are complete; an OPTIONAL open goal never holds the step, so it is
-- reported complete too. A note is text. Nothing is ever guessed complete.
--
-- LIVE vs SHOWN STEP: get_current_step() is always the live step. The arrow
-- (get_current_waypoint) follows the step the window SHOWS, which the player can
-- page away from the route. An arrow whose step is not the live step is never used:
-- the destination is then the live step's own goal point (the marked goal first).
--
-- TASK GOALS: a "task" goal is a self-report Polestar cannot see (it holds the
-- step until ticked). Once every other counted goal of the step is done, the task
-- goals are ticked with toggle_goal - after a settle time, once each, logged.
-- 0.1.10: ticking is an ACTION, never part of a read: only NS.tick_tasks (called by
-- the quest engine while the bot runs) ticks. A refused toggle (false) is retried
-- TASK_TRIES times, TASK_RETRY seconds apart.
-- ============================================================================

local M = {}

-- ----------------------------------------------------------------------------
-- the verb table: Polestar verb -> the action key quest/guide.lua understands
-- ----------------------------------------------------------------------------
local VERBS = {
    accept = "accept", turnin = "turnin",
    kill = "kill", collect = "get", ["goto"] = "goto", talk = "talk",
    use = "use", buy = "buy", vendor = "vendor", train = "trainer",
    sethome = "home", hearth = "hearth", fly = "fly", getfp = "fpath",
    level = "level", note = "text", equip = "equip",
    abandon = "abandon",                -- quest/goal_actions: core.quests.abandon_quest_by_id
    destroy = "trash",                  -- quest/goal_actions: delete the bag item (never the Hearthstone)
    deposit = "bank",                   -- quest/goal_actions: held for the player (no bank API)
    enter = "goto",                     -- walk to the place (a zone / building / dungeon door)
    explore = "goto",                   -- walk to the place; Polestar completes it on discovery
    die = "learnspell",                 -- engine kind manual: going to die is left to the player
    -- Polestar reads these itself; the bot waits (and skips the step after 300 s without progress)
    -- (the key "condition" is the engine's kind wait: the goal's status comes from Polestar)
    money = "condition", skill = "condition", rep = "condition", achieve = "condition", auction = "condition",
    wait = "condition", buff = "condition", learn = "condition", spec = "condition", craft = "condition",
    cast = "condition",
    -- "complete" (a quest objective), "interact" and "task" are resolved per goal
}
M.VERBS = VERBS
M.HEARTHSTONE_ID = 6948

local TASK_SETTLE = 3.0               -- seconds every other goal must have been done
M.TASK_SETTLE = TASK_SETTLE

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    -- 0.1.34 (audit API-03): reported once per site (errsite.lua), no longer swallowed
    local okr, es = pcall(require, "errsite")
    if okr and type(es) == "table" then es.report("quest/polestar", v) end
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

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then
        pcall(el.trail, "polestar", fmt, ...)
    end
end

--- core.addons.polestar, or nil when this build has none (core before 2.196).
function M.api()
    local addons = type(core) == "table" and core.addons or nil
    local ns = type(addons) == "table" and addons.polestar or nil
    if type(ns) == "table" then return ns end
    return nil
end

-- 0.1.40 (user 2026-12-08, the Sylvanas Polestar page): core.addons.polestar.get_route() -> polestar_route | nil
-- { current_leg, legs = { { kind = walk|fly|boat|zeppelin|tram|portal|teleport|hearth|lift, label, is_current,
-- straight, spell_id?, item_id?, yards?, continent_id, points = vec3[] (z 0) } } }, nil when the arrow has no target,
-- Shortest Path Forever has the route, or Polestar is not loaded. Needs core 2.306; NOT in the selected stub
-- (2026-12-05) or the runtime capture (docs/API_REQUESTS.md): used only when the function is there, else nil and the
-- callers read the arrow's text as before. Each call rebuilds the whole route - the caller polls a few times a second.
local route_said = nil
function M.has_route()
    local ns = M.api()
    return ns ~= nil and type(ns.get_route) == "function"
end
function M.route()
    local ns = M.api()
    local have = ns ~= nil and type(ns.get_route) == "function"
    if route_said ~= have then
        route_said = have
        trail("get_route %s", have and "available: travel legs come from Polestar's route"
            or "not in this core (needs 2.306): travel legs are read from the arrow's text")
    end
    if not have or safe(ns.is_loaded) ~= true then return nil end
    local r = safe(ns.get_route)
    if type(r) ~= "table" or type(r.legs) ~= "table" or type(r.current_leg) ~= "number" then return nil end
    return r
end

local function str(v)
    if type(v) == "string" and v ~= "" then return v end
    return nil
end

local function id(v)
    local n = tonumber(v)
    if n and n > 0 then return n end
    return nil
end

-- ----------------------------------------------------------------------------
-- reading the target name out of the guide window's line
-- ----------------------------------------------------------------------------
-- "Kill 8 Kobold Vermin" -> "Kobold Vermin"; "Click the Stolen Supplies" ->
-- "Stolen Supplies"; "Use Flask of Oil" -> "Flask of Oil".
local LEAD = { "kill", "slay", "defeat", "click", "open", "loot", "collect", "get", "use", "talk to",
    "speak to", "speak with", "find", "interact with", "gather", "buy", "grab", "pick up", "take",
    "turn in", "accept", "equip", "destroy", "free", "rescue", "search", "examine", "inspect" }

function M.target_from_text(text)
    local s = str(text)
    if not s then return nil end
    s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    local low = s:lower()
    for i = 1, #LEAD do
        local w = LEAD[i]
        if low:sub(1, #w + 1) == w .. " " then
            s = s:sub(#w + 2)
            break
        end
    end
    s = s:gsub("^%d+%s*[xX]?%s+", "")                    -- "8 " / "8x "
    s = s:gsub("^[Tt]he%s+", ""):gsub("^[Aa]n?%s+", "")
    s = s:gsub("%s*%b()%s*$", "")                         -- "(0/8)"
    s = s:gsub("%s*%d+%s*/%s*%d+%s*$", "")                -- "0/8"
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    return s
end

-- ----------------------------------------------------------------------------
-- one Polestar goal -> one engine goal
-- ----------------------------------------------------------------------------
--- True when the goal does not hold the step: done, skipped, not for this
--- character, or optional and still open.
-- 0.1.44 (user 2026-12-08, finding 6): "Do Optional Goals Nearby" (gui optional_near, off by default). An open optional
-- goal whose place is within OPT_NEAR yd of the player the first time its step is read is worked like any other goal; the
-- choice is kept for that goal (no flapping as the player walks). Off, or farther, it is passed as before (Polestar's
-- optional goal never holds the step, so the step can still move on without it).
M.OPT_NEAR = 150
local OPT = { n = 0, take = {} }
M._OPT = OPT
local function optional_taken(g)
    local okg, gui = pcall(require, "gui")
    if not okg or type(gui) ~= "table" or type(gui.is_on) ~= "function" then return false end
    local okn, on = pcall(gui.is_on, "optional_near", false)
    if not okn or on ~= true then return false end
    local key = tostring(g.step) .. "|" .. tostring(g.index) .. "|" .. tostring(g.text)
    local v = OPT.take[key]
    if v ~= nil then return v end
    if g.has_position ~= true or g.position == nil then return false end
    local okp, izi = pcall(require, "common/izi_sdk")
    local me = okp and type(izi) == "table" and type(izi.me) == "function" and safe(izi.me) or nil
    local here = me and safe(function() return me:get_position() end) or nil
    local gx, gy = safe(function() return g.position.x end), safe(function() return g.position.y end)
    if type(here) ~= "table" or type(here.x) ~= "number" or type(gx) ~= "number" or type(gy) ~= "number" then return false end
    v = (here.x - gx) ^ 2 + (here.y - gy) ^ 2 <= M.OPT_NEAR * M.OPT_NEAR
    if OPT.n >= 200 then OPT.take, OPT.n = {}, 0 end
    OPT.take[key], OPT.n = v, OPT.n + 1
    if v then trail("optional goal %s of step %s taken (within %d yd): %s", tostring(g.index), tostring(g.step), M.OPT_NEAR, tostring(g.text)) end
    return v
end

function M.counts_as_complete(g)
    if type(g) ~= "table" then return true end
    local st = g.status
    if g.is_complete == true or st == "done" or st == "skipped" or st == "na" then return true end
    if g.optional == true then return not optional_taken(g) end
    return false
end

--- The engine action key for a Polestar goal.
function M.action_for(g)
    local verb = type(g.type) == "string" and g.type:lower() or ""
    if verb == "complete" then
        return "complete"                           -- walk to its place and wait for the quest to complete (engine kind wait)
    end
    if verb == "interact" then
        return id(g.npc_id) and "clicknpc" or "click"
    end
    if verb == "task" then return "confirm" end     -- a self-report: ticked by tick_tasks
    -- 0.1.3: "use Hearthstone" written as a use goal is the Hearthstone goal (engine kind hearth:
    -- stands still, waits out the cooldown, uses item 6948) - not a generic item use
    if verb == "use" and id(g.item_id) == M.HEARTHSTONE_ID then return "hearth" end
    if VERBS[verb] then return VERBS[verb] end
    return verb ~= "" and verb or "text"
end

-- ----------------------------------------------------------------------------
-- where an item drops / which object holds it / where the mobs stand
-- (data/polestar_sources.lua, from the installed guide data: tools/import_polestar_sources.py)
-- ----------------------------------------------------------------------------
local SOURCES = nil
local function source_table()
    if SOURCES == nil then
        local ok, t = pcall(require, "data/polestar_sources")
        SOURCES = (ok and type(t) == "table") and t or false
    end
    return SOURCES or nil
end
function M._set_sources(t) SOURCES = t end

local VERB_KEY = { collect = "c", kill = "k", interact = "i" }

--- The data row of a goal: { s = sources, o = object, p = spots } or nil.
function M.source_row(g)
    local tbl = source_table()
    local verb = type(g) == "table" and type(g.type) == "string" and g.type:lower() or ""
    local key = VERB_KEY[verb]
    local q, oi = id(g.quest_id), tonumber(g.objective) or 0
    if not tbl or not key or not q then return nil end
    local r = tbl[key .. ":" .. q .. ":" .. oi]
    if r == nil and oi == 0 then r = tbl[key .. ":" .. q .. ":1"] end
    return r
end

--- "Handful of Oats from Sack of Oats" -> "Handful of Oats", "Sack of Oats".
function M.split_from(name)
    local s = str(name)
    if not s then return nil, nil end
    local item, src = s:match("^(.-)%s+from%s+(.+)$")
    if item and item ~= "" and src and src ~= "" then return item, src end
    return s, nil
end

local function add_name(list, seen, n)
    if type(n) == "string" and n ~= "" and not seen[n] then
        seen[n] = true
        list[#list + 1] = n
    end
end

function M.engine_goal(g)
    local action = M.action_for(g)
    local npc_id, npc = id(g.npc_id), str(g.npc_name)
    local item_id = id(g.item_id)
    local target, target_id
    local src_ids, src_names, obj_names = {}, {}, {}
    local seen_n, seen_o = {}, {}
    local row = (action == "kill" or action == "get" or action == "click" or action == "clicknpc") and M.source_row(g) or nil
    if action == "kill" then
        target = npc or M.target_from_text(g.text)
        target_id = npc_id
        npc, npc_id = nil, nil
    elseif action == "get" then
        local item, src = M.split_from(M.target_from_text(g.text))
        target = item
        target_id = item_id
        if src and not (row and row.s) then   -- 0.1.10: also a spots-only data row (78 rows have no sources)
            add_name(src_names, seen_n, src)
            add_name(obj_names, seen_o, src)
        end
    elseif action == "use" or action == "buy" or action == "equip" or action == "trash" then
        target = M.target_from_text(g.text)
        target_id = item_id
    elseif action == "click" or action == "clicknpc" then
        target = M.target_from_text(g.text)
        if action == "click" and row and row.o then
            target = row.o[2]
            add_name(obj_names, seen_o, row.o[2])
        end
    elseif action == "complete" then
        target = M.target_from_text(g.text)
    elseif action == "fly" or action == "fpath" or action == "goto" or action == "hearth" or action == "level"
        or action == "condition" or action == "learnspell" then
        target = str(g.text)
    end
    if row and row.s then
        for _, e in ipairs(row.s) do
            if e[1] == "o" then
                add_name(obj_names, seen_o, e[3])
            else
                if e[2] and e[2] > 0 then src_ids[#src_ids + 1] = e[2] end
                add_name(src_names, seen_n, e[3])
            end
        end
    end
    -- Phase 2 (I2): a "get" goal with no source in the static import takes its droppers and objects from Polestar's QuestDB
    -- (itemsrc, data/polestar_items.lua).
    if action == "get" and item_id and #src_ids == 0 and #obj_names == 0 then
        local oki, isrc = pcall(require, "itemsrc")
        if oki and type(isrc) == "table" then
            for _, n in ipairs(isrc.droppers(item_id)) do src_ids[#src_ids + 1] = n end
            for _, n in ipairs(isrc.object_names(item_id)) do add_name(obj_names, seen_o, n) end
        end
    end
    return {
        action = action,
        quest_id = id(g.quest_id),
        npc_id = npc_id,
        target_id = target_id,
        target = target,
        npc = npc,
        src_ids = src_ids, src_names = src_names, obj_names = obj_names,
        is_complete = M.counts_as_complete(g),
        -- extras the engine ignores but diagnostics and the GUI can show
        objective = tonumber(g.objective) or 0,
        progress = tonumber(g.progress) or 0,
        progress_max = tonumber(g.progress_max) or 0,
        line = str(g.text),
        verb = type(g.type) == "string" and g.type:lower() or nil,   -- 0.1.10: the raw Polestar verb (Questing tab)
        polestar_index = tonumber(g.index) or 0,
        polestar_status = g.status,
        is_current = g.is_current == true,
    }
end

--- A Polestar step -> the engine step { num, is_complete, goals }.
function M.engine_step(step)
    if type(step) ~= "table" then return nil end
    local num = tonumber(step.num)
    if not num or num < 1 or num % 1 ~= 0 then return nil end
    local goals = {}
    local raw = type(step.goals) == "table" and step.goals or {}
    for i = 1, #raw do
        goals[#goals + 1] = M.engine_goal(raw[i])
    end
    return {
        num = num,
        is_complete = step.is_complete == true or step.status == "done",
        goals = goals,
        title = str(step.title),
        note = str(step.note),
        along = step.along == true,
    }
end

-- ----------------------------------------------------------------------------
-- waypoints
-- ----------------------------------------------------------------------------
local function goal_waypoint(step_num, pos, g)
    if type(g) ~= "table" or g.has_position ~= true then return nil end
    local map_id = tonumber(g.map_id) or 0
    if map_id == 0 then return nil end
    return {
        map_id = map_id,
        x = tonumber(g.map_x), y = tonumber(g.map_y),
        title = str(g.text) or "",
        type = "way",
        goal_num = pos,                  -- the engine's goal index = the position in the step's goal list
        is_manual = false,
        step = step_num,
        position = g.position,
        continent_id = g.continent_id,
    }
end

--- The goal's spawn spots after its own point, nearest-neighbour ordered, as waypoints of the same
--- goal. Only for kill / collect goals whose data names spots on the goal's own map.
local function spot_waypoints(step_num, pos, g, first)
    local row = M.source_row(g)
    local out = {}
    if not row or not row.p or tonumber(row.p[1]) ~= tonumber(g.map_id) then return out end
    local left = {}
    for _, xy in ipairs(row.p[2]) do left[#left + 1] = { x = xy[1] / 100, y = xy[2] / 100 } end
    local cx, cy = first.x or 0, first.y or 0
    while #left > 0 do
        local bi, bd = 1, nil
        for i = 1, #left do
            local d = (left[i].x - cx) ^ 2 + (left[i].y - cy) ^ 2
            if not bd or d < bd then bi, bd = i, d end
        end
        local p = table.remove(left, bi)
        -- the goal's own point stands already: skip a spot within 1.5% of it
        if (p.x - (first.x or 0)) ^ 2 + (p.y - (first.y or 0)) ^ 2 > 0.015 ^ 2 then
            out[#out + 1] = {
                map_id = first.map_id, x = p.x, y = p.y, title = first.title, type = "way",
                goal_num = pos, is_manual = false, step = step_num, spot = true,
            }
        end
        cx, cy = p.x, p.y
    end
    return out
end

--- 0.1.11 (log 2026-12-05 20:24-20:53, Redridge, Great Goretusk Snout 2/5 for 29 minutes): Polestar moves a
--- search goal's point from spot to spot by itself (Spots.repick: a visited spot is left, then the oldest of two
--- comes back), so a route that STARTED at that point was re-ordered on every move and the engine's route index
--- landed on another point each time - the bot paced between two spots 690 times and killed nothing for 23 min.
--- A kill / collect goal with data spots on its map walks those spots only, nearest-neighbour from the data's
--- first (busiest) spot: the same list every tick. Polestar's moving point is used only when there are none.
function M.stable_spots(step_num, pos, g, wp)
    local row = M.source_row(g)
    if not row or not row.p or tonumber(row.p[1]) ~= tonumber(g.map_id) or type(row.p[2]) ~= "table" then return nil end
    local first = row.p[2][1]
    if type(first) ~= "table" then return nil end
    local head = {
        map_id = wp.map_id, x = first[1] / 100, y = first[2] / 100, title = wp.title, type = "way",
        goal_num = pos, is_manual = false, step = step_num, spot = true, continent_id = wp.continent_id,
    }
    local out = { head }
    for _, sp in ipairs(spot_waypoints(step_num, pos, g, head)) do
        sp.continent_id = wp.continent_id
        out[#out + 1] = sp
    end
    return out
end

--- Every open goal of a step that has a place, in step order; a kill / collect goal with data spots
--- walks those (M.stable_spots), not its moving point.
function M.step_waypoints(step)
    local out = {}
    if type(step) ~= "table" then return out end
    local raw = type(step.goals) == "table" and step.goals or {}
    for i = 1, #raw do
        local g = raw[i]
        if not M.counts_as_complete(g) then
            local wp = goal_waypoint(step.num, i, g)
            if wp then
                local verb = type(g.type) == "string" and g.type:lower() or ""
                local spots = (verb == "kill" or verb == "collect") and M.stable_spots(step.num, i, g, wp) or nil
                if spots and #spots > 0 then
                    for _, sp in ipairs(spots) do out[#out + 1] = sp end
                else
                    out[#out + 1] = wp
                end
            end
        end
    end
    return out
end

--- The engine position of the goal with Polestar index `index` in the step (nil when none).
function M.position_of(step, index)
    local raw = type(step) == "table" and type(step.goals) == "table" and step.goals or {}
    for i = 1, #raw do
        if tonumber(raw[i].index) == tonumber(index) then return i end
    end
    return nil
end

--- The arrow the engine follows. Polestar's own arrow when it belongs to the
--- live step; otherwise the live step's marked goal, then its first open goal
--- with a place. nil when nothing on the step has a place.
function M.pick_waypoint(live_step, arrow)
    if type(live_step) ~= "table" then return nil end
    local wps = M.step_waypoints(live_step)
    if type(arrow) == "table" and arrow.is_valid == true and arrow.has_position == true
        and tonumber(arrow.step) == tonumber(live_step.num) and (tonumber(arrow.map_id) or 0) ~= 0 then
        return {
            map_id = tonumber(arrow.map_id), x = tonumber(arrow.map_x), y = tonumber(arrow.map_y),
            title = str(arrow.label) or "", type = "way", goal_num = M.position_of(live_step, arrow.goal),
            is_manual = false, step = tonumber(arrow.step), position = arrow.position,
            radius = tonumber(arrow.radius), continent_id = arrow.continent_id,
        }
    end
    local raw = type(live_step.goals) == "table" and live_step.goals or {}
    for i = 1, #raw do
        local g = raw[i]
        if g.is_current == true and not M.counts_as_complete(g) then
            local wp = goal_waypoint(live_step.num, i, g)
            if wp then return wp end
        end
    end
    return wps[1]
end

-- ----------------------------------------------------------------------------
-- objectives (target ids / names of the step and its along goals)
-- ----------------------------------------------------------------------------
function M.objectives(steps)
    local out = {}
    for s = 1, #steps do
        local goals = type(steps[s]) == "table" and steps[s].goals or {}
        for i = 1, #goals do
            local g = goals[i]
            if not M.counts_as_complete(g) then
                local a = M.action_for(g)
                local eg = M.engine_goal(g)
                for _, i in ipairs(eg.src_ids) do out[#out + 1] = i end
                for _, n in ipairs(eg.obj_names) do out[#out + 1] = n end
                if a == "kill" then
                    out[#out + 1] = id(g.npc_id) or M.target_from_text(g.text)
                elseif a == "click" then
                    out[#out + 1] = M.target_from_text(g.text)
                end
            end
        end
    end
    return out
end

--- The along goals grouped into sticky steps (one per Polestar step number).
function M.sticky_steps(along)
    local by, order = {}, {}
    for i = 1, #(type(along) == "table" and along or {}) do
        local g = along[i]
        local n = tonumber(g.step)
        if n and n >= 1 and n % 1 == 0 then
            if not by[n] then
                by[n] = { num = n, is_complete = false, goals = {} }
                order[#order + 1] = n
            end
            local list = by[n].goals
            list[#list + 1] = g
        end
    end
    local out = {}
    for i = 1, #order do out[#out + 1] = by[order[i]] end
    return out
end

-- ----------------------------------------------------------------------------
-- task goals (self-reports Polestar cannot see)
-- ----------------------------------------------------------------------------
local ticked = {}                       -- "<guide>|<step>|<goal>" -> true
local tries = {}                        -- "<guide>|<step>|<goal>" -> { n = refused toggles, t = last try }
local ready_since = {}                  -- step key -> time every other goal was first done
local TASK_TRIES, TASK_RETRY = 3, 5.0
M.TASK_TRIES, M.TASK_RETRY = TASK_TRIES, TASK_RETRY

--- Which task goals of the live step may be ticked now: the step has task goals
--- open, every other counted goal is complete, and that has held for TASK_SETTLE
--- seconds. Returns a list of Polestar goal indices (possibly empty).
function M.tickable_tasks(step, guide_id, t)
    local out = {}
    if type(step) ~= "table" then return out end
    local raw = type(step.goals) == "table" and step.goals or {}
    local open_tasks, others_open = {}, false
    for i = 1, #raw do
        local g = raw[i]
        local verb = type(g.type) == "string" and g.type:lower() or ""
        if verb == "task" then
            if g.status == "active" or g.status == "pending" then
                if g.optional ~= true then open_tasks[#open_tasks + 1] = g end
            end
        elseif verb ~= "note" and not M.counts_as_complete(g) then
            others_open = true
        end
    end
    local key = tostring(guide_id) .. "|" .. tostring(step.num)
    if #open_tasks == 0 or others_open then
        ready_since[key] = nil
        return out
    end
    ready_since[key] = ready_since[key] or t
    if t - ready_since[key] < TASK_SETTLE then return out end
    for i = 1, #open_tasks do
        local k = key .. "|" .. tostring(open_tasks[i].index)
        local tr = tries[k]
        if not ticked[k] and (not tr or (tr.n < TASK_TRIES and t - tr.t >= TASK_RETRY)) then
            out[#out + 1] = tonumber(open_tasks[i].index)
        end
    end
    return out
end

-- Phase 1 (I-verbs, docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md): Polestar closes a quest-less "interact" / "use" goal
-- itself only once a LATER quest goal of the step is done (Engine Own.laterQuestDone). With no later quest goal it holds the
-- step for good. Such a goal is ticked once (toggle_goal) when it is the step's only open goal and the bot sent an interact /
-- object use / item use (actlog.since) after it became so, then waited QUESTLESS_SETTLE s for Polestar to see it itself.
-- Quest-less "kill" goals are left to Polestar and the step watchdog (no kill is stamped per goal).
M.QUESTLESS_VERBS = { interact = true, use = true }
M.QUESTLESS_SETTLE = 3
local questless_since = {}             -- "<guide>|<step>|<goal>" -> time it became the step's only open goal
function M.tickable_questless(step, guide_id, t, since)
    local out = {}
    if type(step) ~= "table" or type(step.goals) ~= "table" then return out end
    local raw, open, open_n = step.goals, nil, 0
    for i = 1, #raw do
        local g = raw[i]
        local verb = type(g.type) == "string" and g.type:lower() or ""
        if verb ~= "note" and verb ~= "task" and not M.counts_as_complete(g) then
            open_n = open_n + 1
            open = { g = g, i = i, verb = verb }
        end
    end
    local base = tostring(guide_id) .. "|" .. tostring(step.num)
    if open_n ~= 1 or not M.QUESTLESS_VERBS[open.verb] or id(open.g.quest_id) or open.g.optional == true then
        for k in pairs(questless_since) do
            if k:sub(1, #base + 1) == base .. "|" then questless_since[k] = nil end
        end
        return out
    end
    for j = open.i + 1, #raw do
        if id(raw[j].quest_id) then return out end   -- Polestar closes it once that later quest goal is done
    end
    local k = base .. "|" .. tostring(open.g.index)
    if ticked[k] then return out end
    questless_since[k] = questless_since[k] or t
    local ago = type(since) == "function" and since() or nil
    if ago == nil or t - ago < questless_since[k] then return out end      -- no action since it became the open goal
    if ago < M.QUESTLESS_SETTLE then return out end                          -- give Polestar a moment to see it itself
    local tr = tries[k]
    if tr and (tr.n >= TASK_TRIES or t - tr.t < TASK_RETRY) then return out end
    out[#out + 1] = tonumber(open.g.index)
    return out
end
function M._questless_reset() questless_since = {} end

local function action_since()
    local fr = package.loaded["actlog"]
    if type(fr) ~= "table" or type(fr.since) ~= "function" then return nil end
    local ok, d = pcall(fr.since, { "interact", "use_object", "use_item" })
    return ok and tonumber(d) or nil
end

--- Tick the task goals that may be ticked now. Returns how many were ticked.
function M.tick_tasks(ns, step, guide_id)
    local t = now()
    local list = M.tickable_tasks(step, guide_id, t)
    for _, gi in ipairs(M.tickable_questless(step, guide_id, t, action_since)) do
        list[#list + 1] = gi
        trail("quest-less goal %d of step %s: the only open goal, the bot interacted - ticking it in Polestar", gi,
            tostring(type(step) == "table" and step.num))
    end
    local n = 0
    for i = 1, #list do
        local k = tostring(guide_id) .. "|" .. tostring(step.num) .. "|" .. tostring(list[i])
        local ok = safe(ns.toggle_goal, step.num, list[i])
        if ok == true then
            ticked[k] = true                         -- once each: a second toggle would clear the tick
            n = n + 1
            trail("task goal %d of step %d ticked", list[i], step.num)
        else
            local tr = tries[k] or { n = 0, t = t }
            tr.n, tr.t = tr.n + 1, t
            tries[k] = tr
            trail("task goal %d of step %d not ticked (try %d of %d)", list[i], step.num, tr.n, TASK_TRIES)
        end
    end
    return n
end

function M._reset()
    ticked, ready_since, tries, questless_since = {}, {}, {}, {}
    M.set_mirror(nil)
    M._forget_cache()
end

-- ----------------------------------------------------------------------------
-- the namespace quest/guide.lua reads (the guide seven + skip)
-- ----------------------------------------------------------------------------
local cache = { t = -1, step = nil, raw = nil, along = nil, arrow = nil, gid = "" }

-- ----------------------------------------------------------------------------
-- THE LEADER'S STEP (Polestar Party, user 2026-12-05: "Leader's step shared"). A follower is told the leader's guide id and live
-- step (MFParty G line). While both clients are in the same Polestar guide, the engine reads THAT step (core.addons.polestar
-- get_step(n)) instead of the follower's own live step: its accepts, turn-ins and objectives are this character's own Polestar
-- goal statuses. The live step is never skipped or ticked from a mirror (skip_current_step answers false, tasks are not ticked).
-- ----------------------------------------------------------------------------
local mirror = { gid = nil, step = nil }
--- set_mirror(guide_id, step): follow that step; set_mirror(nil): the follower's own live step again.
function M.set_mirror(gid, step)
    if gid == nil then
        if mirror.gid ~= nil then mirror = { gid = nil, step = nil } cache = { t = -1, step = nil, raw = nil, along = nil, arrow = nil, gid = "" } end
        return
    end
    step = tonumber(step)
    if type(gid) ~= "string" or not step or step < 1 then return M.set_mirror(nil) end
    if mirror.gid ~= gid or mirror.step ~= step then
        mirror = { gid = gid, step = step }
        cache = { t = -1, step = nil, raw = nil, along = nil, arrow = nil, gid = "" }
    end
end

--- The mirror's state this tick: nil (no mirror, another guide, or no such step) or { step = n, live = bool, complete = bool }.
function M.mirror_state()
    if mirror.gid == nil then return nil end
    local ns = M.api()
    if not ns then return nil end
    local g = safe(ns.get_guide)
    if type(g) ~= "table" or tostring(g.id or "") ~= mirror.gid then return nil end
    local raw = safe(ns.get_step, mirror.step)
    if type(raw) ~= "table" or (tonumber(raw.num) or 0) ~= mirror.step then return nil end
    local complete = raw.is_complete == true or raw.status == "done" or raw.status == "skipped" or raw.status == "na"
    if not complete and type(raw.goals) == "table" then
        complete = true
        for i = 1, #raw.goals do
            if not M.counts_as_complete(raw.goals[i]) then complete = false break end
        end
    end
    -- the world point of the step's first open goal that has one (where the step is done), nil when it has none
    local anchor
    -- 0.2.2: the goal's own Polestar position (a kill / collect route is data spots, which carry none)
    local pos
    for _, g in ipairs(type(raw.goals) == "table" and raw.goals or {}) do
        if not M.counts_as_complete(g) and g.has_position == true and g.position ~= nil then pos = g.position break end
    end
    if pos ~= nil then
        local okx, x = pcall(function() return pos.x end)
        local oky, y = pcall(function() return pos.y end)
        if okx and oky and type(x) == "number" and type(y) == "number" then anchor = { x = x, y = y } end
    end
    return { step = mirror.step, live = tonumber(g.live_step) == mirror.step, complete = complete, anchor = anchor }
end

function M._forget_cache() cache = { t = -1, step = nil, raw = nil, along = nil, arrow = nil, gid = "" } end

local function read_all(ns)
    local t = now()
    if cache.t == t and cache.raw then return cache end
    cache = { t = t, step = nil, raw = nil, along = nil, arrow = nil, gid = "" }
    local guide = safe(ns.get_guide)
    cache.gid = type(guide) == "table" and tostring(guide.id or "") or ""
    local raw = safe(ns.get_current_step)
    local mirrored = false
    local mst = M.mirror_state()
    if mst and not mst.live then
        local mraw = safe(ns.get_step, mirror.step)
        if type(mraw) == "table" and (tonumber(mraw.num) or 0) >= 1 then raw, mirrored = mraw, true end
    end
    if type(raw) == "table" and (tonumber(raw.num) or 0) >= 1 then
        cache.raw = raw
        cache.step = M.engine_step(raw)
        cache.along = mirrored and {} or (safe(ns.get_along_goals) or {})
        cache.arrow = (not mirrored) and safe(ns.get_current_waypoint) or nil     -- the arrow follows the live step
    end
    return cache
end

--- 0.1.10: Polestar's own world position as a plain { x, y, z } (positions are userdata in the
--- client: read the fields, never test the type). nil when the goal has no believable point.
local function world_of(p)
    if p == nil then return nil end
    local ok, x, y, z = pcall(function() return p.x, p.y, p.z end)
    x, y, z = ok and tonumber(x), ok and tonumber(y), ok and tonumber(z)
    if not x or not y or x ~= x or y ~= y or (x == 0 and y == 0) then return nil end
    if not z or z ~= z then z = 0 end
    return { x = x, y = y, z = z }
end
M.world_of = world_of

local function engine_wp(w)
    if not w then return nil end
    return {
        map_id = w.map_id, x = w.x, y = w.y, title = w.title, type = w.type,
        goal_num = w.goal_num, is_manual = w.is_manual,
        world = world_of(w.position), continent_id = tonumber(w.continent_id),
        radius = tonumber(w.radius),
    }
end

local NS = {}

function NS.is_loaded()
    local ns = M.api()
    if not ns then return false end
    return safe(ns.is_loaded) == true
end

--- 0.1.44 (finding 6): get_guide().is_complete - a guide is loaded and nothing is left in it.
function NS.guide_complete()
    local ns = M.api()
    if not ns or type(ns.get_guide) ~= "function" then return false end
    local g = safe(ns.get_guide)
    return type(g) == "table" and g.is_complete == true
end

function NS.has_current_step()
    local ns = M.api()
    if not ns then return false end
    return safe(ns.has_current_step) == true
end

function NS.get_current_step()
    local ns = M.api()
    if not ns then return nil end
    return read_all(ns).step
end

function NS.get_current_stickies()
    local ns = M.api()
    if not ns then return {} end
    local c = read_all(ns)
    local out = {}
    if not c.raw then return out end
    local live = tonumber(c.raw.num)
    local steps = M.sticky_steps(c.along)
    -- 0.1.58: the along goal Polestar's arrow leads to (waypoint step + goal) is marked is_current (quest/guide works it first)
    local a = c.arrow
    local ok_a, a_valid, a_step, a_goal = pcall(function() return a.is_valid, a.step, a.goal end)
    a_step, a_goal = ok_a and a_valid == true and tonumber(a_step) or nil, ok_a and tonumber(a_goal) or nil
    for i = 1, #steps do
        if steps[i].num ~= live then
            local es = M.engine_step(steps[i])
            if es then
                if a_step and a_goal and a_step == es.num then
                    for k = 1, #es.goals do
                        if es.goals[k].polestar_index == a_goal then es.goals[k].is_current = true end
                    end
                end
                out[#out + 1] = es
            end
        end
    end
    return out
end

function NS.get_objectives()
    local ns = M.api()
    if not ns then return {} end
    local c = read_all(ns)
    if not c.raw then return {} end
    local steps = { c.raw }
    local st = M.sticky_steps(c.along)
    for i = 1, #st do steps[#steps + 1] = st[i] end
    return M.objectives(steps)
end

function NS.get_current_waypoint()
    local ns = M.api()
    if not ns then return nil end
    local c = read_all(ns)
    return engine_wp(M.pick_waypoint(c.raw, c.arrow))
end

function NS.get_step_waypoints()
    local ns = M.api()
    if not ns then return {} end
    local c = read_all(ns)
    local out = {}
    local list = M.step_waypoints(c.raw)
    for i = 1, #list do out[#out + 1] = engine_wp(list[i]) end
    return out
end

--- 0.1.10: tick the live step's task goals that may be ticked now (an ACTION: the quest engine
--- calls it while the bot runs; reads never tick). Returns how many were ticked.
function NS.tick_tasks()
    local ns = M.api()
    if not ns then return 0 end
    local c = read_all(ns)
    if not c.raw then return 0 end
    local mst = M.mirror_state()
    if mst and not mst.live then return 0 end              -- a mirrored step's tasks are never ticked
    return M.tick_tasks(ns, c.raw, c.gid)
end

function NS.skip_current_step()
    local ns = M.api()
    if not ns then return false end
    local mst = M.mirror_state()
    if mst and not mst.live then return false end          -- the live step is not the one being done: never skipped
    return safe(ns.skip_current_step) == true
end

--- 0.1.23: the spell name of an open "cast" goal of the live step whose spell is a teleport
--- ("Teleport: Darnassus"; Polestar's mage guides mark it optional), else nil. Done, skipped and
--- not-for-this-character goals never count; an optional open one does (it is a suggestion).
function M.teleport_in_step(raw)
    local goals = type(raw) == "table" and type(raw.goals) == "table" and raw.goals or {}
    for i = 1, #goals do
        local g = goals[i]
        local verb = type(g.type) == "string" and g.type:lower() or ""
        local st = g.status
        if verb == "cast" and g.is_complete ~= true and st ~= "done" and st ~= "skipped" and st ~= "na" then
            local text = type(g.text) == "string" and g.text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") or ""
            local name = text:match("(Teleport:%s*[^%.%(%)\r\n,]+)")
            if name then return (name:gsub("%s+$", "")) end
        end
    end
    return nil
end

function M.teleport_goal()
    local ns = M.api()
    if not ns then return nil end
    return M.teleport_in_step(read_all(ns).raw)
end

--- A teleport just landed: the next read asks Polestar again.
function M.forget_cache() M._forget_cache() end

-- Party 0.2.17 / Questing 0.1.41 (user 2026-12-08, "Trainer look-ahead"): the guide's own trainer visit coming up. core.addons.polestar.get_guide()
-- .live_step and get_step(index) (polestar_step_info: status current / upcoming / done / skipped / na, along, goals with the
-- guide verb `type` and their own status). The step number of the first step from the live one, at most TRAIN_AHEAD steps on,
-- that still holds an open "train" goal for this character; nil when none (or no guide). trainer.lua leaves its own
-- every-3-levels walk to that step. Read at most every TRAIN_AHEAD_GAP s.
M.TRAIN_AHEAD = 15
M.TRAIN_AHEAD_GAP = 5
local TA = { t = -1e9, key = nil, step = nil }
M._TA = TA
local SHUT = { done = true, skipped = true, na = true }
function M.train_ahead()
    local ns = M.api()
    if not ns or type(ns.get_step) ~= "function" or safe(ns.is_loaded) ~= true then return nil end
    local g = safe(ns.get_guide)
    local live = type(g) == "table" and tonumber(g.live_step) or 0
    local count = type(g) == "table" and tonumber(g.step_count) or 0
    if live < 1 or count < 1 then return nil end
    local t = now()
    local key = tostring(g.id or "") .. "#" .. live
    if TA.key == key and t - TA.t >= 0 and t - TA.t < M.TRAIN_AHEAD_GAP then return TA.step end
    TA.t, TA.key, TA.step = t, key, nil
    local last = math.min(count, live + M.TRAIN_AHEAD - 1)
    for i = live, last do
        local s = safe(ns.get_step, i)
        if type(s) == "table" and (tonumber(s.num) or 0) >= 1 and not SHUT[s.status or ""] and s.along ~= true
            and type(s.goals) == "table" then
            for j = 1, #s.goals do
                local goal = s.goals[j]
                if type(goal) == "table" and type(goal.type) == "string" and goal.type:lower() == "train"
                    and goal.is_complete ~= true and not SHUT[goal.status or ""] then
                    TA.step = tonumber(s.num) or i
                    return TA.step
                end
            end
        end
    end
    return nil
end

-- Party 0.2.17 / Questing 0.1.41 (user 2026-12-08, "Bag and supply trips ignore the guide"): the guide's own stop at a merchant coming up. The first
-- step from the live one, at most TOWN_AHEAD steps on, with an open goal that stops at a seller: a "vendor" / "buy" goal, a
-- "sethome" goal (an innkeeper sells food and drink), or any goal whose place is within TOWN_NEAR yd of an NPC of one of
-- `cats` (npcdb categories: seller, repair, food, water) on the same continent - a turn-in in town. Returns
-- { step, pos = {x, y, z}, why } or nil. Read at most every TRAIN_AHEAD_GAP s per guide, live step and category list.
M.TOWN_AHEAD = 8
M.TOWN_NEAR = 80
local STOP_VERBS = { vendor = true, buy = true, sethome = true }
local TWA = { t = -1e9, key = nil, hit = nil }
M._TWA = TWA
local function near_npc(player, pos, cont, cats)
    local ok, db = pcall(require, "npcdb")
    if not ok or type(db) ~= "table" or type(db.world) ~= "function" or type(db.side) ~= "function" then return nil end
    local side = safe(db.side, player)
    for c = 1, #cats do
        local list = safe(db.world, cats[c], side) or {}
        for i = 1, #list do
            local e = list[i]
            if e.cont == cont and type(e.x) == "number" then
                local dx, dy = e.x - pos.x, e.y - pos.y
                if dx * dx + dy * dy <= M.TOWN_NEAR * M.TOWN_NEAR then return e.name or cats[c] end
            end
        end
    end
    return nil
end
function M.town_ahead(player, cats)
    local ns = M.api()
    if not ns or type(ns.get_step) ~= "function" or safe(ns.is_loaded) ~= true then return nil end
    cats = type(cats) == "table" and cats or { "seller" }
    local g = safe(ns.get_guide)
    local live = type(g) == "table" and tonumber(g.live_step) or 0
    local count = type(g) == "table" and tonumber(g.step_count) or 0
    if live < 1 or count < 1 then return nil end
    local t = now()
    local key = tostring(g.id or "") .. "#" .. live .. "#" .. table.concat(cats, ",")
    if TWA.key == key and t - TWA.t >= 0 and t - TWA.t < M.TRAIN_AHEAD_GAP then return TWA.hit end
    TWA.t, TWA.key, TWA.hit = t, key, nil
    for i = live, math.min(count, live + M.TOWN_AHEAD - 1) do
        local s = safe(ns.get_step, i)
        if type(s) == "table" and (tonumber(s.num) or 0) >= 1 and not SHUT[s.status or ""] and s.along ~= true
            and type(s.goals) == "table" then
            for j = 1, #s.goals do
                local goal = s.goals[j]
                if type(goal) == "table" and goal.is_complete ~= true and not SHUT[goal.status or ""]
                    and goal.has_position == true and type(goal.position) ~= "nil" then
                    local p = safe(function() return { x = goal.position.x, y = goal.position.y, z = goal.position.z } end)
                    if p and type(p.x) == "number" and type(p.y) == "number" then
                        local verb = type(goal.type) == "string" and goal.type:lower() or ""
                        local why = STOP_VERBS[verb] and verb or near_npc(player, p, goal.continent_id, cats)
                        if why then
                            TWA.hit = { step = tonumber(s.num) or i, pos = p, why = why }
                            return TWA.hit
                        end
                    end
                end
            end
        end
    end
    return nil
end

--- The reads table quest/guide.lua indexes by name.
function M.namespace() return NS end

-- Phase 1 (docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md): the loaded guide's id and the live step's raw goals, for
-- quest/psquests (escort / group / choice rules keyed by guide id and step signature).
--- The loaded guide's id ("" when none).
function M.guide_id()
    local ns = M.api()
    if not ns then return "" end
    return read_all(ns).gid or ""
end
--- Phase 1 (I8): the quests the guide accepts from the live step on, at most M.ACCEPT_AHEAD steps: { [quest] = step }.
--- Read at most every TRAIN_AHEAD_GAP s per guide and live step; {} when Polestar answers nothing.
M.ACCEPT_AHEAD = 30
-- Phase 2 (I12): the same pass collects the items the guide's open goals need ahead (keep.lua): { [item] = step }.
M.ITEM_VERBS = { collect = true, get = true, use = true, loot = true, deliver = true, give = true }
local AA = { t = -1e9, key = nil, set = {}, items = {}, turnins = {} }
local function scan_ahead()
    local ns = M.api()
    if not ns or type(ns.get_step) ~= "function" or safe(ns.is_loaded) ~= true then return nil end
    local g = safe(ns.get_guide)
    local live = type(g) == "table" and tonumber(g.live_step) or 0
    local count = type(g) == "table" and tonumber(g.step_count) or 0
    if live < 1 or count < 1 then return nil end
    local t = now()
    local key = tostring(g.id or "") .. "#" .. live
    if AA.key == key and t - AA.t >= 0 and t - AA.t < M.TRAIN_AHEAD_GAP then return AA end
    AA.t, AA.key, AA.set, AA.items, AA.turnins = t, key, {}, {}, {}
    for i = live, math.min(count, live + M.ACCEPT_AHEAD - 1) do
        local s = safe(ns.get_step, i)
        if type(s) == "table" and not SHUT[s.status or ""] and type(s.goals) == "table" then
            for j = 1, #s.goals do
                local goal = s.goals[j]
                local open = type(goal) == "table" and goal.is_complete ~= true and not SHUT[goal.status or ""]
                local verb = open and type(goal.type) == "string" and goal.type:lower() or ""
                local q = open and tonumber(goal.quest_id) or nil
                if q and q > 0 and verb == "accept" and AA.set[q] == nil then
                    AA.set[q] = tonumber(s.num) or i
                end
                if q and q > 0 and verb == "turnin" and AA.turnins[q] == nil then
                    AA.turnins[q] = tonumber(s.num) or i
                end
                local it = open and tonumber(goal.item_id) or nil
                if it and it > 0 and M.ITEM_VERBS[verb] and AA.items[it] == nil then
                    AA.items[it] = tonumber(s.num) or i
                end
            end
        end
    end
    return AA
end
function M.accepts_ahead()
    local a = scan_ahead()
    return a and a.set or {}
end
function M.items_ahead()
    local a = scan_ahead()
    return a and a.items or {}
end
--- Phase 2 (I7): the quests the guide hands in from the live step on, at most ACCEPT_AHEAD steps: { [quest] = step }.
function M.turnins_ahead()
    local a = scan_ahead()
    return a and a.turnins or {}
end

--- Phase 1 (D3, user 2026-12-12 "Follow Polestar's hold"): the player Polestar's live waypoint waits for - its label reads
--- "For <name>: ..." (core.addons.polestar get_current_waypoint().label) - or nil.
function M.hold_for()
    local ns = M.api()
    if not ns then return nil end
    local c = read_all(ns)
    local a = c.arrow
    if not c.raw or type(a) ~= "table" then return nil end
    if a.step ~= nil and tonumber(a.step) ~= tonumber(c.raw.num) then return nil end
    local label = str(a.label)
    if not label then return nil end
    local name = label:match("^%s*[Ff]or%s+([^:%s][^:]-)%s*:")
    return name
end

--- The live step's raw Polestar goals (core.addons.polestar get_current_step().goals), {} when none.
function M.raw_goals()
    local ns = M.api()
    if not ns then return {} end
    local raw = read_all(ns).raw
    return type(raw) == "table" and type(raw.goals) == "table" and raw.goals or {}
end

--- Where the route is: "<title> step <live>/<count>", shown beside the step.
function M.describe()
    local ns = M.api()
    if not ns or safe(ns.is_loaded) ~= true then return nil end
    local g = safe(ns.get_guide)
    if type(g) ~= "table" or (g.id or "") == "" then return nil end
    local viewed = tonumber(g.viewed_step) or 0
    local live = tonumber(g.live_step) or 0
    local title = str(g.title) or tostring(g.id)
    if g.is_complete == true or live == 0 then return title .. ": guide complete" end
    local s = string.format("%s: step %d of %d (%d/%d done)", title, live,
        tonumber(g.step_count) or 0, tonumber(g.steps_done) or 0, tonumber(g.steps_total) or 0)
    if viewed ~= live and viewed ~= 0 then
        s = s .. string.format(" - window shows step %d", viewed)
    end
    return s
end

return M
