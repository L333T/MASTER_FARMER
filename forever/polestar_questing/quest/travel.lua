-- ============================================================================
-- Master Farmer - Polestar Questing
-- quest/travel.lua - flights: the old guide ".fly" goals and far-goal flight trips
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 2.307.0: SPLIT OUT OF quest/engine.lua, which sat at Lua's hard limit of
-- 200 locals per chunk (audit LUA-5) - the next `local` there would have
-- stopped the quest pack compiling. Moved unchanged apart from the engine
-- pieces it shares, which the engine hands over in TR.init (C below):
--   C.walk_to, C.find_giver          the engine's walk / NPC finder
--   C.act_until(), C.set_act_until() the engine's shared interact timer
--   C.ACT_GAP, C.TALK_REACH          the engine's constants
-- Public: TR.init, TR.in_flight (exported by the engine as quest.in_flight),
-- TR.fly_goal, TR.far_travel, TR.reset_goal.
--
-- 1.34.0 (user 2026-10-26: "Correct the older quest product to correctly interact with taxi
-- flight paths"). The TBC guides have no "fly" lines - the guide's travel router
-- (LibRover) plans the flights and shows them on the arrow as a route leg titled
-- "Talk to <npc>\nFly to <node>" at the flight master (data_common.lua
-- point_context_templates). The bot walked past that leg, the whole way on foot.
-- Now TR.route_flight takes it: walk to the leg's point, talk to the flight master
-- there, open its map, take <node> (the router names the in-game node), wait out
-- the flight, and carry on with the same goal on landing. A leg that cannot be
-- flown (node unknown / not on the map, no flight master, no take-off) is logged
-- and walked instead for FM.RT.BLOCK_S s.
-- Also: a "fly" goal's landing node is resolved from its waypoint's POSITION
-- (data/taxi_nodes.lua, the in-game names) before its title; the bot dismounts
-- before taking a flight; no game UI reload on landing (that was the guide's step
-- refresh - guide completes a fly goal itself within 50 yd of the landing).
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")
local gamever = require("gamever")
local gossip = require("gossip")
local state = require("state")
local npc = require("quest/npc")
local targeting = require("targeting")
local movement = require("movement")
local mount = require("movement/mount")
local guide = require("quest/guide")
local airborne = require("airborne")

local TR = {}
local C = {}

--- Called once by quest/engine.lua with the pieces this module shares with it.
function TR.init(ctx)
    for k, v in pairs(ctx) do C[k] = v end
end

-- Same contracts as the engine's own helpers.
local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    -- 0.1.34 (audit API-03): reported once per site (errsite.lua), no longer swallowed
    local okr, es = pcall(require, "errsite")
    if okr and type(es) == "table" then es.report("quest/travel", result) end
    return nil
end

local errorlog = nil
do
    local ok, mod = pcall(require, "errorlog")
    if ok and type(mod) == "table" then
        errorlog = mod
    end
end

local function trail(tag, fmt, ...)
    if errorlog then
        errorlog.trail(tag, fmt, ...)
    end
end

-- ============================================================================
-- FLIGHT (2.95.0) - the old guide ".fly <destination>"
-- ============================================================================
-- Walk to the flight master (found like any NPC goal), open its map - picking
-- the taxi gossip option when it talks first - find the destination by name
-- (the node list is per flight master, so it is matched by name every time,
-- never by a remembered index) and take it. In the air the bot does nothing.
-- 2.106.0 - FLIGHT MASTER FIXES
--   * A quest window left open at the flight master (Thor at AXIOM Hill
--     is both quest giver and gryphon master) has no taxi option; the bot
--     used to wait on it forever ("gossip has no taxi option"). Now any open
--     frame without a taxi option is closed and the NPC is talked to again.
--   * The taxi option is found through izi.gossip (TAXI icon, "taxi" type,
--     then the option text) and selected with the view's own :select().
--   * the old guide colour tags (|cWORD_FRIENDLY_...|r) are stripped from the
--     destination before it is matched against the flight map's node names;
--     an exact node name wins, then the part before the comma.
--   * The flight is tracked by position, not only is_flying (not proven true
--     on a taxi): nothing else runs while it travels, a take-off that never
--     leaves the ground is retried, and on landing the goal is closed so the
--     bot heads for the guide's next position.
local g_fly_warned = false
local g_fly_noopt = 0          -- frames opened at the flight master with no taxi option
local g_fly_fails = 0          -- take-offs that never left the ground
local FLY_NOOPT_MAX = 4
local FLY_FAIL_MAX = 3
local FLY_TAKEOFF = 8.0        -- seconds for a take-off to show movement
local FLY_SPEED = 10.0         -- yd/s: faster than this is a flight
local FLY_LANDED = 2.5         -- seconds still before a flight counts as landed
local FLY_MISSED = 100         -- yd from take-off: a flight nobody watched, not a failure

-- { dest, taken, from, last, last_t, still_since, airborne, step, goal }
local g_flight = nil
local g_trip = nil             -- 2.115.0: flight trip toward a far goal (see far_travel)

local function clean_text(text)
    text = type(text) == "string" and text or ""
    text = text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|c%u+_[%u_]-_", ""):gsub("|r", "")
    return text
end

local function fly_destination(goal)
    local text = clean_text(goal.text or goal.target)
    local dest = text:match("^[Ff]ly%s+to%s+(.+)$") or text:match("^[Ff]ly%s+(.+)$") or text
    dest = dest:gsub("^%s+", ""):gsub("%s*[%.,!]+$", ""):gsub("%s+$", "")
    return dest ~= "" and dest or nil
end

--- The node to fly to for `dest` on the OPEN taxi map: index, node count,
--- and - when the destination is on the map but cannot be taken - its
--- node_type. 2.280.0 (Taxi API): only a REACHABLE node is ever returned;
--- CURRENT is where the character stands, DISTANT is another continent,
--- NONE is undiscovered - take_node does nothing for those, which used to
--- look like a failed take-off three times before the step was skipped.
--- A client that answers "" for the type is trusted (older builds).
local function taxi_node_for(dest)
    local n = safe(function() return core.taxi.num_nodes() end)
    if type(n) ~= "number" or n <= 0 or not dest then return nil, n end
    local want = dest:lower()
    local want_head = want:match("^([^,]+)") or want
    local exact, partial = nil, nil
    local blocked = nil            -- node_type of a matching node that cannot be taken
    local exact_blocked = nil      -- ... of the EXACT match: then no looser match is flown to
    for i = 1, n do
        local name = safe(function() return core.taxi.node_name(i) end)
        if type(name) == "string" and name ~= "" and name ~= "INVALID" then
            local low = name:lower()
            local head = low:match("^([^,]+)") or low
            local rank = nil
            -- 1.2.194: whole names only. A shared word is not the same
            -- flight point ("Camp Taurajo" was flown to "Camp Mojache").
            if low == want or head == want then
                rank = 1
            elseif head == want_head then
                rank = 2
            end
            if rank then
                local ntype = safe(function() return core.taxi.node_type(i) end)
                local can = type(ntype) ~= "string" or ntype == "" or ntype == "REACHABLE"
                if can then
                    if rank == 1 and not exact then exact = i
                    elseif rank == 2 and not partial then partial = i end
                else
                    if rank == 1 then exact_blocked = exact_blocked or ntype end
                    blocked = blocked or ntype
                end
            end
        end
    end
    -- The named flight point exists but cannot be flown to: never a
    -- different one that merely shares part of its name.
    if not exact and exact_blocked then return nil, n, exact_blocked end
    local idx = exact or partial
    return idx, n, (not idx) and blocked or nil
end



--- Select the taxi option of the open gossip frame. True when one was chosen.
-- 2.239.0 flight-master helpers, in one table (this file is at Lua's 200-local limit).
local FM = {
    GOSSIP_TRIES = 3,          -- gossip windows without a flight option before the next NPC
    FLAG = 0x2000,             -- UNIT_NPC_FLAG_FLIGHTMASTER
}

--- 2.280.0: the names of the nodes the open map can fly to now (for the log).
function FM.reachable_names(n)
    local names = {}
    for i = 1, n do
        local ntype = safe(function() return core.taxi.node_type(i) end)
        if type(ntype) ~= "string" or ntype == "" or ntype == "REACHABLE" then
            names[#names + 1] = tostring(safe(function() return core.taxi.node_name(i) end))
        end
    end
    return names
end

--- GUIDs as text (2.239.0): on this client get_guid() can be userdata, and
--- two reads of the same GUID need not compare equal.
function FM.guid_text(u)
    local g = safe(function() return u:get_guid() end)
    if g == nil then return nil end
    local ok, s = pcall(tostring, g)
    if ok and type(s) == "string" and s ~= "" then return s end
    return nil
end

function FM.close_then_interact(unit, player, now)
    local guid = FM.guid_text(unit)
    local dist = safe(function() return player:distance_to(unit) end)
    if not guid or not dist or dist > (movement.NPC_REACH or C.TALK_REACH) then
        FM.ready = nil
        return false
    end
    mount.suppress(C.ACT_GAP + 2)
    local mounted = safe(function() return player:is_mounted() end)
    local moving = safe(function() return player:is_moving() end)
    if mounted == true then mount.dismount(player, "flight master") end
    if mounted ~= false or moving ~= false or not mount.ready_for_npc(player, C.ACT_GAP + 2) then
        FM.ready = nil
        return false
    end
    local panel = safe(function() return core.quests.get_open_quest_info() end)
    if panel then
        safe(function() core.quests.close_quest() end)
        FM.ready = nil
        return false
    end
    if not FM.ready or FM.ready.guid ~= guid then
        FM.ready = {guid = guid, at = now + 1}
        return false
    end
    if now < FM.ready.at then return false end
    local sent = safe(function() return movement.interact(unit) end) == true
    if sent then FM.ready = nil end
    return sent
end

local function approach_master(player, unit, pos, yards, label, now)
    local nav = package.loaded["movement/nav"]
    local origin = safe(function() return player:get_position() end)
    local guid = FM.guid_text(unit)
    if nav and origin and guid and yards <= 5 and math.abs(origin.z - pos.z) <= 1.5
        and type(nav.raycast) == "function" and type(movement.step_into) == "function" then
        local probe = FM.approach
        if not probe or probe.guid ~= guid or now - probe.at >= 3 then
            probe = {guid = guid, at = now}
            FM.approach = probe
            if not nav.raycast(origin, pos, function(ok, hit)
                if FM.approach == probe then probe.clear = ok == true and hit == false end
            end) then probe.clear = false end
        end
        if probe.clear == nil then return true end
        if probe.clear and movement.step_into(pos, "npc") then return true end
    end
    return C.walk_to(pos, label, C.TALK_REACH - 0.5, true)
end

-- 1.2.196: a "fly" / "fpath" goal's talks that opened nothing, per goal. They had
-- no limit: a master that never answered was asked every few seconds for good.
FM.TALKS = 4
FM.talk = { key = nil, n = 0, looks = 0 }
function FM.talks(key)
    if FM.talk.key ~= key then FM.talk.key, FM.talk.n, FM.talk.looks = key, 0, 0 end
    return FM.talk
end

--- The next talk of goal `goal`: after FM.TALKS that opened no window the goal is
--- held and false is answered; else the NPC is talked to.
function FM.talk_or_give_up(unit, player, now, goal, label)
    local talk = FM.talks(tostring(guide.step_num()) .. "|" .. tostring(goal.index))
    if talk.n >= FM.TALKS then
        talk.n = 0
        trail("act", "flight master did not answer %d talks - skipping the step (%s)", FM.TALKS, tostring(label))
        guide.mark_goal_done(guide.step_num(), goal.index, "the flight master did not answer")
        return false
    end
    if FM.close_then_interact(unit, player, now) then talk.n = talk.n + 1 end
    return true
end

function FM.is_flight_master(u)
    local f = safe(function() return u:get_npc_flags() end)
    return type(f) == "number" and f > 0 and math.floor(f / FM.FLAG) % 2 == 1
end

--- One log line with what an open gossip window offers (why no flight option).
function FM.log_gossip_options(who)
    local parts = {}
    local opts = safe(function() return core.quests.get_gossip_options() end)
    if type(opts) == "table" then
        for i = 1, math.min(#opts, 8) do
            local o = opts[i]
            if type(o) == "table" then
                parts[#parts + 1] = string.format("'%s' type=%s icon=%s", tostring(o.name),
                    tostring(o.gossip_type), tostring(o.icon))
            end
        end
    end
    trail("travel", "%s's gossip has no flight option: %s", tostring(who),
        #parts > 0 and table.concat(parts, "; ") or "no options listed")
end

--- GUIDE: the nearest living friendly NPC flagged flight master (0x2000)
--- within `range` of `center` (default: the player). Returns unit, distance.
function FM.flat(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

function FM.nearest(player, range, center)
    local here = center or safe(function() return player:get_position() end)
    if not here or type(here.x) ~= "number" then return nil end
    local best, best_d = nil, nil
    local list = targeting.visible_objects() or {}
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true
            and safe(function() return u:is_player() end) ~= true
            and safe(function() return u:is_dead() end) ~= true
            and safe(function() return player:can_attack(u) end) ~= true
            and FM.is_flight_master(u) then
            local p = safe(function() return u:get_position() end)
            local d = p and FM.flat(here, p)
            if d and d <= range and (best_d == nil or d < best_d) then best, best_d = u, d end
        end
    end
    return best, best_d
end

local function taxi_gossip()
    -- gossip.lua (2.144.0): izi's TAXI icon, then type "taxi" / wording.
    return (gossip.select({ icon = "TAXI", type = "taxi", whole_words = true,
        words = { "fly", "flying", "flight", "ride", "taxi" } }))
end

local function pos_of(player)
    local p = safe(function() return player:get_position() end)
    if p and type(p.x) == "number" then return { x = p.x, y = p.y, z = p.z or 0 } end
    return nil
end

local function dist3(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- On a flight path? The game's own answer (airborne.on_taxi) counts for any
--- flight, the bot's or not. A take-off of ours is also tracked: in the air, or
--- moving faster than a character can run; it ends FLY_LANDED seconds after the
--- movement stops.
--- Polestar Party 0.2.85: the flight node name a take-off of ours is flying to (g_flight.dest), nil when none - the party
--- leader whispers it so a follower takes the same flight (party/ride).
function TR.flight_dest()
    return g_flight and g_flight.dest or nil
end

function TR.in_flight(player)
    if not player then return false end
    if not g_flight then return airborne.on_taxi(player) end
    local now = izi.now()
    local here = pos_of(player)
    if not here then return true end
    if airborne.any(player) then
        g_flight.still_since = nil
        g_flight.airborne = true
        g_flight.last, g_flight.last_t = here, now
        return true
    end
    local dt = now - g_flight.last_t
    if dt >= 0.5 then
        local speed = dist3(here, g_flight.last) / dt
        g_flight.last, g_flight.last_t = here, now
        if speed > FLY_SPEED then
            g_flight.airborne = true
            g_flight.still_since = nil
        else
            g_flight.still_since = g_flight.still_since or now
        end
    end
    if not g_flight.airborne then
        if now - g_flight.taken < FLY_TAKEOFF then return true end
        -- The take-off window is over and no flight was seen (1.2.194: however
        -- far the character walked since). Far from the start means a flight
        -- happened while nothing was watching; near it, it never started.
        if dist3(here, g_flight.from) < FLY_MISSED then
            g_fly_fails = g_fly_fails + 1
            trail("act", "flight to %s did not take off (%d/%d)", tostring(g_flight.dest), g_fly_fails, FLY_FAIL_MAX)
        else
            trail("act", "flight to %s ended unseen", tostring(g_flight.dest))
        end
        g_flight = nil
        return false
    end
    if g_flight.still_since and (now - g_flight.still_since) >= FLY_LANDED then
        trail("act", "landed at %s (%.0f yd from take-off)", tostring(g_flight.dest), dist3(here, g_flight.from))
        -- the old guide normally ticks the fly goal off on landing; close it if it
        -- has not, so the bot heads for the guide's next position.
        -- Not for a travel flight (2.115.0): that one only got the bot
        -- closer, the goal itself still has to be done.
        if g_flight.travel then
            g_trip = nil
            FM.RT.key = nil                  -- 1.34.0: a route flight - the goal itself goes on
        elseif guide.step_num() == g_flight.step then
            pcall(guide.mark_goal_done, g_flight.step, g_flight.goal)
        end
        g_flight = nil
        g_fly_fails = 0
        -- 1.34.0: no game UI reload on landing (the guide's 2.107.0 step refresh) -
        -- the guide's own step state follows the player; a reload only cost seconds
        return false
    end
    return true
end

-- GUIDE fly (user, 2026-10-17): LibTaxi:FindTaxi puts the landing node's
-- coordinates and name on the goal - the API only shows them as the step
-- waypoint (title = taxi node name). Done within FM.ARRIVE (the guide's dist 50)
-- of it; the flight master is the nearest flight-master NPC by the player.
FM.ARRIVE = 50
FM.NEAR = 120

-- 1.7.27 (user: "get all taxi NPCs from the guide addon"): no flight master in
-- sight - walk to the nearest of the guide's (merchants.nearest_flight, the local
-- import of its ["Flight master"] list: npc id, faction, map position). Within
-- FM.ZY_THERE yd of it the flagged NPC (FM.nearest) takes over; when none is
-- there (moved, dead, wrong phase), that npc id is skipped for the goal and the
-- next nearest one is walked to. The flight map itself is still read only
-- through core.taxi (names every visit, REACHABLE nodes only, close).
FM.ZY_THERE = 15
FM.zy = { key = nil, skip = {} }
function FM.guide_walk(player, key, why)
    if FM.zy.key ~= key then FM.zy.key, FM.zy.skip = key, {} end
    local ok_m, merchants = pcall(require, "merchants")
    if not ok_m or type(merchants) ~= "table" or type(merchants.nearest_flight) ~= "function" then return false end
    local fm, d = merchants.nearest_flight(player, FM.zy.skip)
    if not fm then return false end
    if d <= FM.ZY_THERE then
        trail("travel", "Guide flight master %d (%s) not found at its spot - the next one", fm.npc_id, tostring(fm.name))
        FM.zy.skip[fm.npc_id] = true
        return true
    end
    C.walk_to({ x = fm.x, y = fm.y, z = fm.z }, "flight master " .. tostring(fm.name))
    state.set_note("Quest", string.format("Guide: to the guide's flight master (%.0f yd) for %s", d, tostring(why)))
    return true
end

-- ----------------------------------------------------------------------------
-- 1.34.0 shared pieces: the landing node by position, the take-off, route legs
-- ----------------------------------------------------------------------------
FM.CAT_YD = 80                 -- a catalog flight point this close to the fly waypoint is its node

--- The in-game name of the flight point at world position `pos` (data/taxi_nodes.lua,
--- TaxiNodes.dbc names), preferring one whose name starts like `hint`; nil when none.
function FM.node_name_at(pos, hint)
    local ok, cat = pcall(require, "data/taxi_nodes")
    if not ok or type(cat) ~= "table" or type(cat.nodes) ~= "table" or not pos then return nil end
    local head = type(hint) == "string" and hint:lower():match("^([^,]+)") or nil
    local best, best_d, named, named_d = nil, nil, nil, nil
    for i = 1, #cat.nodes do
        local n = cat.nodes[i]
        local d = FM.flat(pos, n)
        if d <= FM.CAT_YD then
            if not best_d or d < best_d then best, best_d = n, d end
            local nh = n.name:lower():match("^([^,]+)")
            if head and nh and (nh == head or nh:find(head, 1, true) or head:find(nh, 1, true))
                and (not named_d or d < named_d) then
                named, named_d = n, d
            end
        end
    end
    local n = named or best
    return n and n.name or nil
end

--- Take node `idx` of the open map: dismount first (one tick), then the take-off,
--- tracked by TR.in_flight. `travel` = a leg toward the goal (the goal stays open).
function FM.take(player, idx, dest, goal, travel, now)
    if safe(function() return player:is_mounted() end) == true then
        -- 1.2.196: no remount, one request a second (mount.dismount)
        if safe(function() return mount.dismount(player, "taking a flight", C.ACT_GAP + 2) end) ~= false then
            trail("act", "flight to %s: dismounting first", tostring(dest))
        end
        return true
    end
    do  -- 0.1.87 / 0.2.69: a party leader gathers its party before it flies (travelgate.lua)
        local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
        local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("flight", tostring(dest)) or nil
        if held then
            state.set_note(travel and "Travel" or "Quest", "Flight to " .. tostring(dest) .. " - " .. held)
            return true
        end
    end
    local node = tostring(safe(function() return core.taxi.node_name(idx) end))
    movement.nav_stop()
    -- 0.1.34 (audit INT-08): nav_stop may defer; take off only once the walk has really
    -- stopped (is_moving exactly false), otherwise try again next tick
    local still = type(movement.is_moving) == "function" and safe(function() return movement.is_moving() end)
    if still ~= false then
        if not FM.wait_said or now - FM.wait_said >= 2 then
            FM.wait_said = now
            trail("act", "flight to %s: waiting for the walk to stop", tostring(dest))
        end
        return true
    end
    pcall(function() core.taxi.take_node(idx) end)
    local here = pos_of(player) or { x = 0, y = 0, z = 0 }
    g_flight = { dest = dest, taken = now, from = here, last = here, last_t = now,
        step = guide.step_num(), goal = goal and goal.index, travel = travel or nil }
    trail("act", "flight to %s: node %d (%s) taken", tostring(dest), idx, node)
    state.set_note(travel and "Travel" or "Quest", "Taking off to " .. tostring(dest))
    return true
end

-- the guide's route legs (see the header). key = the destination being flown to;
-- block = destination -> time before which the leg is walked instead.
FM.RT = { key = nil, block = {}, tries = 0, misses = 0, BLOCK_S = 300, AT_YD = 8, NEAR = 40, TRIES = 4 }

--- the guide's arrow title of a flight leg -> npc name (or nil), destination node name;
--- nil for anything else (a walk, a boat, "Arrive at" / "Pass" while in the air).
function FM.route_taxi(title)
    if type(title) ~= "string" or title == "" then return nil end
    local t = clean_text(title):gsub("[\r\n]+", " | ")
    if t:match("^%s*[Aa]rrive") or t:match("^%s*[Pp]ass ") then return nil end
    local dest = t:match("[Ff]ly to%s+(.-)%s*$") or t:match("[Ff]erry to%s+(.-)%s*$")
    if not dest or dest == "" or dest == "?" or dest:find("|", 1, true) then return nil end
    local npc = t:match("[Tt]alk to%s+(.-),?%s*|")
    if npc == "" or npc == "?" then npc = nil end
    return npc, dest
end

--- The flight master at the leg's point: flagged, within RT.NEAR of it, the
--- router's NPC by name first.
function FM.route_npc(player, pos, npc_name)
    if npc_name then
        local list = targeting.visible_objects() or {}
        for i = 1, #list do
            local u = list[i]
            if u and safe(function() return u:is_valid() end) == true and safe(function() return u:is_dead() end) ~= true
                and safe(function() return u:get_name() end) == npc_name then
                local p = safe(function() return u:get_position() end)
                if p and FM.flat(p, pos) <= FM.RT.NEAR then return u end
            end
        end
    end
    return (FM.nearest(player, FM.RT.NEAR, pos))
end

--- 1.34.0: the guide's arrow is a flight leg - take it (see the header). True while it
--- owns the tick; false = not a flight leg / blocked / given up (the goal is walked).
function TR.route_flight(player, goal, kind, label)
    if kind == "fly" or kind == "fpath" or kind == "hearth" or kind == "confirm" then return false end
    if g_flight then return TR.in_flight(player) end
    if safe(function() return player:is_in_combat() end) == true then return false end
    local RT = FM.RT
    local pos, title = guide.route_leg()
    -- 0.1.23: Polestar's route leg ("Fly to X" / "Learn the flight path at X, then fly to Y") on its arrow
    if not pos and FM.ps_on() then pos, title = FM.ps().fly_leg(player) end
    local npc_name, dest = FM.route_taxi(title)
    local now = izi.now()
    if not pos or not dest or (RT.block[dest] or 0) > now then
        RT.key = nil
        return false
    end
    if RT.key ~= dest then
        RT.key, RT.tries, RT.misses = dest, 0, 0
        g_fly_fails = 0
        trail("travel", "the guide's route: '%s' - taking the flight (%s)", (clean_text(title):gsub("[\r\n]+", " / ")),
            tostring(label))
    end
    local function give_up(why)
        RT.block[dest], RT.key = now + RT.BLOCK_S, nil
        trail("travel", "the guide's route flight to %s: %s - walking instead for %d s", dest, why, RT.BLOCK_S)
        pcall(function() core.taxi.close() end)
        return false
    end
    if g_fly_fails >= FLY_FAIL_MAX then
        g_fly_fails = 0
        return give_up("the flight did not take off")
    end
    -- 1. the flight map is open: the router's node
    local idx, n, blocked = taxi_node_for(dest)
    if type(n) == "number" and n > 0 then
        if not idx then
            return give_up((blocked == "NONE" and "not discovered by this character")
                or (blocked == "CURRENT" and "already at that flight point")
                or (blocked == "DISTANT" and "on another continent")
                or ("not on this flight master's map (can fly to: " .. table.concat(FM.reachable_names(n), ", ") .. ")"))
        end
        return FM.take(player, idx, dest, goal, true, now)
    end
    -- 2. a frame open at the flight master: its taxi option
    if safe(function() return core.quests.is_gossip_frame_shown() end) == true then
        if now >= C.act_until() then
            C.set_act_until(now + C.ACT_GAP)
            if not taxi_gossip() then
                RT.misses = RT.misses + 1
                if RT.misses == 1 then FM.log_gossip_options(npc_name or "the flight master") end
                if RT.misses >= FM.GOSSIP_TRIES then
                    pcall(function() core.quests.close_gossip() end)
                    return give_up("the flight master offered no flight")
                end
            end
        end
        state.set_note("Travel", "Talking to the flight master")
        return true
    end
    -- 3. the flight master at the leg's point
    local unit = FM.route_npc(player, pos, npc_name)
    local here = pos_of(player)
    if not unit then
        if here and FM.flat(here, pos) > RT.AT_YD then
            C.walk_to(pos, "Guide route: flight master for " .. dest)
            state.set_note("Travel", string.format("Guide route: to the flight master (%.0f yd) - fly to %s",
                FM.flat(here, pos), dest))
            return true
        end
        return give_up("no flight master at the guide's route point")
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > (movement.NPC_REACH or C.TALK_REACH) then
        FM.ready = nil
        local p = safe(function() return unit:get_position() end)
        if not p then return give_up("the flight master has no position") end
        approach_master(player, unit, p, d, "flight master", now)
        state.set_note("Travel", "To the flight master - fly to " .. dest)
        return true
    end
    movement.nav_stop()
    if now >= C.act_until() then
        if RT.tries >= RT.TRIES then return give_up("the flight map never opened") end
        C.set_act_until(now + C.ACT_GAP)
        if FM.close_then_interact(unit, player, now) then
            RT.tries = RT.tries + 1
            trail("travel", "route flight: talking to %s (try %d)", tostring(safe(function() return unit:get_name() end)), RT.tries)
        end
    end
    state.set_note("Travel", "Talking to the flight master - fly to " .. dest)
    return true
end

local function fly_goal(player, goal, wps, label)
    local now = izi.now()
    -- the title is the guide's English node name, a HINT: matched with ", ..." stripped
    local dest = (wps[1] and wps[1].title) or fly_destination(goal)
    if type(dest) == "string" then dest = (dest:match("^([^,]+)") or dest):gsub("%s+$", "") end
    -- 1.34.0: the in-game node name at the landing waypoint wins over the title
    dest = (wps[1] and wps[1].pos and FM.node_name_at(wps[1].pos, dest)) or dest
    if wps[1] and wps[1].pos and not g_flight then
        local here = pos_of(player)
        if here and FM.flat(here, wps[1].pos) <= FM.ARRIVE then
            trail("act", "at %s - fly goal done", tostring(dest))
            guide.mark_goal_done(guide.step_num(), goal.index)
            return true
        end
    end
    -- In the air (or taking off): nothing to do but wait.
    if TR.in_flight(player) or airborne.any(player) then
        state.set_note("Quest", "Flying to " .. tostring(dest))
        return true
    end
    if g_fly_fails >= FLY_FAIL_MAX then
        trail("act", "flight to %s failed %d times - skipping the step", tostring(dest), g_fly_fails)
        g_fly_fails = 0
        pcall(function() core.taxi.close() end)
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    -- 1. The flight map is open: pick the destination by name.
    local idx, n, blocked = taxi_node_for(dest)
    local talk = FM.talks(tostring(guide.step_num()) .. "|" .. tostring(goal.index))
    if type(n) == "number" and n > 0 then
        g_fly_noopt = 0
        talk.n, talk.looks = 0, 0
        if idx then
            return FM.take(player, idx, dest, goal, false, now)      -- 1.34.0: dismount, take, track
        end
        -- 2.280.0: why the destination cannot be taken, from its node_type
        if blocked == "CURRENT" then
            trail("act", "flight to %s: already at that flight point - step done", tostring(dest))
        elseif not g_fly_warned then
            g_fly_warned = true
            local why = (blocked == "NONE" and "not discovered by this character")
                or (blocked == "DISTANT" and "on another continent")
                or "not on this flight master's map"
            trail("act", "no flight to '%s' from here: %s (can fly to: %s) - skipping the step",
                tostring(dest), why, table.concat(FM.reachable_names(n), ", "))
        end
        pcall(function() core.taxi.close() end)
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    -- 2. A frame is open at the flight master: take its taxi option, or - a
    --    quest window, a gossip without one - close it and talk again.
    local gossip_open = safe(function() return core.quests.is_gossip_frame_shown() end) == true
    if not gossip_open then talk.looks = 0 end
    if gossip_open then
        talk.n = 0                                  -- the talk was answered
        if now >= C.act_until() then
            C.set_act_until(now + C.ACT_GAP)
            if taxi_gossip() then
                talk.looks = 0
                trail("act", "flight master: taxi option selected")
            else
                -- 1.2.196: the options can arrive after the frame
                talk.looks = talk.looks + 1
                if talk.looks == 1 and g_fly_noopt == 0 then FM.log_gossip_options("the flight master") end
                if talk.looks >= FM.GOSSIP_TRIES then
                    talk.looks = 0
                    g_fly_noopt = g_fly_noopt + 1
                    trail("act", "flight master frame has no taxi option - closing it and talking again (%d/%d)",
                        g_fly_noopt, FLY_NOOPT_MAX)
                    pcall(function() core.quests.close_gossip() end)
                    pcall(function() core.quests.close_quest() end)
                    pcall(npc.close)
                    if g_fly_noopt >= FLY_NOOPT_MAX then
                        g_fly_noopt = 0
                        trail("act", "flight master never offered a flight - skipping the step")
                        guide.mark_goal_done(guide.step_num(), goal.index)
                    end
                end
            end
        end
        state.set_note("Quest", "Guide: " .. label)
        return true
    end
    -- 3. Walk to the flight master and talk (guide: the nearest flight master,
    --    not one at the destination waypoint).
    local unit = FM.nearest(player, FM.NEAR)
    if not unit then
        -- 1.7.27: none in sight - the nearest of the guide's flight masters (local import)
        if FM.guide_walk(player, tostring(guide.step_num()) .. "|" .. tostring(goal.index), "the flight to " .. tostring(dest)) then
            return true
        end
        state.set_note("Quest", "Guide: no flight master in sight for the flight to " .. tostring(dest))
        return false
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > (movement.NPC_REACH or C.TALK_REACH) then
        FM.ready = nil
        local p = safe(function() return unit:get_position() end)
        if p then
            approach_master(player, unit, p, d, label, now)
            return true
        end
        return false
    end
    movement.nav_stop()
    if now >= C.act_until() then
        C.set_act_until(now + C.ACT_GAP)
        -- A quest window left over from this NPC blocks its flight map.
        if not FM.talk_or_give_up(unit, player, now, goal, label) then return true end
    end
    state.set_note("Quest", "Guide: talk to the flight master")
    return true
end

-- ============================================================================
-- FLIGHT TRAVEL TO FAR GOALS (2.115.0)
-- ============================================================================
-- A guide goal thousands of yards away (the Dun Morogh turn-in from Elwynn)
-- was walked in a straight line over mountains, fighting everything on the
-- way. Now, when the goal is more than FAR_TRAVEL yards off and a flight
-- would clearly shorten the trip:
--   1. walk to the nearest flight point of the player's faction on this
--      continent (data/taxi_nodes.lua - positions from TaxiNodes.dbc),
--   2. talk to the friendly NPCs standing there, nearest first, until one
--      opens a flight map (directly or through its taxi gossip option),
--   3. of the flight points ON THAT MAP (only the ones this character knows),
--      take the one closest to the goal - if it really is closer,
--   4. fly (tracked by quest.in_flight, which pauses the whole bot), land,
--      and carry on with the same goal from there.
-- Anything that does not work out - no flight master found, no known flight
-- point closer to the goal, three take-offs that never left the ground - is
-- logged, and the goal is walked as before for TRAVEL_BLOCK seconds.
local FAR_TRAVEL = 1000        -- yards to the goal before a flight is considered
local TRAVEL_GAIN = 0.6        -- the flight must leave at most 60% of the trip to walk
local FM_SEARCH = 30           -- yards around the flight point to look for its master
local FM_TRIES = 2             -- interacts per NPC before trying the next one
local TRAVEL_BLOCK = 300       -- seconds a goal is walked after a failed flight plan

local taxi_nodes = nil
-- g_trip ({ key, start, target, tried, fm_guid, fm_tries }) is declared with g_flight.
local g_trip_block = {}        -- goal key -> time before which no flight is planned
local g_map_logged = false

local function catalog()
    if taxi_nodes == nil then
        local ok, m = pcall(require, "data/taxi_nodes")
        taxi_nodes = (ok and type(m) == "table") and m or false
    end
    return taxi_nodes or nil
end

local function faction_key(player)
    local ok, f = pcall(require, "data/factions")
    if ok and type(f) == "table" and type(f.of_player) == "function" then
        local key = f.of_player(player)
        if type(key) == "string" then return key:lower() end
    end
    return nil
end

local function node_usable(n, map, fkey)
    if n.map ~= map then return false end
    -- Not on this game version (WoW Forever: no Outland, no TBC-added
    -- flight points, 2.124.0).
    local cat = catalog()
    if cat and type(cat.in_game) == "function" and not cat.in_game(n) then return false end
    if fkey == "alliance" then return n.alliance == true end
    if fkey == "horde" then return n.horde == true end
    return n.alliance == true or n.horde == true
end

local function d2(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

-- 0.1.18 (log 2026-12-06 13:50-14:49, one hour): Auberdine's flight map had no known flight point closer to the
-- Barrens goal; the goal was walked, and 300 s later (TRAVEL_BLOCK, per step|goal key - the next goal of the step at the
-- same spot was not blocked at all) the planner chose Auberdine again from the catalog, which lists flight points this
-- character never learned: 1700 yd back to the same flight master, six times. Every flight map shows the whole
-- network this character knows, so the map's answer holds for that goal area from ANY flight master on the
-- continent: NO_GAIN remembers it by continent and target position for NO_GAIN.SECS (a flight point learned on
-- the way is not readable without a flight map open, so the verdict ends with the time).
local NO_GAIN = { list = {}, RADIUS = 400, SECS = 2700 }
function NO_GAIN.add(map, target)
    if type(map) ~= "number" or not target then return end
    NO_GAIN.list[#NO_GAIN.list + 1] = { map = map, x = target.x, y = target.y, ["until"] = izi.now() + NO_GAIN.SECS }
end
function NO_GAIN.covers(map, target)
    local now, keep, hit = izi.now(), {}, false
    for i = 1, #NO_GAIN.list do
        local v = NO_GAIN.list[i]
        if v["until"] > now then
            keep[#keep + 1] = v
            if v.map == map and target and d2(v, target) <= NO_GAIN.RADIUS then hit = true end
        end
    end
    NO_GAIN.list = keep
    return hit
end
function NO_GAIN.clear() NO_GAIN.list = {} end
TR._no_gain = NO_GAIN                                -- tests

local function trip_fail(key, why, map, target)
    trail("travel", "no flight: %s - walking the goal instead", why)
    g_trip_block[key] = izi.now() + TRAVEL_BLOCK
    if map and target then NO_GAIN.add(map, target) end
    g_trip = nil
    pcall(function() core.taxi.close() end)
    return false
end

-- 0.1.38 (user 2026-12-08: "find and correct polestar questing logic that has the player navigate to a waypoint
-- instead of using the flight path/taxi"; log 15:48: in Ironforge, a Wetlands turn-in 1822 yd away in a straight line,
-- "no flight point shortens the 1822 yd trip ... best landing 1605 yd from goal - walking", then AXIOM's own plan ran
-- out 1672 yd short): the far-travel test compared STRAIGHT lines. Across mountains (Ironforge -> Loch Modan -> the
-- Wetlands) the walk is far longer than the line, so a flight that wins on foot lost on paper. When the lines say no,
-- AXIOM's find_distance (a query, nothing moves; the documented "Walk, or take the flight?" choice) measures the real
-- walks - to the goal, to the flight master, and from the WALK_LANDINGS known landings nearest the goal to it - and the
-- flight is taken when walk-to-flight-master + landing walk <= the walk x gain. No AXIOM answer within WALK_WAIT s
-- (or no route server): the straight-line verdict stands, as before.
-- 0.1.89 / Party 0.2.71 (log 2026-12-12 10:43-10:54: "To Stormwind, Elwynn flight master" for 11 minutes, each walk ending at the
-- nearest reachable floor 35 yd short, 27 yd below the master; user 2026-12-12: "hearth if nearer, else walk"): a flight master
-- the walk gets no FM.APPROACH_GAIN yd closer to in FM.APPROACH_STALL s (fights, rests and the trip's own pauses excluded: the
-- clock restarts after a gap) is not used for FM.UNREACH_S s; the goal is walked (bindhearth.consider hearths when the bind is
-- nearer and the Hearthstone is ready).
FM.APPROACH_STALL, FM.APPROACH_GAIN, FM.APPROACH_GAP, FM.UNREACH_S = 60, 5, 5, 1800
FM.unreach = {}
function FM.unreachable(n)
    local u = type(n) == "table" and FM.unreach[tostring(n.name)] or nil
    return u ~= nil and izi.now() < u
end
function FM.approach_stalled(trip, to_start, now)
    if trip.fm_guid then trip.ap = nil return false end
    local ap = trip.ap
    if not ap or now - ap.seen > FM.APPROACH_GAP then
        trip.ap = { best = to_start, t = now, seen = now }
        return false
    end
    ap.seen = now
    if to_start < ap.best - FM.APPROACH_GAIN then
        ap.best, ap.t = to_start, now
        return false
    end
    return now - ap.t >= FM.APPROACH_STALL
end
FM.WALK_LANDINGS = 3
FM.WALK_WAIT = 4
local W = nil                     -- { key, t0, left, walk, walk_how, to_fm, land = { [i] = { node, yd } }, sent }
TR._walk = function() return W end
function TR._walk_reset() W = nil end

local function nav_adapter()
    local ok, S = pcall(require, "movement/axiom")
    if not ok or type(S) ~= "table" or type(S.client) ~= "function" or type(S.find_distance) ~= "function" then return nil end
    local c = S.client()
    if not c then return nil end
    return S, c
end

--- Ask AXIOM for the three kinds of walk once per goal key. true when the questions went out.
local function measure_walks(key, here, target, start, landings)
    local S, c = nav_adapter()
    if not S then return false end
    local w = { key = key, t0 = izi.now(), left = 0, land = {}, sent = 0 }
    local function ask(from, to, put)
        w.left = w.left + 1
        local sent = S.find_distance(c, from, to, function(yd, how)
            if W ~= w then return end
            put(yd, how)
            w.left = w.left - 1
        end, { roads = true })
        if sent then w.sent = w.sent + 1 else w.left = w.left - 1 end
        return sent
    end
    W = w
    local goal = { x = target.x, y = target.y, z = 0 }                     -- z 0: the server finds the floor (docs)
    if not ask({ x = here.x, y = here.y, z = here.z or 0 }, goal, function(yd, how) w.walk, w.walk_how = yd, how end) then
        W = nil
        return false
    end
    ask({ x = here.x, y = here.y, z = here.z or 0 }, { x = start.x, y = start.y, z = start.z or 0 },
        function(yd) w.to_fm = yd end)
    for i = 1, #landings do
        local n = landings[i]
        w.land[i] = { node = n }
        ask({ x = n.x, y = n.y, z = n.z or 0 }, goal, function(yd) w.land[i].yd = yd end)
    end
    return true
end

--- The measured verdict: "fly", node, fly_yd, walk_yd / "walk", nil, fly_yd, walk_yd / "wait" / nil (no answer).
local function walk_verdict(key, gain)
    local w = W
    if not w or w.key ~= key then return nil end
    if w.left > 0 then
        if izi.now() - w.t0 < FM.WALK_WAIT then return "wait" end
        return nil
    end
    local best, best_yd = nil, nil
    for i = 1, #w.land do
        local l = w.land[i]
        if l.yd and (best_yd == nil or l.yd < best_yd) then best, best_yd = l.node, l.yd end
    end
    if not best or not w.to_fm then return nil end
    local fly = w.to_fm + best_yd
    if w.walk == nil then
        if w.walk_how == "none" then return "fly", best, fly, nil end          -- no way on foot at all
        return nil
    end
    if fly <= w.walk * gain then return "fly", best, fly, w.walk end
    return "walk", best, fly, w.walk
end

--- The flight point on the OPEN map that lands closest to the target (0.1.38: `prefer`, the measured landing, first).
local function best_map_node(map, fkey, target, start, prefer)
    local n = safe(function() return core.taxi.num_nodes() end)
    if type(n) ~= "number" or n <= 0 then return nil end
    local cat = catalog()
    local best_i, best_e, best_d = nil, nil, nil
    for i = 1, n do
        local name = safe(function() return core.taxi.node_name(i) end)
        local list = cat and type(name) == "string" and name ~= "" and name ~= "INVALID" and cat.find(name) or nil
        -- 2.239.0: only a node this character can fly to now (not CURRENT,
        -- DISTANT or undiscovered). "" = the client does not say: allowed.
        local ntype = safe(function() return core.taxi.node_type(i) end)
        if type(ntype) == "string" and ntype ~= "" and ntype ~= "REACHABLE" then list = nil end
        if type(list) == "table" then
            for k = 1, #list do
                local e = list[k]
                if node_usable(e, map, fkey) and d2(e, start) > 50 then
                    local d = d2(e, target)
                    if prefer and e.name == prefer then return i, e, d end
                    if best_d == nil or d < best_d then
                        best_i, best_e, best_d = i, e, d
                    end
                end
            end
        end
    end
    return best_i, best_e, best_d
end

--- True while a flight trip toward a far goal owns the tick.
local function far_travel(player, goal, kind, wps, label)
    if kind == "fly" or #wps == 0 or g_flight then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    local here = pos_of(player)
    if not here then return false end
    -- The goal's nearest waypoint.
    local target, dist = nil, nil
    for i = 1, #wps do
        local p = wps[i].pos
        if p and type(p.x) == "number" then
            local d = d2(here, p)
            if dist == nil or d < dist then target, dist = p, d end
        end
    end
    local key = tostring(guide.step_num()) .. "|" .. tostring(goal.index)
    local far_yd, gain = FM.far_limits()
    if not target or dist <= far_yd then
        if g_trip and g_trip.key == key then g_trip = nil end
        return false
    end
    if (g_trip_block[key] or 0) > izi.now() then return false end
    -- 0.1.40: Polestar's route (get_route) plans this trip - its flight legs are taken by TR.ps_travel / route_flight;
    -- no flight of the bot's own on top (one started before the route showed up finishes)
    if not (g_trip and g_trip.key == key) and FM.ps_on() and type(FM.ps().route_active) == "function"
        and FM.ps().route_active(player) then
        return false
    end
    local cat = catalog()
    local fkey = faction_key(player)
    if not cat then return false end
    -- CONTINENT (2.117.0). The catalog uses continent ids (0 Eastern Kingdoms,
    -- 1 Kalimdor, 530 Outland). core.get_map_id() is only documented as "the
    -- current map"; the 02:18 log refused a 3795 yd trip from Lakeshire with
    -- "no flight point shortens it", which is what a non-continent id gives.
    -- Anything else is replaced by the continent of the nearest flight point.
    local map, raw_map = gamever.continent_of(here)
    if type(map) ~= "number" then return false end
    if not g_map_logged then
        g_map_logged = true
        trail("travel", "core.get_map_id() = %s -> continent %s", tostring(raw_map), tostring(map))
    end

    -- Plan once per goal: nearest start point, and is a flight worth it at all?
    if not g_trip or g_trip.key ~= key then
        -- 0.1.18: a flight map already said no known flight point lands closer to this goal area
        if NO_GAIN.covers(map, target) then
            g_trip_block[key] = izi.now() + TRAVEL_BLOCK
            trail("travel", "no flight: a flight map showed no known flight point closer to this goal area - walking it")
            return false
        end
        local start, sd, near_goal = nil, nil, nil
        local landings = {}
        for i = 1, #cat.nodes do
            local n = cat.nodes[i]
            if node_usable(n, map, fkey) then
                local d = d2(here, n)
                if (sd == nil or d < sd) and not FM.unreachable(n) then start, sd = n, d end
                -- 0.1.23: a landing this character is known NOT to have is no landing
                local g = d2(n, target)
                if FM.may_land(player, n) then
                    if near_goal == nil or g < near_goal then near_goal = g end
                    landings[#landings + 1] = { n = n, g = g }
                end
            end
        end
        local prefer, land_max = nil, nil
        if start and near_goal ~= nil and sd + near_goal > dist * gain then
            -- 0.1.38: the straight lines say no - measure the real walks (AXIOM find_distance) before walking
            local verdict, node, fly_yd, walk_yd = walk_verdict(key, gain)
            if verdict == nil and not (W and W.key == key) then
                table.sort(landings, function(a, b) return a.g < b.g end)
                local pick = {}
                for i = 1, math.min(FM.WALK_LANDINGS, #landings) do
                    if d2(landings[i].n, start) > 50 then pick[#pick + 1] = landings[i].n end
                end
                if #pick > 0 and measure_walks(key, here, target, start, pick) then
                    trail("travel", "goal %.0f yd away in a straight line - measuring the walk against a flight from %s"
                        .. " (%d landing(s))", dist, start.name, #pick)
                    verdict = "wait"
                end
            end
            if verdict == "wait" then
                state.set_note("Travel", "Measuring the walk against a flight")
                return true
            end
            if verdict == "fly" then
                prefer = node.name
                land_max = d2(node, target) + 50
                trail("travel", "the walk is %s, a flight %.0f yd on foot (%.0f to %s, landing at %s) - flying",
                    walk_yd and string.format("%.0f yd", walk_yd) or "impossible (no way on foot)", fly_yd, W and W.to_fm or -1, start.name, node.name)
            elseif verdict == "walk" then
                return trip_fail(key, string.format("walked %.0f yd vs %.0f yd with a flight from %s (landing %s)",
                    walk_yd, fly_yd, start.name, node and node.name or "?"))
            end
        end
        if not start or near_goal == nil or (prefer == nil and sd + near_goal > dist * gain) then
            return trip_fail(key, string.format(
                "no flight point shortens the %.0f yd trip (continent %s, %s, nearest %s %.0f yd, best landing %.0f yd from goal)",
                dist, tostring(map), tostring(fkey), start and start.name or "none", sd or -1, near_goal or -1))
        end
        g_trip = { key = key, start = start, target = { x = target.x, y = target.y, z = target.z },
            tried = {}, fm_guid = nil, fm_tries = 0, fm_name = nil, gossip_misses = 0, prefer = prefer, land_max = land_max }
        g_fly_fails = 0
        trail("travel", "goal %.0f yd away - flying: walk to %s (%.0f yd)", dist, start.name, sd)
    end
    local trip = g_trip
    if g_fly_fails >= FLY_FAIL_MAX then
        g_fly_fails = 0
        return trip_fail(key, "the flight did not take off")
    end
    local now = izi.now()

    -- 3. Flight map open: take the known flight point closest to the goal.
    local n_nodes = safe(function() return core.taxi.num_nodes() end)
    if type(n_nodes) == "number" and n_nodes > 0 then
        local idx, e, gd = best_map_node(map, fkey, trip.target, trip.start, trip.prefer)
        if not idx or gd > (trip.land_max or dist * gain) then
            return trip_fail(key, "no known flight point is closer to the goal", map, trip.target)
        end
        trail("travel", "flying to %s (lands %.0f yd from the goal, was %.0f)", e.name, gd, dist)
        return FM.take(player, idx, e.name, goal, true, now)          -- 1.34.0
    end

    -- 2b. A gossip window: its taxi option, else this NPC is not the one.
    if safe(function() return core.quests.is_gossip_frame_shown() end) == true then
        if now >= C.act_until() then
            C.set_act_until(now + C.ACT_GAP)
            if taxi_gossip() then
                trip.gossip_misses = 0
            else
                -- 2.239.0: the options can arrive after the frame; give the
                -- window FM_GOSSIP_TRIES looks, and log what it offered.
                trip.gossip_misses = (trip.gossip_misses or 0) + 1
                if trip.gossip_misses == 1 then FM.log_gossip_options(trip.fm_name or "the NPC") end
                if trip.gossip_misses >= FM.GOSSIP_TRIES then
                    if trip.fm_guid then trip.tried[trip.fm_guid] = true end
                    trip.fm_guid, trip.fm_tries, trip.gossip_misses = nil, 0, 0
                    pcall(function() core.quests.close_gossip() end)
                end
            end
        end
        state.set_note("Travel", "Talking to the flight master")
        return true
    end

    -- 1. Walk to the flight point.
    local sp = trip.start
    local to_start = d2(here, sp)
    if FM.approach_stalled(trip, to_start, now) then
        FM.unreach[tostring(sp.name)] = now + FM.UNREACH_S
        return trip_fail(key, string.format("the flight master at %s cannot be reached (%.0f yd, no closer in %d s) - not tried again for %d min",
            tostring(sp.name), to_start, FM.APPROACH_STALL, FM.UNREACH_S / 60))
    end
    if to_start > FM_SEARCH * 0.5 and not trip.fm_guid then
        -- 0.1.86 (log 2026-12-11 21:36-21:42: "To Stormwind, Elwynn flight master 494y" for 6 minutes, AXIOM 0 walks issued):
        -- the flight point record had no height (sp.z nil) - the walk went out without one. The player's height stands in
        -- (the walk picks the mesh floor nearest it), as for the guide's own points.
        local sz = tonumber(sp.z) or (here and tonumber(here.z)) or 0
        C.walk_to({ x = sp.x, y = sp.y, z = sz }, "flight master at " .. sp.name)
        state.set_note("Travel", string.format("To %s flight master  %.0fy", sp.name, to_start))
        return true
    end

    -- 2. Find its flight master: friendly NPCs near the flight point, nearest first.
    local unit = nil
    if trip.fm_guid then
        local list = targeting.visible_objects() or {}
        for i = 1, #list do
            local u = list[i]
            if u and safe(function() return u:is_valid() end) == true
                and FM.guid_text(u) == trip.fm_guid then
                unit = u
                break
            end
        end
        if not unit then trip.fm_guid = nil end
    end
    if not unit then
        -- 2.239.0: the NPC flagged FLIGHTMASTER first (guards and vendors
        -- stand at flight points too), then the nearest friendly NPC.
        local best_d, best_fm = nil, false
        local any_fm = false
        local list = targeting.visible_objects() or {}
        for i = 1, #list do
            local u = list[i]
            if u and safe(function() return u:is_valid() end) == true
                and safe(function() return u:is_player() end) ~= true
                and safe(function() return u:is_dead() end) ~= true
                and safe(function() return player:can_attack(u) end) ~= true then
                local g = FM.guid_text(u)
                local p = safe(function() return u:get_position() end)
                if p and d2(p, sp) <= FM_SEARCH and FM.is_flight_master(u) then any_fm = true end
                if g ~= nil and not trip.tried[g] and p and d2(p, sp) <= FM_SEARCH then
                    local d = d2(here, p)
                    local fm = FM.is_flight_master(u)
                    if best_d == nil or (fm and not best_fm) or (fm == best_fm and d < best_d) then
                        unit, best_d, best_fm = u, d, fm
                    end
                end
            end
        end
        -- 3.0.6: other NPCs are tried only where NO NPC is flagged flight
        -- master - the 10:32 log asked a boar, a guard and five players' pets
        if unit and not best_fm and any_fm then unit = nil end
        if not unit then
            return trip_fail(key, "no flight master found at " .. sp.name)
        end
        trip.fm_guid = FM.guid_text(unit)
        trip.fm_name = safe(function() return unit:get_name() end)
        trip.fm_tries, trip.gossip_misses = 0, 0
        trail("travel", "flight master candidate %s%s", tostring(trip.fm_name),
            best_fm and " (flight master flag)" or "")
    end
    local ud = safe(function() return player:distance_to(unit) end) or 99
    if ud > (movement.NPC_REACH or C.TALK_REACH) then
        FM.ready = nil
        local p = safe(function() return unit:get_position() end)
        if p then approach_master(player, unit, p, ud, "flight master", now) end
        state.set_note("Travel", "To the flight master")
        return true
    end
    movement.nav_stop()
    if now >= C.act_until() then
        if trip.fm_tries >= FM_TRIES then
            if trip.fm_guid then trip.tried[trip.fm_guid] = true end   -- audit 1.19.0: a nil guid key threw
            trip.fm_guid, trip.fm_tries = nil, 0
            return true
        end
        C.set_act_until(now + C.ACT_GAP)
        if FM.close_then_interact(unit, player, now) then
            trip.fm_tries = trip.fm_tries + 1
            trail("travel", "talking to %s (try %d)", tostring(safe(function() return unit:get_name() end)), trip.fm_tries)
        end
    end
    state.set_note("Travel", "Talking to the flight master")
    return true
end

-- GUIDE fpath / ferry (user, 2026-10-17): discover a flight path / ferry -
-- guide completes it from its own taxi database once the node is known, so
-- the bot talks to the flight master there (at the goal's waypoint when the
-- line has one, else by the player) and opens its map, then closes it.
FM.DISCOVER_NEAR = 60
FM.disc = { key = nil, opened = nil }
function TR.fpath_goal(player, goal, wps, label)
    local now = izi.now()
    local key = tostring(guide.step_num()) .. "|" .. tostring(goal.index)
    if FM.disc.key ~= key then FM.disc.key, FM.disc.opened, FM.disc.misses = key, nil, 0 end
    local n = safe(function() return core.taxi.num_nodes() end)
    if type(n) == "number" and n > 0 then
        FM.disc.opened = FM.disc.opened or now
        if now - FM.disc.opened >= 1.5 then
            pcall(function() core.taxi.close() end)
            trail("act", "flight path discovered (taxi map opened) - %s", tostring(label))
            guide.mark_goal_done(guide.step_num(), goal.index)
        end
        state.set_note("Quest", "Guide: discovering the flight path")
        return true
    end
    local center = wps[1] and wps[1].pos or nil
    local unit = FM.nearest(player, FM.DISCOVER_NEAR, center)
    if not unit then
        -- 1.7.27: a discover line with no waypoint - the nearest guide flight master
        if not center and FM.guide_walk(player, key, "discovering the flight path") then return true end
        return false                                   -- walk the goal's route first
    end
    local gossip_open = safe(function() return core.quests.is_gossip_frame_shown() end) == true
    if gossip_open then
        FM.talks(key).n = 0                         -- the talk was answered
        if now >= C.act_until() then
            C.set_act_until(now + C.ACT_GAP)
            if not taxi_gossip() then
                FM.log_gossip_options("the flight master")
                -- audit 2026-10-17: no taxi option N times - talking to the flight
                -- master already discovers the path; close and take the next goal
                FM.disc.misses = (FM.disc.misses or 0) + 1
                if FM.disc.misses >= 4 then
                    FM.disc.misses = 0
                    pcall(function() core.quests.close_gossip() end)
                    trail("act", "flight path step: no taxi option after 4 tries - %s marked done", tostring(label))
                    guide.mark_goal_done(guide.step_num(), goal.index)
                end
            end
        end
        state.set_note("Quest", "Guide: " .. tostring(label))
        return true
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > (movement.NPC_REACH or C.TALK_REACH) then
        FM.ready = nil
        local p = safe(function() return unit:get_position() end)
        if p then approach_master(player, unit, p, d, label, now) return true end
        return false
    end
    movement.nav_stop()
    if now >= C.act_until() then
        C.set_act_until(now + C.ACT_GAP)
        if not FM.talk_or_give_up(unit, player, now, goal, label) then return true end
    end
    state.set_note("Quest", "Guide: talk to the flight master - " .. tostring(label))
    return true
end

--- A new goal: the flight-master bookkeeping of the last one is dropped.
-- 1.2.52 (user 2026-11-19, the guide's pointer arrow showed the Hearthstone icon): the guide's
-- travel router (LibRover, data_common.lua "Hearth to {name}") put a Hearthstone leg on its
-- arrow and the bot walked 1270 yd instead. The leg is used: item 6948 out of combat, once
-- the walk stands still. Not carried / on cooldown / the cast did not take = walk (never a
-- wait), and a failed use blocks the leg for HEARTH_BLOCK_S.
local HEARTH_ID, HEARTH_GAP, HEARTH_BLOCK_S = 6948, 15, 600
local g_hearth = { used_t = -1e9, tries = 0, block_until = 0, map = nil }

function TR.hearth_leg_title(title)
    if type(title) ~= "string" then return false end
    local t = clean_text(title):lower()
    if t:find("garrison", 1, true) or t:find("dalaran", 1, true) then return false end
    return t:find("hearth to", 1, true) ~= nil or t:find("hearthstone", 1, true) ~= nil
end

--- True while the Hearthstone use owns the tick; false = not a hearth leg / cannot / given up.
function TR.route_hearth(player, goal, kind, label)
    if kind == "hearth" or kind == "confirm" then return false end
    local title = guide.route_title()
    if not TR.hearth_leg_title(title) then
        g_hearth.tries = 0
        return false
    end
    local now = izi.now()
    if now < g_hearth.block_until then return false end
    local hearth = require("bindhearth")
    -- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, H4): one give-up for every Hearthstone path (bindhearth.give_up)
    if type(hearth.blocked) == "function" and hearth.blocked(now) then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end   -- H4: a ghost cannot hearth
    if safe(function() return player:is_casting_spell() end) == true then
        state.set_note("Travel", "Casting the Hearthstone (the guide's route)")
        return true
    end
    do  -- H4: the same gates as Polestar's hearth leg - no hearth on a ship, none while a timed quest runs
        local pt = package.loaded["quest/ps_travel"]
        if type(pt) == "table" and type(pt.carried) == "function" and pt.carried(player) then return false end
        if type(pt) == "table" and type(pt.timed_block) == "function" and pt.timed_block("Hearthstone") then return false end
    end
    local okb, bags = pcall(require, "bags")
    if not okb or type(bags) ~= "table" or bags.count(HEARTH_ID) <= 0 then return false end
    local cd = safe(function() return player:get_item_cooldown(HEARTH_ID) end)
    local recall = hearth.recall_spell(player, cd)
    if type(cd) == "number" and cd > 0 and not recall then return false end
    if g_hearth.tries >= 3 then
        g_hearth.tries, g_hearth.block_until = 0, now + HEARTH_BLOCK_S
        trail("travel", "the guide's route hearth: the Hearthstone did not take 3 times - walking for %d s", HEARTH_BLOCK_S)
        if type(hearth.give_up) == "function" then pcall(hearth.give_up, now, "the guide's route hearth did not take") end
        return false
    end
    movement.nav_stop()
    if movement.is_moving() then
        state.set_note("Travel", "Stopping to use the Hearthstone (the guide's route)")
        return true
    end
    do  -- PP 0.3.5 / PQ 0.1.110 (H2): a party leader gathers its party first (travelgate.lua)
        local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
        local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("hearth", "Hearthstone") or nil
        if held then
            state.set_note("Travel", "Waiting to use the Hearthstone - " .. held)
            return true
        end
    end
    if now - g_hearth.used_t >= HEARTH_GAP then
        g_hearth.used_t = now
        g_hearth.tries = g_hearth.tries + 1
        local used
        if recall then used = hearth.cast_recall(player, recall) else used = bags.use_id(HEARTH_ID) end
        if used then
            trail("travel", "the guide's route: '%s' - %s used (%s)", (clean_text(title):gsub("[\r\n]+", " / ")),
                recall and "Astral Recall" or "Hearthstone", tostring(label))
        end
    end
    state.set_note("Travel", (recall and "Astral Recall" or "Hearthstone") .. " - the guide's route")
    return true
end

-- ----------------------------------------------------------------------------
-- 0.1.23 (user 2026-12-06): Polestar's route legs, known / nearby flight paths, mage teleports
-- (quest/ps_travel.lua; this file sits near Lua's local limit, so the pieces live on FM)
-- ----------------------------------------------------------------------------
FM.ALWAYS_FAR, FM.ALWAYS_GAIN = 500, 0.85
FM.pt = nil
function FM.ps()
    if FM.pt == nil then
        local ok, m = pcall(require, "quest/ps_travel")
        FM.pt = (ok and type(m) == "table") and m or false
        if FM.pt then
            local ctx = { FM = FM, taxi_gossip = taxi_gossip, state = state, movement = movement, in_flight = TR.in_flight }
            for k, v in pairs(C) do ctx[k] = v end
            FM.pt.init(ctx)
        end
    end
    return FM.pt or nil
end
function FM.ps_on() return FM.ps() ~= nil end
--- "Always Use Flight Paths" on: goals over 500 yd, a flight that leaves at most 85% of the walk.
function FM.far_limits()
    local pt = FM.ps()
    if pt and pt.setting("always_fly", true) then return FM.ALWAYS_FAR, FM.ALWAYS_GAIN end
    return FAR_TRAVEL, TRAVEL_GAIN
end
function FM.may_land(player, n)
    local pt = FM.ps()
    if not pt then return true end
    local ok, v = pcall(pt.may_have, player, n)
    return not ok or v ~= false
end
--- True while a Polestar travel leg (teleport, walk to its flight master) or a nearby flight path owns the tick.
function TR.ps_travel(player, goal, kind, wps, label)
    local pt = FM.ps()
    if not pt then return false end
    return pt.tick(player, goal, kind, wps, label) == true
end

--- 0.1.59: true while a Mage's city teleport to a goal on another continent owns the tick (before the port flight).
-- 0.1.89 / Party 0.2.71 (user 2026-12-12: "Ship to Menethil" - in Darkshore with a Wetlands goal the leader teleported to Stormwind,
-- in the middle of AXIOM's Auberdine -> Menethil trip): the city teleport is passed over when the ship's landing port is nearer
-- the goal than the teleport's city and the departure port is within TR.SHIP_NEAR yd; the ship trip (TR.port_flight /
-- travel_to) takes it. A goal nearer the city still teleports.
TR.SHIP_NEAR = 2000
function TR.ship_beats_teleport(player, dest, pt)
    if type(dest) ~= "table" or type(dest.map_id) ~= "number" or type(pt.continent_teleport) ~= "function" then return false end
    local here = pos_of(player)
    if not here then return false end
    local hc = gamever.continent_of(here)
    if type(hc) ~= "number" or hc == dest.map_id then return false end
    local name = pt.continent_teleport(player, dest)
    if not name then return false end
    local city
    for i = 1, #(pt.CITIES or {}) do if pt.CITIES[i].name == name then city = pt.CITIES[i] end end
    if not city then return false end
    local dep, arr = TR.pick_port(here, hc, dest, dest.map_id, faction_key(player))
    if not dep or not arr or d2(here, dep) > TR.SHIP_NEAR or d2(arr, dest) >= d2(city, dest) then return false end
    local key = tostring(name) .. "|" .. tostring(arr.name)
    if TR.ship_said ~= key then
        TR.ship_said = key
        trail("travel", "goal on another continent: the ship %s -> %s lands %.0f yd from it, %s %.0f yd - taking the ship",
            tostring(dep.name), tostring(arr.name), d2(arr, dest), tostring(name), d2(city, dest))
    end
    return true
end

function TR.ps_continent(player, goal, kind, label, dest)
    local pt = FM.ps()
    if not pt or type(pt.continent_tick) ~= "function" then return false end
    if TR.ship_beats_teleport(player, dest, pt) then return false end
    return pt.continent_tick(player, goal, kind, label, dest) == true
end

function TR.reset_goal()
    FM.ready, FM.approach = nil, nil
    FM.talk.key = nil
    g_fly_warned, g_fly_noopt, g_fly_fails = false, 0, 0
end

-- 0.1.31 (user 2026-12-07: "fix player not using flight paths"; log 04:11-04:19, Polestar Questing 0.1.30): a goal on the
-- other continent (Thousand Needles from Stormwind) went straight to AXIOM's travel_to, which has no flight-taxi booking
-- (AxiomAPI: "travel_to is not a flight-path API") - it rode the tram to Ironforge and WALKED toward the Menethil ship,
-- through Dun Morogh, never asking for a flight. Now the bot first flies to the ship's departure flight point with the
-- ordinary far-travel trip (walk to the flight master, best known landing) and hands the trip to travel_to only within
-- the far-travel distance of that port; the landing continent is flown as any same-continent goal.
-- PORTS: the ship / zeppelin routes between Eastern Kingdoms (0) and Kalimdor (1), by the flight point at each end
-- (names as in data/taxi_nodes.lua). The route chosen: both ends usable by the faction, the least walk on the far side
-- (arrival port -> goal), the departure distance counting a quarter (it is flown).
TR.PORTS = {
    { "Menethil Harbor, Wetlands", "Theramore, Dustwallow Marsh" },
    { "Menethil Harbor, Wetlands", "Auberdine, Darkshore" },
    { "Stormwind, Elwynn", "Auberdine, Darkshore" },
    { "Booty Bay, Stranglethorn", "Ratchet, The Barrens" },
    { "Undercity, Tirisfal", "Orgrimmar, Durotar" },
    { "Grom'gol, Stranglethorn", "Orgrimmar, Durotar" },
}
TR.port_said = nil
--- The node of catalog name `name` on continent `map` usable by faction `fkey`, or nil.
function TR.port_node(name, map, fkey)
    local cat = catalog()
    if not cat or type(cat.nodes) ~= "table" then return nil end
    for i = 1, #cat.nodes do
        local n = cat.nodes[i]
        if n.name == name and node_usable(n, map, fkey) then return n end
    end
    return nil
end
--- The departure and arrival flight points for a trip from `here` (continent hc) to `dest` (continent dc), or nil.
function TR.pick_port(here, hc, dest, dc, fkey)
    local best, best_s, best_arr = nil, nil, nil
    for i = 1, #TR.PORTS do
        local r = TR.PORTS[i]
        for side = 1, 2 do
            local dep = TR.port_node(r[side], hc, fkey)
            local arr = TR.port_node(r[3 - side], dc, fkey)
            if dep and arr then
                local sc = d2(here, dep) * 0.25 + d2(arr, dest)
                if best_s == nil or sc < best_s then best, best_s, best_arr = dep, sc, arr end
            end
        end
    end
    return best, best_arr
end
--- True while a flight toward the departure port of a cross-continent goal owns the tick. `dest` is
--- guide.travel_destination(goal): { x, y, z, map_id = continent }.
function TR.port_flight(player, goal, kind, label, dest)
    if type(dest) ~= "table" or type(dest.map_id) ~= "number" or not dest.x or not dest.y then return false end
    if kind == "fly" or kind == "hearth" or kind == "confirm" or kind == "fpath" or g_flight then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    local here = pos_of(player)
    if not here then return false end
    local hc = gamever.continent_of(here)
    if type(hc) ~= "number" or hc == dest.map_id then return false end
    local fkey = faction_key(player)
    local dep, arr = TR.pick_port(here, hc, dest, dest.map_id, fkey)
    if not dep then return false end
    local key = tostring(guide.step_num()) .. "|" .. tostring(goal and goal.index) .. "|" .. dep.name
    if TR.port_said ~= key then
        TR.port_said = key
        trail("travel", "goal on another continent: the ship from %s (%.0f yd) to %s - flying to the port first",
            dep.name, d2(here, dep), arr.name)
    end
    return far_travel(player, goal, kind, { { pos = { x = dep.x, y = dep.y, z = dep.z } } }, label) == true
end

TR.fly_goal = fly_goal
TR._FM = FM                                   -- the tests
TR.far_travel = far_travel

return TR
