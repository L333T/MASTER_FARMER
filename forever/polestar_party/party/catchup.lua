-- ============================================================================
-- Master Farmer - Polestar Party
-- catchup: a follower far from its leader gets to the leader the quickest way (required as "party/catchup")
-- ============================================================================
-- 0.2.49 (user 2026-12-11): "When a player is following a leader if the distance is >= 200 yards then get the Leader x, y, z
-- position create logic that will use the quickest method for the Follower to navigate to the Leaders position. When follower
-- is navigating to Leader position update the Leaders position no more than every 500 ms. Create logic to use hearthstone,
-- known flight paths, if player class is mage known teleports methods will be fastest then begin navigation using these if
-- needed."
--
-- party/plan returns the follower action "catchup" (C.CATCHUP_FAR yd or more from the leader, or the leader on another map at
-- no known distance). party.lua then calls K:tick every update until the plan leaves "catchup" (K:release).
--
--   K.new(deps)                 -> a catch-up runner. deps are the outside calls (K.bind() gives the real ones; tests pass mocks)
--   K.choose(o)                 -> { method = "walk"|"travel"|"teleport"|"hearth", eta = s|nil, hop = Hop|nil }   PURE
--       o = { straight = yd, walk_yd = yd|nil, walk_how = "reached"|"cut"|"none"|nil, speed = yd/s|nil,
--             same = true|false|nil (the leader on my continent), leader = { x, y, c }, hops = Hop[] }
--       Hop = { kind = "teleport"|"hearth", name, id|nil, x, y, c, recall|nil }: where it lands and on which continent.
--       walk     the leader is on my continent (or unknown): walking yards from AXIOM's find_distance (walk_yd; "cut" is
--                distance + left, an estimate), else the straight line * DETOUR; "none" = no way on foot
--       travel   the leader is on another continent: AXIOM's travel_to (ships, zeppelins, tram, lifts) to the leader's place
--       hop      a Hearthstone (or Astral Recall) / a Mage city teleport landing on the leader's continent: CAST_S + LOAD_S +
--                the straight line from the landing * DETOUR. It wins when it is MIN_GAIN_S faster than walking, or when
--                there is no walk (another continent / no way on foot)
--       The flight paths are measured by quest/travel's far_travel (AXIOM find_distance against every known landing - the same
--       choice the guide's own far goals use): K:tick asks it first for a walk of FLY_FROM yd or more, and it takes the flight
--       only when the flight is shorter; otherwise it answers false and the walk goes on.
--   K:tick(player, leader, now) -> true while the catch-up owns the update (false: in combat / dead / the leader cannot be
--                                  located: the caller's cascade runs)
--   K:release()                 -> the plan left "catchup": stop the trip / walk this module started (never a ship ride)
--   K:status()                  -> { method, eta, target, why } for the status panel
--
-- THE LEADER'S POSITION is read at most every SAMPLE (0.5) s. A walk already sent is re-aimed only when the leader has moved
-- REAIM yd from the place sent (AXIOM's travel_to keeps a trip whose place is "within 3 yd" and refuses another place while a
-- trip runs, so a re-aim stops the trip first - never while it rides a ship, a zeppelin, the tram or a lift).
-- MOVEMENT is the product's AXIOM adapter only: movement.travel_to (AXIOM travel_to, 1.35+, Forever) where supported, else
-- movement.approach_to(place, false, "party") (move_to). The casts go through spellcheck.cast_safe / bags.use_id (the product's
-- one cast path and item path), standing still and out of combat.
-- ============================================================================

local C = require("party/constants")

local K = {}
K.__index = K

K.SAMPLE = 0.5            -- s: the leader's position is read at most this often
K.CAST_S = 10             -- s: a Hearthstone / Astral Recall / city teleport cast
K.LOAD_S = 8              -- s: the loading screen after it
K.DETOUR = 1.3            -- straight-line yards -> walking yards, until AXIOM's find_distance answers
K.MIN_GAIN_S = 30         -- s a hop must save over a known walk
K.RUN = 7                 -- yd/s when the player's speed cannot be read (the run speed)
K.MEASURE_GAP = 15        -- s between two find_distance asks
K.MEASURE_MOVE = 100      -- yd the leader must have moved from the last measured place before a new ask
K.REAIM = 30              -- yd the leader moves before a walk already sent is re-aimed
K.FLY_FROM = 500          -- yd of walking from which the known flight paths are asked (quest/travel far_travel)
K.FLY_BLOCK = 60          -- s far_travel is not asked again after it said "walk"
K.HOP_TRIES = 3           -- casts of one hop before it is blocked
K.HOP_GAP = 12            -- s between two casts of a hop
K.HOP_JUMP = 300          -- yd: a position jump this long after a cast = it took
K.HOP_LAND = 6            -- s after a cast was seen running for the jump to show
K.HOP_BLOCK = 600         -- s a hop that did not take 3 times is left alone
-- 0.2.69 (log 2026-12-11 21:57-22:05: the leader teleported to Ironforge and flew on to Refuge Pointe; the follower hearthed to a
-- bind the save file placed in Ironforge but the Hearthstone was bound in Thelsamar, then WALKED 8 minutes after a leader in the
-- air, and the bind was overwritten with a road):
--   a leader moving TAXI_MIN..TAXI_MAX yd/s between two samples is on a flight path: the follower stops and waits for the
--   landing (TAXI_HOLD s after the last fast sample), then picks the quickest way to where it landed;
--   a Hearthstone to a bind not confirmed by a landing this session costs UNSURE_S s more (a Mage city teleport near the leader
--   wins a close call), and a Hearthstone landing of the catch-up teaches bindhearth the bind.
K.TAXI_MIN = 20           -- yd/s: faster than any mount
K.TAXI_MAX = 80           -- yd/s: more is a teleport / loading-screen jump, not a flight
K.TAXI_HOLD = 4           -- s after the last fast sample the leader still counts as flying
-- 0.2.94 (audit docs/POLESTAR_PARTY_TWO_CLIENT_AUDIT_2026-12-15.md E2, log 2026-12-15 00:29: the leader flew Nijel's Point ->
-- Auberdine for 4 min 45 s; 24 s in, one slow / stale sample of its position ended the wait and the follower walked 6032 yd
-- after a leader in the air): once a flight was seen, the leader is "landed" only after its samples stayed below TAXI_MIN for
-- LAND_S s, or its [MF] T line says "-" (pchat / party/ride: the leader's own flight, resent every 15 s). A fresh T line
-- "taxi" from the leader always counts as flying. FLY_MAX caps the wait.
K.LAND_S = 8
-- PP 0.3.2 (log 2026-12-15 10:24:18-10:24:45: the leader flew Sentinel Hill -> Menethil Harbor out of object range; its map
-- position refreshes in jumps, so two samples 0.5 s apart were either the SAME point (0 yd/s - counted as "slow") or a jump of
-- 100+ yd (over TAXI_MAX - ignored); 8 s of unchanged samples read as "landed (slow for 8 s)" and the follower walked after a
-- leader in the air, "walk restart storm" toward each new map point): during a flight an UNCHANGED sample (under STILL_YD) is
-- no news - it only lands the leader after STILL_LAND s - and a jump of up to FLY_JUMP yd is the flight catching up.
-- PP 0.3.3 (follower log 2026-12-15 10:41:18-10:41:35, 10:42:42 and 10:55:01: "walk stop requested: Axiom transport handoff"
-- twice a second and a "walk restart storm" every 5 s, 548-5113 yd from the leader on the same continent): every tick tried
-- AXIOM's travel_to first; travel_to stops a running walk of ours for the hand-over and is refused while that stop is under
-- way, so the catch-up sent a new walk, which the next tick's travel_to stopped again. Now a leader on my continent nearer than
-- TRIP_FAR yd is walked to (no trip tried, as the guide's own far trips, movement N.TRIP_FAR), and a trip refused while our
-- walk is still stopping waits up to HANDOFF_S s for the stop instead of starting another walk.
K.TRIP_FAR = 1500
K.HANDOFF_S = 3
K.TRIP_BLOCK = 30          -- s no trip is tried after a hand-over that never came (the walk goes on undisturbed)
K.STILL_YD = 0.5
K.STILL_LAND = 30
K.FLY_JUMP = 250
K.FLY_MAX = 900
K.UNSURE_S = 30           -- s added to a Hearthstone whose bind no landing confirmed
-- PP 0.3.5 (review 2026-12-16):
--   ASK_TIMEOUT  N1: the adapter drops a find_distance reply after any stop / map change (movement/axiom S.invalidate), and the
--                catch-up's own re-aim stop is one - `asking` stayed true and no walk was measured again until release, so a
--                stale "no walk" answer let every hop beat walking. An ask unanswered for ASK_TIMEOUT s is given up.
--   REAIM_TRIP   N4: AXIOM keeps a trip only for the same place (3 yd); a trip to another continent was stopped and planned
--                again every REAIM (30) yd the leader moved. A trip is re-aimed only after the leader moved REAIM_TRIP yd.
--   HEARTH_GAIN_S  the Hearthstone's hour-long cooldown is spent only when it saves Polestar's HEARTH_MARGIN (Nav/Travel.lua);
--                a Mage city teleport keeps MIN_GAIN_S.
K.ASK_TIMEOUT = 20
K.REAIM_TRIP = 400
K.HEARTH_GAIN_S = 120
K.TRIP_RIDES = { wait = true, board = true, stand = true, to_exit = true, at_exit = true, step_off = true }   -- never stopped

local function finite(n)
    return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge
end

local function flat(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

--- A phase of AXIOM's get_travel() that rides something (or waits for it): a re-aim never stops it.
local function riding(phase)
    if type(phase) ~= "string" then return false end
    if K.TRIP_RIDES[phase] then return true end
    return phase:find("^tram_") ~= nil or phase:find("^lift_") ~= nil
end
K._riding = riding

-- ---- the choice -----------------------------------------------------------------------------------------------------------
function K.choose(o)
    if type(o) ~= "table" or type(o.leader) ~= "table" then return { method = "walk" } end
    local speed = (finite(o.speed) and o.speed > 0) and o.speed or K.RUN
    local walk_s = nil
    if o.same ~= false then
        local yd = nil
        if o.walk_how ~= "none" then
            yd = finite(o.walk_yd) and o.walk_yd or (finite(o.straight) and o.straight * K.DETOUR or nil)
        end
        if yd then walk_s = yd / speed end
    end
    local best = { method = o.same == false and "travel" or "walk", eta = walk_s }
    local best_hop_s = nil
    for _, h in ipairs(type(o.hops) == "table" and o.hops or {}) do
        if type(h) == "table" and finite(h.x) and finite(h.y) and h.c ~= nil and h.c == o.leader.c
            and finite(o.leader.x) and finite(o.leader.y) then
            local eta = K.CAST_S + K.LOAD_S + flat(h, o.leader) * K.DETOUR / speed + (h.unsure and K.UNSURE_S or 0)
            local gain = h.kind == "hearth" and K.HEARTH_GAIN_S or K.MIN_GAIN_S
            local beats_walk = walk_s == nil or eta + gain <= walk_s
            if beats_walk and (best_hop_s == nil or eta < best_hop_s) then
                best_hop_s = eta
                best = { method = h.kind, eta = eta, hop = h }
            end
        end
    end
    return best
end

-- ---- the runner -----------------------------------------------------------------------------------------------------------
function K.new(deps)
    local self = setmetatable({}, K)
    self.deps = type(deps) == "table" and deps or K.bind()
    self:reset()
    return self
end

function K:reset()
    self.target, self.sampled = nil, nil       -- the leader's place { x, y, z|nil, c|nil } and when it was read
    self.m = nil                               -- the last walk measure { yd, how, at, x, y }
    self.asking = false
    self.ask_t, self.ask_n = nil, (self.ask_n or 0) + 1   -- PP 0.3.5 (N1): when the open ask was sent; a reply to an older one is dropped
    self.sent = nil                            -- the place our walk / trip was sent to
    self.sent_kind = nil                       -- "travel" / "walk"
    self.hop = nil                             -- a cast hop being watched { key, kind, from, cast_t, seen, ended }
    self.tries = {}                            -- hop key -> casts so far
    self.blocked = {}                          -- hop key -> blocked until
    self.landed = {}                           -- hop key -> when it took
    self.fly_block = -1e9
    self.handoff_t = nil                       -- 0.3.3: when a trip first waited for our walk's hand-over stop
    self.trip_block_until = nil                -- 0.3.3: no trip tried before this (a hand-over that never came)
    self.pick = nil
    self.said = nil
end

local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c = pcall(fn, ...)
    if ok then return a, b, c end
    return nil
end

function K:note(text)
    call(self.deps.note, text)
end

function K:trail(fmt, ...)
    local ok, text = pcall(string.format, fmt, ...)
    if ok then call(self.deps.trail, text) end
end

--- Stop what this module sent (never a ride on a ship / tram / lift).
function K:release()
    local D = self.deps
    if self.sent then
        local phase = call(D.trip_phase)
        if not riding(phase) and call(D.walk_is_ours, self.sent) == true then call(D.stop) end
    end
    self:reset()
end

function K:status()
    local p = self.pick
    return { method = p and p.method or nil, eta = p and p.eta or nil, target = self.target, why = self.said }
end

--- The leader's place, read at most every SAMPLE s.
function K:sample(leader, now)
    if self.target and self.sampled and now >= self.sampled and now - self.sampled < K.SAMPLE then return self.target end
    local loc = call(self.deps.locate, leader)
    if type(loc) ~= "table" or not finite(loc.x) or not finite(loc.y) then return self.target end
    local prev, prev_t = self.target, self.sampled
    self.target = { x = loc.x, y = loc.y, z = finite(loc.z) and loc.z or nil, c = loc.c }
    self.sampled = now
    if prev and finite(prev_t) and now > prev_t and now - prev_t <= 5 and prev.c == self.target.c then
        local moved = flat(prev, self.target)
        local v = moved / (now - prev_t)
        if (v >= K.TAXI_MIN and v <= K.TAXI_MAX) or (self.lead_fly_t and v > K.TAXI_MAX and moved <= K.FLY_JUMP) then
            self.lead_fly_t, self.lead_slow_t, self.lead_still_t = now, nil, nil
        elseif v < K.TAXI_MIN and self.lead_fly_t then
            if moved < K.STILL_YD then                                         -- 0.3.2: an unchanged map point is no news
                self.lead_still_t = self.lead_still_t or now
            else
                self.lead_slow_t = self.lead_slow_t or now
            end
        end
    end
    return self.target
end

--- 0.2.69: is the leader on a flight path (fast samples within TAXI_HOLD s)?
--- 0.2.94: also while the leader's own T line says "taxi", and after a fast sample until LAND_S s of slow samples (a single
--- slow or stale sample is no landing); "why" names the signal: "line" | "samples".
function K:leader_flying(now, leader)
    local line = call(self.deps.leader_taxi, leader, now)
    if line == true then return true, "line" end
    if not finite(self.lead_fly_t) or now < self.lead_fly_t then return false end
    if line == false then return now - self.lead_fly_t <= K.TAXI_HOLD, "samples" end    -- the leader's line says "-": landed
    if now - self.lead_fly_t <= K.TAXI_HOLD then return true, "samples" end
    if now - self.lead_fly_t > K.FLY_MAX then return false end
    if finite(self.lead_slow_t) and now >= self.lead_slow_t and now - self.lead_slow_t >= K.LAND_S then return false end
    if finite(self.lead_still_t) and now >= self.lead_still_t and now - self.lead_still_t >= K.STILL_LAND then return false end
    return true, "samples"
end

--- AXIOM find_distance, at most every MEASURE_GAP s and only after the leader moved MEASURE_MOVE yd from the last measure.
function K:measure(here, target, now)
    if self.asking then
        -- PP 0.3.5 (N1): a reply the adapter dropped never comes - the ask is given up after ASK_TIMEOUT s
        if finite(self.ask_t) and now >= self.ask_t and now - self.ask_t < K.ASK_TIMEOUT then return end
        self.asking = false
        self.m = nil                                   -- the old measure is no answer for where the leader is now
    end
    local m = self.m
    if m and now - m.at < K.MEASURE_GAP then return end
    if m and flat(m, target) < K.MEASURE_MOVE and now - m.at < K.MEASURE_GAP * 4 then return end
    local asked_at = now
    local tx, ty = target.x, target.y
    self.asking, self.ask_t = true, now
    self.ask_n = (self.ask_n or 0) + 1
    local n = self.ask_n
    local sent = call(self.deps.measure, here, { x = target.x, y = target.y, z = target.z or 0 }, function(yd, how)
        if n ~= self.ask_n then return end             -- a late reply to an ask already given up
        self.asking = false
        self.m = { yd = finite(yd) and yd or nil, how = how, at = asked_at, x = tx, y = ty }
    end)
    if sent ~= true then
        self.asking = false
        self.m = { yd = nil, how = nil, at = now, x = tx, y = ty }   -- not sent: the straight line until the next ask
    end
end

--- Watch a cast hop: true while it owns the update, nil when it is over (took or failed).
function K:watch_hop(player, now)
    local D, h = self.deps, self.hop
    local here = call(D.my_pos, player)
    if here and h.from and flat(here, h.from) >= K.HOP_JUMP then
        self:trail("catch-up: %s took (%.0f yd)", h.key, flat(here, h.from))
        if h.kind == "hearth" then call(D.learn_bind, player, here) end           -- 0.2.69: the landing is the bind
        self.landed[h.key] = now
        self.hop, self.tries[h.key] = nil, 0
        self.target, self.sampled, self.m, self.sent = nil, nil, nil, nil
        return nil
    end
    if call(D.casting, player) == true then
        h.seen, h.ended = true, nil
        self:note("Party: casting " .. h.key .. " to reach the leader")
        return true
    end
    if now - h.cast_t < K.HOP_GAP then
        self:note("Party: casting " .. h.key .. " to reach the leader")
        return true
    end
    if h.seen then
        h.ended = h.ended or now
        if now - h.ended < K.HOP_LAND then
            self:note("Party: " .. h.key .. " - landing")
            return true
        end
    end
    self.hop = nil                                   -- the cast did not take: K:tick may try again
    if (self.tries[h.key] or 0) >= K.HOP_TRIES then
        self.blocked[h.key] = now + K.HOP_BLOCK
        self.tries[h.key] = 0
        self:trail("catch-up: %s did not take %d times - not used for %d s", h.key, K.HOP_TRIES, K.HOP_BLOCK)
    end
    return nil
end

--- Cast a hop (standing still, out of combat).
function K:start_hop(player, hop, now)
    local D = self.deps
    local key = hop.name or hop.kind
    if call(D.is_moving) == true then
        call(D.stop)
        self:note("Party: stopping to cast " .. key)
        return true
    end
    local here = call(D.my_pos, player)
    if not here then return false end
    local cast = call(D.cast_hop, player, hop) == true
    self.tries[key] = (self.tries[key] or 0) + 1
    self.hop = { key = key, kind = hop.kind, from = { x = here.x, y = here.y }, cast_t = now }
    self.sent = nil
    self:trail("catch-up: the leader is %s - %s (%s, try %d)", self.pick and self.pick.eta and string.format("about %.0f s away", self.pick.eta) or "far",
        key, cast and "cast" or "not cast", self.tries[key])
    self:note("Party: casting " .. key .. " to reach the leader")
    return true
end

--- The hops this character can use now (not blocked, not landed within the last 2 minutes).
function K:usable_hops(player, now)
    local out = {}
    local list = call(self.deps.hops, player)
    for _, h in ipairs(type(list) == "table" and list or {}) do
        local key = h.name or h.kind
        if (self.blocked[key] or -1e9) <= now and now - (self.landed[key] or -1e9) >= 120 then out[#out + 1] = h end
    end
    return out
end

--- Walk (same continent) or travel (another continent) to the leader, re-aimed when it moved REAIM yd.
function K:go(target, same, now)
    local D = self.deps
    local phase = call(D.trip_phase)
    if self.sent and call(D.walk_is_ours, self.sent) == true then
        if riding(phase) then
            self:note("Party: riding to the leader (" .. tostring(phase) .. ")")
            return true
        end
        if flat(self.sent, target) < (self.sent_kind == "travel" and K.REAIM_TRIP or K.REAIM) then   -- PP 0.3.5 (N4)
            self:note(string.format("Party: going to the leader (%s)", self.sent_kind == "travel" and "trip" or "walk"))
            return true
        end
        call(D.stop)                                 -- the leader moved on: re-aim (a trip refuses another place while it runs)
    end
    local place = { x = target.x, y = target.y, z = target.z or 0, map_id = target.c }
    local kind = "travel"
    local ok = false
    local near = false
    if same == true then
        local here = call(D.my_pos)
        near = type(here) == "table" and finite(here.x) and flat(here, target) < K.TRIP_FAR
    end
    local blocked = finite(self.trip_block_until) and now < self.trip_block_until and same == true
    if not near and not blocked and call(D.travel_supported) == true and target.c ~= nil then
        ok = call(D.travel_to, place) == true
        if ok then
            self.handoff_t = nil
        elseif call(D.is_moving) == true then
            -- 0.3.3: the trip stopped our walk to take over and the stop is under way - no new walk meanwhile
            self.handoff_t = self.handoff_t or now
            if now >= self.handoff_t and now - self.handoff_t < K.HANDOFF_S then
                self:note("Party: handing the walk over to AXIOM's trip")
                return true
            end
            self.handoff_t, self.trip_block_until = nil, now + K.TRIP_BLOCK
            self:trail(string.format("catch-up: AXIOM's trip did not take over in %d s - walking, no trip tried for %d s",
                K.HANDOFF_S, K.TRIP_BLOCK))
        end
    end
    if ok then self.handoff_t = nil end
    if not ok then
        if same == false then
            self:note("Party: the leader is on another continent - no trip available")
            return true
        end
        if same == nil then
            -- a plain walk across an unknown continent line walks into the sea (log 2026-12-11 09:44: the follower drowned
            -- following a ship); AXIOM's trip above plans it or fails, a walk waits for a known continent
            self:note("Party: the leader's continent is unknown - no walk")
            return true
        end
        kind = "walk"
        local mz = target.z
        if not finite(mz) then
            local here = call(D.my_pos)
            mz = here and here.z or 0
        end
        ok = call(D.walk_to, { x = target.x, y = target.y, z = mz }) == true
    end
    if ok then
        self.sent, self.sent_kind = { x = target.x, y = target.y }, kind
        self:note(string.format("Party: going to the leader (%s)", kind == "travel" and "trip" or "walk"))
    else
        self.sent = nil
        self:note("Party: cannot send a walk to the leader yet")
    end
    return true
end

function K:tick(player, leader, now)
    local D = self.deps
    if not finite(now) then now = 0 end
    if call(D.is_dead, player) == true then return false end
    if self.hop then
        local r = self:watch_hop(player, now)
        if r ~= nil then return r end
    end
    if call(D.in_flight, player) == true then
        self:note("Party: on a flight to the leader")
        return true
    end
    if call(D.in_combat, player) == true then return false end
    local target = self:sample(leader, now)
    if not target then
        self:note("Party: the leader's position is unknown")
        return false
    end
    local flying, fly_why = self:leader_flying(now, leader)
    if flying then                                                                 -- 0.2.69
        if self.fly_said ~= fly_why then
            self.fly_said = fly_why
            self:trail("catch-up: the leader is on a flight path (%s) - waiting for the landing before choosing the way",
                fly_why == "line" and "its own T line says taxi" or "its position moves at flight speed")
        end
        if self.sent then
            -- PP 0.3.5 (N3): never stop a ride on a ship / tram / lift (as K:release and K:go)
            if riding(call(D.trip_phase)) then
                self:note("Party: riding on while the leader flies (" .. tostring(call(D.trip_phase)) .. ")")
                return true
            end
            call(D.stop)
            self.sent = nil
        end
        self:note("Party: the leader is on a flight - waiting for the landing")
        return true
    end
    if self.fly_said then
        self:trail("catch-up: the leader landed (%s) - choosing the way to it", self.lead_slow_t
            and string.format("slow for %.0f s", now - self.lead_slow_t)
            or (self.lead_still_t and string.format("standing for %.0f s", now - self.lead_still_t))
            or "its T line says it no longer flies")
    end
    self.fly_said = nil
    self.lead_fly_t, self.lead_slow_t, self.lead_still_t = nil, nil, nil
    local here = call(D.my_pos, player)
    if not here then return false end
    local mine = call(D.my_continent, here)
    local same = nil
    if mine ~= nil and target.c ~= nil then same = mine == target.c end
    local straight = flat(here, target)
    if same ~= false then self:measure(here, target, now) end
    local m = self.m
    local hops = self:usable_hops(player, now)
    local pick = K.choose({ straight = straight, walk_yd = m and m.yd or nil, walk_how = m and m.how or nil,
        speed = call(D.speed, player), same = same, leader = target, hops = hops })
    self.pick = pick
    local why = pick.method .. (pick.hop and (" " .. tostring(pick.hop.name or pick.hop.kind)) or "")
    if why ~= self.said then
        self.said = why
        -- 0.2.51 (log 2026-12-11 13:53:19: "leader 10785 yd away - quickest: walk (about 2003 s)" with no word on the
        -- Hearthstone, teleports or flights): how many hops were usable, and the flight answer below
        self:trail("catch-up: leader %.0f yd away (straight, %s continent) - quickest: %s%s; %d Hearthstone / teleport hop(s) usable",
            straight, same == true and "same" or (same == false and "another" or "unknown"), why,
            pick.eta and string.format(" (about %.0f s)", pick.eta) or "", #hops)
    end
    if pick.hop then return self:start_hop(player, pick.hop, now) end
    local walk_yd = (m and m.yd) or straight * K.DETOUR
    if pick.method == "walk" and same == true and walk_yd >= K.FLY_FROM and now >= self.fly_block then
        local owns = call(D.fly, player, target)
        if owns == true then
            self.sent = nil
            return true
        end
        self.fly_block = now + K.FLY_BLOCK
        self:trail("catch-up: no known flight path is quicker than the %.0f yd walk - walking, asked again in %d s",
            walk_yd, K.FLY_BLOCK)
    end
    return self:go(target, same, now)
end

-- ---- the real outside calls -----------------------------------------------------------------------------------------------
local function mod(name)
    local loaded = package.loaded[name]
    if loaded ~= nil then return loaded end
    local ok, m = pcall(require, name)
    if ok then return m end
    return nil
end

local function ucall(unit, method, ...)
    if unit == nil then return nil end
    local ok, fn = pcall(function() return unit[method] end)
    if not ok or type(fn) ~= "function" then return nil end
    local ok2, v = pcall(fn, unit, ...)
    if ok2 then return v end
    return nil
end

local function pos_of(player)
    local p = ucall(player, "get_position")
    if p == nil then return nil end
    local ok, x, y, z = pcall(function() return p.x, p.y, p.z end)
    if not ok or not finite(x) or not finite(y) then return nil end
    return { x = x, y = y, z = finite(z) and z or nil }
end

K.HEARTH_ID = 6948
K.RUNE = 17031

--- The real outside calls. `locate(member)` is party.lua's (it knows the roster and the map positions).
function K.bind(locate)
    local D = {}
    D.locate = locate
    D.my_pos = function(player)
        if player == nil then
            local om = type(core) == "table" and core.object_manager or nil
            player = om and om.get_local_player and om.get_local_player() or nil
        end
        return pos_of(player)
    end
    D.my_continent = function(here)
        -- gamever.continent_of (0 Eastern Kingdoms / 1 Kalimdor / 530 Outland), else core.get_instance_id() (the same ids)
        local gv = mod("gamever")
        if gv and type(gv.continent_of) == "function" then
            local ok, c = pcall(gv.continent_of, here)
            if ok and type(c) == "number" then return c end
        end
        if type(core) == "table" and type(core.get_instance_id) == "function" then
            local ok, id = pcall(core.get_instance_id)
            if ok and type(id) == "number" and id >= 0 then return id end
        end
        return nil
    end
    D.is_dead = function(player) return ucall(player, "is_dead_or_ghost") end
    D.in_combat = function(player) return ucall(player, "is_in_combat") end
    D.casting = function(player) return ucall(player, "is_casting_spell") end
    D.speed = function(player)
        -- game_object:get_movement_speed() (game_object.lua.txt:404); a standing player answers 0 there, so the larger of it
        -- and the run speed
        local v = ucall(player, "get_movement_speed")
        if finite(v) and v > K.RUN then return v end
        return K.RUN
    end
    D.in_flight = function(player)
        local tr = mod("quest/travel")
        if tr and type(tr.in_flight) == "function" then return tr.in_flight(player) == true end
        return false
    end
    --- 0.2.94: the leader's own [MF] T line: true = a fresh "taxi" line, false = a fresh "-" / trip line or none stored
    --- after one was seen, nil = nothing known (party/ride keeps the record in party/wire as o.trip; "-" clears it)
    D.leader_taxi = function(leader, now)
        if type(leader) ~= "table" or type(leader.key) ~= "string" then return nil end
        local wire = mod("party/wire")
        local o = wire and type(wire.get) == "function" and wire.get(leader.key) or nil
        if type(o) ~= "table" then return nil end
        local t = o.trip
        if type(t) == "table" and t.kind == "taxi" and finite(t.at) and now >= t.at and now - t.at <= 45 then return true end
        if finite(o.trip_none_at) and now >= o.trip_none_at and now - o.trip_none_at <= 45 then return false end
        return nil
    end
    D.fly = function(player, target)
        local tr = mod("quest/travel")
        if not tr or type(tr.far_travel) ~= "function" then return false end
        local goal = { index = "party_leader", title = "the party leader" }
        local wps = { { pos = { x = target.x, y = target.y, z = target.z or 0 } } }
        return tr.far_travel(player, goal, "goto", wps, "the party leader") == true
    end
    D.measure = function(here, target, cb)
        local S = mod("movement/axiom")
        if not S or type(S.client) ~= "function" or type(S.find_distance) ~= "function" then return false end
        local c = S.client()
        if c == nil then return false end
        return S.find_distance(c, { x = here.x, y = here.y, z = here.z or 0 }, target, cb) == true
    end
    D.travel_supported = function()
        local mv = mod("movement")
        return mv ~= nil and type(mv.travel_supported) == "function" and mv.travel_supported() == true
    end
    D.travel_to = function(place)
        local mv = mod("movement")
        if not mv or type(mv.travel_to) ~= "function" then return false end
        return mv.travel_to(place) == true
    end
    D.walk_to = function(place)
        local mv = mod("movement")
        if not mv or type(mv.approach_to) ~= "function" then return false end
        return mv.approach_to(place, false, "party") == true
    end
    D.walk_is_ours = function(sent)
        local mv = mod("movement")
        if not mv then return false end
        if type(mv.travel_active) == "function" and mv.travel_active() == true then return true end
        return type(mv.headed_to) == "function" and mv.headed_to(sent, K.REAIM + 5) == true
    end
    D.trip_phase = function()
        local mv = mod("movement")
        if mv and type(mv.travel_phase) == "function" then return mv.travel_phase() end
        return nil
    end
    D.is_moving = function()
        local mv = mod("movement")
        return mv ~= nil and type(mv.is_moving) == "function" and mv.is_moving() == true
    end
    D.stop = function()
        local mv = mod("movement")
        if mv and type(mv.nav_stop) == "function" then mv.nav_stop() end
    end
    D.hops = function(player)
        local out = {}
        local bags = mod("bags")
        local izi = mod("common/izi_sdk")
        -- Mage city teleports (quest/ps_travel: PT.CITIES / PT.TELEPORTS, the Rune of Teleportation)
        local pt = mod("quest/ps_travel")
        if pt and type(pt.is_mage) == "function" and pt.is_mage(player) and type(pt.CITIES) == "table"
            and bags and type(bags.count) == "function" and bags.count(K.RUNE) > 0 and izi and type(izi.spell) == "function" then
            for _, city in ipairs(pt.CITIES) do
                local name = city.name:match("^Teleport: (.+)$")
                local id = name and pt.TELEPORTS and pt.TELEPORTS[name:lower()] or nil
                local sp = id and izi.spell(id) or nil
                if sp and ucall(sp, "is_learned") == true and ucall(sp, "cooldown_up") == true then
                    out[#out + 1] = { kind = "teleport", name = city.name, id = id, x = city.x, y = city.y, c = city.c }
                end
            end
        end
        -- the Hearthstone (or Astral Recall) to the learned bind (bindhearth.lua)
        local bh = mod("bindhearth")
        local bind = bh and type(bh.st) == "table" and (bh.st.bind or bh.st.hint) or nil
        if type(bind) == "table" and finite(bind.x) and bind.cont ~= nil and bags and type(bags.count) == "function"
            and bags.count(K.HEARTH_ID) > 0 then
            local cd = ucall(player, "get_item_cooldown", K.HEARTH_ID)
            local recall = type(bh.recall_spell) == "function" and bh.recall_spell(player, cd) or nil
            if (finite(cd) and cd <= 0) or recall then
                out[#out + 1] = { kind = "hearth", name = recall and "Astral Recall" or "Hearthstone", x = bind.x, y = bind.y,
                    c = bind.cont, recall = recall, unsure = bind.confirmed ~= true }
            end
        end
        return out
    end
    D.cast_hop = function(player, hop)
        if ucall(player, "is_in_combat") ~= false then return false end
        if hop.kind == "hearth" then
            local bh = mod("bindhearth")
            if hop.recall and bh and type(bh.cast_recall) == "function" then return bh.cast_recall(player, hop.recall) == true end
            local bags = mod("bags")
            return bags ~= nil and type(bags.use_id) == "function" and bags.use_id(K.HEARTH_ID) == true
        end
        local izi = mod("common/izi_sdk")
        local sc = mod("spellcheck")
        if not izi or not sc or type(sc.cast_safe) ~= "function" or not hop.id then return false end
        return sc.cast_safe(izi.spell(hop.id), player, hop.name) == true
    end
    D.learn_bind = function(player, here)
        local bh = mod("bindhearth")
        if bh and type(bh.learn) == "function" and type(here) == "table" then
            bh.learn(player, { x = here.x, y = here.y, z = here.z }, "catch-up Hearthstone landing")
        end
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

return K
