-- ============================================================================
-- Master Farmer - Polestar Party
-- ride: a follower takes the SAME ship / zeppelin / tram / lift trip or the same flight as its leader (required as "party/ride")
-- ============================================================================
-- 0.2.85 (user 2026-12-14: "Edit the follower logic to correctly take Trams, boats and flight paths to get to the leaders
-- location as quickly as possible. Follower doesnt correctly get on a boat.")
-- Log 2026-12-12 09:14-09:21 (both clients): the leader's quest engine sent AXIOM's travel_to to Auberdine ("Travelling with Axiom
-- Navigation"); AXIOM walked it to the Stormwind Harbor dock, waited for the ship and boarded it. The follower stood 8 yd away in
-- the ordinary follow (a move_to toward the leader) and, when the leader stepped onto the deck, its move_to ended "nearest
-- reachable floor reached, 8.4 yd from the destination": a deck is off the walking map, and a move_to never boards a ship, the
-- tram or a lift (AXIOM docs: only travel_to does). Left alone the follower would have stayed on the dock; past 200 yd the
-- catch-up walked toward a leader at sea. The run was stopped by hand.
--
-- THE LEADER says what it is riding: every party tick pchat asks RD.leader_trip() and whispers it to the followers ([MF] T line,
-- party/pchat): on a change at once, then again every RESEND s while it lasts.
--   T|trip|<map>|<x>|<y>|<z>   an AXIOM trip of ours runs (movement/axiom S.trip_asked(): the place travel_to was asked for,
--                              world yards, map_id = the world map) to ANOTHER map, or one whose get_travel() phase is not "walk"
--                              (to a dock, waiting, boarding, riding a ship / zeppelin / the Deeprun Tram / a lift). A long walk
--                              on this map sent as a trip (nav_holds TRIP_FAR) is not said: a follower on it would walk on alone
--                              while the leader stops to fight - the ordinary follow keeps it beside the leader.
--   T|taxi|<map>|<x>|<y>|<z>   a flight path of ours (quest/travel TR.flight_dest(): the landing node's name, placed by
--                              data/taxi_nodes.find; map = the node's continent)
--   T|-                        neither
-- THE FOLLOWER (party.lua act_follower, after the fight and before the catch-up / follow; RD:tick):
--   trip   AXIOM's travel_to to the SAME place (movement.travel_to): AXIOM walks to the same dock / tram station / lift, waits,
--          boards the same transport the leader waits for and gets off where the leader does. A trip already running to that
--          place is kept; another trip of ours is stopped first - never while it rides (waits at a dock, boards, rides, leaves).
--          Within ARRIVE yd of the place, on its map, there is nothing to do.
--   taxi   the flight to the leader's landing (quest/travel far_travel: the known flight points, the same choice the guide's far
--          goals make; it walks to the flight master, opens the map and takes the node). The leader's travel gate holds its flight
--          until the party is within 50 yd, so the follower is at the same flight master. No flight is quicker / known -> the
--          catch-up decides (it waits for the leader's landing and then picks the quickest way, as before).
--   gone   the leader's line says "-" or is older than FRESH s: a trip of this module that is riding goes on to the end (never
--          stopped on a deck); one still on foot is stopped and the ordinary follow / catch-up goes on.
-- The follower never acts on a line from anyone but its leader (pchat reads [MF] whispers from party members only; party.lua
-- passes the leader's roster entry).
--   RD.new(deps) / RD.bind()     the runner and its real outside calls (tests pass mocks)
--   RD:tick(player, lead, now)   -> true while it owns the follower's update
--   RD:release()                 stop a trip of this module that is not riding; forget it
--   RD:status()                  -> { kind, place, why }
--   RD.leader_trip()             -> { kind = "trip"|"taxi", map, x, y, z } | nil   (the leader's own trip, for pchat)
--   RD.line(t)                   -> the T line for pchat (MFParty format, "|" separated)
--   RD.parse(body)               -> { kind, map, x, y, z } | { none = true } | nil   (a T line body after "T|" / "T~")
-- ============================================================================

local RD = {}
RD.__index = RD

RD.FRESH = 45             -- s a leader's T line counts (the leader resends an active one every RESEND s)
RD.RESEND = 15            -- s between two copies of the same active T line
RD.ARRIVE = 25            -- yd from the trip's place (same map) inside which a follower has nothing to ride
RD.TAXI_NEAR = 150        -- yd from the leader's landing inside which no flight is taken
RD.SEND_GAP = 3           -- s between two travel_to asks for the same place
RD.SEND_TRIES = 5         -- refused asks before the place is left for BLOCK_S s (the catch-up / follow goes on)
RD.BLOCK_S = 60
RD.FLY_BLOCK = 60         -- s a landing that far_travel would not fly to is left alone
-- AXIOM get_travel() phases that wait for, board or ride a transport (party/catchup K.TRIP_RIDES, tram_* / lift_*): never stopped
RD.RIDES = { wait = true, board = true, stand = true, to_exit = true, at_exit = true, step_off = true }

local function finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function riding(phase)
    if type(phase) ~= "string" then return false end
    if RD.RIDES[phase] then return true end
    return phase:find("^tram_") ~= nil or phase:find("^lift_") ~= nil
end
RD._riding = riding

local function dist3(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, (tonumber(a.z) or 0) - (tonumber(b.z) or 0)
    if not finite(tonumber(a.z)) or not finite(tonumber(b.z)) or a.z == 0 or b.z == 0 then dz = 0 end
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function same_place(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or not finite(a.x) or not finite(b.x) then return false end
    if a.map_id ~= nil and b.map_id ~= nil and a.map_id ~= b.map_id then return false end
    local dx, dy = a.x - b.x, a.y - b.y
    return dx * dx + dy * dy <= 9 * 9
end
RD._same_place = same_place

-- ---- the line ---------------------------------------------------------------------------------------------------------------
function RD.line(t)
    if type(t) ~= "table" or (t.kind ~= "trip" and t.kind ~= "taxi") or not finite(t.x) or not finite(t.y)
        or type(t.map) ~= "number" or t.map < 0 then
        return "T|-"
    end
    return string.format("T|%s|%d|%.0f|%.0f|%.0f", t.kind, math.floor(t.map), t.x, t.y, finite(t.z) and t.z or 0)
end

function RD.parse(body)
    if type(body) ~= "string" then return nil end
    body = body:gsub("~", "|")
    if body == "-" then return { none = true } end
    local kind, map, x, y, z = body:match("^(%a+)|(%d+)|(%-?%d+%.?%d*)|(%-?%d+%.?%d*)|(%-?%d+%.?%d*)$")
    if (kind ~= "trip" and kind ~= "taxi") or #map > 6 then return nil end
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    if not finite(x) or not finite(y) or not finite(z) or math.abs(x) > 1e5 or math.abs(y) > 1e5 then return nil end
    return { kind = kind, map = tonumber(map), x = x, y = y, z = z }
end

-- ---- the leader's own trip ----------------------------------------------------------------------------------------------------
local function mod(name)
    local loaded = package.loaded[name]
    if loaded ~= nil then return loaded end
    local ok, m = pcall(require, name)
    if ok then return m end
    return nil
end

local function safe(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

--- The landing node of a flight name (data/taxi_nodes.find), the one on `cont` first.
local function node_of(name, cont)
    local cat = mod("data/taxi_nodes")
    if type(cat) ~= "table" or type(cat.find) ~= "function" then return nil end
    local list = safe(cat.find, name)
    if type(list) ~= "table" then return nil end
    for _, n in ipairs(list) do
        if type(n) == "table" and n.map == cont then return n end
    end
    return list[1]
end

function RD.leader_trip()
    local S = package.loaded["movement/axiom"]
    local asked = S and safe(S.trip_asked) or nil
    if type(asked) == "table" and finite(asked.x) and finite(asked.y) and type(asked.map_id) == "number" then
        local map = (type(core) == "table" and type(core.get_map_id) == "function") and safe(core.get_map_id) or nil
        local mv = package.loaded["movement"]
        local phase = mv and safe(mv.travel_phase) or nil
        if map ~= asked.map_id or (type(phase) == "string" and phase ~= "walk") then
            return { kind = "trip", map = asked.map_id, x = asked.x, y = asked.y, z = tonumber(asked.z) or 0 }
        end
        return nil
    end
    local tr = package.loaded["quest/travel"]
    local dest = tr and safe(tr.flight_dest) or nil
    if type(dest) == "string" and dest ~= "" then
        local cont = nil
        if type(core) == "table" and type(core.get_instance_id) == "function" then cont = safe(core.get_instance_id) end
        local n = node_of(dest, cont)
        if type(n) == "table" and finite(n.x) and finite(n.y) and type(n.map) == "number" then
            return { kind = "taxi", map = n.map, x = n.x, y = n.y, z = tonumber(n.z) or 0 }
        end
    end
    return nil
end

-- ---- the follower's runner ----------------------------------------------------------------------------------------------------
function RD.new(deps)
    local self = setmetatable({}, RD)
    self.deps = type(deps) == "table" and deps or RD.bind()
    self:reset()
    return self
end

function RD:reset()
    self.sent = nil          -- the place our travel_to went to { x, y, z, map_id }
    self.sent_t = nil
    self.fails = 0
    self.blocked = {}        -- place key -> until
    self.kind = nil
    self.said = nil
end

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b = pcall(fn, ...)
    if ok then return a, b end
    return nil
end

function RD:note(text) call(self.deps.note, text) end

function RD:trail(fmt, ...)
    local ok, text = pcall(string.format, fmt, ...)
    if ok and text ~= self.said then
        self.said = text
        call(self.deps.trail, text)
    end
end

local function key_of(t)
    return string.format("%s:%s:%.0f:%.0f", tostring(t.kind), tostring(t.map), t.x / 10, t.y / 10)
end

function RD:status()
    return { kind = self.kind, place = self.sent, why = self.said }
end

--- Stop a trip of this module that is not riding (a ride goes on to its end) and forget it.
function RD:release()
    local D = self.deps
    if self.sent and call(D.travel_active) == true and not riding(call(D.trip_phase))
        and same_place(call(D.trip_asked), self.sent) then
        call(D.stop)
    end
    self:reset()
end

--- 0.2.85: main.lua ends its update before party.tick while our trip runs - party.trip_pump asks this there: the leader's
--- line gone, a trip of ours on foot is stopped (a ride goes on).
function RD:watch(lead, now)
    if not self.sent then return false end
    local t = call(self.deps.leader_line, lead, now)
    if type(t) == "table" and not t.none then return false end
    return self:idle()
end

--- No line from the leader (or "-"): a ride of ours goes on; a trip on foot is stopped.
function RD:idle()
    local D = self.deps
    if self.sent and call(D.travel_active) == true and same_place(call(D.trip_asked), self.sent) then
        local phase = call(D.trip_phase)
        if riding(phase) then
            self:note("Party: riding with the leader (" .. tostring(phase) .. ")")
            return true
        end
        self:trail("ride: the leader's trip is over - our trip on foot is stopped, following again")
        call(D.stop)
    end
    if self.kind == "taxi" and call(D.in_flight) == true then
        self:note("Party: on the leader's flight")
        return true
    end
    self.sent, self.sent_t, self.kind = nil, nil, nil
    return false
end

function RD:trip(t, here, now)
    local D = self.deps
    local place = { x = t.x, y = t.y, z = t.z ~= 0 and t.z or nil, map_id = t.map }
    local key = key_of(t)
    if call(D.my_map) == t.map and here and dist3(here, { x = t.x, y = t.y, z = t.z }) <= RD.ARRIVE then
        return self:idle()
    end
    if (self.blocked[key] or -1e9) > now then return self:idle() end
    if call(D.travel_supported) ~= true then
        self:trail("ride: the leader rides a trip but AXIOM travel_to is not available here - following on foot")
        return false
    end
    self.kind = "trip"
    if call(D.travel_active) == true then
        local asked = call(D.trip_asked)
        local phase = call(D.trip_phase)
        if same_place(asked, place) then
            self.sent = self.sent or place
            self:note("Party: riding with the leader (" .. tostring(phase or "trip") .. ")")
            return true
        end
        if riding(phase) then
            self:note("Party: riding (" .. tostring(phase) .. ") - the leader's trip next")
            return true
        end
        self:trail("ride: another trip runs - stopped for the leader's trip to (%.0f, %.0f) map %d", t.x, t.y, t.map)
        call(D.stop)
        return true
    end
    if self.sent_t and now >= self.sent_t and now - self.sent_t < RD.SEND_GAP then
        self:note("Party: starting the leader's trip")
        return true
    end
    self.sent_t = now
    if call(D.travel_to, { x = place.x, y = place.y, z = place.z or 0, map_id = place.map_id }) == true then
        self.sent, self.fails = place, 0
        self:trail("ride: the leader rides a trip to (%.0f, %.0f) map %d - the same trip sent (AXIOM boards the same ship / tram / lift)",
            t.x, t.y, t.map)
        self:note("Party: taking the leader's trip")
        return true
    end
    self.fails = self.fails + 1
    if self.fails >= RD.SEND_TRIES then
        self.blocked[key], self.fails = now + RD.BLOCK_S, 0
        self:trail("ride: AXIOM refused the leader's trip to (%.0f, %.0f) map %d %d times - following without it for %d s",
            t.x, t.y, t.map, RD.SEND_TRIES, RD.BLOCK_S)
        return false
    end
    self:note("Party: starting the leader's trip")
    return true
end

function RD:taxi(player, t, here, now)
    local D = self.deps
    if call(D.in_flight, player) == true then
        self.kind = "taxi"
        self:note("Party: on the leader's flight")
        return true
    end
    local key = key_of(t)
    if here and dist3(here, { x = t.x, y = t.y }) <= RD.TAXI_NEAR then return self:idle() end
    if (self.blocked[key] or -1e9) > now then return self:idle() end
    if call(D.fly, player, { x = t.x, y = t.y, z = t.z }) == true then
        self.kind = "taxi"
        self:trail("ride: the leader flies to (%.0f, %.0f) - taking the flight there", t.x, t.y)
        self:note("Party: taking the leader's flight")
        return true
    end
    self.blocked[key] = now + RD.FLY_BLOCK
    self:trail("ride: no known flight to the leader's landing (%.0f, %.0f) - the catch-up waits for the landing", t.x, t.y)
    return self:idle()
end

function RD:tick(player, lead, now)
    local D = self.deps
    if not finite(now) then now = 0 end
    if call(D.is_dead, player) == true then self:reset() return false end
    local t = call(D.leader_line, lead, now)
    if type(t) ~= "table" or t.none then return self:idle() end
    if call(D.in_combat, player) == true then return false end
    local here = call(D.my_pos, player)
    if t.kind == "taxi" then return self:taxi(player, t, here, now) end
    return self:trip(t, here, now)
end

-- ---- the real outside calls ---------------------------------------------------------------------------------------------------
local function ucall(unit, method, ...)
    if unit == nil then return nil end
    local ok, fn = pcall(function() return unit[method] end)
    if not ok or type(fn) ~= "function" then return nil end
    local ok2, v = pcall(fn, unit, ...)
    if ok2 then return v end
    return nil
end

function RD.bind()
    local D = {}
    D.leader_line = function(lead, now)
        if type(lead) ~= "table" or type(lead.key) ~= "string" then return nil end
        local wire = mod("party/wire")
        local o = wire and type(wire.get) == "function" and wire.get(lead.key) or nil
        local t = type(o) == "table" and o.trip or nil
        if type(t) ~= "table" or not finite(t.at) or now < t.at or now - t.at > RD.FRESH then return nil end
        return t
    end
    D.my_pos = function(player)
        local p = ucall(player, "get_position")
        if p == nil then return nil end
        local ok, x, y, z = pcall(function() return p.x, p.y, p.z end)
        if not ok or not finite(x) or not finite(y) then return nil end
        return { x = x, y = y, z = finite(z) and z or 0 }
    end
    D.my_map = function()
        if type(core) == "table" and type(core.get_map_id) == "function" then return safe(core.get_map_id) end
        return nil
    end
    D.is_dead = function(player) return ucall(player, "is_dead_or_ghost") end
    D.in_combat = function(player) return ucall(player, "is_in_combat") end
    D.in_flight = function(player)
        local tr = mod("quest/travel")
        if player == nil then
            local om = type(core) == "table" and core.object_manager or nil
            player = om and safe(om.get_local_player) or nil
        end
        return tr ~= nil and type(tr.in_flight) == "function" and player ~= nil and tr.in_flight(player) == true
    end
    D.fly = function(player, place)
        local tr = mod("quest/travel")
        if not tr or type(tr.far_travel) ~= "function" then return false end
        local goal = { index = "party_ride", title = "the leader's landing" }
        return tr.far_travel(player, goal, "goto", { { pos = { x = place.x, y = place.y, z = place.z or 0 } } },
            "the leader's landing") == true
    end
    D.travel_supported = function()
        local mv = mod("movement")
        return mv ~= nil and type(mv.travel_supported) == "function" and mv.travel_supported() == true
    end
    D.travel_to = function(place)
        local mv = mod("movement")
        return mv ~= nil and type(mv.travel_to) == "function" and mv.travel_to(place) == true
    end
    D.travel_active = function()
        local mv = mod("movement")
        return mv ~= nil and type(mv.travel_active) == "function" and mv.travel_active() == true
    end
    D.trip_phase = function()
        local mv = mod("movement")
        if mv and type(mv.travel_phase) == "function" then return mv.travel_phase() end
        return nil
    end
    D.trip_asked = function()
        local S = mod("movement/axiom")
        return S and type(S.trip_asked) == "function" and S.trip_asked() or nil
    end
    D.stop = function()
        local mv = mod("movement")
        if mv and type(mv.nav_stop) == "function" then mv.nav_stop() end
    end
    D.note = function(text)
        local st = mod("state")
        if st and type(st.set_note) == "function" then st.set_note("Party", text) end
    end
    D.trail = function(text)
        local el = mod("errorlog")
        if el and type(el.trail) == "function" then el.trail("party", "%s", text) end
    end
    return D
end

return RD
