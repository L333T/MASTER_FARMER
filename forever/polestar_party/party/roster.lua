-- ============================================================================
-- Master Farmer - Polestar Party
-- roster: the party as one list of Members, local player first (required as "party/roster")
-- ============================================================================
-- Source: core.object_manager.get_party_members() (everyone but the local player, one entry per occupied slot, at any range:
-- name, realm, flags, class, map position; `object` only in object range) and core.object_manager.get_local_player().
-- That call has NO level. The level is the game object's get_level() when the member's object is present and valid, else what
-- the member's own MFParty addon reported (party/wire), else nil. It is never 0.
--
--   roster.key(name, realm)     -> "Name-Realm" (one key for "Name" and "Name-Localrealm", see party/wire)
--   roster.read(now)            -> Member[]  (self first)
--       Member = { key, name, realm, token, online, visible, role, class, class_id, level, level_source ("game"|"wire"|nil),
--                  map_id, x, y (0-1 on map_id), unit, is_self, seen_at, held }
--   roster.live(members, now)   -> the members that are online and not a stale held entry
--   roster.leader(members)      -> Member | nil, why ("self" | "addon" | "duo" | "unknown" | "solo")
--   roster.reset()
--
-- Hold rules (the product clock `now` is always passed in, never read here):
--   * an empty read (or a throwing call) keeps the previous members, marked held, for EMPTY_READ_GRACE seconds counted from
--     the first empty read, then the party is dropped. One empty frame must not break the party.
--   * an offline member stays listed (online = false) for OFFLINE_HOLD seconds, then is dropped.
--
-- WHO LEADS (follow-up F; user: "The party invite and leader will be set before the Polestar Group plugin is ran, and will remain
-- the leader"). There is no election: the leader is the game group's leader. core.party.is_leader() answers ONLY for the local
-- player (core.lua.txt:3424, UnitIsGroupLeader("player")) and get_party_members() entries carry no leader field, so:
--   1. core.party.is_leader() == true -> the local player leads ("self")
--   2. is_leader() not true and another listed member's MFParty U line carries lead = 1 (that client's own
--      UnitIsGroupLeader("player"), party/wire) -> that member ("addon"); two flagged members (a hand-over whose lines cross)
--      -> the one whose U line arrived last.
--   3. is_leader() == false, no flag, exactly one other listed member (a 2-person party) -> that member ("duo")
--   2b. (fix wave) is_leader() not true and MY OWN echoed U line (the addon receives its own party messages) is the newest
--      line with lead = 1 -> me ("echo"); another member's newer flag wins ("addon"). The flags are read whether is_leader()
--      answered false or nothing; the duo rule (3) still needs a known false.
--   4. otherwise nil ("unknown": no addon data yet, or MFParty missing; the follower holds and the status panel says so).
--      is_leader() not answering a boolean (missing, throwing, nil) is "unknown" too: rule 3 needs a known "I do not lead".
--   No other member -> nil ("solo"). party.lua asks every tick, so a replaced member (a roster change) is read again at once.
-- ============================================================================

local C = require("party/constants")
local wire = require("party/wire")

local roster = {}

-- Blizzard class ids to class files, for the local player (a game_object only knows the numeric class).
local CLASS_FILES = { "WARRIOR", "PALADIN", "HUNTER", "ROGUE", "PRIEST", "DEATHKNIGHT", "SHAMAN", "MAGE", "WARLOCK", "MONK",
    "DRUID", "DEMONHUNTER" }

local held = {}                  -- party members (not self) of the last non-empty read
local empty_since = nil          -- the first `now` of the current run of empty reads
local offline_since = {}         -- key -> first `now` seen offline
local reported = {}

roster.key = wire.key

--- Report an error once per place (AGENTS.md section 4: not every frame).
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] roster " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        local ok = pcall(errorlog.error, "roster." .. where, tostring(err))
        if ok then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, msg) end
end

local function om()
    return type(core) == "table" and type(core.object_manager) == "table" and core.object_manager or nil
end

--- Game objects and positions come from the client as userdata, tests use tables: both can be indexed.
local function indexable(v)
    local t = type(v)
    return t == "table" or t == "userdata"
end

--- A call on a unit, guarded: the value or nil.
-- PP 0.2.99 (speed): the method is read without a closure per call
local function index_of(t, k) return t[k] end
local function unit_call(unit, method)
    if not indexable(unit) then return nil end
    local okf, fn = pcall(index_of, unit, method)
    if not okf then report("unit." .. method, fn) return nil end
    if type(fn) ~= "function" then return nil end
    local ok, value = pcall(fn, unit)
    if ok then return value end
    report("unit." .. method, value)
    return nil
end

local function valid(unit)
    return indexable(unit) and unit_call(unit, "is_valid") == true
end

local function positive(n)
    return type(n) == "number" and n > 0 and n or nil
end

--- level, source for a member: the game object in range, else the member's own addon report, else nil.
local function resolve_level(key, unit)
    if valid(unit) then
        local level = positive(unit_call(unit, "get_level"))
        if level then return level, "game" end
    end
    local seen = wire.get(key)
    local level = seen and positive(seen.level)
    if level then return level, "wire" end
    return nil, nil
end

local function self_member(now)
    local mgr = om()
    if not mgr or type(mgr.get_local_player) ~= "function" then return nil end
    local ok, me = pcall(mgr.get_local_player)
    if not ok then report("get_local_player", me) return nil end
    if not valid(me) then return nil end
    local name = unit_call(me, "get_name")
    if type(name) ~= "string" or name == "" then return nil end
    local key = wire.key(name, "")
    local class_id = unit_call(me, "get_class")
    local level = positive(unit_call(me, "get_level"))
    local map_id
    local game_ui = type(core) == "table" and core.game_ui or nil
    if type(game_ui) == "table" and type(game_ui.get_current_map_id) == "function" then
        local okm, id = pcall(game_ui.get_current_map_id)
        if okm then map_id = positive(id) else report("get_current_map_id", id) end
    end
    local m = { key = key, name = name, realm = wire.local_realm(), token = "player", online = true, visible = true,
        class = type(class_id) == "number" and CLASS_FILES[class_id] or nil, class_id = type(class_id) == "number" and class_id or nil,
        level = level, level_source = level and "game" or nil, map_id = map_id, unit = me, is_self = true, seen_at = now,
        held = false }
    if not level then m.level, m.level_source = resolve_level(key, nil) end
    return m
end

local function party_member(entry, now)
    local key = wire.key(entry.name, entry.realm)
    local level, source = resolve_level(key, entry.object)
    return { key = key, name = entry.name, realm = entry.realm or "", token = entry.unit_token, online = entry.is_online ~= false,
        visible = entry.is_visible == true, role = entry.role, class = entry.class_file, class_id = entry.class_id,
        level = level, level_source = source, map_id = entry.map_id, x = entry.map_x, y = entry.map_y,
        unit = valid(entry.object) and entry.object or nil, is_self = false, seen_at = now, held = false }
end

--- The raw party entries, or an empty list when the call fails or answers nothing.
local function read_entries()
    local mgr = om()
    if not mgr or type(mgr.get_party_members) ~= "function" then return {} end
    local ok, list = pcall(mgr.get_party_members)
    if not ok then
        report("get_party_members", list)
        return {}
    end
    return type(list) == "table" and list or {}
end

function roster.read(now)
    now = type(now) == "number" and now or 0
    local out = {}
    local me = self_member(now)
    if me then out[1] = me end

    local entries = read_entries()
    if #entries == 0 then
        if empty_since == nil then empty_since = now end
        if #held > 0 and now - empty_since >= C.EMPTY_READ_GRACE then
            held, offline_since = {}, {}
        end
        for _, m in ipairs(held) do
            local copy = {}
            for k, v in pairs(m) do copy[k] = v end
            copy.held = true
            out[#out + 1] = copy
        end
        return out
    end

    empty_since = nil
    local members, present = {}, {}
    for _, entry in ipairs(entries) do
        if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
            local m = party_member(entry, now)
            if not present[m.key] then
                present[m.key] = true
                if m.online then
                    offline_since[m.key] = nil
                else
                    offline_since[m.key] = offline_since[m.key] or now
                end
                if not offline_since[m.key] or now - offline_since[m.key] < C.OFFLINE_HOLD then
                    members[#members + 1] = m
                end
            end
        end
    end
    for key in pairs(offline_since) do
        if not present[key] then offline_since[key] = nil end
    end
    held = members
    for _, m in ipairs(members) do out[#out + 1] = m end
    return out
end

--- The members worth acting on: online, and not a held entry older than the empty-read grace.
function roster.live(members, now)
    local out = {}
    if type(members) ~= "table" then return out end
    for _, m in ipairs(members) do
        if m.online ~= false and not (m.held and type(now) == "number" and type(m.seen_at) == "number"
            and now - m.seen_at > C.EMPTY_READ_GRACE) then
            out[#out + 1] = m
        end
    end
    return out
end

--- core.party.is_leader(): true / false, or nil when it cannot be read (missing, throwing, not a boolean).
local function self_leads()
    local party = type(core) == "table" and core.party or nil
    if type(party) ~= "table" or type(party.is_leader) ~= "function" then return nil end
    local ok, v = pcall(party.is_leader)
    if not ok then report("is_leader", v) return nil end
    if v == true or v == false then return v end
    return nil
end

-- Phase 3 (D7, user 2026-12-12 "Auto, with override"): the Party tab's Role (party/opts). Leader -> me ("forced"). Follower -> never
-- me: the Leader name's member ("name"), else another member's lead flag ("addon": MFParty or the party chat U line), else the
-- only other member of a 2-person party ("duo"). Auto -> the rules above, then the Leader name ("name") before "unknown".
--- The member the Party tab's Leader name names (case ignored, "Name" or "Name-Realm"), or nil.
function roster.named(members, want)
    if type(want) ~= "string" or want == "" then return nil end
    local key = wire.key(want):lower()
    local bare = (want:match("^([^%-]+)") or want):lower()
    for _, m in ipairs(type(members) == "table" and members or {}) do
        if type(m) == "table" then
            if type(m.key) == "string" and m.key:lower() == key then return m end
            if type(m.name) == "string" and m.name:lower() == bare and not want:find("-", 1, true) then return m end
        end
    end
    return nil
end

local function role_opts()
    local ok, o = pcall(require, "party/opts")
    if not ok or type(o) ~= "table" then return "auto", "" end
    local okr, r = pcall(o.role)
    local okn, n = pcall(o.leader_name)
    return okr and r or "auto", okn and n or ""
end

function roster.leader(members)
    if type(members) ~= "table" then return nil, "solo" end
    local me, others = nil, {}
    for _, m in ipairs(members) do
        if type(m) == "table" then
            if m.is_self == true then me = m else others[#others + 1] = m end
        end
    end
    if #others == 0 then return nil, "solo" end
    local role, want = role_opts()
    if role == "leader" and me then return me, "forced" end
    if role == "follower" then
        local named = roster.named(others, want)
        if named then return named, "name" end
        local best, best_at = nil, nil
        for _, m in ipairs(others) do
            local rec = m.key ~= nil and wire.get(m.key) or nil
            if type(rec) == "table" and rec.lead == true then
                local at = type(rec.u_at) == "number" and rec.u_at or 0
                if best == nil or at > best_at then best, best_at = m, at end
            end
        end
        if best then return best, "addon" end
        if #others == 1 then return others[1], "duo" end
        return nil, "unknown"
    end
    local mine = self_leads()
    if mine == true and me then return me, "self" end
    -- the newest lead flag among the other members AND my own echoed U line (fix wave: if is_leader() wrongly answers false
    -- or nil, the addon's echo of my own line, UnitIsGroupLeader("player"), still says that I lead)
    local best, best_at = nil, nil
    local candidates = {}
    if me then candidates[1] = me end
    for _, m in ipairs(others) do candidates[#candidates + 1] = m end
    for _, m in ipairs(candidates) do
        local rec = m.key ~= nil and wire.get(m.key) or nil
        if type(rec) == "table" and rec.lead == true then
            local at = type(rec.u_at) == "number" and rec.u_at or 0
            if best == nil or at > best_at then best, best_at = m, at end
        end
    end
    if best and best == me then return me, "echo" end
    if best then return best, "addon" end
    if mine == false and #others == 1 then return others[1], "duo" end
    local named = roster.named(members, want)
    if named then return named, "name" end
    return nil, "unknown"
end

function roster.reset()
    held, empty_since, offline_since = {}, nil, {}
    reported = {}
end

return roster
