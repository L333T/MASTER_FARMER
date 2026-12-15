-- ============================================================================
-- Master Farmer - Polestar Party
-- wire: decodes the MFParty addon's hidden addon messages and keeps what each member reported
-- (required as "party/wire")
-- ============================================================================
-- The addon (products_src/forever/mfparty_addon/MFParty) sends lines of the form  <kind>|<field>|...  with the prefix
-- MFPARTY1. The game event CHAT_MSG_ADDON delivers them: args[1] prefix, args[2] message, args[3] channel, args[4] sender
-- "Name-Realm" (core.lua stub, the LibKS example at core.game_ui.request_party_keystones).
--
-- THE DECODER BELOW IS A COPY OF MFParty/Codec.lua (decode side). The product cannot load that file at run time (the addon
-- lives in another install folder), so the two must accept and reject exactly the same lines, leading zeros in numbers
-- included. tests/test_polestar_party_wire.lua loads the real Codec.lua and compares both decoders on the golden fixture
-- tests/fixtures/mfparty_wire.txt and on mutated lines. Change one, change the other.
--
--   wire.on_addon(args [, now]) -> boolean   true when a valid MFPARTY1 line was decoded and stored
--   wire.get(key)               -> Observed | nil
--       Observed = { level, xp (0-100), class_id, map_id, x, y (0-1 map fraction, the addon sends 0-1000), dead (boolean),
--                    mana (0-100), lead (boolean: the sender's own client leads its group, U field 9 of addon 0.2.0+;
--                    false for an older addon's eight-field line), u_at (product-clock time of the newest U line), quests = { [quest_id] = { {cur, max}, ... } | "C" | false (left the log) },
--                    quests_snapshot (true once a Q|S full-snapshot line arrived: a quest absent from `quests` is then NOT held),
--                    snapshot_at (product-clock time the newest Q|S arrived; party/quests trusts the silence of a snapshot only
--                    C.Q_SNAPSHOT_TRUST seconds, because a Q|D lost after it is never seen),
--                    results = { [quest_id] = { [member_key] = reason } }, result_at = { [quest_id] = { [member_key] = time } },
--                    addon_version, at }
--       `results[q][m]` stays the reason string; `result_at[q][m]` is the product-clock time that reason was received.
--   wire.result(key, quest, member [, now [, max_age]]) -> reason | nil
--       The reason sender `key` last reported for `member` on `quest`, nil when there is none or when it is older than
--       max_age seconds (default C.RESULT_MAX_AGE = 300; "older" = now - received > max_age, exactly max_age is still fresh).
--       With no numeric `now` the age is not checked. Consumers must read results through this call, never through
--       `.results` directly: a stored result never expires on its own (party/quests reads only wire.result).
--   wire.mfparty_fresh(key [, now [, max_age]]) -> boolean   0.2.77: a MFParty ADDON line (source "mfparty", stamped
--                               mfparty_at) from `key` within max_age s (default C.MFPARTY_GRACE); [MF] whisper / chat lines
--                               never count
--   wire.forget(key)            drop the record of one member (key as for wire.get)
--   wire.prune(live_keys)       keep only the records of members still in the party, and drop, inside the surviving records, the
--                               results about members that left. live_keys is a set { [key] = true } or an array { key, ... }
--                               (every key goes through wire.key, so "Name" and "Name-Realm" both work). Include the local
--                               player's own key when it may appear as a sender.
--   wire.key(name [, realm])    -> "Name-Realm" for a same-realm sender too (the one key shared with party/roster)
--   wire.decode(text)           -> kind, fields | nil
--   wire.reset()
-- ============================================================================

local C = require("party/constants")

local wire = {}

wire.PREFIX = "MFPARTY1"
local MAX_LEN = 255
local MAX_SEEN = 64          -- records kept; the oldest one goes first (a party is at most 5, this only bounds spam)
local REASONS = { ok = true, done = true, full = true, invalid = true, far = true, on = true, low = true, class = true, race = true }

local find, sub = string.find, string.sub

-- ---- decoder: verbatim from MFParty/Codec.lua --------------------------------------------------------------------------
local function uint(s, max)
    if type(s) ~= "string" or #s == 0 or #s > 9 or find(s, "%D") then return false end
    return max == nil or tonumber(s) <= max
end

local function questBody(body, allowEmpty)
    if body == "" then return allowEmpty and true or false end
    local pos = 1
    while true do
        local semi = find(body, ";", pos, true)
        local entry = sub(body, pos, (semi or #body + 1) - 1)
        local id, state = entry:match("^(%d+):(.+)$")
        if not id or #id > 9 then return false end
        if state ~= "-" and state ~= "C" then
            for pair in (state .. ","):gmatch("([^,]*),") do
                if not pair:match("^%d+/%d+$") or #pair > 19 then return false end
            end
        end
        if not semi then return true end
        pos = semi + 1
    end
end

-- G (0.4.1+): the step's quest work, Polestar's "2K" hint: a<quest> accept, t<quest> hand-in, w<quest> other work,
-- comma-separated, at most 40.
local function workList(s)
    if type(s) ~= "string" or s == "" then return false end
    local n = 0
    for x in (s .. ","):gmatch("([^,]*),") do
        n = n + 1
        if n > 40 or not x:match("^[atw]%d+$") or #x > 10 then return false end
    end
    return true
end

local CHECK = {
    H = function(f) return #f == 1 and f[1] ~= "" and #f[1] <= 16 end,
    U = function(f)
        return (#f == 8 or (#f == 9 and (f[9] == "0" or f[9] == "1"))) and uint(f[1], 999) and uint(f[2], 100)
            and uint(f[3]) and uint(f[4]) and uint(f[5], 1000) and uint(f[6], 1000) and (f[7] == "0" or f[7] == "1")
            and uint(f[8], 100)
    end,
    G = function(f)
        if not ((#f == 2 or #f == 4) and f[1] ~= "" and #f[1] <= 48 and uint(f[2]) and tonumber(f[2]) >= 1) then return false end
        return #f == 2 or (uint(f[3], 3) and workList(f[4]))
    end,
    Q = function(f)
        return #f == 2 and (f[1] == "S" or f[1] == "D") and questBody(f[2], f[1] == "S")
    end,
    R = function(f)
        return #f == 3 and uint(f[1]) and f[2] ~= "" and REASONS[f[3]] == true
    end,
}

local function clean(s)
    -- No "|" and no control characters (they cannot cross chat either).
    return type(s) == "string" and not find(s, "[%z\1-\31\127|]")
end

function wire.decode(text)
    if type(text) ~= "string" or #text > MAX_LEN or #text < 3 then return nil end
    if not clean((text:gsub("|", ""))) then return nil end
    local kind = sub(text, 1, 1)
    if sub(text, 2, 2) ~= "|" then return nil end
    local check = CHECK[kind]
    if not check then return nil end
    local fields = {}
    for field in (sub(text, 3) .. "|"):gmatch("([^|]*)|") do fields[#fields + 1] = field end
    if not check(fields) then return nil end
    return kind, fields
end

-- ---- keys ------------------------------------------------------------------------------------------------------------
local local_realm_cache = nil

--- A realm the way the client writes it inside "Name-Realm": no spaces, no punctuation.
local function normalize_realm(realm)
    if type(realm) ~= "string" then return "" end
    return (realm:gsub("[%s%p]", ""))
end

--- The local player's realm, normalised ("" while the client gives none). Cached once it is known.
function wire.local_realm()
    if local_realm_cache then return local_realm_cache end
    local character = type(core) == "table" and core.character or nil
    if type(character) == "table" then
        for _, getter in ipairs({ "get_normalized_realm_name", "get_realm_name" }) do
            if type(character[getter]) == "function" then
                local ok, value = pcall(character[getter])
                local realm = ok and normalize_realm(value) or ""
                if realm ~= "" then
                    local_realm_cache = realm
                    return realm
                end
            end
        end
    end
    return ""
end

--- One key per player: "Name-Realm". A same-realm player is "Name" in a roster and "Name" or "Name-Localrealm" as a
--- sender, and all of those give the local realm's key. With no local realm known a bare name stays bare.
--- The name may carry the realm itself ("Bob-Proudmoore"); an explicit realm argument wins over it.
-- PP 0.2.99 (speed: 7% of the party harness): each answer is remembered per local realm, name and realm (at most KEY_MAX
-- names, then the memo starts over) - the same inputs give the same key
local KEY_MEMO, KEY_MAX = { mine = nil, n = 0, by = {} }, 2000
local key_of
function wire.key(name, realm)
    if type(name) ~= "string" then return "" end
    if realm ~= nil and type(realm) ~= "string" then return key_of(name, realm) end   -- an odd realm value: not remembered
    local mine = wire.local_realm()
    if KEY_MEMO.mine ~= mine or KEY_MEMO.n > KEY_MAX then KEY_MEMO.mine, KEY_MEMO.n, KEY_MEMO.by = mine, 0, {} end
    local rk = type(realm) == "string" and realm or ""
    local row = KEY_MEMO.by[name]
    if row == nil then row = {} KEY_MEMO.by[name] = row KEY_MEMO.n = KEY_MEMO.n + 1 end
    local k = row[rk]
    if k == nil then k = key_of(name, realm) row[rk] = k end
    return k
end
key_of = function(name, realm)
    local base, suffix = name:match("^([^%-]+)%-(.+)$")
    if not base then
        -- 2026-12-05 (probe log): a character here is "Mister Bisket" (a space) in an addon sender and a system message, while
        -- get_party_members splits it into name "Mister" + realm "Bisket" - the same player must give the same key
        base, suffix = name:match("^(%S+)%s+(%S.*)$")
    end
    if base then
        name = base
        if realm == nil or realm == "" then realm = suffix end
    end
    realm = normalize_realm(realm)
    local mine = wire.local_realm()
    if realm == "" or (mine ~= "" and realm:lower() == mine:lower()) then realm = mine end
    if realm == "" then return name end
    return name .. "-" .. realm
end

-- ---- state -------------------------------------------------------------------------------------------------------------
local seen = {}
local seen_count = 0

local function clock()
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
    if type(izi) ~= "table" then
        local ok, mod = pcall(require, "common/izi_sdk")
        izi = ok and mod or nil
    end
    if type(izi) == "table" and type(izi.now) == "function" then
        local ok, t = pcall(izi.now)
        if ok and type(t) == "number" then return t end
    end
    if type(core) == "table" and type(core.time) == "function" then
        local ok, t = pcall(core.time)
        if ok and type(t) == "number" then return t end
    end
    return 0
end

local function record_for(key, now)
    local o = seen[key]
    if o then return o end
    if seen_count >= MAX_SEEN then
        local oldest, at = nil, math.huge
        for k, v in pairs(seen) do
            if v.at < at then oldest, at = k, v.at end
        end
        if oldest then seen[oldest] = nil seen_count = seen_count - 1 end
    end
    o = { quests = {}, results = {}, result_at = {}, at = now }
    seen[key] = o
    seen_count = seen_count + 1
    return o
end

local function apply_quests(o, body, replace)
    if replace then o.quests = {} end
    if body == "" then return end
    for entry in (body .. ";"):gmatch("([^;]*);") do
        local id, state = entry:match("^(%d+):(.+)$")
        id = tonumber(id)
        if id then
            if state == "-" then
                o.quests[id] = false
            elseif state == "C" then
                o.quests[id] = "C"
            else
                local counts = {}
                for cur, max in (state .. ","):gmatch("(%d+)/(%d+),") do
                    counts[#counts + 1] = { tonumber(cur), tonumber(max) }
                end
                o.quests[id] = counts
            end
        end
    end
end

--- 0.3.4 (audit C/D): a member's guide step from any transport. `hint` ({ ahead, work }, party/stephint) is the step's quest
--- work; a line without one keeps the hint only for the same guide and step (the MFParty and [MF] lines of one step may
--- differ in carrying it), and any other step drops it. guide nil / step < 1 (no guide, Polestar's "1P|0") clears the step.
function wire.set_step(o, guide, step, hint, now)
    if type(o) ~= "table" then return end
    step = tonumber(step)
    if type(guide) ~= "string" or guide == "" or not step or step < 1 then
        o.guide_id, o.step, o.hint = nil, nil, nil
        o.step_at = now
        return
    end
    if hint ~= nil then
        o.hint = hint
    elseif o.guide_id ~= guide or o.step ~= step then
        o.hint = nil
    end
    o.guide_id, o.step, o.step_at = guide, step, now
end

local function apply(o, kind, f, now)
    if kind == "H" then
        o.addon_version = f[1]
    elseif kind == "U" then
        o.level, o.xp, o.class_id, o.map_id = tonumber(f[1]), tonumber(f[2]), tonumber(f[3]), tonumber(f[4])
        o.x, o.y = tonumber(f[5]) / 1000, tonumber(f[6]) / 1000
        o.dead = f[7] == "1"
        o.mana = tonumber(f[8])
        o.lead = f[9] == "1"
        o.u_at = now
    elseif kind == "G" then
        local hint = nil
        if f[4] then
            hint = { ahead = tonumber(f[3]), work = {} }
            for x in (f[4] .. ","):gmatch("([^,]*),") do hint.work[#hint.work + 1] = x end
        end
        wire.set_step(o, f[1], tonumber(f[2]), hint, now)
    elseif kind == "Q" then
        apply_quests(o, f[2], f[1] == "S")
        if f[1] == "S" then o.quests_snapshot = true o.snapshot_at = now end
    elseif kind == "R" then
        local quest = tonumber(f[1])
        local per_quest = o.results[quest]
        if not per_quest then per_quest = {} o.results[quest] = per_quest end
        local member = wire.key(f[2])
        per_quest[member] = f[3]
        local stamps = o.result_at[quest]
        if not stamps then stamps = {} o.result_at[quest] = stamps end
        stamps[member] = now
    end
end

--- Event handler body for CHAT_MSG_ADDON. Only decodes and records, so it is cheap enough for the event callback.
--- args = { prefix, message, channel, sender }; `now` is optional (the product clock).
--- The channel is not checked: a consumer only reads the records of members who are in the roster.
function wire.on_addon(args, now)
    if type(args) ~= "table" or args[1] ~= wire.PREFIX then return false end
    return wire.on_line(args[2], args[4], now, "mfparty")
end

-- Phase 3 (D7, user 2026-12-12: a source coded into Polestar Party instead of the MFParty addon): party/pchat (the [MF] party
-- chat lines carry the same lines, "|" written as "~") and party/pswire (Polestar's own messages) feed the same records.
--- One MFParty-format line from `sender` ("Name-Realm"): decoded and stored like an addon message. source = "mfparty" | "chat".
function wire.on_line(text, sender, now, source)
    if type(sender) ~= "string" or sender == "" then return false end
    local kind, fields = wire.decode(text)
    if not kind then return false end
    local key = wire.key(sender)
    if key == "" then return false end
    now = type(now) == "number" and now or clock()
    local o = record_for(key, now)
    o.at = now
    o.source = source or "mfparty"
    if o.source == "mfparty" then o.mfparty_at = now end     -- 0.2.77: only a real MFParty addon line proves the addon runs
    apply(o, kind, fields, now)
    return true
end

--- 0.2.77: did `key` send a MFParty addon line (not a whispered / party-chat [MF] line) within max_age s (default
--- C.MFPARTY_GRACE)? A member whose client runs MFParty has its prefix registered, so it receives the addon's hidden lines.
function wire.mfparty_fresh(key, now, max_age)
    if type(key) ~= "string" or key == "" then return false end
    local o = wire.get(key)
    if type(o) ~= "table" or type(o.mfparty_at) ~= "number" then return false end
    now = type(now) == "number" and now or clock()
    max_age = type(max_age) == "number" and max_age or C.MFPARTY_GRACE
    return now >= o.mfparty_at and now - o.mfparty_at <= max_age
end

--- The record of `key` (created when missing), for the decoders that write fields directly (party/pswire, party/pchat).
function wire.record(key, now)
    if type(key) ~= "string" or key == "" then return nil end
    key = wire.key(key)
    if key == "" then return nil end
    now = type(now) == "number" and now or clock()
    local o = record_for(key, now)
    o.at = now
    return o
end

--- A share result read from the leader's own system chat (party/pchat): stored as if `key` (the leader) had sent an R line.
function wire.put_result(key, quest, member, reason, now)
    if type(quest) ~= "number" or type(member) ~= "string" or not REASONS[reason] then return false end
    local o = wire.record(key, now)
    if not o then return false end
    now = type(now) == "number" and now or clock()
    apply(o, "R", { tostring(quest), member, reason }, now)
    return true
end

function wire.get(key)
    if type(key) ~= "string" then return nil end
    return seen[wire.key(key)]
end

function wire.result(key, quest, member, now, max_age)
    local o = wire.get(key)
    if not o or type(quest) ~= "number" or type(member) ~= "string" then return nil end
    local per_quest = o.results[quest]
    if not per_quest then return nil end
    member = wire.key(member)
    local reason = per_quest[member]
    if reason == nil then return nil end
    if type(now) == "number" then
        local limit = type(max_age) == "number" and max_age or C.RESULT_MAX_AGE
        local stamps = o.result_at[quest]
        local at = stamps and stamps[member]
        if type(at) ~= "number" or now - at > limit then return nil end
    end
    return reason
end

function wire.forget(key)
    if type(key) ~= "string" then return end
    key = wire.key(key)
    if seen[key] then
        seen[key] = nil
        seen_count = seen_count - 1
    end
end

function wire.prune(live_keys)
    if type(live_keys) ~= "table" then return end
    local live = {}
    for k, v in pairs(live_keys) do
        if type(k) == "string" and v == true then
            live[wire.key(k)] = true
        elseif type(v) == "string" then
            live[wire.key(v)] = true
        end
    end
    for key, o in pairs(seen) do
        if not live[key] then
            seen[key] = nil
            seen_count = seen_count - 1
        else
            for quest, per_quest in pairs(o.results) do
                for member in pairs(per_quest) do
                    if not live[member] then
                        per_quest[member] = nil
                        if o.result_at[quest] then o.result_at[quest][member] = nil end
                    end
                end
                if next(per_quest) == nil then
                    o.results[quest] = nil
                    o.result_at[quest] = nil
                end
            end
        end
    end
end

function wire.reset()
    seen, seen_count = {}, 0
    local_realm_cache = nil
    KEY_MEMO.mine, KEY_MEMO.n, KEY_MEMO.by = nil, 0, {}
end

--- The record table, for tests.
function wire._seen() return seen end

return wire
