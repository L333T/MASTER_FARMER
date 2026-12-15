-- ============================================================================
-- Master Farmer - Polestar Party
-- party: the party tick the quest branch of main.lua asks first (required as "party": a sibling file of the party folder, so the plain scripts-folder loader finds it too (not party/init.lua)
-- folder name, as for party/classes)
-- ============================================================================
--   party.tick(player) -> true | false
--       The contract of the old quest.party_tick (removed from this fork's quest/engine.lua): true = the party used this tick (the
--       guide tick does not run), false = run the unchanged solo quest.tick. The old third answer "dialog" (a guide dialog while
--       holding near an ally) belonged to the dropped follow-a-human mode; no path returns it any more. With settings.party_mode() ~= 1 the answer is false and NOTHING else happens (no core call, no
--       clock read): the product is exactly Polestar Questing's solo run.
--       Order: lifecycle (loading screens) -> roster -> leader -> holdings -> plan.decide -> act.
--       THE LEADER (follow-up F, user: "The party invite and leader will be set before the Polestar Group plugin is ran, and will
--       remain the leader"): no election and no invites. party/roster.leader(members) every tick: me when core.party.is_leader(),
--       else the member whose MFParty U line carries lead = 1, else the other member of a 2-person party, else unknown -> the
--       follower HOLDS (plan "hold": the engine fight first, else its own follow walk is stopped; the status panel says
--       "leader unknown - set Role or Leader name (Party tab)").
--       THE GATHER (follow-up F): the party's first leader tick passes ctx.gather to party/plan, so the leader waits (the
--       ordinary far wait and budget) until every follower is within leader_ranges(L).release (L, 15 yd by default) before it sets off (party/plan).
--       THE LEASH (follow-up F): settings.party_leash() (the Party tab slider: the leash's outer edge, 10..20 yd, default 15; inner edge 8 yd) is read every tick and every
--       distance comes from party/constants ranges(L): the plan (far / wait / release / turn-in), party/follow (start beyond L,
--       goal ranges.goal behind the leader, stop near it), party/assist and the combat leash (ranges.chase).
--         leader  advance: false (the leader runs the Polestar guide normally; party buffs first when due)
--                 wait:    the engine fight first (a fight is never stopped); otherwise stops only a guide or party walk this
--                          product started (never a combat walk), returns true
--         follower         never runs the guide while the party lasts. Every tick: the engine's fight (quest.party_fight, which is
--                          the engine's fight_back) with the leader's target handed over through targeting.set_preferred and
--                          targeting.set_current(unit, "kill"); then follow (far), turnin, do (kill / loot / interact) or assist
--                          (party buffs, stay near the leader: party/follow's leash). Each claims party/owner. Returns true.
--                          THE COMBAT LEASH (follow-up C): before the fight, a kill target farther than ranges(L).chase from the
--                          leader that is not engaged yet (targeting.engaged: in combat or wounded) is dropped with
--                          targeting.set_current(nil), so the follower is not drawn away from the leader. An engaged target (a
--                          fight under way, a mob attacking us) is kept; unknown (no leader unit, no distance) drops nothing.
--         hold     (follower, leader unknown) the engine fight first; otherwise its own follow walk is stopped. Returns true.
--         solo     false. The party ending (SOLO / INIT, mode switched off) stops this product's follow walk, clears the
--                  preferred target and resets the follow state once; the guide resumes.
--   party.urgent(player) -> true | false   0.2.45 (user 2026-12-10: "always instantly attack any enemy target that the other
--       player is in combat with"). main.lua asks it right after flee, BEFORE the sleeping bag, loot, conjure, rest, buffs,
--       trainer, vendor and equip (each of those returns from the update, so a member busy with one never helped). With party
--       mode on, a running party, me alive and NOT in combat (my own fight runs the normal way): a member in combat whose target
--       or attacker I can attack (party/assist preferred_target / attacker_of) -> my rest and my Cozy Sleeping Bag session end
--       (resting.clear, sleepbag.interrupt) and the engine fights it (quest.party_fight). A fighting member with no attacker in
--       my reach that is farther than C.HELP_WITHIN -> walk to it (party/follow approach, NO distance cap) - never breaking a
--       rest or a bag for that walk alone. true = the update is used.
--   DEAD AND RESTING MEMBERS (0.2.45, user 2026-12-10): every tick the party remembers where each member was last seen alive and
--       where it lies dead (its unit's position while dead and not a ghost; else the last alive spot; else its map position).
--       party/plan's follower action "corpse" and the leader's "dead" wait walk to within C.GATHER_WITHIN (5 yd) of that corpse
--       and stay until the member is seen alive; "rest" (a member with a Food / Drink / Refreshment aura or the Cozy Sleeping
--       Bag's Resting aura) and the leader's "rest" wait walk to within 5 yd of the resting member and stay while it rests.
--   party.status()          -> { state, decision, leader, leader_why, leash, members, holdings, dists } for the status panel
--                              (read only); leader_why = party/roster.leader's reason ("self" "echo" "addon" "duo" "unknown" "solo"),
--                              leash = the L used this tick; dists = { [member.key] = yards from the local player }, refreshed
--                              every DIST_GAP seconds
--   party.plan_holdings(h)  -> the holdings handed to party/plan: no_log entries dropped (a quest that is not in my log is never a
--                              "do"), blocked coerced to a boolean
--   party.reset()           every party module back to its start state (Start, tests)
--   party.on_unload()       stop what this product started (own walk, preferred target), then reset
--
-- MOVEMENT: a follow request goes through the product's adapter, movement.approach_to(point, false, "party") (movement.lua; it
-- reaches AXIOM through movement/nav.lua and movement/axiom.lua). _G.AXIOM_NAV.client is resolved at the point of use and
-- client:is_server_available() is checked first; unavailable = the request is skipped, reported once, and follow:finished() is
-- called so the next request is not held back. The adapter has no per-request done callback, so the latest request counts as
-- done (follow:finished()) once the product's running walk no longer heads to its goal (movement.headed_to). A stop is sent only
-- while the product's own walk still heads to the goal of OUR latest request. Nothing here turns the player.
-- DEVIATION from party/follow's `opts = { avoid_mobs = true }`: the adapter takes no per-request option. Its walk options come
-- from the walk mode (movement/nav.lua walk_options): "guide" / "move" carry avoid_mobs, but they are travel walks the adapter
-- pauses for a fight and re-routes indoors; mode "party" carries none and instead gets the adapter's own unsafe-pack check on
-- the request and on the path ahead (nav_to / pulse). Follow walks keep mode "party"; avoid_mobs is not sent.
--
-- CONTINENTS (follow of a leader known only by its map position): core.get_instance_id() is the instance map id of where I am
-- (the continent in the open world; Eastern Kingdoms is 0), get_world_pos_from_map_pos's second answer is the continent of the
-- leader's map, 0 when unknown. Same id = same continent (0 and 0 included: in the Eastern Kingdoms both are 0); a known
-- (non-zero) different id = another continent; the leader's 0 against my non-zero = unknown (no walk).
-- ============================================================================

local C = require("party/constants")
local wire = require("party/wire")
local roster = require("party/roster")
local owner = require("party/owner")
local plan = require("party/plan")
local follow = require("party/follow")
local quests = require("party/quests")
local assist = require("party/assist")
local lifecycle = require("party/lifecycle")
local catchup = require("party/catchup")
local ride = require("party/ride")            -- 0.2.85: the same ship / tram / lift trip or flight as the leader
require("party/lootshare")                    -- 0.2.88: loot.lua asks it (package.loaded) who loots a corpse
require("party/useplan")                      -- 0.2.93: quest/engine_use + quest/engine ask it (package.loaded) how an item is used
local stepsync = require("party/stepsync")    -- 0.2.89: the member furthest behind in the Polestar guide leads

local party = {}

party.QUEST_TICK_GAP = 0.5     -- seconds between two quests.tick calls (its leader watch), unless an offer was queued
party.DIST_GAP = 0.5           -- seconds between two refreshes of the member distances the status panel shows
party.CACHE_GAP = 1.0          -- seconds a holdings list / finish distance / targets-near answer is reused
party.BUFF = { GAP = 4, FAIL = 300, MANA = 30, CHECK = 1,   -- per-GUID retry gap, skip after a failed cast, min mana %, check gap
    STRONGER = 600, REFUSE_S = 3 }   -- 0.2.86: a member the client refused as "more powerful spell" is left alone STRONGER s
party.INTERACT_DONE = 30       -- seconds an object we used is not asked again
party.LOOT_DONE = 120          -- seconds a corpse we handed to loot.lua is not handed again
party.TURNIN_DONE = 30         -- seconds a hand-in that ended is not tried again
party.WALK_MATCH = 3           -- yards: the product's running walk still heads to our latest follow goal

local reported = {}
local P

local function new_runtime()
    return { active = false, gather = true, leader_why = nil, R = C.ranges(), plan = plan.new_state(), F = nil, locator = nil, sig = nil,
        quest_at = nil, holdings = {}, holdings_at = nil, cache = {}, dists = {}, dist_at = nil, decision = nil, members = {}, me = nil, lead = nil,
        walk = nil, preferred_guid = nil, done = {}, busy = nil, buff_next = {}, buff_at = nil, configured = false, axiom_warned = false, share_since = nil,
        corpses = {}, alive_at = {}, bag_left = {}, catching = false, K = nil }
end
P = new_runtime()

-- ---- plumbing -----------------------------------------------------------------------------------------------------------------
--- Report an error once per place (AGENTS.md section 4: not every frame).
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        if pcall(errorlog.error, "party." .. where, tostring(err)) then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, msg) end
end

--- A product module, loaded when first needed (the party layer is required lazily by main.lua; tests put fakes here).
--- PP 0.2.99 (user 2026-12-15: "speed it up" - tests/test_polestar_party_harness.lua ran ~120 s, at the suite's limit): a module
--- that is not there is asked again only every MOD_RETRY calls (the harness made 4.3 million failed requires of
--- data/consumables, quest/polestar and movement/combat, each a raised and caught error). package.loaded is still read first
--- on every call, so a module loaded later (or a test fake) is seen at once.
party.MOD_RETRY = 200
party._mod_miss = {}
local function mod(name)
    local m = package.loaded[name]
    if m == nil then
        local miss = party._mod_miss
        local left = miss[name]
        if left ~= nil and left > 0 then
            miss[name] = left - 1
            return nil
        end
        local ok, r = pcall(require, name)
        if ok then m, miss[name] = r, nil else miss[name] = party.MOD_RETRY end
    end
    return type(m) == "table" and m or nil
end

local function indexable(v)
    local t = type(v)
    return t == "table" or t == "userdata"
end

--- A guarded call on a unit: the value or nil (a unit can go invalid between two lines).
-- PP 0.2.99 (speed): no closure per call - the method is read with pcall(index_of) and called with pcall(f, unit, ...);
-- the same value, and the same report when the read or the call fails
local function index_of(t, k) return t[k] end
local function ucall(unit, method, ...)
    if not indexable(unit) then return nil end
    local ok, value = pcall(index_of, unit, method)
    if ok then ok, value = pcall(value, unit, ...) end
    if ok then return value end
    report("unit." .. method, value)
    return nil
end

local function valid(unit)
    return ucall(unit, "is_valid") == true
end

local function clock()
    local izi = mod("common/izi_sdk")
    if izi and type(izi.now) == "function" then
        local ok, t = pcall(izi.now)
        if ok and type(t) == "number" then return t end
    end
    if type(core) == "table" and type(core.time) == "function" then
        local ok, t = pcall(core.time)
        if ok and type(t) == "number" then return t end
    end
    return 0
end

--- 0.2.56: a line in the session log (errorlog trail, category "party").
local function trail(fmt, ...)
    local el = mod("errorlog")
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

--- 0.2.56: how many enemies attack me (targeting.attackers), nil when it cannot be told.
local function targeting_attackers(player)
    local tg = mod("targeting")
    if not tg or type(tg.attackers) ~= "function" then return nil end
    local ok, n = pcall(tg.attackers, player)
    if ok and type(n) == "number" then return n end
    return nil
end

local function set_note(text)
    local st = mod("state")
    if st and type(st.set_note) == "function" then pcall(st.set_note, "Party", text) end
end

-- ---- follow bindings (party/follow takes them injected) ------------------------------------------------------------------------
local function world_from_map(map_id, mx, my)
    local vec2 = mod("common/geometry/vector_2")
    if not vec2 or type(core) ~= "table" or type(core.game_ui) ~= "table"
        or type(core.game_ui.get_world_pos_from_map_pos) ~= "function" then return nil end
    local w, continent = core.game_ui.get_world_pos_from_map_pos(map_id, vec2.new(mx, my))
    if not indexable(w) then return nil end
    return w.x, w.y, continent
end

--- core.get_instance_id(): my instance map id (0 is the Eastern Kingdoms, a real id), nil when it cannot be read.
local function my_continent()
    if type(core) ~= "table" or type(core.get_instance_id) ~= "function" then return nil end
    local ok, id = pcall(core.get_instance_id)
    if ok and type(id) == "number" and id >= 0 then return id end
    if not ok then report("get_instance_id", id) end
    return nil
end

--- Is the leader's map (continent id from get_world_pos_from_map_pos, 0 = unknown) on my continent? true / false / nil.
local function same_continent(_, continent)
    if type(continent) ~= "number" then return nil end
    local mine = my_continent()
    if mine == nil then return nil end
    if continent == mine then return true end          -- includes 0 / 0: both answers say Eastern Kingdoms
    if continent == 0 then return nil end              -- the leader's continent is unknown
    return false                                       -- a known, different continent
end

local function follower_module()
    if not P.F then P.F = follow.new({ world_from_map = world_from_map, same_continent = same_continent }) end
    return P.F
end

local function locator()
    if not P.locator then P.locator = follow.new({ world_from_map = world_from_map, same_continent = same_continent }) end
    return P.locator
end

-- ---- the product's own walk ---------------------------------------------------------------------------------------------------
-- The walk modes a leader's wait may stop: the guide's own walks (nil / move / guide / indoor / npc / route) and party walks.
-- Never "combat" (the engine's fight closes on its target with it) nor flee / gather / lift / boat / portal / swim legs.
local WAIT_STOPS = { move = true, guide = true, indoor = true, npc = true, route = true, party = true }

--- Is a guide or party walk of this product running (movement/nav's destination: only a walk this product started has one)?
local function own_walk()
    local nav = mod("movement/nav")
    if not nav or type(nav.destination) ~= "function" then return false end
    local ok, x = pcall(nav.destination)
    if not ok then report("nav.destination", x) return false end
    if x == nil then return false end
    local mode = nil
    if type(nav.mode) == "function" then
        local okm, m = pcall(nav.mode)
        if not okm then report("nav.mode", m) return false end
        mode = m
    end
    return mode == nil or WAIT_STOPS[mode] == true
end

--- Does the product's running walk still head to the goal of our latest follow request?
local function walk_is_ours()
    if not P.walk then return false end
    local mv = mod("movement")
    if not mv or type(mv.headed_to) ~= "function" then return false end
    local ok, yes = pcall(mv.headed_to, P.walk, party.WALK_MATCH)
    if not ok then report("headed_to", yes) return false end
    return yes == true
end

local function stop_own_follow()
    if walk_is_ours() then
        local mv = mod("movement")
        local ok, err = pcall(mv.nav_stop)
        if not ok then report("nav_stop", err) end
    end
    P.walk = nil
end

--- The latest follow request's walk is over (the adapter has no done callback): follow:finished(), once.
local function check_walk_done()
    if P.walk and not walk_is_ours() then
        P.walk = nil
        if P.F then P.F:finished() end
    end
end

--- Send a follow step through the adapter. true when a walk was asked for.
local function dispatch(r, now, note)
    if type(r) ~= "table" then return false end
    if r.stop then stop_own_follow() end
    if not r.move then return false end
    -- 0.2.57 (plan 2026-12-11 section 2): no follow walk while CONFIRMED rooted / stunned (combatcheck.immobilized); the
    -- leader goal is kept and asked again on the next tick once control clears - nothing counted as a failed follow
    do
        local ck = package.loaded["combatcheck"]
        if type(ck) == "table" and type(ck.immobilized) == "function" then
            local ok, held = pcall(ck.immobilized)
            if ok and held == true then
                set_note("Party: rooted - follow held")
                return false
            end
        end
    end
    local F = follower_module()
    local api = _G.AXIOM_NAV
    local client = indexable(api) and api.client or nil
    local up = false
    if indexable(client) and type(client.is_server_available) == "function" then
        local ok, v = pcall(client.is_server_available, client)
        if not ok then report("is_server_available", v) end
        up = ok and v == true
    end
    if not up then
        if not P.axiom_warned then
            P.axiom_warned = true
            report("axiom", "AXIOM navigation is not available: follow requests are skipped until it is")
            reported["axiom"] = nil                     -- the next outage is reported again
        end
        F:finished()
        return false
    end
    P.axiom_warned = false
    if not owner.claim("regroup", now) then
        F:finished()
        return false
    end
    local mv = mod("movement")
    local sent = false
    if mv and type(mv.approach_to) == "function" then
        local ok, v = pcall(mv.approach_to, r.move, false, "party")
        if not ok then report("approach_to", v) end
        sent = ok and v == true
    end
    if sent then
        P.walk = { x = r.move.x, y = r.move.y, z = r.move.z }
        set_note(note or "Party: walking to the leader")   -- 0.2.49: the caller says where (a leader printed "Following the leader")
        return true
    end
    F:finished()
    return false
end

--- Undo what the follower side started: our walk, the preferred target, the follow state, the owner claims.
local function follower_cleanup()
    if P.RD then pcall(P.RD.release, P.RD) end         -- 0.2.85: a ride of ours still on foot
    stop_own_follow()
    if P.F then P.F:reset() end
    if P.preferred_guid then
        local tg = mod("targeting")
        if tg and type(tg.set_preferred) == "function" then pcall(tg.set_preferred, nil) end
        P.preferred_guid = nil
    end
    P.busy = nil
    owner.reset()
end

--- PULL FROM MAXIMUM RANGE (2026-12-05, user): the leader stops closing 2 yd inside the spell's maximum range (movement/combat
--- pull_band; nil = the product's 3 yd) so it casts before the target's threat range; followers and solo keep the default.
local PULL_BAND = 2
local function set_pull(on)
    local mc = mod("movement/combat")
    if type(mc) ~= "table" then return end
    local want = on and PULL_BAND or nil
    if mc.pull_band ~= want then mc.pull_band = want end
end

--- The party ended (or the mode was switched off): stand down once; the guide resumes.
local function stand_down(why)
    set_pull(false)
    if P.catching and P.K then pcall(P.K.release, P.K) end
    P.catching = false
    follower_cleanup()
    local tg = mod("targeting")
    if tg and type(tg.set_preferred) == "function" then pcall(tg.set_preferred, nil) end
    P.active = false
    P.decision = nil
    P.members, P.dists = {}, {}                    -- the status panel shows no party once it has ended
    P.plan = plan.new_state()
    P.gather = true                                -- the next party starts with a gather again (party/plan ctx.gather)
    set_note(why)
end

-- ---- plan context -------------------------------------------------------------------------------------------------------------
--- world x, y, z (z nil for a map position), source of a member
local function position(m)
    if type(m) ~= "table" then return nil end
    if valid(m.unit) then
        local p = ucall(m.unit, "get_position")
        if indexable(p) and type(p.x) == "number" and type(p.y) == "number" then return p.x, p.y, p.z, "unit" end
    end
    local loc = locator():locate(m)
    if loc then return loc.x, loc.y, loc.z, loc.source, loc.continent end
    return nil
end

-- PP 0.3.3 (leader log 2026-12-15 10:55:59: "travel gate: holding flight Southshore - Mr is at an unknown distance away" -
-- Mr in another zone of the same continent, its MFParty map position already turned into world yards): a map-only position
-- on another map counts when it is on MY continent (a unit position is always on mine) or both map positions name the same
-- continent; world yards span the whole continent.
local function map_pair_ok(a, as, ac, b, bs, bc)
    if not (as == "map" or bs == "map") then return true end
    if a.map_id and a.map_id == b.map_id then return true end
    if as == "map" and bs == "map" then return type(ac) == "number" and ac == bc and ac ~= 0 end
    local c = as == "map" and ac or bc
    return same_continent(nil, c) == true
end

local function dist(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return nil end
    if valid(a.unit) and valid(b.unit) then
        -- 0.2.51 (logs 2026-12-11 14:11 / 14:13: the leader waited "follower far" and the follower stood "with the leader" for
        -- 21-23 s - the follower 9 yd higher on a slope, 14.1 yd flat / 16.8 yd 3D; party/follow measures flat, this measured
        -- 3D with distance_to): flat yards from both positions, as party/follow; distance_to only without a position
        local pa, pb = ucall(a.unit, "get_position"), ucall(b.unit, "get_position")
        if indexable(pa) and indexable(pb) and type(pa.x) == "number" and type(pa.y) == "number"
            and type(pb.x) == "number" and type(pb.y) == "number" then
            local dx, dy = pa.x - pb.x, pa.y - pb.y
            return math.sqrt(dx * dx + dy * dy)
        end
        local d = ucall(a.unit, "distance_to", b.unit)
        if type(d) == "number" then return d end
    end
    local ax, ay, _, as, ac = position(a)
    local bx, by, _, bs, bc = position(b)
    if not ax or not bx then return nil end
    if not map_pair_ok(a, as, ac, b, bs, bc) then return nil end
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

-- 0.2.71 FLOOR GAP (log 2026-12-12 10:04-10:06: in Stormwind the leader stood 76 yd above the follower, 15-19 yd flat; the follower's
-- walks ended at the nearest reachable floor below and the leader waited its whole 120 s budget; user 2026-12-12: "stop waiting,
-- carry on"): member b within party.FLOOR_FLAT yd flat of a and party.FLOOR_DZ yd or more above / below it, that has come no
-- party.FLOOR_GAIN yd nearer (3D) in party.FLOOR_STALL s, is on a floor the walk cannot reach - the leader does not wait for it and
-- the follower does not walk at the leader. It ends once the height gap is under FLOOR_DZ or the flat distance over FLOOR_FLAT.
party.FLOOR_FLAT, party.FLOOR_DZ, party.FLOOR_GAIN, party.FLOOR_STALL = 40, 10, 2, 10
party._floor = {}
function party.floor_gap(a, b, now)
    local key = tostring(type(a) == "table" and a.key) .. ">" .. tostring(type(b) == "table" and b.key)
    local ax, ay, az = position(a)
    local bx, by, bz = position(b)
    if not ax or not bx or type(az) ~= "number" or type(bz) ~= "number" then party._floor[key] = nil return false end
    local dx, dy, dz = ax - bx, ay - by, az - bz
    local flat = math.sqrt(dx * dx + dy * dy)
    if flat > party.FLOOR_FLAT or math.abs(dz) < party.FLOOR_DZ then party._floor[key] = nil return false end
    local d3 = math.sqrt(flat * flat + dz * dz)
    local s = party._floor[key]
    if not s or now - s.seen > 3 or now < s.seen then
        party._floor[key] = { best = d3, t = now, seen = now }
        return false
    end
    s.seen = now
    if d3 < s.best - party.FLOOR_GAIN then s.best, s.t = d3, now return false end
    if now - s.t >= party.FLOOR_STALL and not s.said then
        s.said = true
        trail("floor gap: %s is %.0f yd %s, %.0f yd flat, no nearer in %d s - not waited for / not walked at",
            tostring(type(b) == "table" and b.key), math.abs(dz), dz < 0 and "above" or "below", flat, party.FLOOR_STALL)
    end
    return now - s.t >= party.FLOOR_STALL
end

local function observed(m)
    if type(m) ~= "table" then return nil end
    local out = {}
    if m.is_self then
        local unit = m.unit
        out.dead = ucall(unit, "is_dead_or_ghost") == true or ucall(unit, "is_dead") == true
        local pw = mod("power")
        if pw and type(pw.mana_pct) == "function" then
            local ok, v = pcall(pw.mana_pct, unit)
            if ok and type(v) == "number" then out.mana = v end
        end
        return out
    end
    local rec = wire.get(m.key)
    if type(rec) == "table" then out.dead, out.mana = rec.dead, rec.mana end
    if valid(m.unit) then
        local dead = ucall(m.unit, "is_dead_or_ghost")
        if type(dead) == "boolean" then out.dead = dead end
        -- 0.2.51: health % for the leader's "follower low health" wait (get_health / get_max_health, game_object)
        local okf, fh = pcall(function() return m.unit.get_health end)
        local h, mx
        if okf and type(fh) == "function" then h, mx = ucall(m.unit, "get_health"), ucall(m.unit, "get_max_health") end
        if type(h) == "number" and type(mx) == "number" and mx > 0 then out.hp = h / mx * 100 end
    end
    if out.dead == nil and out.mana == nil and out.hp == nil then return nil end
    return out
end

local function in_combat(m)
    if type(m) ~= "table" or not valid(m.unit) then return nil end
    local v = ucall(m.unit, "is_in_combat")
    if type(v) == "boolean" then return v end
    return nil
end

-- ---- 0.2.45: resting members and corpses -----------------------------------------------------------------------------------
party.BAG_REST_MAX = 240                -- 0.2.70: s the bag's Resting aura alone counts as resting
party.REST_AURA = 1331671                -- the Cozy Sleeping Bag's Resting aura (sleepbag.lua RESTING_AURA_ID)
local REST_NAMES = { ["Food"] = true, ["Drink"] = true, ["Refreshment"] = true, ["Food & Drink"] = true }

--- Is another member eating, drinking or lying in a Cozy Sleeping Bag? true / false; nil when its unit is not in object range.
local function member_resting(m)
    if type(m) ~= "table" or m.is_self == true or not valid(m.unit) then return nil end
    if ucall(m.unit, "is_dead_or_ghost") == true then return false end
    local au = mod("auras")
    if not au or type(au.buff_up) ~= "function" then return nil end
    -- 0.2.46 (log 2026-12-10 20:21:17-20:22:47): the bag's Resting aura stays on for its whole 180 s after the member got up
    -- (its bag rest was broken), so the other Mage stood "with the resting member" for 90 s while that member was not resting.
    -- The aura alone counts only until the member is seen moving or fighting with it; then it is ignored until it drops.
    -- 0.2.70 (log 2026-12-11 23:05-23:23): BOTH Mages had lain in the bag, both kept its Resting aura and both stood still - the
    -- leader "waits: follower resting", the follower stood "with the resting member", 18 minutes, neither moved so neither was
    -- released. The aura alone now counts for party.BAG_REST_MAX s from when it was first seen on that member (a bag session
    -- holds 180 s); eating and drinking still count for as long as they last.
    local key = m.key
    local okb, bag = pcall(au.buff_up, m.unit, { party.REST_AURA })
    if not okb then report("auras.buff_up", bag) return nil end
    P.bag_since = P.bag_since or {}
    if bag ~= true then
        if key ~= nil then P.bag_left[key], P.bag_since[key] = nil, nil end
    elseif key ~= nil and (ucall(m.unit, "is_moving") == true or ucall(m.unit, "is_in_combat") == true) then
        P.bag_left[key] = true
    elseif key ~= nil then
        local t = clock()
        P.bag_since[key] = P.bag_since[key] or t
        if t - P.bag_since[key] > party.BAG_REST_MAX then P.bag_left[key] = true end
    end
    local ids = {}
    local cons = mod("data/consumables")
    if cons then
        for _, list in ipairs({ cons.FOOD_AURA_IDS, cons.DRINK_AURA_IDS }) do
            for _, id in ipairs(type(list) == "table" and list or {}) do ids[#ids + 1] = id end
        end
    end
    local ok, up = true, false
    if #ids > 0 then ok, up = pcall(au.buff_up, m.unit, ids) end
    if not ok then report("auras.buff_up", up) return nil end
    if up == true then return true end
    if bag == true and not (key ~= nil and P.bag_left[key]) then return true end
    if type(au.buff_rows) == "function" then
        local okr, rows = pcall(au.buff_rows, m.unit)
        if okr and type(rows) == "table" then
            for _, b in ipairs(rows) do
                if type(b) == "table" and REST_NAMES[b.buff_name] then return true end
            end
        end
    end
    return false
end
party._member_resting = member_resting

--- Remember each member's last alive spot and, once it is dead, its corpse (the user: "move to the dead party members corpse and
--- remain until the party member is alive"). Only the local player's own corpse can be read from the game
--- (core.game_ui.get_corpse_position), so another member's corpse is where its body was seen.
local function track_bodies(members, now)
    for _, m in ipairs(members) do
        if type(m) == "table" and m.is_self ~= true and m.key ~= nil then
            local seen = observed(m)
            local dead = type(seen) == "table" and seen.dead == true
            if dead then
                if not P.corpses[m.key] then
                    local place
                    if valid(m.unit) and ucall(m.unit, "is_ghost") ~= true then
                        local p = ucall(m.unit, "get_position")
                        if indexable(p) and type(p.x) == "number" and type(p.y) == "number" then
                            place = { x = p.x, y = p.y, z = type(p.z) == "number" and p.z or nil, at = now, source = "body" }
                        end
                    end
                    local alive = P.alive_at[m.key]
                    if not place and alive then place = { x = alive.x, y = alive.y, z = alive.z, at = now, source = "last_alive" } end
                    if not place then
                        local x, y, z, src = position(m)
                        if x then place = { x = x, y = y, z = z, at = now, source = src } end
                    end
                    if place then
                        P.corpses[m.key] = place
                        set_note("Party: " .. tostring(m.name or m.key) .. " died - going to the corpse")
                    end
                end
            elseif type(seen) == "table" and seen.dead == false then
                P.corpses[m.key] = nil
                if valid(m.unit) then
                    local p = ucall(m.unit, "get_position")
                    if indexable(p) and type(p.x) == "number" and type(p.y) == "number" then
                        P.alive_at[m.key] = { x = p.x, y = p.y, z = type(p.z) == "number" and p.z or nil, at = now }
                    end
                end
            end
        end
    end
end
party._track_bodies = track_bodies

local function member_by_key(key)
    for _, m in ipairs(P.members or {}) do
        if type(m) == "table" and m.key == key then return m end
    end
    return nil
end

--- Where a "corpse" / "rest" action (or a leader's "dead" / "rest" wait) walks to: the corpse of a dead member, else the member.
local function gather_place(kind, key)
    if key == nil then return nil end
    if kind == "corpse" or kind == "dead" then
        local c = P.corpses[key]
        if c then return c end
    end
    local m = member_by_key(key)
    if not m then return nil end
    local x, y, z = position(m)
    if not x then return nil end
    return { x = x, y = y, z = z }
end
party._gather_place = gather_place

local function cached(kind, key, now, fn)
    local box = P.cache[kind]
    if not box then box = {} P.cache[kind] = box end
    local c = box[key]
    if c and now - c.at < party.CACHE_GAP and now >= c.at then return c.v end
    local v = fn()
    box[key] = { at = now, v = v }
    return v
end

-- ---- 0.2.88: quest givers that are NPCs OR objects ------------------------------------------------------------------------
-- (user 2026-12-14: "Ensure the Follower turns in quests when following"; follower log 2026-12-14 19:21-20:53: its own step read
-- "turnin 1437" the whole session - Vahlarriel's Search ends at OBJECT 50961 (Polestar_QuestDB finish -50961), and the hand-in and
-- the pickup knew only NPCs (shim.finish_npc / start_npc: nil), so 1437 was never handed in, 1465 (starts at that object) never
-- taken, and the accepts of 1438 (20:08:55) and 1439 (20:52:04) at the next NPCs failed "no window opened".)
--- The giver of quest q on `side` ("start" | "finish"): { kind = "npc" | "object", id, name, spawns } - an NPC first, else an
--- object - or nil (an item start, an unknown quest).
local function giver_of(q, side)
    local shim = mod("data/shim")
    if not shim or type(shim.quest) ~= "function" then return nil end
    local ok, rec = pcall(shim.quest, q)
    if not ok then report("shim.quest", rec) return nil end
    local list = type(rec) == "table" and rec[side] or nil
    if type(list) ~= "table" then return nil end
    for _, kind in ipairs({ "npc", "object" }) do
        for _, e in ipairs(list) do
            if type(e) == "table" and e.kind == kind and type(shim[kind]) == "function" then
                local okn, n = pcall(shim[kind], e.id)
                if not okn then report("shim." .. kind, n) return nil end
                return { kind = kind, id = e.id, name = type(n) == "table" and n.name or nil,
                    spawns = type(n) == "table" and n.spawns or nil }
            end
        end
    end
    return nil
end
party._giver_of = giver_of

--- The live giver in object range of me (80 yd), or nil: an NPC by id / name (quest/npc find), an object by name (the quest
--- engine's own object search, quest/guide find_object with ground givers allowed).
local function find_giver_unit(player, g)
    if type(g) ~= "table" then return nil end
    if g.kind == "object" then
        local guide = mod("quest/guide")
        if not guide or type(guide.find_object) ~= "function" or type(g.name) ~= "string" then return nil end
        local ok, o = pcall(guide.find_object, player, 80, { npc = g.name, target = g.name }, nil, true)
        if not ok then report("guide.find_object", o) return nil end
        return o
    end
    local npc = mod("quest/npc")
    if not npc or type(npc.find) ~= "function" then return nil end
    local ok, u = pcall(npc.find, player, g.id, g.name, nil, 80)
    if not ok then report("npc.find", u) return nil end
    return u
end
party._find_giver_unit = find_giver_unit

--- Walk to the giver; true once it is in reach (4 yd, as npc.at_npc). NPCs keep npc.at_npc; an object is walked to by its
--- position (movement.nav_to) and the walk stopped in reach.
party.OBJECT_REACH = 4
local function at_giver(player, g, unit)
    if g.kind ~= "object" then
        local npc = mod("quest/npc")
        if not npc or type(npc.at_npc) ~= "function" then return nil end
        local ok, at = pcall(npc.at_npc, player, g.id, nil, g.name)
        if not ok then report("npc.at_npc", at) return nil end
        return at == true
    end
    local mv = mod("movement")
    local d = ucall(player, "distance_to", unit)
    if type(d) ~= "number" then return nil end
    if d > party.OBJECT_REACH then
        local p = ucall(unit, "get_position")
        if mv and type(mv.nav_to) == "function" and indexable(p) then
            local ok, err = pcall(mv.nav_to, p)
            if not ok then report("movement.nav_to", err) end
        end
        return false
    end
    if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
    return true
end
party._at_giver = at_giver

local function finish_dist(q, now)
    return cached("finish", q, now, function()
        local fin = giver_of(q, "finish")
        if type(fin) ~= "table" or type(fin.spawns) ~= "table" then return nil end
        local lx, ly = position(P.lead)
        if not lx then return nil end
        local cont = my_continent()
        local best
        for _, s in ipairs(fin.spawns) do
            if type(s) == "table" and type(s.x) == "number" and type(s.y) == "number"
                and (s.map == nil or cont == nil or s.map == cont) then
                local dx, dy = s.x - lx, s.y - ly
                local d = math.sqrt(dx * dx + dy * dy)
                if not best or d < best then best = d end
            end
        end
        return best
    end)
end

-- ---- 0.2.48 (user 2026-12-10): hand-ins near a follower ------------------------------------------------------------------------
--- Yards from (x, y) to quest q's finish NPC: the nearest spawn on my continent, or the live NPC when it is in object range of
--- me (it may have walked off its spawn). nil when unknown.
local function finish_dist_from(q, x, y)
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    local fin = giver_of(q, "finish")
    if type(fin) ~= "table" then return nil end
    local best
    if P.me and valid(P.me.unit) and fin.id then
        local unit = find_giver_unit(P.me.unit, fin)
        if unit then
            local p = ucall(unit, "get_position")
            if indexable(p) and type(p.x) == "number" and type(p.y) == "number" then
                best = math.sqrt((p.x - x) ^ 2 + (p.y - y) ^ 2)
            end
        end
    end
    if best then return best end
    local cont = my_continent()
    for _, s in ipairs(type(fin.spawns) == "table" and fin.spawns or {}) do
        if type(s) == "table" and type(s.x) == "number" and type(s.y) == "number"
            and (s.map == nil or cont == nil or s.map == cont) then
            local d = math.sqrt((s.x - x) ^ 2 + (s.y - y) ^ 2)
            if not best or d < best then best = d end
        end
    end
    return best
end
party._finish_dist_from = finish_dist_from

--- A completed quest in my log whose finish NPC is within C.TURNIN_NEAR of me, not tried lately (plan ctx.turnin_near).
local function turnin_near(now)
    return cached("turnin_near", 0, now, function()
        local mx, my = position(P.me)
        if not mx then return nil end
        for _, h in ipairs(P.holdings or {}) do
            if type(h) == "table" and h.complete == true and h.no_log ~= true and type(h.quest_id) == "number"
                and (P.done["q:" .. tostring(h.quest_id)] or 0) <= now then
                local d = finish_dist_from(h.quest_id, mx, my)
                if d and d <= C.TURNIN_NEAR then return h.quest_id end
            end
        end
        return nil
    end)
end
party._turnin_near = turnin_near

--- One MFParty Q entry: complete ("C", or every objective cur >= max).
local function wire_complete(st)
    if st == "C" then return true end
    if type(st) ~= "table" or #st == 0 then return false end
    for _, o in ipairs(st) do
        if type(o) ~= "table" or type(o[1]) ~= "number" or type(o[2]) ~= "number" or o[1] < o[2] then return false end
    end
    return true
end

--- Does another member hold a completed quest (its MFParty Q lines) whose finish NPC is within C.TURNIN_NEAR of it? true /
--- false; nil when nothing is known (no wire record or position). The leader follows such a member (plan wait "turnin").
local function handing_in(m)
    if type(m) ~= "table" or m.is_self == true or m.key == nil then return nil end
    local rec = wire.get(m.key)
    if type(rec) ~= "table" or type(rec.quests) ~= "table" then return nil end
    local now = clock()
    return cached("handing_in", m.key, now, function()
        local x, y = position(m)
        if not x then return nil end
        for q, st in pairs(rec.quests) do
            if type(q) == "number" and wire_complete(st) then
                local d = finish_dist_from(q, x, y)
                if d and d <= C.TURNIN_NEAR then return true end
            end
        end
        return false
    end)
end
party._handing_in = handing_in

local function targets_near(h, now)
    if type(h) ~= "table" or h.no_log == true then return false end
    return cached("near", h.quest_id, now, function()
        local ok, req = pcall(assist.do_step, h, P.me, P.lead, P.R)
        if not ok then report("assist.do_step", req) end
        if ok and req ~= nil then return true end
        local okt, t = pcall(quests.objective_targets, h)
        if not okt then report("objective_targets", t) return nil end
        local lx, ly = position(P.lead)
        if not lx then return nil end
        local cont = my_continent()
        for _, s in ipairs(type(t) == "table" and type(t.spawns) == "table" and t.spawns or {}) do
            if type(s) == "table" and type(s.x) == "number" and type(s.y) == "number"
                and (s.map == nil or cont == nil or s.map == cont) then
                local dx, dy = s.x - lx, s.y - ly
                if math.sqrt(dx * dx + dy * dy) <= P.R.chase then return true end
            end
        end
        return false
    end)
end

function party.plan_holdings(list)
    local out = {}
    for _, h in ipairs(type(list) == "table" and list or {}) do
        if type(h) == "table" and h.no_log ~= true then
            out[#out + 1] = { quest_id = h.quest_id, mode = h.mode, complete = h.complete == true,
                blocked = h.blocked ~= nil and h.blocked ~= false }
        end
    end
    return out
end

local function holdings(now)
    if P.holdings_at and now >= P.holdings_at and now - P.holdings_at < party.CACHE_GAP then return P.holdings end
    P.holdings_at = now
    local ok, list = pcall(quests.holdings, P.me, P.lead, now)
    if not ok then report("quests.holdings", list) list = {} end
    P.holdings = type(list) == "table" and list or {}
    return P.holdings
end

local function holding_for(q)
    for _, h in ipairs(P.holdings) do
        if h.quest_id == q then return h end
    end
    return nil
end

-- ---- actions ------------------------------------------------------------------------------------------------------------------
--- Arcane Intellect (the class module's list) on members missing it: out of combat, in line of sight, one cast per CHECK s.
--- A member is not asked again for BUFF.GAP s after a cast, BUFF.FAIL s after a failed one.
-- 0.2.86 (user 2026-12-14; log 2026-12-14 18:58-19:13: the level-32 follower cast Arcane Intellect on the level-38 leader 51 times
-- and the client answered "A more powerful spell is already active" 82 times - a retry every 4 s, because cast_safe answers true
-- when the cast is SENT and the refusal comes back as a UI error). The leader's buff is one the name check (Arcane Intellect /
-- Arcane Brilliance) does not know - its own self-buff was refused the same way (smart._upk.check_refusal held it). Now the
-- party cast is held the same way: a "more powerful" refusal (events.since("stronger_at")) within REFUSE_S s of our cast leaves
-- that member alone STRONGER s, and the member's buff names are written to the trail once so the next log names the buff.
function party.buff_refused(now)
    local last = P.buff_last
    if type(last) ~= "table" then return false end
    local ev = mod("events")
    -- the refusal must land inside REFUSE_S s of our cast (a later one is the self-buff upkeep's or another cast's)
    if ev and type(ev.since) == "function" and ev.since("stronger_at", last.t) == true
        and ev.since("stronger_at", last.t + party.BUFF.REFUSE_S) ~= true then
        P.buff_next[last.guid] = now + party.BUFF.STRONGER
        P.buff_last = nil
        local names = {}
        local list = ucall(last.unit, "get_buffs")
        for _, b in ipairs(type(list) == "table" and list or {}) do
            if indexable(b) then
                local okn, n = pcall(function() return b.buff_name end)
                local oki, id = pcall(function() return b.buff_id end)
                if okn and type(n) == "string" then names[#names + 1] = n .. (oki and type(id) == "number" and ("#" .. id) or "") end
            end
        end
        trail("Arcane Intellect (%s) on %s refused - a more powerful spell is active; not cast on it again for %d s. Its buffs: %s",
            tostring(last.spell), tostring(last.name or last.guid), party.BUFF.STRONGER,
            #names > 0 and table.concat(names, ", ") or "unreadable")
        return true
    end
    if now < last.t or now - last.t > party.BUFF.REFUSE_S then P.buff_last = nil end
    return false
end

local function buff_tick(player, me, members, now)
    party.buff_refused(now)
    if P.buff_at and now < P.buff_at and now >= P.buff_at - party.BUFF.CHECK then return false end
    P.buff_at = now + party.BUFF.CHECK
    if ucall(player, "is_in_combat") == true or ucall(player, "is_channeling_or_casting") == true
        or ucall(player, "is_mounted") == true then return false end
    local pw = mod("power")
    if pw and type(pw.mana_pct) == "function" then
        local ok, v = pcall(pw.mana_pct, player)
        if ok and type(v) == "number" and v < party.BUFF.MANA then return false end
    end
    local classes = mod("party/classes")
    local cm = classes and type(classes.get) == "function" and classes.get(me.class) or nil
    if not cm or type(cm.party_buffs) ~= "function" then return false end
    local others = {}
    for _, m in ipairs(members) do
        if not m.is_self then others[#others + 1] = m end
    end
    local ok, list = pcall(cm.party_buffs, me, others)
    if not ok then report("party_buffs", list) return false end
    for _, e in ipairs(type(list) == "table" and list or {}) do
        local guid = e.target_guid or e[2]
        local spell_id = e.spell_id or e[1]
        if type(guid) == "string" and (P.buff_next[guid] or 0) <= now then
            local unit
            for _, m in ipairs(others) do
                if valid(m.unit) and ucall(m.unit, "get_guid") == guid then unit = m.unit break end
            end
            if unit then
                local mv = mod("movement")
                if mv and type(mv.has_los) == "function" and mv.has_los(player, unit) ~= true then
                    P.buff_next[guid] = now + party.BUFF.GAP
                else
                    local izi, sc = mod("common/izi_sdk"), mod("spellcheck")
                    if not izi or type(izi.spell) ~= "function" or not sc or type(sc.cast_safe) ~= "function" then return false end
                    local oks, sp = pcall(izi.spell, spell_id)
                    if not oks then report("izi.spell", sp) return false end
                    local okc, res = pcall(sc.cast_safe, sp, unit, "Arcane Intellect")
                    if not okc then report("cast_safe", res) end
                    if okc and res == true then
                        P.buff_next[guid] = now + party.BUFF.GAP
                        local who
                        for _, m in ipairs(others) do if m.unit == unit then who = m.name break end end
                        P.buff_last = { guid = guid, t = now, unit = unit, spell = spell_id, name = who }   -- 0.2.86
                        set_note("Arcane Intellect on a party member")
                        return true
                    end
                    P.buff_next[guid] = now + party.BUFF.FAIL
                    return false
                end
            end
        end
    end
    return false
end

party._buff_tick = buff_tick                          -- 0.2.86: tests
party._runtime = function() return P end

--- Hand over a kill target to the engine: targeting.set_current(unit, "kill") unless it is already the current kill.
local function set_kill(unit)
    local guid = ucall(unit, "get_guid")
    local st = mod("state")
    local t = st and st.target or nil
    if type(t) == "table" and t.kind == "kill" and guid ~= nil and t.guid == guid then return end
    local tg = mod("targeting")
    if tg and type(tg.set_current) == "function" then
        local ok, err = pcall(tg.set_current, unit, "kill")
        if not ok then report("set_current", err) end
    end
end

--- The leader's target as the preferred one; cleared when it changes or is lost.
local function update_preferred(target)
    local tg = mod("targeting")
    if not tg or type(tg.set_preferred) ~= "function" then return end
    local guid = target and ucall(target, "get_guid") or nil
    if guid == P.preferred_guid then return end
    if P.preferred_guid ~= nil then pcall(tg.set_preferred, nil) end
    P.preferred_guid = nil
    if guid ~= nil then
        local ok, err = pcall(tg.set_preferred, target)
        if not ok then report("set_preferred", err) return end
        P.preferred_guid = guid
    end
end

--- A quest task of this follower that has started (accept / hand-in / quest object): while it runs the plan keeps the follower
--- on it instead of following (party/plan ctx.busy), at most C.BUSY_MAX s (then the task is left alone for TURNIN_DONE s).
local function set_busy(action, q, now)
    local b = P.busy
    if b and b.action == action and b.quest == q then return end
    P.busy = { action = action, quest = q, since = now }
end

local function clear_busy(q)
    if P.busy and (q == nil or P.busy.quest == q) then P.busy = nil end
end

local function read_busy(now)
    local b = P.busy
    if not b then return nil end
    if now - b.since > C.BUSY_MAX then
        if b.action ~= "do" then P.done[(b.action == "accept" and "a:" or "q:") .. tostring(b.quest)] = now + party.TURNIN_DONE end
        P.busy = nil
        return nil
    end
    return b
end

--- Yards from the leader to the nearest spawn of a record on my continent, nil when unknown.
local function spawn_dist_from_leader(spawns)
    if type(spawns) ~= "table" then return nil end
    local lx, ly = position(P.lead)
    if not lx then return nil end
    local cont = my_continent()
    local best
    for _, sp in ipairs(spawns) do
        if type(sp) == "table" and type(sp.x) == "number" and type(sp.y) == "number"
            and (sp.map == nil or cont == nil or sp.map == cont) then
            local dx, dy = sp.x - lx, sp.y - ly
            local d = math.sqrt(dx * dx + dy * dy)
            if not best or d < best then best = d end
        end
    end
    return best
end

--- The start NPC of a quest: { id, name, spawns } or nil (an object / item start, or an unknown quest).
local function start_npc(q)
    return giver_of(q, "start")                        -- 0.2.88: an object start too (quest 1465, object 50961)
end

--- A quest the leader holds that I do not, whose start NPC stands within ranges(L).turnin of the leader: the first one not
--- tried lately. nil = none. (Cached for CACHE_GAP s with the other readers.)
local function pickup(now)
    return cached("pickup", 0, now, function()
        local okm, ids = pcall(quests.missing, P.me, P.lead, now)
        if not okm then report("quests.missing", ids) return nil end
        for _, q in ipairs(ids) do
            if (P.done["a:" .. tostring(q)] or 0) <= now then
                local g = start_npc(q)
                local d = g and spawn_dist_from_leader(g.spawns) or nil
                if d and d <= P.R.turnin then return q end
            end
        end
        return nil
    end)
end

--- 0.2.46 (log 2026-12-10 20:22:56-20:23:16): a hand-in NPC that walks (Kinelory, an escort) stood 41 yd from the leader; the
--- follower walked at it (the walk failed every time), then back towards the leader, once a second for 20 s while the leader
--- waited. An accept / hand-in happens only "where the leader stands": an NPC farther than ranges(L).turnin + NPC_REACH from the
--- leader is left alone for TURNIN_DONE s. nil distance (a position unread) does not block.
party.NPC_REACH = 5
local function npc_off_leader(unit)
    local lx, ly = position(P.lead)
    if not lx then return false end
    local p = ucall(unit, "get_position")
    if type(p) ~= "table" and type(p) ~= "userdata" then return false end
    local okp, nx, ny = pcall(function() return p.x, p.y end)
    if not okp or type(nx) ~= "number" or type(ny) ~= "number" then return false end
    local dx, dy = nx - lx, ny - ly
    return math.sqrt(dx * dx + dy * dy) > P.R.turnin + party.NPC_REACH
end
party._npc_off_leader = npc_off_leader

--- 0.2.48: is this NPC within C.TURNIN_NEAR of me? false when a position cannot be read.
local function npc_near_me(unit)
    local mx, my = position(P.me)
    if not mx then return false end
    local p = ucall(unit, "get_position")
    if type(p) ~= "table" and type(p) ~= "userdata" then return false end
    local okp, nx, ny = pcall(function() return p.x, p.y end)
    if not okp or type(nx) ~= "number" or type(ny) ~= "number" then return false end
    return math.sqrt((nx - mx) ^ 2 + (ny - my) ^ 2) <= C.TURNIN_NEAR
end
party._npc_near_me = npc_near_me

--- Accept a quest at its start NPC (where the leader stands). true while it acts.
local function accept(player, q, now)
    local key = "a:" .. tostring(q)
    if (P.done[key] or 0) > now then clear_busy(q) return false end
    local npc = mod("quest/npc")
    local g = npc and start_npc(q) or nil
    if not g then clear_busy(q) return false end
    local unit = find_giver_unit(player, g)
    if not unit then clear_busy(q) return false end
    if npc_off_leader(unit) then P.done[key] = now + party.TURNIN_DONE clear_busy(q) return false end
    if not owner.claim("interact", now) then return true end
    set_busy("accept", q, now)
    local at = at_giver(player, g, unit)
    if at == nil then clear_busy(q) return false end
    if at ~= true then
        set_note(g.kind == "object" and "Walking to the quest object" or "Walking to the quest giver")
        return true
    end
    local okt, res = pcall(npc.accept, player, q, g.name, g.kind == "npc" and g.id or nil, unit)
    if not okt then report("npc.accept", res) P.done[key] = now + party.TURNIN_DONE clear_busy(q) return false end
    if res ~= nil then P.done[key] = now + party.TURNIN_DONE clear_busy(q) end
    set_note("Accepting a quest")
    return true
end

--- A hand-in at the quest's finish NPC (only where the leader stands). true while it acts.
local function turnin(player, q, now)
    local key = "q:" .. tostring(q)
    if (P.done[key] or 0) > now then clear_busy(q) return false end
    local npc = mod("quest/npc")
    if not npc then return false end
    local fin = giver_of(q, "finish")                  -- 0.2.88: an NPC or an object (quest 1437 ends at object 50961)
    if type(fin) ~= "table" then return false end
    local unit = find_giver_unit(player, fin)
    if not unit then clear_busy(q) return false end
    -- 0.2.48: a finish NPC within C.TURNIN_NEAR of me is handed in at too (the leader follows me there)
    if npc_off_leader(unit) and not npc_near_me(unit) then P.done[key] = now + party.TURNIN_DONE clear_busy(q) return false end
    if not owner.claim("interact", now) then return true end
    set_busy("turnin", q, now)
    local at = at_giver(player, fin, unit)
    if at == nil then clear_busy(q) return false end
    if at ~= true then
        set_note(fin.kind == "object" and "Walking to the quest's finish object" or "Walking to the quest's finish NPC")
        return true
    end
    local okt, res = pcall(npc.turn_in, player, q, fin.name, fin.kind == "npc" and fin.id or nil, unit)
    if not okt then report("npc.turn_in", res) P.done[key] = now + party.TURNIN_DONE clear_busy(q) return false end
    if res ~= nil then P.done[key] = now + party.TURNIN_DONE clear_busy(q) end
    set_note("Handing in a shared quest")
    return true
end

--- A loot / interact request from assist.do_step, remembered per object. true while it acts.
local function do_object(req, now, q)
    local thing = req.kind == "interact" and req.object or req.unit
    local guid = ucall(thing, "get_guid") or tostring(thing)
    local key = req.kind .. ":" .. tostring(guid)
    if (P.done[key] or 0) > now then clear_busy(q) return false end
    if req.kind == "loot" then
        local loot = mod("loot")
        if loot and type(loot.note_kill) == "function" then
            local ok, err = pcall(loot.note_kill, thing)
            if not ok then report("loot.note_kill", err) end
        end
        P.done[key] = now + party.LOOT_DONE
        return false                                      -- loot.lua walks and loots in its own (earlier) tick step
    end
    if not owner.claim("interact", now) then return true end
    local mv = mod("movement")
    if not mv or type(mv.interact) ~= "function" then return false end
    set_busy("do", q, now)
    local ok, sent = pcall(mv.interact, thing)
    if not ok then report("interact", sent) P.done[key] = now + party.INTERACT_DONE clear_busy(q) return false end
    if sent == true then P.done[key] = now + party.INTERACT_DONE clear_busy(q) end
    set_note("Party: quest object")
    return true
end

--- ALLY ASSIST (user, 2026-12-05: "If Leader is not in combat and a party member is in combat, then attack the enemy target"):
--- while the leader is KNOWN to be out of combat, the target of the first other member (never the leader, never me) that is in
--- combat, through assist.preferred_target(me, member, R) - the same guards as the leader's target (a living enemy I can attack,
--- near me and near that member, never while a mob already attacks me). Unknown combat state of the leader = nothing.
--- 0.2.56: the party's one focus target (party/assist party_focus): an enemy attacking any member, the leader's choice first.
local function party_focus(me, members, lead)
    local ok, t, n = pcall(assist.party_focus, me, members, lead, P.R)
    if not ok then report("assist.party_focus", t) return nil, 0 end
    return t, n or 0
end
party._party_focus = party_focus

--- 0.2.64 (user 2026-12-11: "the Follower should let the Leader choose the enemy targets. If the Follower is attacked then the
--- Leader should attack the target attacking the follower"): am I the leader? Then a mob on a follower is my target
--- (assist.leader_choice: keep my own when it is one, else protect the follower in the most danger). A follower takes the
--- leader's current target (assist.follower_choice), else the party focus. One trail line per change of choice.
local function is_leading(me, lead)
    return type(me) == "table" and type(lead) == "table" and lead.key ~= nil and lead.key == me.key
end
party._is_leading = is_leading

local function said_choice(who, u, why)
    local g = tostring(ucall(u, "get_guid"))
    if P.choice_said == who .. g .. tostring(why) then return end
    P.choice_said = who .. g .. tostring(why)
    trail("party target (%s): %s - %s", who, tostring(ucall(u, "get_name")), tostring(why))
end

local function leader_target(me, members)
    local ok, t, why = pcall(assist.leader_choice, me, members, P.R)
    if not ok then report("assist.leader_choice", t) return nil end
    if t ~= nil then said_choice("leader", t, why == "keep" and "keeps the enemy on a follower" or "protects the follower") end
    return t
end
party._leader_target = leader_target

local function follower_target(me, lead, members)
    local ok, t, why = pcall(assist.follower_choice, me, lead, members, P.R)
    if not ok then report("assist.follower_choice", t) return nil end
    if t ~= nil then said_choice("follower", t, why == "leader" and "the leader's target" or "no leader target - party focus") end
    return t
end
party._follower_target = follower_target

local function ally_target(player, me, lead, members)
    if type(me) ~= "table" or type(lead) ~= "table" or type(members) ~= "table" then return nil end
    -- 0.2.56 (log 2026-12-11 17:04:04-17:04:50: the leader was in combat after its own kill, this returned nil, and it walked
    -- to loot 5 yd from the follower that 3 enemies were killing): the party focus first, whatever my own combat state; the
    -- 0.2.45 "the leader helps only out of combat" gate is gone
    if is_leading(me, lead) then                              -- 0.2.64: the leader defends a follower first
        local lt = leader_target(me, members)
        if lt ~= nil then return lt end
    end
    local focus = party_focus(me, members, lead)
    if focus ~= nil then return focus end
    for _, m in ipairs(members) do
        if type(m) == "table" and m ~= me and m ~= lead and m.is_self ~= true and m.online ~= false and in_combat(m) == true then
            local ok, t = pcall(assist.preferred_target, me, m, P.R, true)
            if not ok then report("assist.ally_target", t)
            elseif t ~= nil then return t end
            -- 0.2.39: else the nearest enemy attacking that member (it fights one mob while another hits it)
            local oka, a = pcall(assist.attacker_of, me, m, P.R)
            if not oka then report("assist.attacker_of", a)
            elseif a ~= nil then return a end
        end
    end
    return nil
end

--- Leader unknown (hold): the party still fights ONE target - the target of the first member that is in combat.
local function hold_target(me, members)
    if type(me) ~= "table" or type(members) ~= "table" then return nil end
    local focus = party_focus(me, members, nil)               -- 0.2.56: an enemy attacking any member first
    if focus ~= nil then return focus end
    for _, m in ipairs(members) do
        if type(m) == "table" and m ~= me and m.is_self ~= true and m.online ~= false and in_combat(m) == true then
            local ok, t = pcall(assist.preferred_target, me, m, P.R, true)
            if not ok then report("assist.hold_target", t)
            elseif t ~= nil then return t end
        end
    end
    return nil
end

--- The combat leash (see the header): drop an unengaged kill target farther than ranges(L).chase from the leader.
local function leash_kill(lead)
    local st = mod("state")
    local t = st and st.target or nil
    if type(t) ~= "table" or t.kind ~= "kill" or not valid(t.unit) then return end
    if type(lead) ~= "table" or not valid(lead.unit) then return end
    local tg = mod("targeting")
    if not tg or type(tg.engaged) ~= "function" or type(tg.set_current) ~= "function" then return end
    local oke, engaged = pcall(tg.engaged, t.unit)
    if not oke then report("targeting.engaged", engaged) return end
    if engaged ~= false then return end
    local dl = ucall(lead.unit, "distance_to", t.unit)
    if type(dl) ~= "number" or dl <= P.R.chase then return end
    -- 0.2.51 (log 2026-12-11 14:22:36: "target too far from the leader - not chased" in the 7-enemy fight that killed both): an
    -- enemy whose target is a party member is never dropped - it is in the party's fight wherever it stands
    local tt = ucall(t.unit, "get_target")
    if valid(tt) then
        local tg_guid = ucall(tt, "get_guid")
        for _, m in ipairs(P.members or {}) do
            if type(m) == "table" and valid(m.unit) and tg_guid ~= nil and ucall(m.unit, "get_guid") == tg_guid then return end
        end
    end
    local ok, err = pcall(tg.set_current, nil)
    if not ok then report("set_current", err) return end
    set_note("Party: target too far from the leader - not chased")
end

-- ---- 0.2.49: the catch-up (party/catchup) -------------------------------------------------------------------------------------
-- 0.2.16's follower_travel (the follower's own Polestar route legs to the shared step, beyond 500 yd) is replaced: the follower
-- now goes to the LEADER'S POSITION the quickest way (walk / AXIOM trip / flight / Hearthstone / Mage teleport), and that from
-- 200 yd (user 2026-12-11). Logs 2026-12-11 07:48-08:06 / 09:36-10:16: the leader teleported to Ironforge and later sailed to
-- Auberdine; the follower walked 1000-4800 yd behind, followed the ship into the sea and drowned, then stood in Hillsbrad for
-- 30 minutes under the note "with the leader".

--- My continent (gamever.continent_of: the player's map, then the nearest flight point's continent), nil when unknown.
local function continent_here(pos)
    local gv = mod("gamever")
    if gv and type(gv.continent_of) == "function" then
        local ok, c = pcall(gv.continent_of, pos)
        if not ok then report("gamever.continent_of", c) elseif type(c) == "number" then return c end
    end
    return my_continent()                              -- core.get_instance_id(): the same 0 / 1 / 530 ids
end

--- A member's world place for the catch-up: { x, y, z|nil, c|nil } (c = its continent: mine for a unit in object range, else the
--- UiMap's continent from gamever.continent_of_uimap, else get_world_pos_from_map_pos's non-zero answer).
local function catch_locate(m)
    local loc = locator():locate(m)
    if not loc then return nil end
    local c = nil
    if loc.source == "unit" then
        c = continent_here({ x = loc.x, y = loc.y, z = loc.z })
    else
        local gv = mod("gamever")
        if gv and type(gv.continent_of_uimap) == "function" and type(loc.map_id) == "number" then
            local ok, v = pcall(gv.continent_of_uimap, loc.map_id)
            if ok and type(v) == "number" then c = v end
        end
        if c == nil and type(loc.continent) == "number" and loc.continent ~= 0 then c = loc.continent end
        -- an answer of 0 is the Eastern Kingdoms or "unknown": it counts as mine when I am in the Eastern Kingdoms too (as
        -- same_continent does for the follow walk)
        if c == nil and loc.continent == 0 and continent_here(nil) == 0 then c = 0 end
    end
    return { x = loc.x, y = loc.y, z = loc.z, c = c }
end
party._catch_locate = catch_locate

local function catch_module()
    if not P.K then P.K = catchup.new(catchup.bind(catch_locate)) end
    return P.K
end
party._catch_module = catch_module

--- Straight yards from me to the leader for the plan (ctx.leader_far): across map ids too (world coordinates), math.huge on
--- another known continent, nil when either place is unknown.
local function leader_far_yd(me, lead)
    if type(me) ~= "table" or type(lead) ~= "table" or not valid(me.unit) then return nil end
    local p = ucall(me.unit, "get_position")
    if not indexable(p) or type(p.x) ~= "number" or type(p.y) ~= "number" then return nil end
    local t = catch_locate(lead)
    if not t then return nil end
    local mine = continent_here({ x = p.x, y = p.y, z = p.z })
    if mine ~= nil and t.c ~= nil and mine ~= t.c then return math.huge end
    local dx, dy = p.x - t.x, p.y - t.y
    return math.sqrt(dx * dx + dy * dy)
end
party._leader_far_yd = leader_far_yd

--- The plan left "catchup": stop the catch-up's own walk / trip (never a ride) and forget it.
local function end_catchup()
    if P.catching and P.K then
        local ok, err = pcall(P.K.release, P.K)
        if not ok then report("catchup.release", err) end
    end
    P.catching = false
end

-- ---- 0.2.85: the leader's ship / tram / lift trip or flight (party/ride) -----------------------------------------------------------
local function ride_module()
    if not P.RD then P.RD = ride.new(ride.bind()) end
    return P.RD
end
party._ride_module = ride_module

--- Stop a ride of ours that is still on foot (a ride on a deck goes on) and forget it.
local function end_ride()
    if P.RD then
        local ok, err = pcall(P.RD.release, P.RD)
        if not ok then report("ride.release", err) end
    end
end

--- main.lua ends its update before party.tick while an AXIOM trip or a flight runs: a LEADER still whispers its trip line.
function party.trip_pump()
    if not P.active or type(P.me) ~= "table" or type(P.lead) ~= "table" then return false end
    if P.lead.key ~= P.me.key then
        -- a follower on its ride: the leader's line gone, a trip still on foot is stopped (a ride on a deck goes on)
        if P.RD then
            local ok, err = pcall(P.RD.watch, P.RD, P.lead, clock())
            if not ok then report("ride.watch", err) end
        end
        return false
    end
    local pc = mod("party/pchat")
    if not pc or type(pc.trip_pump) ~= "function" then return false end
    local ok, err = pcall(pc.trip_pump, clock())
    if not ok then report("pchat.trip_pump", err) return false end
    return true
end

local function act_follower(player, d, me, lead, members, now)
    local qe = mod("quest/engine")
    if d.action == "recover" then
        stop_own_follow()
        set_note("Dead - recovering")
        return true
    end
    if d.action == "hold" then
        -- the leader is unknown: defend, never follow anyone and never run the guide
        local focus = hold_target(me, members)
        update_preferred(focus)
        if focus ~= nil then set_kill(focus) end
        if qe and type(qe.party_fight) == "function" and qe.party_fight(player, focus and "Party: assisting" or "Party: defending", focus) == true then
            owner.claim("combat", now)
            stop_own_follow()
            return true
        end
        owner.release("combat")
        stop_own_follow()
        if P.F then P.F:reset() end
        set_note("Party: " .. tostring(d.reason))
        return true
    end
    -- Phase 3 (D7): the leader's party chat command in force (party/pchat): wait / stop hold me here (defending), come follows
    local ck = party.chat_cmd(now)
    if ck == "wait" or ck == "stop" then
        stop_own_follow()
        if P.F then P.F:reset() end
        if qe and type(qe.party_fight) == "function" and qe.party_fight(player, "Party: defending") == true then
            owner.claim("combat", now)
            return true
        end
        owner.release("combat")
        set_note("Party: the leader said " .. ck)
        return true
    end
    if ck == "come" and d.action ~= "follow" and d.action ~= "catchup" and d.action ~= "corpse" then
        d = { role = d.role, action = "follow", reason = "the leader said come" }
    end
    -- Phase 3 (D7): "Follower: follow the leader" off - this client quests on its own guide (the party's fights still help)
    if not party.opt("fol_follow") then
        follower_cleanup()
        return false
    end
    leash_kill(lead)

    -- the kill target: 0.2.56 the party focus (an enemy attacking any member, the leader's target first), then the leader's
    -- target (its pull), else the "do" kill request
    -- 0.2.64: the LEADER chooses - its current target first, even while a mob hits me (the leader comes to my attacker,
    -- assist.leader_choice), else the party focus
    local target = party.opt("fol_assist") and follower_target(me, lead, members) or nil    -- Phase 3: Party tab box
    if target == nil then
        -- 0.2.39 (user: "attack the enemy target or targets attacking the party member"): a mob hitting the leader that the
        -- leader has not targeted (no target, a friendly NPC, a quest object)
        local oka, a = pcall(assist.attacker_of, me, lead, P.R)
        if not oka then report("assist.attacker_of", a) else target = a end
    end
    if target == nil then target = ally_target(player, me, lead, members) end
    update_preferred(target)
    local req
    if d.action == "do" then
        local h = holding_for(d.target_quest)
        if h and h.no_log ~= true then
            local ok, r = pcall(assist.do_step, h, me, lead, P.R)
            if not ok then report("assist.do_step", r) end
            req = ok and r or nil
        end
    end
    local kill = target           -- the leader's target (or a fighting member's); a follower picks no kill of its own
    if kill then set_kill(kill) end

    -- FIGHT FIRST, every tick: the engine's fight_back (defend, keep the kill target, finish the fight)
    local fought = false
    if qe and type(qe.party_fight) == "function" then
        fought = qe.party_fight(player, target and "Party: assisting" or (kill and "Party: quest kill" or "Party: defending"), target) == true
    end
    if fought then
        owner.claim("combat", now)
        if P.walk then stop_own_follow() if P.F then P.F:finished() end end
        return true
    end
    owner.release("combat")

    local F = follower_module()
    -- 0.2.45: a dead member's corpse / a resting member - within C.GATHER_WITHIN of it, at any distance, and stay
    if d.action == "corpse" or d.action == "rest" then
        owner.release("interact")
        local place = gather_place(d.action, d.target_key)
        if place then
            dispatch(F:approach(me, place, now, C.GATHER_WITHIN, C.GATHER_GOAL), now, "Party: walking to the member")
            set_note(d.action == "corpse" and "Party: at the dead member's corpse until it is alive"
                or "Party: with the resting member (within 5 yd)")
        else
            set_note("Party: " .. tostring(d.reason) .. " - place unknown, holding")
        end
        return true
    end
    -- 0.2.85 (user 2026-12-14; log 2026-12-12 09:19: the follower's move_to toward the leader on the ship's deck ended "nearest
    -- reachable floor reached" on the dock): the leader rides a ship / zeppelin / the tram / a lift or flies - the follower takes
    -- the same AXIOM trip (AXIOM boards the same transport) or the flight to the same landing, at any distance (party/ride)
    do
        local RD = ride_module()
        local ok, owns = pcall(RD.tick, RD, player, lead, now)
        if not ok then
            report("ride.tick", owns)
        elseif owns == true then
            if P.walk then stop_own_follow() if P.F then P.F:finished() end end
            owner.release("interact")
            if P.catching then end_catchup() end
            return true
        end
    end
    if d.action == "catchup" then
        -- 0.2.49: the quickest way to the leader's position (party/catchup); our follow walk is stopped first
        if P.walk then stop_own_follow() if P.F then P.F:finished() end end
        owner.release("interact")
        P.catching = true
        local K = catch_module()
        local ok, owns = pcall(K.tick, K, player, lead, now)
        if not ok then report("catchup.tick", owns) end
        return true
    end
    end_catchup()
    if (d.action == "follow" or d.action == "assist") and party.floor_gap(me, lead, now) then
        -- 0.2.71: the leader is on a floor the walk cannot reach - stand at this floor until it comes down or moves on
        if P.walk then stop_own_follow() if P.F then P.F:finished() end end
        set_note("Party: the leader is on a floor I cannot reach - waiting here")
        if d.action == "follow" then return true end
    end
    if d.action == "follow" then
        owner.release("interact")
        dispatch(F:step(d, me, lead, now), now, "Party: following the leader (" .. tostring(d.reason) .. ")")
        return true
    end
    if d.action == "accept" and accept(player, d.target_quest, now) then return true end
    if d.action == "turnin" and turnin(player, d.target_quest, now) then return true end
    if req and req.kind ~= "kill" and do_object(req, now, d.target_quest) then return true end
    if d.action == "accept" or d.action == "turnin" or d.action == "do" then clear_busy(d.target_quest) end
    owner.release("interact")
    if buff_tick(player, me, members, now) then return true end
    -- 0.2.49 (log 2026-12-11 05:26: the leader died fighting 6 yd away while this follower, its target "out of sight - marked
    -- unreachable", sight-walked and never fought): a leader in combat whose enemy I cannot fight from here - walk to the
    -- leader (within GATHER_WITHIN), where its attackers are in my sight and reach
    -- 0.2.81 (user 2026-12-13: after Blink "never run back toward the enemy target"): while the after-Blink hold runs
    -- (movement/locks Lk.after_blink: the blinked-from enemy alive, the Mage in combat) no party walk - not to the fighting
    -- leader, not the follow step - the fight goes on from where the Blink landed
    do
        local Lk = package.loaded["movement/locks"]
        if type(Lk) == "table" and type(Lk.after_blink) == "function" and Lk.after_blink() then
            stop_own_follow()
            if qe and type(qe.party_fight) == "function" and qe.party_fight(player, "Party: after Blink - casting from here") == true then
                owner.claim("combat", now)
                return true
            end
            set_note("Party: after Blink - casting from here")
            return true
        end
    end
    if in_combat(lead) == true then
        local x, y, z = position(lead)
        if x then
            dispatch(F:approach(me, { x = x, y = y, z = z }, now, C.GATHER_WITHIN, C.GATHER_GOAL), now,
                "Party: to the fighting leader")
            set_note("Party: to the fighting leader")
            return true
        end
    end
    -- assist: stay near the leader (party/follow: walk beyond 15 yd to 4 yd short of it)
    local dl = dist(me, lead)
    -- 0.2.49 (logs 2026-12-11: "with the leader" x184 with the leader 100-4800 yd away): the note says the real distance.
    -- 0.2.51 (logs 2026-12-11 14:14-14:18: "walking to the leader" and "with the leader" written in one tick, ~400 times): one
    -- note per tick - walking when this tick sent or keeps a walk, else "with the leader"
    local walking_note = type(dl) == "number" and string.format("Party: walking to the leader (%.0f yd)", dl)
        or "Party: walking to the leader"
    if party.floor_gap(me, lead, now) then return true end           -- 0.2.71: the note is set by the tick above
    local walked = dispatch(F:step({ role = "follower", action = "follow" }, me, lead, now), now, walking_note)
    if walked ~= true and not (P.walk ~= nil and F.pending == true) then
        set_note(type(dl) == "number" and dl > P.R.far and walking_note or "Party: with the leader")
    end
    return true
end

--- THE LEADER'S STEP (user 2026-12-05, "Leader's step shared"): a follower reads the leader's Polestar guide id and live step (MFParty
--- G line, at most MIRROR_AGE s old) and hands them to quest/polestar, which lets the quest engine do THAT step with this
--- character's own Polestar goals. Anyone else (leader, solo, no fresh line) clears it.
local MIRROR_AGE = 120
local function sync_mirror(role, lead, now)
    local ps = mod("quest/polestar")
    if not ps or type(ps.set_mirror) ~= "function" then return end
    local gid, step
    -- 2026-12-05 (user: "Follower should always follow party leader, attacking the targets the leader attacks"): a follower never
    -- runs the quest engine on the leader's step; the mirror stays off (the G line is still published by MFParty 0.3.0).
    if false and role == "follower" and type(lead) == "table" and lead.key ~= nil then
        local rec = wire.get(lead.key)
        if type(rec) == "table" and rec.guide_id and rec.step and type(rec.step_at) == "number" and now - rec.step_at <= MIRROR_AGE then
            gid, step = rec.guide_id, rec.step
        end
    end
    local ok, err = pcall(ps.set_mirror, gid, step)
    if not ok then report("polestar.set_mirror", err) end
end

local function act(player, d, me, lead, members, now)
    set_pull(d.role == "leader")
    if d.action ~= "catchup" then end_catchup() end
    sync_mirror(d.role, lead, now)
    if d.role == "solo" then
        follower_cleanup()
        return false
    end
    if d.role == "leader" then
        -- 0.2.45: a "dead" / "rest" wait walks to the corpse / the resting member (party/plan target_key)
        local gathering = d.action == "wait" and d.target_key ~= nil and d.reason ~= "follower in combat"
        local ally = ally_target(player, me, lead, members)
        if ally ~= nil then
            -- a member fights and I am idle: help it (the engine's fight), then the plan resumes
            stop_own_follow()
            if P.F then P.F:reset() end
            update_preferred(ally)
            set_kill(ally)
            local qe = mod("quest/engine")
            if qe and type(qe.party_fight) == "function" and qe.party_fight(player, "Party: helping a member", ally) == true then
                owner.claim("combat", now)
                if own_walk() then
                    local mv = mod("movement")
                    local okn, err = pcall(mv.nav_stop)
                    if not okn then report("nav_stop", err) end
                end
                set_note("Party: helping a member")
                return true
            end
            owner.release("combat")
        elseif not gathering then
            follower_cleanup()
        end
        -- Phase 3 (D7): "Leader: wait for followers" off - no wait (a follower in combat is still helped)
        if d.action == "wait" and d.reason ~= "follower in combat" and not party.opt("lead_wait") then
            if buff_tick(player, me, members, now) then return true end
            return false
        end
        if d.action == "wait" then
            -- the fight first: a fight closing on its target is never stopped by the wait
            local qe = mod("quest/engine")
            if qe and type(qe.party_fight) == "function" and qe.party_fight(player, "Party: defending") == true then return true end
            -- 0.2.49 (user 2026-12-11: "If the Leader is NOT in combat and the Follower is in combat the Leader should ALWAYS
            -- assist the Follower ... the leader should path to the Follower and assist the Follower before resuming"): no attacker
            -- of the follower in my reach (ally_target above found none) - walk to the follower; its attackers come into reach
            if d.reason == "follower in combat" and d.target_key ~= nil then
                local fm = member_by_key(d.target_key)
                local fx, fy, fz = position(fm)
                if fx then
                    if own_walk() and not walk_is_ours() then
                        local mv = mod("movement")
                        local ok, err = pcall(mv.nav_stop)
                        if not ok then report("nav_stop", err) end
                    end
                    dispatch(follower_module():approach(me, { x = fx, y = fy, z = fz }, now, C.HELP_WITHIN, C.HELP_WITHIN - 2), now,
                        "Leader: to the fighting follower")
                    set_note("Leader: to the fighting follower")
                    return true
                end
            end
            -- 0.2.51 (log 2026-12-11 14:30:41: the leader waited 23 s for its resting follower at 80% health / 65% mana without
            -- eating or drinking): below C.REST_WITH % health or mana the leader rests too (resting.request_full, once)
            if d.reason == "follower resting" then
                local rs = mod("resting")
                if rs and type(rs.request_full) == "function"
                    and not (type(rs.full_requested) == "function" and rs.full_requested() == true) then
                    local h, mx = ucall(player, "get_health"), ucall(player, "get_max_health")
                    local hp = (type(h) == "number" and type(mx) == "number" and mx > 0) and (h / mx * 100) or nil
                    local mp
                    local pw = mod("power")
                    if pw and type(pw.mana_pct) == "function" then
                        local okm, v = pcall(pw.mana_pct, player)
                        if okm and type(v) == "number" then mp = v end
                    end
                    if (hp and hp < C.REST_WITH) or (mp and mp < C.REST_WITH) then
                        local okr, err = pcall(rs.request_full, "resting with the follower")
                        if not okr then report("request_full", err) end
                    end
                end
            end
            local place = gathering and gather_place(d.reason == "follower dead" and "dead" or "rest", d.target_key) or nil
            if place then
                if own_walk() and not walk_is_ours() then
                    local mv = mod("movement")
                    local ok, err = pcall(mv.nav_stop)
                    if not ok then report("nav_stop", err) end
                end
                -- 0.2.48: a follower handing in is followed to within my leash (its goal distance), not 5 yd
                local handin = d.reason == "follower handing in"
                dispatch(follower_module():approach(me, place, now, handin and P.R.leash or C.GATHER_WITHIN,
                    handin and P.R.goal or C.GATHER_GOAL), now, handin and "Leader follows: follower handing in a quest"
                    or ("Leader waits: " .. tostring(d.reason)))
                set_note(handin and "Leader follows: follower handing in a quest"
                    or ("Leader waits: " .. tostring(d.reason) .. " (within 5 yd)"))
                return true
            end
            if own_walk() then
                local mv = mod("movement")
                local ok, err = pcall(mv.nav_stop)
                if not ok then report("nav_stop", err) end
            end
            buff_tick(player, me, members, now)
            set_note("Leader waits: " .. tostring(d.reason))
            return true
        end
        if buff_tick(player, me, members, now) then return true end
        -- 0.2.95 (audit L1): hand-overs to a member behind on the guide failed - wait at my step (party/stepsync.hold_for)
        local okh, held = pcall(stepsync.hold_for, now)
        if not okh then report("stepsync.hold_for", held) held = nil end
        if held and party.opt("step_lead") then
            local qe = mod("quest/engine")
            if qe and type(qe.party_fight) == "function" and qe.party_fight(player, "Party: defending") == true then return true end
            if own_walk() then
                local mv = mod("movement")
                local ok, err = pcall(mv.nav_stop)
                if not ok then report("nav_stop", err) end
            end
            set_note("Leader waits: " .. tostring(held) .. " is behind on the guide (the lead hand-over did not take effect)")
            return true
        end
        return false
    end
    return act_follower(player, d, me, lead, members, now)
end

-- ---- the tick -----------------------------------------------------------------------------------------------------------------
-- 0.2.69 (log 2026-12-11 21:56:54 "Leader waits: follower far", 21:57:06 "Teleport: Ironforge cast", 21:58:22 a flight to Refuge
-- Pointe: the follower was left 3527 yd behind): travelgate.lua holds the LEADER's teleport / Hearthstone / flight while an online
-- member is farther than HOP_GATHER yd (or at no known distance), at most HOP_HOLD_MAX s per hop; then it goes and says so. The
-- followers walk in meanwhile (the ordinary follow / catch-up), and leave right behind it.
party.HOP_GATHER = 50
party.HOP_HOLD_MAX = 120
party._hop = { key = nil, since = nil, seen = nil, said = false, gone = false }
function party.hop_gate(kind, name)
    local d = P.decision
    if not P.active or type(d) ~= "table" or d.role ~= "leader" or type(P.me) ~= "table" then return nil end
    local far, far_yd = nil, nil
    for _, m in ipairs(type(P.members) == "table" and P.members or {}) do
        if type(m) == "table" and m.is_self ~= true and m.key ~= P.me.key and m.online ~= false then
            local yd = dist(P.me, m)
            if yd == nil or yd > party.HOP_GATHER then far, far_yd = far or m, far_yd or yd end
        end
    end
    local h, now = party._hop, clock()
    local key = tostring(kind) .. "|" .. tostring(name)
    if not far then
        if h.key == key and h.said then trail("travel gate: the party is together - %s %s goes", tostring(kind), tostring(name)) end
        party._hop = { key = nil, since = nil, seen = nil, said = false, gone = false }
        return nil
    end
    if h.key ~= key or not h.since or now < h.since or now - (h.seen or now) > 30 then
        h = { key = key, since = now, seen = now, said = false, gone = false }
        party._hop = h
    end
    h.seen = now
    if now - h.since >= party.HOP_HOLD_MAX then
        if not h.gone then
            h.gone = true
            trail("travel gate: waited %d s for %s - %s %s goes without it", party.HOP_HOLD_MAX,
                tostring(far.name or far.key), tostring(kind), tostring(name))
        end
        return nil
    end
    if not h.said then
        h.said = true
        trail("travel gate: holding %s %s - %s is %s away (gathering within %d yd, at most %d s)", tostring(kind), tostring(name),
            tostring(far.name or far.key), far_yd and string.format("%.0f yd", far_yd) or "at an unknown distance",
            party.HOP_GATHER, party.HOP_HOLD_MAX)
    end
    return string.format("gathering the party (%s %s)", tostring(far.name or "a member"),
        far_yd and string.format("%.0f yd", far_yd) or "far")
end

local function configure()
    if P.configured then return end
    P.configured = true
    do local tg = mod("travelgate") if type(tg) == "table" and type(tg.set) == "function" then tg.set(party.hop_gate) end end
    quests.configure({ step_quest = function()
        local guide = mod("quest/guide")
        if not guide or type(guide.goal) ~= "function" then return nil end
        local goal = guide.goal()
        return type(goal) == "table" and goal.quest_id or nil
    end })
end

--- 0.2.39 (P7): the leader shares by itself only when MFParty runs nowhere in the party - no fresh MFParty U line from ANY member
--- (my own echo included; a leading MFParty refreshes its line every 5 s, a following one every 20 s) for C.MFPARTY_GRACE s of
--- party time - and stops as soon as one arrives, so the product and MFParty never both push. An echo of my own line is not relied
--- on (the client may not deliver it). Anyone else leaves the product share off. A9 (does the product's push reach the party) is
--- still NOT RUN.
local function sync_share(me, lead, members, now)
    local want = false
    if type(me) == "table" and type(lead) == "table" and me.key ~= nil and me.key == lead.key then
        if not P.share_since or now < P.share_since then P.share_since = now end
        local heard = false
        for _, m in ipairs(type(members) == "table" and members or {}) do
            -- 0.2.77 (audit A6): only a real MFParty ADDON line counts (wire.mfparty_fresh); a whispered [MF] status line
            -- (party/pchat, source "chat") made the leader believe MFParty shared and stop sharing itself
            if type(m) == "table" and m.key ~= nil and type(wire.mfparty_fresh) == "function"
                and wire.mfparty_fresh(m.key, now, C.MFPARTY_GRACE) then
                heard = true
                break
            end
        end
        want = not heard and now - P.share_since >= C.MFPARTY_GRACE
    else
        P.share_since = nil
    end
    if want ~= quests.product_share() then
        local ok, err = pcall(quests.configure, { product_share = want })
        if not ok then report("quests.configure", err) return end
        set_note(want and "Party: no MFParty - the leader shares quests itself" or "Party: MFParty shares the quests")
    end
end
party._sync_share = sync_share

local function signature(members)
    local keys = {}
    for i, m in ipairs(members) do keys[i] = m.key end
    table.sort(keys)
    return table.concat(keys, "\n"), keys
end

--- Yards from the local player to each other online member, for the status panel (read in the update tick, never in the draw).
local function refresh_dists(me, members, now)
    if P.dist_at and now >= P.dist_at and now - P.dist_at < party.DIST_GAP then return end
    P.dist_at = now
    local out = {}
    for _, m in ipairs(members) do
        if m ~= me and m.is_self ~= true and m.online ~= false then
            local d = dist(me, m)
            if type(d) == "number" then out[m.key] = d end
        end
    end
    P.dists = out
end

--- 0.2.89 (user 2026-12-14: "If one player is behind then change party leader to that player and catch up on quests"): the
--- leader hands the group lead to the member furthest behind in the Polestar guide (party/stepsync); not while anyone fights,
--- is dead, a ship / flight trip runs, or corpses wait to be looted.
local function step_lead(player, me, lead, members, now)
    if not party.opt("step_lead") then return nil end
    local ok, who, why = pcall(stepsync.tick, {
        me = me, lead = lead, members = members, now = now, player = player,
        wire_get = function(key) return wire.get(key) end,
        in_combat = function(m) return in_combat(m) == true end,
        dead = function(m) local o = observed(m) return type(o) == "table" and o.dead == true end,
        busy = function()
            local trip = ride.leader_trip()
            if trip then return "trip" end
            local lt = mod("loot")
            if lt and type(lt.has_work) == "function" then
                local okl, w = pcall(lt.has_work, player)
                if okl and w then return "looting" end
            end
            return nil
        end,
    })
    if not ok then report("stepsync.tick", who) return nil end
    if type(who) == "table" then
        set_note("Party: " .. tostring(who.name) .. " is behind on the guide - asking the game to make it the leader")
        P.handed_at = now
    end
    return who, why
end
party._step_lead = step_lead

function party.tick(player)
    local s = mod("settings")
    local on = s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1
    if not on then
        if P.active then stand_down("Party mode off") end
        return false
    end
    local now = clock()
    lifecycle.tick(now)
    if lifecycle.paused() then
        if P.active then stop_own_follow() end
        return P.active                                   -- a party in a loading screen holds; no roster read
    end
    configure()
    check_walk_done()

    local members = roster.read(now)
    local state = lifecycle.observe(members, now)
    local me = members[1]
    if type(me) ~= "table" or me.is_self ~= true then
        return P.active                                   -- no local player this tick: nothing to decide
    end
    local sig, keys = signature(members)
    if sig ~= P.sig then
        P.sig = sig
        local ok, err = pcall(wire.prune, keys)
        if not ok then report("wire.prune", err) end
    end
    local lead, why = roster.leader(members)
    P.members, P.me, P.lead, P.leader_why = members, me, lead, why
    P.R = C.ranges()                                  -- 0.2.49: fixed distances (no leash slider)
    party.side_tick(player, me, lead, members, now)   -- Phase 3: invites, party chat, Polestar's messages

    if state == "SOLO" or state == "INIT" then
        if P.active then stand_down("Party ended - questing solo") end
        return false
    end
    P.active = true
    refresh_dists(me, members, now)
    track_bodies(members, now)
    step_lead(player, me, lead, members, now)

    if lifecycle.take_quest_event() or not P.quest_at or now < P.quest_at or now - P.quest_at >= party.QUEST_TICK_GAP then
        P.quest_at = now
        quests.accept_off = not party.opt("fol_accept") and not (type(lead) == "table" and lead.key == me.key)   -- Phase 3
        local ok, err = pcall(quests.tick, now, lead)
        if not ok then report("quests.tick", err) end
        -- 0.2.66: a party quest a full quest log kept out is shown for 5 s (party/quests blocked)
        local bl = type(quests.blocked) == "function" and quests.blocked() or nil
        if type(bl) == "table" and type(bl.at) == "number" and now - bl.at < 5 then
            set_note("Party: quest log full - cannot take " .. tostring(bl.title))
        end
        sync_share(me, lead, members, now)
        if party.opt("lead_share") then                                 -- Phase 3: "Leader: share step quests"
            local ok2, err2 = pcall(quests.share_tick, now, me, lead, roster.live(members, now))
            if not ok2 then report("quests.share_tick", err2)
            elseif type(err2) == "number" then
                local pc = mod("party/pchat")
                if pc then pc.note_push(err2, now) end                  -- the system lines that follow answer this push
            end
        end
    end

    local ctx = {
        now = now, me = me, members = members, leader = lead, mode = 1, leash = P.R.leash, gather = P.gather,
        holdings = party.plan_holdings(holdings(now)),
        dist = dist,
        finish_dist = function(q) return finish_dist(q, now) end,
        targets_near = function(h) return targets_near(h, now) end,
        leader_holds = function(q) return quests.leader_holds(lead, q) end,
        pickup = function() return pickup(now) end,
        busy = function() return read_busy(now) end,
        observed = observed,
        in_combat = in_combat,
        resting = member_resting,
        floor_gap = function(m) return party.floor_gap(me, m, now) end,     -- 0.2.71
        turnin_near = function() return turnin_near(now) end,
        handing_in = handing_in,
        catching = P.catching,                                  -- 0.2.49: the catch-up runs (plan holds it down to 150 yd)
        leader_far = function() return leader_far_yd(me, lead) end,   -- 0.2.49: straight yards to the leader across maps
    }
    local d = plan.decide(ctx, P.plan)
    if d.role == "leader" then P.gather = false end   -- the gather is the first leader tick only; its wait runs on by itself
    P.decision = d
    -- 0.2.71 (log 2026-12-12 09:14, 09:43: each Stormwind landing the follower's trainer walk and the party follow walk stopped each
    -- other every second and the trainer window never opened; user 2026-12-12: "anytime a Leader or Follower goes to the Mage
    -- trainer ... train the spells; no spells to train: a follower continues to the leader, a leader or solo the next goal"): while
    -- trainer.lua owns the character (walking to a trainer, its gossip or its open window, trainer.busy) the party sends no walk and
    -- the guide waits; trainer.lua ends by itself once everything affordable is trained or nothing is left. A catch-up still runs.
    if d.action ~= "catchup" and party.trainer_owns() then
        if P.walk then stop_own_follow() if P.F then P.F:finished() end end
        set_note("Party: at the class trainer - training first")
        return true
    end
    return act(player, d, me, lead, members, now)
end

--- 0.2.71: trainer.lua is walking to a class trainer, talking to it or training (its window open and not finished).
--- At most party.TRAINER_MAX s in a row (a trainer visit that never ends does not hold the party for ever).
party.TRAINER_MAX = 180
party._trainer = { since = nil, said = false }
function party.trainer_owns()
    local t = package.loaded["trainer"]
    local ok, v = false, false
    if type(t) == "table" and type(t.busy) == "function" then ok, v = pcall(t.busy) end
    local tr, now = party._trainer, clock()
    if not (ok and v == true) then tr.since, tr.said = nil, false return false end
    tr.since = tr.since or now
    if now - tr.since >= party.TRAINER_MAX then
        if not tr.said then
            tr.said = true
            trail("trainer visit still running after %d s - the party goes on", party.TRAINER_MAX)
        end
        return false
    end
    return true
end

-- ---- 0.2.45: help a fighting member before anything else ------------------------------------------------------------------
--- End my own rest and Cozy Sleeping Bag session (a partner is attacked).
local function stand_up(player, why)
    local rs = mod("resting")
    if rs and type(rs.is_resting) == "function" and rs.is_resting() == true and type(rs.clear) == "function" then
        local ok, err = pcall(rs.clear)
        if not ok then report("resting.clear", err) end
    end
    local sb = mod("sleepbag")
    if sb and type(sb.active) == "function" and sb.active() == true and type(sb.interrupt) == "function" then
        local ok, err = pcall(sb.interrupt, player, why)
        if not ok then report("sleepbag.interrupt", err) end
    end
end

local function resting_now()
    local rs = mod("resting")
    if rs and type(rs.is_resting) == "function" and rs.is_resting() == true then return true end
    local sb = mod("sleepbag")
    return sb ~= nil and type(sb.active) == "function" and sb.active() == true
end

function party.urgent(player)
    local s = mod("settings")
    if not (s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1) then return false end
    if not P.active or lifecycle.paused() then return false end
    if ucall(player, "is_dead_or_ghost") ~= false then return false end
    -- 0.2.56 (user 2026-12-11: "if anyone in the party is attacked then all party members attack"; log 17:04:04-17:04:50): my
    -- own combat no longer hands the party's fight to the normal cascade - that cascade looted and "waited" while a member died.
    -- In combat, urgent acts only for another member's fight; my own lone fight stays with the cascade (party.tick).
    local in_fight = ucall(player, "is_in_combat") == true
    local now = clock()
    local members = roster.read(now)
    local me = members[1]
    if type(me) ~= "table" or me.is_self ~= true then return false end
    local lead = roster.leader(members)
    P.members, P.me, P.lead = members, me, lead
    P.R = C.ranges()                                  -- 0.2.49: fixed distances (no leash slider)
    local target, fighter
    local others = false                              -- another member is in combat
    for _, m in ipairs(members) do
        if type(m) == "table" and m ~= me and m.is_self ~= true and m.online ~= false and in_combat(m) == true then
            others = true
            fighter = fighter or m
        end
    end
    if in_fight and not others then return false end
    -- the party focus: every member fights the same enemy (party/assist party_focus)
    -- 0.2.64: the leader takes a mob on a follower first (leader_choice); a follower the leader's target (follower_choice)
    if is_leading(me, lead) then
        target = leader_target(me, members) or party_focus(me, members, lead)
    else
        target = party.opt("fol_assist") and follower_target(me, lead, members) or nil      -- Phase 3: Party tab box
    end
    if target ~= nil and in_fight then
        -- potions first (healing.tick in combat uses potions only; it runs after urgent in main.lua)
        local hl = mod("healing")
        if hl and type(hl.tick) == "function" then
            local okh, acted = pcall(hl.tick, player)
            if not okh then report("healing.tick", acted) elseif acted == true then return true end
        end
    end
    for _, m in ipairs(target == nil and members or {}) do
        if type(m) == "table" and m ~= me and m.is_self ~= true and m.online ~= false and in_combat(m) == true then
            fighter = fighter or m
            local ok, t = pcall(assist.preferred_target, me, m, P.R, true)
            if not ok then report("urgent.preferred_target", t) t = nil end
            if t == nil then
                local oka, a = pcall(assist.attacker_of, me, m, P.R)
                if not oka then report("urgent.attacker_of", a) else t = a end
            end
            if t ~= nil then target = t break end
        end
    end
    if target ~= nil then
        stand_up(player, "a party member is fighting")
        update_preferred(target)
        set_kill(target)
        local qe = mod("quest/engine")
        if qe and type(qe.party_fight) == "function" and qe.party_fight(player, "Party: helping a member", target) == true then
            owner.claim("combat", now)
            if P.walk then stop_own_follow() if P.F then P.F:finished() end end
            set_note("Party: helping a member")
            if P.focus_said ~= tostring(ucall(target, "get_guid")) then
                P.focus_said = tostring(ucall(target, "get_guid"))
                trail("party focus: %s (%s) - every member fights it", tostring(ucall(target, "get_name")), in_fight and "in my fight" or "joining")
            end
            return true
        end
        return false
    end
    if fighter == nil then return false end
    -- in combat with nothing of the member's fight in reach: my own fight first (the cascade); out of reach and out of combat
    -- the walk below brings me to the member
    if in_fight and (targeting_attackers(player) or 0) > 0 then return false end
    -- 0.2.49 (user 2026-12-11: the leader ALWAYS assists a fighting follower): the leader stands up for the walk too; a follower
    -- keeps its rest unless an enemy is in its reach (above)
    local leading = type(lead) == "table" and lead.key ~= nil and lead.key == me.key
    if resting_now() and not leading then return false end
    -- 0.2.51 (log 2026-12-11 14:25:25-30: 14 "rest start" lines in 5 s - the leader stood up every tick for a fighter already
    -- within HELP_WITHIN with no enemy in reach, then sat down again): only a walk to the fighter ends the rest
    local d = dist(me, fighter)
    if d ~= nil and d <= C.HELP_WITHIN then return false end
    local x, y, z = position(fighter)
    if not x then return false end
    if resting_now() then stand_up(player, "the follower is fighting") end
    dispatch(follower_module():approach(me, { x = x, y = y, z = z }, now, C.HELP_WITHIN, C.HELP_WITHIN - 2), now,
        "Party: walking to a fighting member")
    set_note("Party: walking to a fighting member")
    return true
end

--- 0.2.51 (logs 2026-12-11: six mana gem conjures cut short by the follow walk, "walk resumed (not castable) ... moving true"):
--- managems stops this product's own follow walk before a stationary conjure (the walk is ours; party.lua issued it).
function party.stop_follow()
    if P.walk == nil then return false end
    stop_own_follow()
    if P.F then P.F:finished() end
    return true
end

--- 0.2.51 (log 2026-12-11 14:23:44: "Leader waits: follower dead (within 5 yd)", then "Loot: Walking to corpse 33y" - loot runs
--- before the party wait in main.lua): true while I lead and another member is dead, so main.lua skips looting (the leader stays
--- at the corpse; its own fight and rest go on).
--- 0.2.56 (log 2026-12-11 17:04:13-17:04:37: the leader walked to two corpses next to a member 3 enemies were killing): true
--- while another online member is in combat (any role) or, for the leader, dead - main.lua skips looting then.
function party.loot_held()
    local s = mod("settings")
    if not (s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1) then return false end
    if not P.active or type(P.me) ~= "table" then return false end
    for _, m in ipairs(P.members or {}) do
        if type(m) == "table" and m.key ~= P.me.key and m.online ~= false and in_combat(m) == true then return true end
    end
    return party.leader_holds()
end

--- 0.2.88 (user 2026-12-14: "the closest party member to the enemy corpse should loot the target while the other party member
--- continues"): every online member as party/lootshare reads it - { key, name, me, leader, x, y, z, src, dead, combat }; nil when
--- party logic is off or no party runs. src "unit" = the member's own object (exact); other sources are a map estimate.
function party.loot_peers()
    local s = mod("settings")
    if not (s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1) then return nil end
    if not P.active or type(P.me) ~= "table" then return nil end
    local out = {}
    for _, m in ipairs(P.members or {}) do
        if type(m) == "table" and m.online ~= false and m.key ~= nil then
            local x, y, z, src = position(m)
            local seen = observed(m)
            out[#out + 1] = { key = m.key, name = m.name or m.key, me = m.key == P.me.key,
                leader = type(P.lead) == "table" and m.key == P.lead.key, x = x, y = y, z = z, src = src,
                dead = type(seen) == "table" and seen.dead == true, combat = in_combat(m) == true }
        end
    end
    return out
end

function party.leader_holds()
    local s = mod("settings")
    if not (s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1) then return false end
    if not P.active or type(P.me) ~= "table" or type(P.lead) ~= "table" or P.lead.key ~= P.me.key then return false end
    for _, m in ipairs(P.members or {}) do
        if type(m) == "table" and m.key ~= P.me.key and m.online ~= false then
            local seen = observed(m)
            if type(seen) == "table" and seen.dead == true then return true end
        end
    end
    return false
end

--- Phase 1 (D3, user 2026-12-12 "Follow Polestar's hold"): Polestar's live waypoint reads "For <name>:" and <name> is an online
--- member of this party other than me, and I lead it - the guide waits for that member there. Returns the member's name, or
--- nil. While it answers, the quest engine walks to the waypoint and fights as usual (party.urgent assists) but never skips the
--- step (engine IS.party_hold: the step watchdog and the choice-step skip are paused).
party._ps_hold = { name = nil, said = nil }
function party.ps_hold()
    local s = mod("settings")
    local h = party._ps_hold
    if not (s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1) then h.name = nil return nil end
    if not P.active or type(P.me) ~= "table" or type(P.lead) ~= "table" or P.lead.key ~= P.me.key then h.name = nil return nil end
    if not party.opt("lead_hold") then h.name = nil return nil end          -- Phase 3: "Leader: follow Polestar's group hold"
    local ps = mod("quest/polestar")
    local want = nil
    if ps and type(ps.hold_for) == "function" then
        local ok, v = pcall(ps.hold_for)
        if ok then want = v else report("polestar.hold_for", v) end
    end
    if type(want) ~= "string" or want == "" then h.name = nil return nil end
    local short = want:match("^([^%-]+)") or want
    for _, m in ipairs(P.members or {}) do
        if type(m) == "table" and m.key ~= P.me.key and m.online ~= false and type(m.name) == "string"
            and m.name:lower() == short:lower() then
            if h.said ~= m.name then
                h.said = m.name
                trail("Polestar holds the step for %s (waypoint \"For %s:\") - waiting there, no step skip", m.name, want)
            end
            h.name = m.name
            set_note("Party: Polestar waits here for " .. m.name)
            return m.name
        end
    end
    h.name = nil
    return nil
end

--- 0.2.52 (party/bagjoin.lua): the units of the other online party members this client can see (Party Mode on, a party running).
function party.member_units()
    local out = {}
    if not P.active or type(P.me) ~= "table" then return out end
    for _, m in ipairs(P.members or {}) do
        if type(m) == "table" and m.key ~= P.me.key and m.online ~= false and m.unit ~= nil then
            local ok, valid = pcall(function() return m.unit:is_valid() end)
            if ok and valid == true then out[#out + 1] = m.unit end
        end
    end
    return out
end

-- ---- Phase 3 (D7): the Party tab's switches, party chat and Polestar's messages ------------------------------------------------
--- A Party tab switch (party/opts); on when the module is missing.
function party.opt(key)
    local o = mod("party/opts")
    if not o or type(o.on) ~= "function" then return true end
    local ok, v = pcall(o.on, key)
    return not ok or v ~= false
end

--- The leader's command in force on this follower ("wait" | "stop" | "come" | nil).
function party.chat_cmd(now)
    local pc = mod("party/pchat")
    if not pc or type(pc.cmd_active) ~= "function" then return nil end
    local ok, v = pcall(pc.cmd_active, now)
    return ok and v or nil
end

--- Every party tick, before the SOLO return: strangers' invites (party/strangers), then, in a party, party chat (party/pchat)
--- and the U5 probe clock of Polestar's messages (party/pswire).
function party.side_tick(player, me, lead, members, now)
    local o = mod("party/opts")
    local st = mod("party/strangers")
    if st then
        local ok, err = pcall(st.tick, { now = now, members = members, leader_name = o and o.leader_name() or "" })
        if not ok then report("strangers.tick", err) end
    end
    if type(members) ~= "table" or #members < 2 then return end
    local pw = mod("party/pswire")
    if pw then pw.start(now) end
    local pc = mod("party/pchat")
    if pc then
        local leading = type(lead) == "table" and type(me) == "table" and lead.key == me.key
        local ok, err = pcall(pc.tick, { now = now, player = player, me = me, lead = lead, members = members, leading = leading,
            dist = function(m) return dist(me, m) end })
        if not ok then report("pchat.tick", err) end
    end
end

function party.status()
    local pc, pw = mod("party/pchat"), mod("party/pswire")
    return { state = lifecycle.state(), active = P.active == true, decision = P.decision, leader = P.lead, leader_why = P.leader_why, leash = P.R.leash,
        members = P.members, holdings = P.holdings, dists = P.dists,
        chat = pc and pc.status() or nil, ps_decoded = pw and pw.status().decoded or nil }      -- Phase 3
end

function party.reset()
    roster.reset()
    wire.reset()
    quests.reset()
    lifecycle.reset()
    owner.reset()
    assist.reset()
    for _, name in ipairs({ "party/pchat", "party/pswire", "party/strangers" }) do     -- Phase 3
        local m = mod(name)
        if m and type(m.reset) == "function" then pcall(m.reset) end
    end
    P = new_runtime()
    reported = {}
end

function party.on_unload()
    set_pull(false)
    end_catchup()
    end_ride()
    if P.active then
        stop_own_follow()
        local tg = mod("targeting")
        if tg and type(tg.set_preferred) == "function" then pcall(tg.set_preferred, nil) end
    end
    party.reset()
end

return party
