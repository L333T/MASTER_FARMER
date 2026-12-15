-- ============================================================================
-- Auto BG - wsg_record.lua
-- Warsong Gulch track recorder (2.36.0)
-- ============================================================================
-- 2026-10-26 (user: "Record accurate WSG tracks in a match"). The bundled tracks
-- (data/wsg_tracks.lua) are refused - their coordinates are not the field's. This
-- records real ones from what happens in a match and saves them per side; the
-- next match wsg_tracks.lua loads them (still validated against Sentinel).
--
-- RECORDED (positions sampled every SAMPLE_YD, then simplified):
--   carry    a flag carrier of OURS (us, else the ally carrier in sight) from the
--            pickup until it captures - alive, the flag gone. The capture point is
--            our flag room (ROOM, learned).
--   efc      the ENEMY carrier with our flag, in its run order (out of our base).
--   corpse   us, from the graveyard (a respawn: a jump of RESPAWN_YD between two
--            ticks) until we stop inside ROOM_YD of the learned flag room - kept
--            only when it ends there (a run to midfield is not a corpse run).
-- A carry ended by a death (the carrier dead / our respawn), a too short run or
-- a stale one is discarded and logged. The newest KEEP per kind are kept.
--
-- FILE <data_dir>/auto_bg_nav/wsg_tracks_<A|H>.txt
--   SEQ|n
--   ROOM|x|y|z
--   TRACK|kind|seq|x,y,z;x,y,z;...
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")

local R = {}

R.ON = true                    -- kill switch
R.MAP = 489                    -- Warsong Gulch
R.SAMPLE_YD = 3                -- a new point every 3 yd moved
R.SIMPLIFY_YD = 2              -- points within 2 yd of the line between their neighbours go
R.MAX_GAP_YD = 25              -- ...but never more than 25 yd between two kept points
R.MIN_LEN_YD = 60              -- a shorter run is not a track
R.RESPAWN_YD = 60              -- our position jumping this far between two ticks: a respawn
R.ROOM_YD = 25                 -- this close to the learned flag room: in it
R.CORPSE_MAX_S = 90            -- a corpse run longer than this is not one
R.STILL_S = 4                  -- standing this long ends a corpse run
R.LOST_S = 5                   -- the enemy carrier out of sight this long: its run is over
R.KEEP = 3                     -- newest tracks kept per kind

local m = follow.m
local DIR = (type(MASTER_FARMER) == "table" and MASTER_FARMER.data_dir) or "intelligent_ally"
R.FOLDER = DIR .. "/auto_bg_nav"

local st = { key = nil, side = nil, last = nil, last_t = nil, rec = {}, db = {} }
R._st = st

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end
local function d3(a, b)
    return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + ((a.z or 0) - (b.z or 0)) ^ 2)
end
local function pt(p) return { x = p.x, y = p.y, z = p.z or 0 } end

local function our_side()
    local ok, f = pcall(core.game_ui.get_battlefield_arena_faction)
    if not ok then return nil end
    if f == 1 then return "A" end
    if f == 0 then return "H" end
    return nil
end

-- ----------------------------------------------------------------------------
-- file
-- ----------------------------------------------------------------------------
local function file_name(side) return R.FOLDER .. "/wsg_tracks_" .. side .. ".txt" end

local function parse(s)
    local db = { seq = 0, room = nil, tracks = {} }
    for line in (s or ""):gmatch("[^\r\n]+") do
        local tag, rest = line:match("^(%u+)|(.*)$")
        if tag == "SEQ" then
            db.seq = tonumber(rest) or 0
        elseif tag == "ROOM" then
            local x, y, z = rest:match("^([%-%d%.]+)|([%-%d%.]+)|([%-%d%.]+)$")
            if x then db.room = { x = tonumber(x), y = tonumber(y), z = tonumber(z) } end
        elseif tag == "TRACK" then
            local kind, seq, pts = rest:match("^(%a+)|(%d+)|(.*)$")
            if kind then
                local wps = {}
                for x, y, z in pts:gmatch("([%-%d%.]+),([%-%d%.]+),([%-%d%.]+)") do
                    wps[#wps + 1] = { x = tonumber(x), y = tonumber(y), z = tonumber(z) }
                end
                if #wps >= 2 then db.tracks[#db.tracks + 1] = { kind = kind, seq = tonumber(seq), waypoints = wps } end
            end
        end
    end
    return db
end

local function load_db(side)
    if st.db[side] then return st.db[side] end
    local ok, s = pcall(core.read_data_file, file_name(side))
    st.db[side] = parse((ok and type(s) == "string") and s or "")
    return st.db[side]
end

local function save_db(side)
    local db = st.db[side]
    if not db then return end
    local lines = { "SEQ|" .. db.seq }
    if db.room then lines[#lines + 1] = string.format("ROOM|%.1f|%.1f|%.1f", db.room.x, db.room.y, db.room.z) end
    for _, tr in ipairs(db.tracks) do
        local p = {}
        for i, w in ipairs(tr.waypoints) do p[i] = string.format("%.1f,%.1f,%.1f", w.x, w.y, w.z) end
        lines[#lines + 1] = "TRACK|" .. tr.kind .. "|" .. tr.seq .. "|" .. table.concat(p, ";")
    end
    local acc = nil
    for part in R.FOLDER:gmatch("[^/]+") do
        acc = acc and (acc .. "/" .. part) or part
        pcall(core.create_data_folder, acc)
    end
    pcall(core.create_data_file, file_name(side))
    pcall(core.write_data_file, file_name(side), table.concat(lines, "\n") .. "\n")
end

-- ----------------------------------------------------------------------------
-- tracks
-- ----------------------------------------------------------------------------
--- Distance of p from the segment a-b (3D).
local function seg_dist(p, a, b)
    local abx, aby, abz = b.x - a.x, b.y - a.y, b.z - a.z
    local l2 = abx * abx + aby * aby + abz * abz
    local u = 0
    if l2 > 0 then u = math.max(0, math.min(1, ((p.x - a.x) * abx + (p.y - a.y) * aby + (p.z - a.z) * abz) / l2)) end
    return d3(p, { x = a.x + abx * u, y = a.y + aby * u, z = a.z + abz * u })
end

--- Ramer-Douglas-Peucker, then no gap over MAX_GAP_YD between kept points.
function R.simplify(pts)
    if #pts <= 2 then return pts end
    local keep = { [1] = true, [#pts] = true }
    local stack = { { 1, #pts } }
    while #stack > 0 do
        local s = table.remove(stack)
        local a, b = s[1], s[2]
        local bi, bd = nil, R.SIMPLIFY_YD
        for i = a + 1, b - 1 do
            local d = seg_dist(pts[i], pts[a], pts[b])
            if d > bd then bi, bd = i, d end
        end
        if bi then
            keep[bi] = true
            stack[#stack + 1] = { a, bi }
            stack[#stack + 1] = { bi, b }
        end
    end
    local out, last_i = {}, nil
    for i = 1, #pts do
        if keep[i] then
            -- refill a long gap with the recorded points between
            if last_i and d3(pts[last_i], pts[i]) > R.MAX_GAP_YD then
                local from = last_i
                for j = last_i + 1, i - 1 do
                    if d3(pts[from], pts[j]) >= R.MAX_GAP_YD * 0.8 then out[#out + 1] = pts[j] from = j end
                end
            end
            out[#out + 1] = pts[i]
            last_i = i
        end
    end
    return out
end

local function length(pts)
    local l = 0
    for i = 2, #pts do l = l + d3(pts[i - 1], pts[i]) end
    return l
end

--- Store a finished recording (newest KEEP per kind).
local function store(kind, pts, why)
    local side = st.side
    local db = side and load_db(side)
    if not db then return false end
    local len = length(pts)
    if len < R.MIN_LEN_YD then
        ilog.write("wsg_rec_short_" .. kind, 5, "WSG recorder: %s run of %.0f yd not kept (under %d yd)", kind, len, R.MIN_LEN_YD)
        return false
    end
    local wps = R.simplify(pts)
    db.seq = db.seq + 1
    table.insert(db.tracks, { kind = kind, seq = db.seq, waypoints = wps })
    local n = 0
    for i = #db.tracks, 1, -1 do
        if db.tracks[i].kind == kind then
            n = n + 1
            if n > R.KEEP then table.remove(db.tracks, i) end
        end
    end
    save_db(side)
    ilog.write("wsg_rec_" .. kind .. db.seq, 0, "WSG recorder: %s track #%d saved for side %s - %d waypoints, %.0f yd (%s)",
        kind, db.seq, side, #wps, len, why or "")
    return true
end

local function learn_room(p)
    local db = st.side and load_db(st.side)
    if not db or not p then return end
    if db.room and d3(db.room, p) <= R.ROOM_YD then
        -- the same room: averaged in a little (each capture stands somewhere else on the stand)
        db.room = { x = db.room.x * 0.7 + p.x * 0.3, y = db.room.y * 0.7 + p.y * 0.3, z = db.room.z * 0.7 + p.z * 0.3 }
    elseif db.room and not (st.room_alt and d3(st.room_alt, p) <= R.ROOM_YD) then
        -- a "capture" somewhere else once: kept aside - the room moves only when it happens twice
        st.room_alt = pt(p)
        ilog.write("wsg_room_alt", 0, "WSG recorder: a capture %.0f yd from our known flag room - not trusted yet",
            d3(db.room, p))
        return
    else
        db.room, st.room_alt = pt(p), nil
    end
    ilog.write("wsg_room", 0, "WSG recorder: our flag room (side %s) at %.1f %.1f %.1f (a capture)", st.side,
        db.room.x, db.room.y, db.room.z)
end

-- ----------------------------------------------------------------------------
-- recording
-- ----------------------------------------------------------------------------
local function sample(r, p, t)
    if not p then return end
    local last = r.pts[#r.pts]
    if not last or d3(last, p) >= R.SAMPLE_YD then r.pts[#r.pts + 1] = pt(p) end
    r.seen_t = t
end

local function drop_rec(kind, why)
    local r = st.rec[kind]
    if r and #r.pts >= 2 then
        ilog.write("wsg_rec_drop_" .. kind, 5, "WSG recorder: %s run discarded - %s", kind, why)
    end
    st.rec[kind] = nil
end

local function active()
    if not R.ON then return false end
    local okm, map = pcall(core.get_map_id)
    if not okm or map ~= R.MAP then return false end
    local side = our_side()
    if not side then return false end
    local oki, inst = pcall(core.get_instance_id)
    local key = tostring(map) .. ":" .. tostring(oki and inst or "?") .. ":" .. side
    if st.key ~= key then
        st.key, st.side, st.last, st.last_t, st.rec = key, side, nil, nil, {}
    end
    return true
end

local function preparation(me)
    for _, a in ipairs(m(me, "get_buffs") or {}) do
        if type(a) == "table" and require("locale").aura_name(a) == "Preparation" then return true end
    end
    return false
end

local function alive(u) return u ~= nil and m(u, "is_valid") == true and m(u, "is_dead") ~= true end

--- Every pvp update in Warsong Gulch. `carrying`: we hold the enemy flag; `fc`: an ally
--- carrier row in sight (unit, guid, pos); `efc`: the enemy carrier row (unit, guid, pos).
function R.tick(me, carrying, fc, efc)
    if not me or not active() then return end
    if preparation(me) then return end
    local t = now()
    local mp = m(me, "get_position")
    if not mp then return end
    local db = load_db(st.side)

    -- a respawn: our position jumped (we died - pvp does not tick while dead)
    local respawned = st.last ~= nil and d3(st.last, mp) >= R.RESPAWN_YD
    st.last, st.last_t = pt(mp), t
    if respawned then
        local c = st.rec.carry
        if c and c.self then drop_rec("carry", "we died carrying") end
        drop_rec("corpse", "died again")
        st.rec.corpse = { pts = {}, t0 = t, still_t = t }
    end

    -- carry: us first, else the ally carrier in sight
    local c = st.rec.carry
    if carrying then
        if not c or not c.self then
            st.rec.carry = { self = true, pts = {}, t0 = t }
            c = st.rec.carry
        end
        sample(c, mp, t)
    elseif c and c.self then
        -- the flag gone and we are alive (pvp ticks): a capture - the end point is our flag room
        sample(c, mp, t)
        if store("carry", c.pts, "our capture") then learn_room(mp) save_db(st.side) end
        st.rec.carry = nil
    elseif fc and fc.guid then
        if not c or c.guid ~= tostring(fc.guid) then
            if c then drop_rec("carry", "another carrier") end
            st.rec.carry = { guid = tostring(fc.guid), unit = fc.unit, pts = {}, t0 = t }
            c = st.rec.carry
        end
        sample(c, fc.pos or m(fc.unit, "get_position"), t)
    elseif c then
        -- the ally carrier no longer holds a flag: alive and seen just now = a capture
        local p = m(c.unit, "get_position")
        if alive(c.unit) and p and t - (c.seen_t or 0) <= 2 then
            sample(c, p, t)
            if store("carry", c.pts, "an ally's capture") then learn_room(p) save_db(st.side) end
        else
            drop_rec("carry", "the carrier died or went out of sight")
        end
        st.rec.carry = nil
    end

    -- efc: the enemy carrier's run with our flag
    local e = st.rec.efc
    if efc and efc.guid then
        if not e or e.guid ~= tostring(efc.guid) then
            if e then store("efc", e.pts, "another enemy carrier") end
            st.rec.efc = { guid = tostring(efc.guid), pts = {}, t0 = t }
            e = st.rec.efc
        end
        sample(e, efc.pos or m(efc.unit, "get_position"), t)
    elseif e and t - (e.seen_t or t) >= R.LOST_S then
        store("efc", e.pts, "the carrier out of sight / dropped / captured")
        st.rec.efc = nil
    end

    -- corpse: from the graveyard to our flag room
    local r = st.rec.corpse
    if r then
        local last = r.pts[#r.pts]
        if not last or d3(last, mp) >= R.SAMPLE_YD then r.still_t = t end
        sample(r, mp, t)
        if carrying or (fc and fc.guid and d3(mp, fc.pos or mp) <= 10) then
            drop_rec("corpse", "went for a flag carrier")
        elseif t - r.t0 > R.CORPSE_MAX_S then
            drop_rec("corpse", "longer than " .. R.CORPSE_MAX_S .. " s")
        elseif t - r.still_t >= R.STILL_S and #r.pts >= 2 then
            if db.room and d3(mp, db.room) <= R.ROOM_YD then
                store("corpse", r.pts, "ended in our flag room")
            else
                drop_rec("corpse", db.room and "it did not end in our flag room" or "our flag room is not known yet (no capture seen)")
            end
            st.rec.corpse = nil
        end
    end
end

--- The recorded tracks for `side` as wsg_tracks definitions, and our flag room.
function R.tracks(side)
    local db = load_db(side)
    local out = {}
    for _, tr in ipairs(db.tracks) do
        local def = { id = "rec_" .. tr.kind .. "_" .. tr.seq, recorded = true, waypoints = tr.waypoints,
            description = "recorded " .. tr.kind .. " #" .. tr.seq }
        if tr.kind == "carry" then
            def.to_home = true
        elseif tr.kind == "corpse" then
            def.to_home, def.corpse_run = true, true
        else
            -- the enemy carrier's run out of our base; walked backwards it is a way home -
            -- only when it starts in our flag room
            def.to_home = false
            def.intercept_only = not (db.room and d3(tr.waypoints[1], db.room) <= R.ROOM_YD * 2)
        end
        out[#out + 1] = def
    end
    return out, db.room
end

function R.status()
    local parts = {}
    for _, k in ipairs({ "carry", "efc", "corpse" }) do
        local r = st.rec[k]
        if r then parts[#parts + 1] = k .. "(" .. #r.pts .. ")" end
    end
    return #parts > 0 and ("recording " .. table.concat(parts, " ")) or "idle"
end

function R.reset() st.key, st.side, st.last, st.last_t, st.rec, st.db = nil, nil, nil, nil, {}, {} end

return R
