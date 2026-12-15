-- ============================================================================
-- Auto BG - wsg_tracks.lua
-- Warsong Gulch track pathing (2.35.0)
-- ============================================================================
-- 2026-10-26 (user: "Use this json example, extract the waypoints and description
-- create an intelligent pathing logic to use in warsong gulch along with supporting
-- and following allies, protecting ally flag carrier, killing enemy player flag
-- carrier"). data/wsg_tracks.lua holds the tracks; this decides when one is walked
-- and which. Every walk goes through navsm.route_to (Sentinel move_to).
--
-- VALIDATION (the data is never trusted): in Warsong Gulch, for our side, after the
-- gates open (no Preparation aura), one Sentinel path query a second from the player
-- to each waypoint of each track; a waypoint with no path (or only a partial one)
-- switches its whole track off for the match (logged once). Only validated tracks
-- are used; with none, every caller gets nil and the 2.25.0 - 2.34.0 behaviour runs.
--
-- USES (pvp.lua):
--   T.carry_home(mp, enemies)   we carry the enemy flag: the next waypoint of the
--                               track to our flag room with the fewest enemies on
--                               what is left of it (entered at its nearest point)
--   T.intercept(mp, efc)        the enemy carrier on a track, running out of our base:
--                               the first waypoint ahead of it we reach first - cut
--                               it off instead of chasing from behind
--   T.corpse_run(mp)            just up at our graveyard: the graveyard -> flag room
--                               track (defend the flag room)
--   T.advance(mp)               the walk's next waypoint (REACH_YD reached = the next)
--
-- 2.36.0 (user: "Record accurate WSG tracks in a match"): wsg_record.lua's tracks for
-- our side (either side now) are added to the bundled ones at each match start and
-- validated the same way - every VALIDATE_EVERY-th waypoint and the last (they are
-- real positions; the bundled data is checked waypoint by waypoint). An enemy
-- carrier's recorded run that does not start in our flag room is for cutting off
-- only (intercept_only), never a way home.
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")
local S = require("axiom")
local REC = require("wsg_record")

local T = {}

T.ON = true                   -- kill switch
T.REACH_YD = 8                -- a waypoint this close is reached
T.ON_TRACK_YD = 30            -- the enemy carrier this close to a track segment is on it
T.ENEMY_NEAR_YD = 25          -- enemies this close to a waypoint make the track dangerous
T.ENEMY_COST = 40             -- yd added per enemy near the rest of a track
T.CORPSE_YD = 40              -- this close to the corpse-run start = just up at our graveyard
T.QUERY_GAP = 1.0             -- s between two validation queries
T.QUERY_WAIT = 10.0           -- s for an answer (the library retries ~6 s on a 422)
T.VALIDATE_EVERY = 4          -- 2.36.0: recorded tracks - every 4th waypoint and the last

local m = follow.m
local data = nil
local st = { key = nil, tracks = {}, qi = 0, pending = false, sent_t = -1e9, last_t = -1e9, walk = nil }
T._st = st

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end
local function d3(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + ((a.z or 0) - (b.z or 0)) ^ 2)
end
local function d2(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end

local function load_data()
    if data == nil then
        local ok, d = pcall(require, "data/wsg_tracks")
        data = (ok and type(d) == "table") and d or false
    end
    return data or nil
end

--- Our side in the battleground: "A" / "H" / nil.
local function our_side()
    local ok, f = pcall(core.game_ui.get_battlefield_arena_faction)
    if not ok then return nil end
    if f == 1 then return "A" end
    if f == 0 then return "H" end
    return nil
end

--- Is this the tracks' battleground and our side? (a new match resets the tracks)
local function active()
    if not T.ON then return false end
    local d = load_data()
    local okm, map = pcall(core.get_map_id)
    if not okm or map ~= ((d and d.instance_map) or REC.MAP) then return false end
    local side = our_side()
    if not side then return false end
    local oki, inst = pcall(core.get_instance_id)
    local key = tostring(map) .. ":" .. tostring(oki and inst or "?") .. ":" .. side
    if st.key ~= key then
        st.key, st.qi, st.pending, st.walk = key, 0, false, nil
        st.tracks = {}
        if d and side == d.faction then                  -- the bundled tracks are one side's
            for _, tr in ipairs(d.tracks or {}) do
                st.tracks[#st.tracks + 1] = { def = tr, state = "unchecked", wi = 0 }
            end
        end
        local okr, rec = pcall(REC.tracks, side)         -- 2.36.0: recorded in earlier matches
        if okr and type(rec) == "table" then
            for _, tr in ipairs(rec) do
                st.tracks[#st.tracks + 1] = { def = tr, state = "unchecked", wi = 0 }
            end
            if #rec > 0 then
                ilog.write("wsg_rec_loaded", 60, "WSG: %d recorded track(s) for side %s loaded - validating", #rec, side)
            end
        end
    end
    return #st.tracks > 0
end

-- ----------------------------------------------------------------------------
-- validation
-- ----------------------------------------------------------------------------
local function preparation(me)
    for _, a in ipairs(m(me, "get_buffs") or {}) do
        if type(a) == "table" and require("locale").aura_name(a) == "Preparation" then return true end
    end
    return false
end

--- Every update in the battleground: one validation query a second at most.
function T.tick(me)
    if not active() or not me then return end
    if preparation(me) then return end
    local t = now()
    if st.pending then
        if t - st.sent_t < T.QUERY_WAIT then return end
        st.pending = false                                   -- no answer: asked again later
    end
    if t - st.last_t < T.QUERY_GAP then return end
    -- the next track still to check
    local tr = nil
    for _, x in ipairs(st.tracks) do
        if x.state == "unchecked" or x.state == "checking" then tr = x break end
    end
    if not tr then return end
    local c = S.client()
    local mp = m(me, "get_position")
    if not c or not mp then return end
    tr.state = "checking"
    tr.wi = tr.wi + 1
    local nwp = #tr.def.waypoints
    if tr.def.recorded then                               -- 2.36.0: a sparse check
        while tr.wi < nwp and tr.wi % T.VALIDATE_EVERY ~= 0 do tr.wi = tr.wi + 1 end
    end
    local wp = tr.def.waypoints[tr.wi]
    if not wp then
        tr.state = "ok"
        ilog.write("wsg_track_ok_" .. tr.def.id, 60, "WSG track %s validated (%d waypoints): %s", tr.def.id,
            #tr.def.waypoints, tostring(tr.def.description))
        return
    end
    st.pending, st.sent_t, st.last_t = true, t, t
    local key = st.key
    local sent = S.find_path(c, { x = mp.x, y = mp.y, z = mp.z }, wp, function(pts, ok, info)
        if st.key ~= key then return end
        st.pending = false
        local good = ok ~= false and pts ~= nil and not (type(info) == "table" and info.partial)
        if not good then
            tr.state = "off"
            ilog.write("wsg_track_off_" .. tr.def.id, 60, "WSG track %s OFF for this match: waypoint %d (%.1f, %.1f, %.1f) has no path%s",
                tr.def.id, tr.wi, wp.x, wp.y, wp.z, (type(info) == "table" and info.error) and (" - " .. info.error) or "")
        end
    end)
    if not sent then st.pending = false end
end

local function usable()
    local out = {}
    for _, x in ipairs(st.tracks) do
        if x.state == "ok" then out[#out + 1] = x.def end
    end
    return out
end

-- ----------------------------------------------------------------------------
-- choices
-- ----------------------------------------------------------------------------
--- A track as a list running TO home (reversed when it runs out of the base).
local function homeward(tr)
    if tr.to_home then return tr.waypoints end
    local r = {}
    for i = #tr.waypoints, 1, -1 do r[#r + 1] = tr.waypoints[i] end
    return r
end

local function nearest_index(wps, p)
    local bi, bd = 1, nil
    for i, w in ipairs(wps) do
        local d = d3(p, w)
        if not bd or d < bd then bi, bd = i, d end
    end
    return bi, bd
end

local function start_walk(kind, id, wps, i)
    st.walk = { kind = kind, id = id, wps = wps, i = i, t = now() }
    ilog.write("wsg_walk_" .. kind .. id, 10, "WSG %s: track %s from waypoint %d of %d", kind, id, i, #wps)
end

--- We carry the enemy flag: the next waypoint home along the safest validated track.
function T.carry_home(mp, enemies)
    if not active() or not mp then return nil end
    if st.walk and st.walk.kind == "carry" then return T.advance(mp) end
    local best, best_cost, best_i, best_id = nil, nil, nil, nil
    for _, tr in ipairs(usable()) do
      if not tr.corpse_run and not tr.intercept_only then   -- the corpse run: from the graveyard only
        local wps = homeward(tr)
        local i, d = nearest_index(wps, mp)
        local cost = d
        for k = i, #wps do
            if k > i then cost = cost + d3(wps[k - 1], wps[k]) end
            for _, e in ipairs(enemies or {}) do
                if e.pos and d3(e.pos, wps[k]) <= T.ENEMY_NEAR_YD then cost = cost + T.ENEMY_COST end
            end
        end
        if not best_cost or cost < best_cost then best, best_cost, best_i, best_id = wps, cost, i, tr.id end
      end
    end
    if not best then return nil end
    start_walk("carry", best_id, best, best_i)
    return T.advance(mp)
end

--- The enemy carrier on one of our tracks heading out: the first waypoint ahead of it
--- that we reach before it does (same speed assumed).
function T.intercept(mp, efc)
    if not active() or not mp or not efc or not efc.pos then return nil end
    local best, best_id, best_i = nil, nil, nil
    for _, tr in ipairs(usable()) do
        if not tr.corpse_run then
            local wps = tr.waypoints                                    -- outward: flag room -> out
            if tr.to_home then
                wps = {}
                for i = #tr.waypoints, 1, -1 do wps[#wps + 1] = tr.waypoints[i] end
            end
            local seg, seg_d = nil, nil
            for k = 1, #wps - 1 do
                local a, b = wps[k], wps[k + 1]
                local abx, aby = b.x - a.x, b.y - a.y
                local l2 = abx * abx + aby * aby
                local u = l2 > 0 and math.max(0, math.min(1, ((efc.pos.x - a.x) * abx + (efc.pos.y - a.y) * aby) / l2)) or 0
                local px, py = a.x + abx * u, a.y + aby * u
                local dd = math.sqrt((efc.pos.x - px) ^ 2 + (efc.pos.y - py) ^ 2)
                if dd <= T.ON_TRACK_YD and (not seg_d or dd < seg_d) then seg, seg_d = k, dd end
            end
            if seg then
                local run = d2(efc.pos, wps[seg + 1])
                for k = seg + 1, #wps do
                    if k > seg + 1 then run = run + d2(wps[k - 1], wps[k]) end
                    if d2(mp, wps[k]) < run then
                        if not best then best, best_id, best_i = wps, tr.id, k end
                        break
                    end
                end
            end
        end
    end
    if not best then return nil end
    st.walk = { kind = "intercept", id = best_id, wps = best, i = best_i, t = now() }
    ilog.write("wsg_cut_" .. best_id, 5, "WSG: enemy flag carrier on track %s - cutting it off at waypoint %d", best_id, best_i)
    return best[best_i]
end

--- Just up at our graveyard with our flag gone: the corpse run to the flag room.
function T.corpse_run(mp)
    if not active() or not mp then return nil end
    if st.walk and st.walk.kind == "corpse" then return T.advance(mp) end
    for _, tr in ipairs(usable()) do
        if tr.corpse_run and d3(mp, tr.waypoints[1]) <= T.CORPSE_YD then
            local wps = tr.waypoints
            local i = nearest_index(wps, mp)
            start_walk("corpse", tr.id, wps, i)
            return T.advance(mp)
        end
    end
    return nil
end

--- The current walk's waypoint to go to (the next once REACH_YD reached); nil at the end.
function T.advance(mp)
    local w = st.walk
    if not w or not mp then return nil end
    while w.wps[w.i] and d3(mp, w.wps[w.i]) <= T.REACH_YD do w.i = w.i + 1 end
    local wp = w.wps[w.i]
    if not wp then st.walk = nil return nil end
    return wp
end

function T.walking(kind) return st.walk ~= nil and (kind == nil or st.walk.kind == kind) end
function T.stop() st.walk = nil end
function T.status()
    local out = {}
    for _, x in ipairs(st.tracks) do out[#out + 1] = x.def.id .. "=" .. x.state end
    return table.concat(out, " ")
end
function T.reset() st.key, st.tracks, st.walk, st.pending = nil, {}, nil, false end

return T
