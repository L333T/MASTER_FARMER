-- ============================================================================
-- Master Farmer - Polestar Questing
-- quest/ps_travel.lua - Polestar's travel legs, known flight paths, teleports, hearth, NPC teleports
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 0.1.23 (user 2026-12-06): "use flight paths ... detect when the Polestar guide suggests a flight
-- path, always attempt to use flight paths, learn new flight paths when near by; cast teleportation
-- spells as mage when suggested".
--
-- WHERE POLESTAR SAYS IT. Polestar's travel router (Polestar/Nav/Travel.lua) plans the trip as
-- legs and puts the current leg on its arrow; core.addons.polestar.get_current_waypoint().label is
-- the arrow's text. The legs this module reads:
--   "Walk to the flight master" / "Ride to the flight master"  (arrow = the flight master)
--   "Fly to <node>"                                            (arrow = the flight master)
--   "Learn the flight path at <node>, then fly to <node>"      (arrow = the flight master)
--   "Cast Teleport: <city>"                                    (arrow = the landing)
--   "Wait m:ss, then cast Teleport: <city>"                    (on cooldown: walked as before)
--   0.1.37: "Cast <spell>" (any known spell), "Hearth to <place>", "Wait m:ss for your Hearthstone, then hearth to <place>",
--   "Ask <npc> to teleport you to <place>", "Take the <boat|zeppelin|tram|portal> to <place>" (named only: AXIOM rides it)
-- Guide lines: a "fly" goal (TR.fly_goal), a "getfp" goal (TR.fpath_goal) and a "cast" goal whose
-- spell is "Teleport: <city>" (optional in Polestar's mage guides).
-- Only the arrow of the LIVE step counts (guide.waypoint() already falls back to the live step's own
-- goal when the window shows another step); its text then is a goal line, which matches no leg.
--
-- NAVIGATION. AXIOM Navigation has no flight-taxi API ("travel_to is not a flight-path API",
-- AxiomAPI/docs/GAPS_AND_CONFLICTS.md); every walk here goes through the engine's walk_to (AXIOM
-- move_to via movement/axiom.lua). The flight map is the core.taxi API (names every visit, node_type
-- REACHABLE only, take_node by index, close). The teleport is a spell cast through spellcheck.cast_safe
-- (core API), standing still, dismounted, out of combat.
--
-- KNOWN FLIGHT PATHS. Every open flight map is read once: REACHABLE / CURRENT / DISTANT nodes are
-- known, NONE nodes are not (core.taxi.node_type). Saved per character in mfpq/known_flight_paths.txt.
-- A continent whose map was read is "settled": its catalog nodes not seen as known are unknown.
--
-- LEARNING. Out of combat, a flight point of the player's faction within LEARN_NEAR yd that this
-- character is not known to have is visited: talk to its flight master (talking discovers the path),
-- read the map, close it. One visit per node; a visit that fails blocks that node for LEARN_BLOCK s.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

local PT = {}
local C = {}

PT.LEARN_NEAR = 150            -- yd: a flight point this close is learned on the way
PT.LEARN_FM = 35               -- yd around the flight point to find its flight master
PT.LEARN_TRIES = 3             -- talks to the flight master per visit
PT.LEARN_BLOCK = 1800          -- s a failed visit blocks that flight point
PT.LEARN_HOLD = 1.5            -- s the map stays open before it is closed
PT.FM_ARRIVE = 6               -- yd from the arrow's flight master: the walk leg is done
PT.TP_FAR = 1000               -- yd: a guide "cast Teleport" goal is used when the goal is farther
PT.TP_GAP = 6                  -- s between cast attempts
PT.TP_LAND = 6                 -- 0.1.66: s after a cast seen running ended before it counts as not taken
PT.TP_TRIES = 3
PT.TP_BLOCK = 600              -- s a teleport that did not take is left alone
PT.TP_JUMP = 300               -- yd: a position jump this long after the cast = it took
PT.TP_SETTLE = 120             -- s after a landing before the same teleport is cast again
PT.RUNE = 17031                -- Rune of Teleportation
PT.FILE_DIR = "mfpq"
PT.FILE = "mfpq/known_flight_paths.txt"

-- Mage teleports by the city in the spell's name (Classic ids; Forever's spell list has 3561-3567).
PT.TELEPORTS = {
    ["stormwind"] = 3561, ["ironforge"] = 3562, ["undercity"] = 3563, ["darnassus"] = 3565,
    ["thunder bluff"] = 3566, ["orgrimmar"] = 3567,
    -- 0.1.34 (audit QL-05): Exodar 32271, Silvermoon 32272, Stonard 49358 and Theramore 49359
    -- are TBC / WotLK spells that WoW Forever does not have - removed
}

function PT.init(ctx)
    for k, v in pairs(ctx) do C[k] = v end
end

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    -- 0.1.34 (audit API-03): reported once per site (errsite.lua), no longer swallowed
    local okr, es = pcall(require, "errsite")
    if okr and type(es) == "table" then es.report("quest/ps_travel", v) end
    return nil
end

local function trail(tag, fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, tag, fmt, ...) end
end

local function mod(name)
    local ok, m = pcall(require, name)
    if ok and type(m) == "table" then return m end
    return nil
end

local function flat(a, b)
    local dx, dy = (a.x or 0) - (b.x or 0), (a.y or 0) - (b.y or 0)
    return math.sqrt(dx * dx + dy * dy)
end

local function pos_of(player)
    local p = safe(function() return player:get_position() end)
    if p and type(p.x) == "number" then return { x = p.x, y = p.y, z = p.z or 0 } end
    return nil
end

local function setting(key, default)
    local gui = mod("gui")
    if gui and type(gui.is_on) == "function" then
        local ok, v = pcall(gui.is_on, key, default)
        if ok and type(v) == "boolean" then return v end
    end
    return default
end
PT.setting = setting

-- ----------------------------------------------------------------------------
-- the arrow's text -> a travel leg
-- ----------------------------------------------------------------------------
local function first_line(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", "")
    local line = text:match("^([^\r\n]*)") or text
    line = line:gsub("^%s+", ""):gsub("%s+$", ""):gsub("[%.!]+$", "")
    return line ~= "" and line or nil
end

--- Polestar's leg text -> { kind = "fly", dest, learn_at } / { kind = "flightmaster" } /
--- { kind = "teleport", spell_name, city } / { kind = "teleport_wait", ... }; nil for anything else.
function PT.parse_leg(text)
    local t = first_line(text)
    if not t then return nil end
    local learn_at, dest = t:match("^Learn the flight path at (.-), then fly to (.+)$")
    if dest then return { kind = "fly", dest = dest, learn_at = learn_at } end
    dest = t:match("^Fly to (.+)$")
    if dest then return { kind = "fly", dest = dest } end
    if t:match("^Walk to the flight master$") or t:match("^Ride to the flight master$") then
        return { kind = "flightmaster" }
    end
    local wait_spell = t:match("^Wait [%d:]+, then cast (.+)$")
    if wait_spell then
        return { kind = "teleport_wait", spell_name = wait_spell, city = wait_spell:match("^Teleport: (.+)$") }
    end
    -- 0.1.37: any "Cast <spell>" leg (Polestar's teleV / bindV: class teleports and bind spells, not only a
    -- Mage's Teleport: <city>); the spell is found in the spell book by name (PT.spell_for)
    local spell = t:match("^Cast (.+)$")
    if spell then return { kind = "teleport", spell_name = spell, city = spell:match("^Teleport: (.+)$") } end
    -- 0.1.37: Polestar's hearth leg (leg.item 6948) and its wait for the cooldown
    local wait_home = t:match("^Wait [%d:]+ for your Hearthstone, then hearth to (.+)$")
    if wait_home then return { kind = "hearth_wait", dest = wait_home } end
    local home = t:match("^Hearth to (.+)$")
    if home then return { kind = "hearth", dest = home } end
    -- 0.1.37: an NPC that teleports (Polestar's RIDE leg with t.npc)
    local npc, where = t:match("^Ask (.-) to teleport you to (.+)$")
    if npc then return { kind = "npc_teleport", npc = npc, dest = where } end
    -- 0.1.37: boats, zeppelins, airships, the tram and portals - AXIOM travel_to rides them (ships, zeppelins,
    -- Skycutters, the Deeprun Tram, lifts; portal pads on the walk), so the leg is only named
    local vehicle, to = t:match("^Take the (%a+) to (.+)$")
    if vehicle then return { kind = "ride", vehicle = vehicle:lower(), dest = to } end
    vehicle, to = t:match("^Riding the (%a+) to (.+)$")
    if vehicle then return { kind = "ride", vehicle = vehicle:lower(), dest = to, aboard = true } end
    return nil
end

-- ----------------------------------------------------------------------------
-- 0.1.40 (user 2026-12-08: "Correct the Polestar Route issue when the player should use Flight Master/Taxi or Cast
-- teleport ect.. Ensure the polestar questing logic correctly follows the Polestar Addon guides"): 80 session logs
-- held ONE travel label on get_current_waypoint().label ("Fly to Lakeshire") - the waypoint's label is the GOAL's
-- line, so "Walk to the flight master", "Cast Teleport: X" and "Hearth to X" were almost never seen. Polestar's legs
-- are core.addons.polestar.get_route() (core 2.306): the current leg's kind, label, spell_id, item_id and points.
-- PT.leg_from_route turns it into the same leg table parse_leg gives (the labels are Travel.lua's), plus spell_id /
-- item_id and the leg's own place: a flight leg's first stop (its flight master), a walk's end, the walk before an
-- NPC teleport. Flight master points are matched to data/taxi_nodes (real heights; route points have z 0), other
-- points get core.get_height_for_position. No get_route in this core: the arrow's text, as before.
-- ----------------------------------------------------------------------------
PT.ROUTE_GAP = 0.3              -- s between get_route reads (each rebuilds the whole route)
PT.FM_SNAP = 60                 -- yd: a route point this close to a catalog flight point is that flight point
local RQ = { t = -1e9, leg = nil, pos = nil, have = false }
PT._RQ = RQ

local vec3 = nil
local function v3(x, y, z)
    if vec3 == nil then
        local ok, m = pcall(require, "common/geometry/vector_3")
        vec3 = (ok and type(m) == "table" and type(m.new) == "function") and m or false
    end
    if vec3 then
        local ok, v = pcall(vec3.new, x, y, z)
        if ok and v then return v end
    end
    return { x = x, y = y, z = z }
end

--- A route point (z 0) with a height: the catalog flight point it is, else the ground there
--- (core.get_height_for_position: from 4 yd above the player's height indoors, from 1000 yd up outside; a miss (0)
--- keeps the player's height).
function PT.route_point(p, player)
    if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then return nil end
    local cat = mod("data/taxi_nodes")
    if cat and type(cat.nodes) == "table" then
        for i = 1, #cat.nodes do
            local n = cat.nodes[i]
            if type(n.x) == "number" and flat(n, p) <= PT.FM_SNAP and type(n.z) == "number" then
                return { x = p.x, y = p.y, z = n.z }, n
            end
        end
    end
    local z = (type(p.z) == "number" and p.z ~= 0) and p.z or nil
    if not z then
        local here = player and pos_of(player) or nil
        local indoors = player and safe(function() return player:is_indoors() end) == true
        local ok, h
        if indoors and here then
            ok, h = pcall(core.get_height_for_position, v3(p.x, p.y, here.z), { probe_up = 4 })
        else
            ok, h = pcall(core.get_height_for_position, v3(p.x, p.y, 0), { probe_up = 1000 })
        end
        if ok and type(h) == "number" and h == h and h ~= 0 then z = h elseif here then z = here.z end
    end
    return { x = p.x, y = p.y, z = z or 0 }
end

local function leg_point(l, last)
    local pts = type(l) == "table" and type(l.points) == "table" and l.points or nil
    if not pts or #pts == 0 then return nil end
    return last and pts[#pts] or pts[1]
end

--- Polestar's route (get_route) -> leg, pos as PT.arrow_leg gives them; nil when the current leg is an ordinary walk
--- (or there is no route). Pure: tests call it with a table.
function PT.leg_from_route(r, player)
    if type(r) ~= "table" or type(r.legs) ~= "table" then return nil end
    local i = tonumber(r.current_leg)
    local l = i and r.legs[i]
    if type(l) ~= "table" then return nil end
    local kind = type(l.kind) == "string" and l.kind or ""
    local label = type(l.label) == "string" and l.label or ""
    local leg = PT.parse_leg(label)
    local raw = nil
    if kind == "teleport" then
        if not leg then leg = { kind = "teleport", spell_name = label:match("^Cast (.+)$") } end
        if type(l.spell_id) == "number" and l.spell_id > 0 then leg.spell_id = l.spell_id end
        if leg.kind == "teleport" and not leg.spell_name and not leg.spell_id then return nil end
    elseif kind == "hearth" then
        if not leg then leg = { kind = "hearth", dest = label:match("[Hh]earth to (.+)$") or "the bind point" } end
        leg.item_id = (type(l.item_id) == "number" and l.item_id > 0) and l.item_id or PT.HEARTH_ID
        -- 0.1.44 (finding 6): where the leg lands - its last point (Polestar's bind location), checked against bindhearth
        local land = leg_point(l, true)
        local lx = land and safe(function() return land.x end)
        local ly = land and safe(function() return land.y end)
        if type(lx) == "number" and type(ly) == "number" and not (lx == 0 and ly == 0) then leg.land = { x = lx, y = ly } end
    elseif kind == "fly" then
        if not leg or leg.kind ~= "fly" then
            local dest = label:match("^Fly to (.+)$")
            if not dest then return nil end
            leg = { kind = "fly", dest = dest }
        end
        raw = leg_point(l, false)                     -- the first stop: the flight master to talk to
    elseif kind == "walk" then
        if not leg then return nil end                -- an ordinary walk: the guide's own goal walk
        if leg.kind == "npc_teleport" then raw = leg_point(l, true) end
    elseif kind == "boat" or kind == "zeppelin" or kind == "tram" or kind == "portal" or kind == "lift" then
        if not leg then leg = { kind = "ride", vehicle = kind } end
    elseif not leg then
        return nil
    end
    if leg.kind == "flightmaster" then raw = leg_point(l, true) end
    if leg.kind == "npc_teleport" and not raw and i > 1 then raw = leg_point(r.legs[i - 1], true) end
    leg.route_kind, leg.from_route, leg.yards = kind, true, tonumber(l.yards)
    local pos = raw and PT.route_point(raw, player) or nil
    return leg, pos
end

--- The current leg of Polestar's route (cached PT.ROUTE_GAP s): leg, pos, or nil.
function PT.route_leg(player)
    local ps = mod("quest/polestar")
    if not ps or type(ps.route) ~= "function" then return nil end
    local now = izi.now()
    if now - RQ.t >= PT.ROUTE_GAP or now < RQ.t then
        RQ.t = now
        RQ.leg, RQ.pos, RQ.finish = nil, nil, nil
        local r = ps.route()
        RQ.have = r ~= nil
        if r then
            -- PP 0.3.5 / PQ 0.1.110: where the whole route ends (its last leg's last point), for PT.route_owns
            local ok_e, e = pcall(function()
                local last = r.legs[#r.legs]
                local pts = type(last) == "table" and type(last.points) == "table" and last.points or nil
                local p = pts and pts[#pts] or nil
                if p and type(p.x) == "number" and type(p.y) == "number" and not (p.x == 0 and p.y == 0) then
                    return { x = p.x, y = p.y }
                end
            end)
            if ok_e then RQ.finish = e end
            local ok, leg, pos = pcall(PT.leg_from_route, r, player)
            if ok then RQ.leg, RQ.pos = leg, pos end
        end
    end
    return RQ.leg, RQ.pos
end

--- True while Polestar's own route (get_route) plans this trip: its flights / teleports / hearths are the trip, so the
--- bot plans no flight of its own (quest/travel.lua far_travel).
function PT.route_active(player)
    PT.route_leg(player)
    return RQ.have == true
end

--- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16, H1): True while Polestar's own route plans the trip to `goal` (its last point
--- within PT.ROUTE_OWN yd of the goal). Polestar's planner (Nav/Travel.lua) already weighs the Hearthstone on that trip
--- (HEARTH_MIN_TRIP 180 s, HEARTH_MARGIN 120 s against the cheapest way incl. flights; left out for a ghost, a quest timer,
--- a guide step that keeps it for later, and Polestar's own Hearthstone option), so the bot adds no hearth of its own.
PT.ROUTE_OWN = 150
function PT.route_owns(player, goal)
    PT.route_leg(player)
    if RQ.have ~= true or type(goal) ~= "table" or type(goal.x) ~= "number" or type(goal.y) ~= "number" then return false end
    local e = RQ.finish
    if type(e) ~= "table" then return false end
    return flat(e, goal) <= PT.ROUTE_OWN
end

--- The live travel leg: Polestar's route (get_route) first, else the arrow's text. leg, pos; nil when none.
function PT.arrow_leg(player)
    local rleg, rpos = PT.route_leg(player or (izi.me and safe(izi.me)) or nil)
    if rleg then return rleg, rpos end
    local guide = mod("quest/guide")
    if not guide or type(guide.waypoint) ~= "function" then return nil end
    local pos, _, title = guide.waypoint()
    local leg = PT.parse_leg(title)
    if not leg then return nil end
    return leg, pos
end

--- For TR.route_flight: the arrow's flight leg as (pos, "Fly to <node>"), else nil.
function PT.fly_leg(player)
    local leg, pos = PT.arrow_leg(player)
    if not leg or leg.kind ~= "fly" or not pos then return nil end
    return pos, "Fly to " .. leg.dest
end

-- ----------------------------------------------------------------------------
-- known flight paths
-- ----------------------------------------------------------------------------
local K = { loaded = false, guid = nil, known = {}, settled = {}, dirty = false, map_read_at = -1e9, current = {}, typed = false }
PT._K = K

local function guid_of(player)
    local g = tostring(safe(function() return player:get_guid() end) or "?")
    return (g:gsub("%s", "_"))
end

local function catalog()
    return mod("data/taxi_nodes")
end

local function faction_key(player)
    local f = mod("data/factions")
    if f and type(f.of_player) == "function" then
        local ok, key = pcall(f.of_player, player)
        if ok and type(key) == "string" then return key:lower() end
    end
    return nil
end

local function node_for_faction(n, fkey)
    local cat = catalog()
    if cat and type(cat.in_game) == "function" and not cat.in_game(n) then return false end
    if fkey == "alliance" then return n.alliance == true end
    if fkey == "horde" then return n.horde == true end
    return n.alliance == true or n.horde == true
end

local function load_known(player)
    local g = guid_of(player)
    if K.loaded and K.guid == g then return end
    K.loaded, K.guid, K.known, K.settled = true, g, {}, {}
    -- 0.1.35 (audit PERF-05): the other characters' lines are kept, so a save writes them back without
    -- reading the file again
    K.others = {}
    local body = safe(function() return core.read_data_file(PT.FILE) end)
    if type(body) ~= "string" then return end
    for line in body:gmatch("[^\n]+") do
        local id, ids, maps = line:match("^(%S+) ([%d,]*) ?([%d,]*)")
        if id == g then
            for n in (ids or ""):gmatch("%d+") do K.known[tonumber(n)] = true end
            for m in (maps or ""):gmatch("%d+") do K.settled[tonumber(m)] = true end
        else
            K.others[#K.others + 1] = line
        end
    end
end

local function save_known(player)
    if not K.dirty then return end
    K.dirty = false
    local g = guid_of(player)
    local lines = {}
    if K.loaded and K.guid == g and type(K.others) == "table" then
        -- 0.1.35 (audit PERF-05): the file was read once by load_known; its other lines are in memory
        for i = 1, #K.others do lines[i] = K.others[i] end
    else
        local body = safe(function() return core.read_data_file(PT.FILE) end)
        if type(body) == "string" then
            for line in body:gmatch("[^\n]+") do
                if line:match("^(%S+)") ~= g then lines[#lines + 1] = line end
            end
        end
    end
    local ids, maps = {}, {}
    for id in pairs(K.known) do ids[#ids + 1] = id end
    for m in pairs(K.settled) do maps[#maps + 1] = m end
    table.sort(ids) table.sort(maps)
    lines[#lines + 1] = g .. " " .. table.concat(ids, ",") .. " " .. table.concat(maps, ",")
    -- write_data_file APPENDS (core.lua stub): the file is emptied first
    pcall(function() core.create_data_folder(PT.FILE_DIR) end)
    -- 0.1.33 (audit API-02): datafile.replace checks the create, skips the append after a refused create, checks the size
    local ok = require("datafile").replace(PT.FILE, table.concat(lines, "\n") .. "\n")
    if not ok then trail("travel", "known flight paths: saving %s failed", PT.FILE) end
end

--- Catalog entries of an in-game node name for this faction.
local function entries_of(name, fkey)
    local cat = catalog()
    if not cat or type(cat.find) ~= "function" then return {} end
    local ok, list = pcall(cat.find, name)
    if not ok then list = nil end
    local out = {}
    if type(list) == "table" then
        for i = 1, #list do
            if node_for_faction(list[i], fkey) then out[#out + 1] = list[i] end
        end
    end
    return out
end

--- Read the open flight map once: known nodes, settled continents. True when a map is open.
function PT.read_map(player)
    local n = safe(function() return core.taxi.num_nodes() end)
    if type(n) ~= "number" or n <= 0 then return false end
    load_known(player)
    local now = izi.now()
    if now - K.map_read_at < 2 then return true end
    K.map_read_at = now
    local fkey = faction_key(player)
    local added, current = 0, nil
    K.current, K.typed = {}, false
    for i = 1, n do
        local name = safe(function() return core.taxi.node_name(i) end)
        local ntype = safe(function() return core.taxi.node_type(i) end)
        if type(name) == "string" and name ~= "" and name ~= "INVALID" then
            local have = ntype == "REACHABLE" or ntype == "CURRENT" or ntype == "DISTANT"
            if type(ntype) == "string" and ntype ~= "" then K.typed = true end
            local list = entries_of(name, fkey)
            for k = 1, #list do
                local e = list[k]
                if have and not K.known[e.id] then K.known[e.id], added = true, added + 1 end
                if ntype ~= "DISTANT" and type(e.map) == "number" and not K.settled[e.map] then
                    K.settled[e.map] = true
                    K.dirty = true
                end
            end
            if ntype == "CURRENT" then
                current = name
                for k = 1, #list do K.current[list[k].id] = true end
            end
        end
    end
    if added > 0 then
        K.dirty = true
        trail("travel", "flight map read%s: %d flight path%s newly known",
            current and (" at " .. current) or "", added, added == 1 and "" or "s")
    end
    save_known(player)
    return true
end

--- false only when this character is known NOT to have catalog node `n`; true = known or unsure.
function PT.may_have(player, n)
    load_known(player)
    if K.known[n.id] then return true end
    return not K.settled[n.map]
end

function PT.is_known(player, n)
    load_known(player)
    return K.known[n.id] == true
end

-- ----------------------------------------------------------------------------
-- learning a flight path on the way
-- ----------------------------------------------------------------------------
local L = { node = nil, tries = 0, block = {}, opened = nil, misses = 0 }
PT._L = L

local function learn_done(player, why, ok)
    local node = L.node
    if node then
        if ok then
            load_known(player)
            K.known[node.id] = true
            K.dirty = true
            save_known(player)
            trail("travel", "flight path %s learned (%s)", node.name, why)
        else
            L.block[node.id] = izi.now() + PT.LEARN_BLOCK
            trail("travel", "flight path %s not learned: %s - not tried again for %d s", node.name, why, PT.LEARN_BLOCK)
        end
    end
    L.node, L.tries, L.opened, L.misses = nil, 0, nil, 0
    pcall(function() core.taxi.close() end)
    return false
end

--- The nearest catalog flight point within LEARN_NEAR yd this character is not known to have.
function PT.unlearned_near(player, here)
    local cat = catalog()
    if not cat or type(cat.nodes) ~= "table" then return nil end
    load_known(player)
    local gv = mod("gamever")
    local map = gv and type(gv.continent_of) == "function" and safe(function() return gv.continent_of(here) end) or nil
    if type(map) ~= "number" then return nil end
    local fkey = faction_key(player)
    local now = izi.now()
    local best, best_d = nil, nil
    for i = 1, #cat.nodes do
        local n = cat.nodes[i]
        if n.map == map and not K.known[n.id] and (L.block[n.id] or 0) <= now and node_for_faction(n, fkey) then
            local d = flat(here, n)
            if d <= PT.LEARN_NEAR and (best_d == nil or d < best_d) then best, best_d = n, d end
        end
    end
    return best, best_d
end

--- True while visiting a nearby flight master owns the tick.
function PT.learn_tick(player, kind)
    if not setting("learn_fp", true) then return false end
    if kind == "fly" or kind == "fpath" or kind == "hearth" or kind == "confirm" then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead() end) == true then return false end
    local here = pos_of(player)
    if not here then return false end
    local FM = C.FM
    local now = izi.now()
    if not L.node then
        -- someone else's window: not ours to use
        if safe(function() return core.quests.is_gossip_frame_shown() end) == true then return false end
        local n, d = PT.unlearned_near(player, here)
        if not n then return false end
        L.node, L.tries, L.opened, L.misses = n, 0, nil, 0
        trail("travel", "flight path %s is %.0f yd away and not known - learning it", n.name, d)
    end
    local node = L.node
    -- Polestar 0.1.73 / Party 0.2.51 (log 2026-12-11 13:57-14:08: "flight path Thelsamar is 63 yd away" read during the
    -- Teleport: Ironforge loading screen, then 10 minutes of walking 1,873 yd toward it and back to the Ironforge flight master
    -- for the guide's flight): a flight point that is no longer within LEARN_NEAR of the player (a teleport, a hearth, a
    -- position read mid-load) is not walked to - it is left for the next time the player passes it
    if flat(here, node) > PT.LEARN_NEAR then
        return learn_done(player, string.format("%s is %.0f yd away now - not walked to", node.name, flat(here, node)), false)
    end
    -- the map is open: the path is discovered; hold it a moment, then close
    -- (only a map opened AT the flight point - CURRENT is this node, or the client reports no node
    -- types and the player stands there: another flight master's map proves nothing here)
    local nn = safe(function() return core.taxi.num_nodes() end)
    if type(nn) == "number" and nn > 0 and flat(here, node) <= PT.LEARN_FM then
        K.map_read_at = -1e9
        PT.read_map(player)
        if K.typed and not (K.current and K.current[node.id]) then
            pcall(function() core.taxi.close() end)       -- someone else's map: closed, then talk here
            return true
        end
        L.opened = L.opened or now
        if now - L.opened >= PT.LEARN_HOLD then return learn_done(player, "flight map opened", true) end
        C.state.set_note("Travel", "Learning the flight path at " .. node.name)
        return true
    end
    if safe(function() return core.quests.is_gossip_frame_shown() end) == true then
        if now >= C.act_until() then
            C.set_act_until(now + C.ACT_GAP)
            if not (C.taxi_gossip and C.taxi_gossip()) then
                L.misses = L.misses + 1
                -- 0.1.33 (audit IN-02): three gossip frames without a flight option prove nothing (another NPC's gossip,
                -- an option the matcher missed). Not marked known: the node waits LEARN_BLOCK, and any later flight map
                -- that lists it (PT.read_map, CURRENT / REACHABLE) records it.
                if L.misses >= 3 then
                    pcall(function() core.quests.close_gossip() end)
                    return learn_done(player, "no flight option in the gossip after 3 tries - not confirmed", false)
                end
            end
        end
        C.state.set_note("Travel", "Learning the flight path at " .. node.name)
        return true
    end
    local unit = FM and FM.nearest(player, PT.LEARN_FM, node) or nil
    if not unit then
        if flat(here, node) > PT.LEARN_FM * 0.5 then
            C.walk_to({ x = node.x, y = node.y, z = node.z or here.z }, "flight master at " .. node.name)
            C.state.set_note("Travel", string.format("To the flight master at %s (%.0f yd) - new flight path",
                node.name, flat(here, node)))
            return true
        end
        return learn_done(player, "no flight master at the flight point", false)
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > (C.movement.NPC_REACH or C.TALK_REACH) then
        local p = safe(function() return unit:get_position() end)
        if not p then return learn_done(player, "the flight master has no position", false) end
        C.walk_to(p, "flight master at " .. node.name, C.TALK_REACH - 0.5, true)
        C.state.set_note("Travel", "To the flight master - new flight path " .. node.name)
        return true
    end
    C.movement.nav_stop()
    if now >= C.act_until() then
        if L.tries >= PT.LEARN_TRIES then return learn_done(player, "the flight master did not answer", false) end
        C.set_act_until(now + C.ACT_GAP)
        if FM.close_then_interact(unit, player, now) then L.tries = L.tries + 1 end
    end
    C.state.set_note("Travel", "Talking to the flight master - new flight path " .. node.name)
    return true
end

-- ----------------------------------------------------------------------------
-- walking to the flight master Polestar's route chose
-- ----------------------------------------------------------------------------
function PT.flightmaster_tick(player, kind)
    if kind == "fly" or kind == "fpath" or kind == "hearth" or kind == "confirm" then return false end
    if not setting("always_fly", true) then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    local leg, pos = PT.arrow_leg(player)
    if not leg or leg.kind ~= "flightmaster" or not pos then return false end
    local here = pos_of(player)
    if not here or flat(here, pos) <= PT.FM_ARRIVE then return false end
    C.walk_to(pos, "the guide's route: the flight master")
    C.state.set_note("Travel", string.format("Guide route: to the flight master (%.0f yd)", flat(here, pos)))
    return true
end

-- ----------------------------------------------------------------------------
-- mage teleports
-- ----------------------------------------------------------------------------
local T = { key = nil, tries = 0, cast_t = -1e9, from = nil, block = {}, landed = {} }
PT._T = T

function PT.teleport_id(spell_name)
    if type(spell_name) ~= "string" then return nil end
    local city = spell_name:match("^%s*Teleport:%s*(.-)%s*$") or spell_name
    return PT.TELEPORTS[city:lower()]
end

local function is_mage(player)
    local enums = mod("common/enums")
    local ids = enums and enums.class_id
    local cid = safe(function() return player:get_class() end)
    return type(ids) == "table" and ids.MAGE ~= nil and cid == ids.MAGE
end
PT.is_mage = is_mage

--- The teleport Polestar suggests now: spell name, why ("route" / "goal"); nil when none.
--- A guide "cast Teleport" goal counts only while the current goal is TP_FAR yd away or has no
--- point on this continent (the spell is for the trip, not for the goal itself).
function PT.suggested(player, goal, wps)
    local leg = PT.arrow_leg(player)
    if leg and leg.kind == "teleport" then return leg.spell_name or ("spell " .. tostring(leg.spell_id)), "route", leg.spell_id end
    local ps = mod("quest/polestar")
    local name = ps and type(ps.teleport_goal) == "function" and ps.teleport_goal() or nil
    -- 0.1.59: no route leg and no guide line - a goal on another continent takes a learned city teleport there
    if not name and PT._xdest then
        local city = PT.continent_teleport(player, PT._xdest)
        if city then return city, "goal on another continent" end
    end
    if not name then return nil end
    local here = pos_of(player)
    if not here then return nil end
    local nearest = nil
    for i = 1, #(wps or {}) do
        local p = wps[i].pos
        if p and type(p.x) == "number" then
            local d = flat(here, p)
            if nearest == nil or d < nearest then nearest = d end
        end
    end
    if nearest ~= nil and nearest <= PT.TP_FAR then return nil end
    -- Phase 2 (I20): the guide's teleport line is cast only when it saves max(60 s, 20 %) of the walk (travelcost)
    if nearest ~= nil then
        local city = nil
        for i = 1, #PT.CITIES do if PT.CITIES[i].name == name then city = PT.CITIES[i] end end
        local okc, tc = pcall(require, "travelcost")
        local gp = wps and wps[1] and wps[1].pos or nil
        if city and okc and type(tc) == "table" and gp and type(gp.x) == "number" then
            local gv = mod("gamever")
            local gc = gv and type(gv.continent_of) == "function" and safe(function() return gv.continent_of(here) end) or nil
            local d_land = (gc == nil or gc == city.c) and flat(city, gp) or math.huge
            local worth, why = tc.teleport_worth(nearest, d_land, player)
            if not worth then
                if T.worth_said ~= name .. tostring(why) then
                    T.worth_said = name .. tostring(why)
                    trail("travel", "%s not cast: %s", name, tostring(why))
                end
                return nil
            end
        end
    end
    return name, "goal"
end

--- Phase 2 (I10, Polestar Quests/Timed.lua): no teleport and no hearth while a timed quest runs (quest/timed).
function PT.timed_block(what)
    local tq = mod("quest/timed")
    if not tq or type(tq.blocks_travel) ~= "function" then return false end
    local ok, blocked, q = pcall(tq.blocks_travel)
    if not ok or not blocked then return false end
    if T.timed_said ~= q then
        T.timed_said = q
        trail("travel", "%s not used: timed quest %s runs (no hearth or teleport until it is handed in)", tostring(what), tostring(q))
    end
    return true
end

-- 0.1.59 (user 2026-12-09, "Mage not casting teleport"; log 16:48:55, 0.1.58): a Mage in Stonetalon with the goal in
-- Elwynn took the ship from Auberdine (TR.port_flight) - Teleport: Stormwind was never looked at, because the port flight
-- runs before the Polestar travel legs and Polestar's route named no teleport. Now a goal on another continent first
-- asks for a learned city teleport landing on that continent (nearest the goal, Rune of Teleportation in the bags,
-- cooldown up); the ship is the fallback. City points: world yards of each capital, continent 0 or 1.
PT.CITIES = {
    { name = "Teleport: Stormwind", c = 0, x = -8913, y = 554 },
    { name = "Teleport: Ironforge", c = 0, x = -4981, y = -881 },
    { name = "Teleport: Undercity", c = 0, x = 1586, y = 239 },
    { name = "Teleport: Darnassus", c = 1, x = 9947, y = 2482 },
    { name = "Teleport: Orgrimmar", c = 1, x = 1630, y = -4373 },
    { name = "Teleport: Thunder Bluff", c = 1, x = -1197, y = 29 },
}
PT._xdest = nil

--- The learned city teleport whose city lies on dest.map_id (another continent than the player's), nearest dest; nil.
function PT.continent_teleport(player, dest)
    if type(dest) ~= "table" or type(dest.map_id) ~= "number" or type(dest.x) ~= "number" then return nil end
    if not is_mage(player) then return nil end
    local here = pos_of(player)
    local gv = mod("gamever")
    local hc = here and gv and type(gv.continent_of) == "function" and safe(function() return gv.continent_of(here) end) or nil
    if type(hc) ~= "number" or hc == dest.map_id then return nil end
    local best, best_d
    for i = 1, #PT.CITIES do
        local c = PT.CITIES[i]
        if c.c == dest.map_id then
            local id = PT.TELEPORTS[c.name:match("^Teleport: (.+)$"):lower()]
            local sp = id and safe(function() return izi.spell(id) end)
            if sp and safe(function() return sp:is_learned() end) == true then
                local d = flat(c, dest)
                if not best_d or d < best_d then best, best_d = c.name, d end
            end
        end
    end
    return best
end

--- For the engine, before the port flight: true while a city teleport to the goal's continent owns the tick.
function PT.continent_tick(player, goal, kind, label, dest)
    if not player or (C.in_flight and C.in_flight(player)) then return false end
    PT._xdest = dest
    local ok, v = pcall(PT.teleport_tick, player, goal, kind, {}, label)
    PT._xdest = nil
    if not ok then
        local es = mod("errsite")
        if es and type(es.report) == "function" then pcall(es.report, "ps_travel.continent_tick", v) end
        return false
    end
    return v == true
end

--- 0.1.37: the spell id for a suggested cast. A Mage's Teleport: <city> keeps its fixed Forever id (and its Rune of
--- Teleportation); any other name is looked up in the character's spell book (spellbook.family, built from
--- core.spell_book.get_spells), so only a spell the character knows is ever cast. id, needs_rune; nil when unknown.
function PT.spell_for(player, name, spell_id)
    -- 0.1.40: Polestar's route names the spell (get_route leg.spell_id): cast that id; a mage city teleport keeps its rune
    if type(spell_id) == "number" and spell_id > 0 then
        for _, v in pairs(PT.TELEPORTS) do if v == spell_id then return spell_id, true end end
        return spell_id, false
    end
    if type(name) ~= "string" or name == "" then return nil end
    local city_id = PT.teleport_id(name)
    if city_id and name:match("^%s*Teleport:") and is_mage(player) then return city_id, true end
    local sb = mod("spellbook")
    local fam = sb and type(sb.family) == "function" and safe(function() return sb.family(name) end) or nil
    if type(fam) == "table" and type(fam.id) == "number" and fam.id > 0 then return fam.id, false end
    return nil
end

-- 0.1.89 / Party 0.2.71 (log 2026-12-12 09:04:54: started on the Auberdine -> Menethil ship, the bot cast Teleport: Stormwind
-- twice - both Interrupted - and at 09:07:53 logged "Teleport: Stormwind took (10258 yd)" for the ship's own crossing): no API
-- says the player stands on a transport (docs/API_REQUESTS.md). CARRIED: an AXIOM trip of ours past its walk (get_travel phase),
-- or the position moving PT.CARRY_SPEED yd/s or more on two reads in a row while neither the player (unit:is_moving) nor our
-- walk moves it - held PT.CARRY_HOLD s after the last such read. Carried, no teleport or Hearthstone is cast. A jump counts as a
-- cast's landing only within PT.TOOK_S s of the cast.
PT.CARRY_SPEED, PT.CARRY_HOLD, PT.CARRY_MAX = 3.0, 8.0, 60.0
PT.TOOK_S = 45
local CR = { p = nil, t = nil, n = 0, until_t = -1e9 }
PT._CR = CR
function PT.carried(player)
    local now = izi.now()
    local mv = C.movement
    if mv and type(mv.trip_riding) == "function" and safe(function() return mv.trip_riding() end) == true then return true end
    local here = player and pos_of(player) or nil
    if not here then return now < CR.until_t end
    if CR.p and CR.t and now - CR.t >= 0.5 then
        local dt = now - CR.t
        local self_moving = safe(function() return player:is_moving() end) == true
        local ours = mv and type(mv.is_moving) == "function" and safe(function() return mv.is_moving() end) == true
        local taxi = safe(function() return player:is_on_taxi() end) == true
        local speed = flat(here, CR.p) / dt
        -- 0.1.93 / Party 0.2.75 (Phase 4, I21): a movement speed of 0 (unit:get_movement_speed) while the position moves is
        -- being carried whatever our walk says; with no speed read, the old rule (neither the player nor our walk moves)
        local spd = safe(function() return player:get_movement_speed() end)
        spd = type(spd) == "number" and spd or nil      -- safe() may return no value: tonumber() of nothing throws
        local still = (spd == 0) or (spd == nil and not self_moving and not ours)
        if dt <= 3 and still and not taxi and speed >= PT.CARRY_SPEED and speed < PT.CARRY_MAX then
            CR.n = CR.n + 1
            if CR.n >= 2 then CR.until_t = now + PT.CARRY_HOLD end
        else
            CR.n = 0
        end
        CR.p, CR.t = here, now
    elseif not CR.p or not CR.t or now < CR.t then
        CR.p, CR.t = here, now
    end
    return now < CR.until_t
end

--- True while a suggested travel spell (a teleport or bind spell) owns the tick.
function PT.teleport_tick(player, goal, kind, wps, label)
    if not setting("mage_teleport", true) then return false end
    if kind == "hearth" or kind == "confirm" then return false end
    local now = izi.now()
    if T.from and now - (T.cast_t or now) > PT.TOOK_S then
        T.from, T.cast_seen, T.cast_end = nil, nil, nil        -- 0.1.89: a later jump is not this cast's landing
    end
    -- a cast of ours: did it take? (a long jump of position)
    if T.from then
        local here = pos_of(player)
        if here and flat(here, T.from) >= PT.TP_JUMP then
            trail("travel", "%s took (%.0f yd) - %s", tostring(T.key), flat(here, T.from), tostring(label))
            T.landed[T.key] = now
            T.key, T.tries, T.from = nil, 0, nil
            local ps = mod("quest/polestar")
            if ps and type(ps.forget_cache) == "function" then pcall(ps.forget_cache) end
            return false
        end
        if safe(function() return player:is_casting_spell() end) == true then
            T.cast_seen, T.cast_end = true, nil
            C.state.set_note("Travel", "Casting " .. tostring(T.key))
            return true
        end
        if now - T.cast_t < PT.TP_GAP then
            C.state.set_note("Travel", "Casting " .. tostring(T.key))
            return true
        end
        -- 0.1.66 (log 2026-12-09 21:26 / 21:32: "Teleport: Ironforge cast (try 2)" 9-10 s after try 1 - the 10 s cast had just
        -- ended and the loading screen was a second away; the second cast was "Interrupted" by it): a cast that was seen running
        -- gets PT.TP_LAND s after it ended for the jump to show before it counts as failed
        if T.cast_seen then
            T.cast_end = T.cast_end or now
            if now - T.cast_end < PT.TP_LAND then
                C.state.set_note("Travel", "Casting " .. tostring(T.key) .. " - landing")
                return true
            end
        end
        T.from, T.cast_seen, T.cast_end = nil, nil, nil  -- the cast did not take: try again below
    end
    local name, why, route_spell = PT.suggested(player, goal, wps)
    if not name then
        T.key, T.tries = nil, 0
        return false
    end
    local id, needs_rune = PT.spell_for(player, name, route_spell)
    if not id then
        if T.unknown ~= name then
            T.unknown = name
            trail("travel", "the guide suggests casting %s (%s) - not in this character's spell book, walking", name, why)
        end
        return false
    end
    if (T.block[name] or 0) > now then return false end
    if now - (T.landed[name] or -1e9) < PT.TP_SETTLE then return false end
    if PT.timed_block(name) then return false end                          -- Phase 2 (I10)
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead() end) == true then return false end
    if PT.carried(player) then
        if T.carried_said ~= name then
            T.carried_said = name
            trail("travel", "%s not cast: a ship / transport is carrying the player - riding on (%s)", name, tostring(label))
        end
        C.state.set_note("Travel", "On a transport - " .. name .. " waits")
        return false
    end
    T.carried_said = nil
    local spell = safe(function() return izi.spell(id) end)
    if not spell or safe(function() return spell:is_learned() end) ~= true then return false end
    local bags = mod("bags")
    if needs_rune and (not bags or type(bags.count) ~= "function" or bags.count(PT.RUNE) <= 0) then
        T.block[name] = now + PT.TP_BLOCK
        trail("travel", "%s suggested (%s) but no Rune of Teleportation (%d) in the bags - walking", name, why, PT.RUNE)
        return false
    end
    if safe(function() return spell:cooldown_up() end) == false then return false end
    if T.key ~= name then
        T.key, T.tries, T.refused_t = name, 0, nil
        trail("travel", "the guide suggests %s (%s) - casting it (%s)", name, why, tostring(label))
    end
    if T.tries >= PT.TP_TRIES then
        T.block[name] = now + PT.TP_BLOCK
        T.key, T.tries = nil, 0
        trail("travel", "%s did not take %d times - walking for %d s", name, PT.TP_TRIES, PT.TP_BLOCK)
        return false
    end
    if safe(function() return player:is_mounted() end) == true then
        local mount = mod("movement/mount")
        if mount then pcall(mount.dismount, player, "casting " .. name, PT.TP_GAP + 4) end
        C.state.set_note("Travel", "Dismounting to cast " .. name)
        return true
    end
    do  -- 0.1.87 / 0.2.69: a party leader gathers its party first (travelgate.lua)
        local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
        local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("teleport", name) or nil
        if held then
            C.state.set_note("Travel", "Waiting to cast " .. name .. " - " .. held)
            return true
        end
    end
    C.movement.nav_stop()
    -- 0.1.33 (audit INT-07): nav_stop may be deferred (awaiting path / fresh leg) and AXIOM resumes after a still frame;
    -- the 10 s cast waits until movement.is_moving() (AXIOM busy) is false too
    local walking = type(C.movement.is_moving) == "function" and safe(function() return C.movement.is_moving() end) ~= false
    if walking or safe(function() return player:is_moving() end) ~= false then
        C.state.set_note("Travel", "Stopping to cast " .. name)
        return true
    end
    -- 0.1.86 (log 2026-12-11 21:32:45: "Teleport: Stormwind did not take 3 times - walking for 600 s" ONE second after the
    -- first "Casting" - three refusals of cast_safe on three ticks in a row, no cast sent, then a 1167 yd walk): a refused cast
    -- waits PT.TP_GAP s before the next try, and the refusal is logged with its reason.
    if T.refused_t and now - T.refused_t < PT.TP_GAP and now >= T.refused_t then
        C.state.set_note("Travel", "Waiting to cast " .. name)
        return true
    end
    local sc = mod("spellcheck")
    local sent, meta = false, nil
    if sc and type(sc.cast_safe) == "function" then
        local okc, a, b = pcall(sc.cast_safe, spell, player, name)
        sent, meta = okc and a == true, okc and b or a
    end
    T.tries = T.tries + 1
    T.cast_t = now
    if sent then
        T.refused_t = nil
        T.from, T.cast_seen, T.cast_end = pos_of(player), nil, nil
        trail("travel", "%s cast (try %d)", name, T.tries)
    else
        T.refused_t = now
        local why_not = type(meta) == "table" and (meta.reason or meta.why) or meta
        trail("travel", "%s refused (try %d of %d): %s - trying again in %d s", name, T.tries, PT.TP_TRIES,
            tostring(why_not), PT.TP_GAP)
    end
    C.state.set_note("Travel", "Casting " .. name)
    return true
end

-- ----------------------------------------------------------------------------
-- 0.1.37: Polestar's "Hearth to <place>" leg - its route knows the bind (Travel.lua: leg.kind "hearth",
-- leg.item 6948), so the Hearthstone is used when the arrow says so. Same use path as the engine's hearth
-- goal and bindhearth.lua: bags.use_id(6948), or a Shaman's Astral Recall while the stone cools down.
-- ----------------------------------------------------------------------------
PT.HEARTH_ID = 6948
PT.HEARTH_CAST_S = 12           -- s: the 10 s cast and a moment to land
local H = { tries = 0, used_t = -1e9, block = 0, from = nil, landed = -1e9 }
PT._H = H

function PT.hearth_tick(player, kind, label)
    if not setting("mage_teleport", true) then return false end
    if kind == "hearth" or kind == "confirm" then return false end      -- the engine's own hearth goal
    local now = izi.now()
    if not H.from and PT.carried(player) then return false end           -- 0.1.89: never on a ship
    if H.from then
        local here = pos_of(player)
        -- Polestar 0.1.73 / Party 0.2.51 (log 2026-12-11 13:57:11: "Teleport: Ironforge took (6895 yd)" and "Hearthstone took
        -- (6895 yd)" for one jump - the stone's cast had been interrupted and a teleport cast after it): a jump after a
        -- teleport cast is the teleport's, not the stone's
        if here and flat(here, H.from) >= PT.TP_JUMP and T.cast_t > H.used_t then
            trail("travel", "Hearthstone not used: the %.0f yd jump was the teleport cast after it - %s", flat(here, H.from),
                tostring(label))
            H.from = nil
            return false
        end
        if here and flat(here, H.from) >= PT.TP_JUMP then
            trail("travel", "Hearthstone took (%.0f yd) - %s", flat(here, H.from), tostring(label))
            H.from, H.tries, H.landed = nil, 0, now
            local ps = mod("quest/polestar")
            if ps and type(ps.forget_cache) == "function" then pcall(ps.forget_cache) end
            return false
        end
        if safe(function() return player:is_casting_spell() end) == true or now - H.used_t < PT.HEARTH_CAST_S then
            C.state.set_note("Travel", "Hearthstone (the guide's route)")
            return true
        end
        H.from = nil                                   -- interrupted: tried again below
    end
    local leg = PT.arrow_leg(player)
    -- PP 0.3.5 / PQ 0.1.110 (review 2026-12-16): "Wait m:ss for your Hearthstone, then hearth to <place>" - Polestar's
    -- planner found the wait plus the hearth quicker than any other way (Nav/Travel.lua hearthWait), so the bot waits
    -- standing (out of combat) instead of walking off; a wait over PT.HEARTH_WAIT_MAX s is walked as before
    if leg and leg.kind == "hearth_wait" then return PT.hearth_wait_tick(player, leg, now) end
    if not leg or leg.kind ~= "hearth" then H.tries = 0 return false end
    local bh0 = mod("bindhearth")
    if bh0 and type(bh0.blocked) == "function" and bh0.blocked(now) then return false end   -- H4: one give-up for all paths
    if now < H.block or now - H.landed < PT.TP_SETTLE then return false end
    if PT.timed_block("Hearthstone") then return false end                 -- Phase 2 (I10)
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end
    local bags = mod("bags")
    if not bags or type(bags.count) ~= "function" or bags.count(PT.HEARTH_ID) <= 0 then return false end
    local cd = safe(function() return player:get_item_cooldown(PT.HEARTH_ID) end)
    cd = type(cd) == "number" and cd or 0
    local bh = mod("bindhearth")
    local recall = bh and type(bh.recall_spell) == "function" and bh.recall_spell(player, cd) or nil
    if cd > 0 and not recall then return false end
    if leg.land and bh and type(bh.route_land) == "function" then pcall(bh.route_land, player, leg.land, leg.dest) end
    if H.tries >= PT.TP_TRIES then
        H.tries, H.block = 0, now + PT.TP_BLOCK
        trail("travel", "the Hearthstone did not take %d times - walking for %d s", PT.TP_TRIES, PT.TP_BLOCK)
        if bh and type(bh.give_up) == "function" then pcall(bh.give_up, now, "Polestar's hearth leg did not take") end
        return false
    end
    if safe(function() return player:is_mounted() end) == true then
        local mount = mod("movement/mount")
        if mount then pcall(mount.dismount, player, "using the Hearthstone", PT.TP_GAP + 4) end
        C.state.set_note("Travel", "Dismounting to use the Hearthstone")
        return true
    end
    C.movement.nav_stop()
    local walking = type(C.movement.is_moving) == "function" and safe(function() return C.movement.is_moving() end) ~= false
    if walking or safe(function() return player:is_moving() end) ~= false then
        C.state.set_note("Travel", "Stopping to use the Hearthstone")
        return true
    end
    do  -- 0.1.87 / 0.2.69: a party leader gathers its party first (travelgate.lua)
        local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
        local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("hearth", "Hearthstone") or nil
        if held then
            C.state.set_note("Travel", "Waiting to use the Hearthstone" .. " - " .. held)
            return true
        end
    end
    if now - H.used_t >= PT.TP_GAP then
        H.used_t, H.tries = now, H.tries + 1
        local used
        if recall then used = bh.cast_recall(player, recall) else used = bags.use_id(leg.item_id or PT.HEARTH_ID) end
        if used then
            H.from = pos_of(player)
            trail("travel", "the guide's route: %s to %s (try %d)", recall and "Astral Recall" or "Hearthstone",
                tostring(leg.dest), H.tries)
        end
    end
    C.state.set_note("Travel", "Hearth to " .. tostring(leg.dest))
    return true
end

PT.HEARTH_WAIT_MAX = 300        -- s: a longer wait for the Hearthstone is walked (as the engine's hearth goal, IS.HEARTH_WAIT_MAX)
function PT.hearth_wait_tick(player, leg, now)
    H.tries = 0
    if PT.timed_block("Hearthstone") then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end
    if PT.carried(player) then return false end
    local bh = mod("bindhearth")
    if bh and type(bh.blocked) == "function" and bh.blocked(now) then return false end
    local bags = mod("bags")
    if not bags or type(bags.count) ~= "function" or bags.count(PT.HEARTH_ID) <= 0 then return false end
    local cd = safe(function() return player:get_item_cooldown(PT.HEARTH_ID) end)
    if type(cd) ~= "number" or cd <= 0 or cd > PT.HEARTH_WAIT_MAX then return false end   -- ready: the next plan says "Hearth to"
    C.movement.nav_stop()
    C.state.set_note("Travel", string.format("Waiting %.0f s for the Hearthstone, then hearth to %s", math.max(cd, 0),
        tostring(leg.dest)))
    return true
end

-- ----------------------------------------------------------------------------
-- 0.1.37: Polestar's "Ask <npc> to teleport you to <place>" leg - walk to that NPC (by name, near the arrow),
-- talk (FM.close_then_interact) and pick the gossip option that names the place (gossip.select by wording).
-- ----------------------------------------------------------------------------
PT.NPC_NEAR = 40                -- yd around the arrow to find the NPC by name
local N = { key = nil, tries = 0, picks = 0, block = {}, from = nil, sent_t = -1e9 }
PT._N = N

local function named_unit(player, name, near)
    local tg = mod("targeting")
    local list = tg and type(tg.visible_objects) == "function" and tg.visible_objects() or {}
    local best, best_d
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true and safe(function() return u:get_name() end) == name then
            local p = safe(function() return u:get_position() end)
            local d = p and near and flat(p, near) or nil
            if p and (not near or d <= PT.NPC_NEAR) and (not best_d or (d or 0) < best_d) then best, best_d = u, d or 0 end
        end
    end
    return best
end

function PT.npc_teleport_tick(player, kind, label)
    if not setting("mage_teleport", true) then return false end
    if kind == "hearth" or kind == "confirm" then return false end
    local now = izi.now()
    if N.from then
        local here = pos_of(player)
        if here and flat(here, N.from) >= PT.TP_JUMP then
            trail("travel", "%s teleported us (%.0f yd)", tostring(N.key), flat(here, N.from))
            N.from, N.key, N.tries, N.picks = nil, nil, 0, 0
            local ps = mod("quest/polestar")
            if ps and type(ps.forget_cache) == "function" then pcall(ps.forget_cache) end
            return false
        end
        if now - N.sent_t < PT.TP_GAP then return true end
        N.from = nil
    end
    local leg, pos = PT.arrow_leg(player)
    if not leg or leg.kind ~= "npc_teleport" then N.key = nil return false end
    local key = leg.npc .. ">" .. leg.dest
    if (N.block[key] or 0) > now then return false end
    if N.key ~= key then N.key, N.tries, N.picks = key, 0, 0 end
    if safe(function() return player:is_in_combat() end) == true then return false end
    local gs = mod("gossip")
    if gs and type(gs.is_open) == "function" and gs.is_open() then
        if now >= C.act_until() then
            C.set_act_until(now + C.ACT_GAP)
            local words = { leg.dest:lower() }
            local sent = gs.select({ words = words })
            N.picks = N.picks + 1
            if sent then
                N.from, N.sent_t = pos_of(player), now
                trail("travel", "asked %s to teleport us to %s", leg.npc, leg.dest)
            elseif N.picks >= PT.TP_TRIES then
                N.block[key] = now + PT.TP_BLOCK
                pcall(function() core.quests.close_gossip() end)
                trail("travel", "%s offers no option naming %s - walking for %d s", leg.npc, leg.dest, PT.TP_BLOCK)
                return false
            end
        end
        C.state.set_note("Travel", "Asking " .. leg.npc .. " for " .. leg.dest)
        return true
    end
    local unit = named_unit(player, leg.npc, pos)
    if not unit then
        local here = pos_of(player)
        if pos and here and flat(here, pos) > PT.NPC_NEAR * 0.5 then return false end   -- the arrow's walk leads there
        N.block[key] = now + PT.TP_BLOCK
        trail("travel", "%s is not here - walking for %d s", leg.npc, PT.TP_BLOCK)
        return false
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > (C.movement.NPC_REACH or C.TALK_REACH) then
        local p = safe(function() return unit:get_position() end)
        if not p then return false end
        C.walk_to(p, leg.npc, C.TALK_REACH - 0.5, true)
        C.state.set_note("Travel", "To " .. leg.npc .. " (teleport to " .. leg.dest .. ")")
        return true
    end
    C.movement.nav_stop()
    if now >= C.act_until() then
        if N.tries >= PT.TP_TRIES then
            N.block[key] = now + PT.TP_BLOCK
            trail("travel", "%s did not answer - walking for %d s", leg.npc, PT.TP_BLOCK)
            return false
        end
        C.set_act_until(now + C.ACT_GAP)
        if C.FM and C.FM.close_then_interact(unit, player, now) then N.tries = N.tries + 1 end
    end
    C.state.set_note("Travel", "Talking to " .. leg.npc .. " (teleport to " .. leg.dest .. ")")
    return true
end

-- ----------------------------------------------------------------------------
-- the one entry point (TR.ps_travel), before the engine's other travel choices
-- ----------------------------------------------------------------------------
function PT.tick(player, goal, kind, wps, label)
    if not player then return false end
    PT.read_map(player)                               -- any open flight map teaches what is known
    if C.in_flight and C.in_flight(player) then return false end
    PT.carried(player)                                -- 0.1.89: one position read every tick
    if PT.teleport_tick(player, goal, kind, wps, label) then return true end
    if PT.hearth_tick(player, kind, label) then return true end
    if PT.npc_teleport_tick(player, kind, label) then return true end
    if PT.flightmaster_tick(player, kind) then return true end
    -- a flight leg of Polestar's own route learns its flight master there (TR.route_flight)
    local leg = PT.arrow_leg(player)
    if leg and leg.kind == "fly" and not L.node then return false end
    if PT.learn_tick(player, kind) then return true end
    return false
end

function PT._reset()
    RQ.t, RQ.leg, RQ.pos, RQ.have, RQ.finish = -1e9, nil, nil, false, nil
    K.loaded, K.guid, K.known, K.settled, K.dirty, K.map_read_at = false, nil, {}, {}, false, -1e9
    L.node, L.tries, L.block, L.opened, L.misses = nil, 0, {}, nil, 0
    T.key, T.tries, T.cast_t, T.from, T.block, T.landed, T.unknown = nil, 0, -1e9, nil, {}, {}, nil
    H.tries, H.used_t, H.block, H.from, H.landed = 0, -1e9, 0, nil, -1e9
    N.key, N.tries, N.picks, N.block, N.from, N.sent_t = nil, 0, 0, {}, nil, -1e9
end

return PT
