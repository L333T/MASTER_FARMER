-- ============================================================================
-- Master Farmer - Polestar Party
-- pchat: the party's own data by whisper to each party member, in place of the MFParty addon (required as "party/pchat")
-- ============================================================================
-- Phase 3 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md. User 2026-12-12 (D7): "Implement a Extra source that is coded into
-- the Polestar Party Questing ... instead of relying on a separate addon"; chat status: "On by default, with each client posting
-- a compact status line in party chat as needed, Out of range and other commands. Visibility in party chat is NOT a concern."
--
-- 0.2.77 (user 2026-12-13: "Use whisper instead of party chat. Get the Leader and Followers names to whisper from party"):
-- SENDING  core.input.send_chat_message(text, "WHISPER", name) (core.lua.txt:4830: target = the player name, a realm suffix is
--          kept; true = the call was reached, not that the line arrived). The recipients are the other ONLINE members of the
--          party roster (party/roster from core.object_manager.get_party_members: name, realm "" on the same realm), whispered
--          as "Name" or "Name-Realm". A line is queued once and whispered to each recipient in turn, one whisper per GAP s; a
--          command addressed to one member ("C come Name") is whispered to that member only. Status, quest and step lines are
--          NOT whispered to a member when this client AND that member both run MFParty (a fresh MFParty line from each:
--          wire.mfparty_fresh) - the addon's hidden channel carries them already; commands always go. At most MAX bytes.
--          Every line starts with TAG; the body is an MFParty line (party/wire's format) with "|" written as "~":
--            [MF] U~<lvl>~<xp%>~<class>~<map>~0~0~<dead>~<mana%>~<lead>   while a member is out of object range, every U_GAP s
--                                                                         (positions come from get_party_members at any range)
--            [MF] Q~D~<quest>:<cur>/<max>,...;...   quest changes, Q_DEBOUNCE s after the first; Q~S~ a full snapshot
--            [MF] G~<guide id>~<live step>          the live Polestar step on change
--            [MF] C <command> [name]                the leader's commands: come, wait, go, rest, sync, stop
--            [MF] T~trip|taxi~<map>~<x>~<y>~<z> / T~-   0.2.85: the LEADER's live ship / tram / lift trip or flight (party/ride),
--                                                   on change and every ride.RESEND s while it lasts; always whispered (MFParty
--                                                   has no such line); stored as wire.record(sender).trip = { kind, map, x, y, z, at }
--          No status line is sent while "Enable Party Logic" is off; commands go out only from the leader.
-- READING  CHAT_MSG_WHISPER (0.2.77, pchat.on_whisper, routed by events.lua BEFORE Auto Reply): args[1] text, args[2] sender
--          "Name-Realm" (the whisper-event-args note: the sender is args[2]). A [MF] whisper is always consumed (Auto Reply never
--          answers it) and read only when its sender is a member of the current party roster (a stranger's "[MF] C stop" does
--          nothing). CHAT_MSG_PARTY / CHAT_MSG_PARTY_LEADER: [MF] lines of an older client and Polestar's own lines; my own
--          echo is ignored. A [MF] data line goes to wire.on_line (the same record as an MFParty
--          message, so plan / quests / assist need no change). A command is queued; tick acts on it only when its sender is
--          the leader and "Accept party commands" is on.
--          Polestar's own party lines (Polestar/Quests/PartyChat.lua: "{rt1} Polestar: [Quest] obj x/y, ...", "... is ready to
--          turn in", "looted [Item], which starts [Quest]") carry |Hquest:<id> links: a quest named there is in the sender's log
--          ("ready" = complete); read while "Read Polestar's party-chat lines" is on.
--          CHAT_MSG_SYSTEM: the answers to the leader's own quest share (ERR_QUEST_PUSH_*), read for PUSH_WINDOW s after a push
--          and stored with wire.put_result. No API reads the client's GlobalStrings, so the ENGLISH texts are matched
--          (docs/API_REQUESTS.md).
-- Event handlers only decode and queue; pchat.tick (party.lua, every party tick) sends and acts.
-- ============================================================================

local wire = require("party/wire")

local M = {}

M.TAG = "[MF] "
M.GAP = 0.6             -- 0.2.77: seconds between two whispers (one line to three members takes 1.8 s)
M.MAX = 255
M.U_GAP = 30
M.G_GAP = 30            -- 0.3.4: the G line is resent this often (stepsync.STEP_MAX_AGE is 90 s)
M.Q_DEBOUNCE = 3
M.Q_READ_GAP = 2
M.QUEUE_MAX = 8
M.STATE_GAP = 1         -- my own state (U / G / Q lines, "come") is looked at once a second; sending runs every tick
M.PUSH_WINDOW = 10
M.COME_FAR = 200        -- the leader says "come" to a follower this far away ...
M.COME_AFTER = 30       -- ... for this long,
M.COME_GAP = 60         -- at most once a minute per member
M.CMD_TIME = { come = 60, wait = 120, stop = 3600 }
M.COMMANDS = { come = true, wait = true, go = true, rest = true, sync = true, stop = true }
M.SHARE_LINES = {       -- ERR_QUEST_PUSH_*_S, enUS
    { "^(.-) has accepted your quest", "ok" },
    { "^(.-) has completed that quest", "done" },
    { "^(.-)'s quest log is full", "full" },
    { "^(.-) is not eligible for that quest", "invalid" },
    { "^(.-) is too far away to receive your quest", "far" },
    { "^(.-) is already on that quest", "on" },
    { "^(.-) is too low level for that quest", "low" },
    { "^(.-) is the wrong class for that quest", "class" },
    { "^(.-) is the wrong race for that quest", "race" },
}

local S

function M.reset()
    S = { queue = {}, last_send = -1e9, last_u = -1e9, u_sig = nil, g_sig = nil, q_last = nil, q_pending = {}, q_first = nil,
        q_read = -1e9, need_snapshot = true, in_cmds = {}, cmd = nil, push = nil, far_since = {}, come_at = {}, me_key = nil,
        t_sig = nil, t_at = -1e9, trips = 0,
        sent = 0, read = 0, ps_read = 0, results = 0, last_line = nil, last_cmd = nil, reported = {},
        recipients = {}, member_keys = {}, whispered = 0, skipped_mfparty = 0, stranger = 0 }
end
M.reset()

local function report(where, err)
    if S.reported[where] then return end
    S.reported[where] = true
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.error) == "function" and pcall(el.error, "party.pchat." .. where, tostring(err)) then return end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, "[Polestar Party] pchat " .. where .. ": " .. tostring(err)) end
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

local function opt(key)
    local ok, o = pcall(require, "party/opts")
    if not ok or type(o) ~= "table" then return true end
    local okv, v = pcall(o.on, key)
    return not okv or v ~= false
end

-- PP 0.3.2 (user 2026-12-15 "Follower still not taking taxi"; logs 10:18:32 / 10:24:09): under the Master Farmer app a product
-- has its OWN package.loaded (LAUNCHER/App/app/products.lua env.require) and a host library such as common/izi_sdk is loaded by
-- the host require, never into it - this clock read only package.loaded and answered 0 in game, every [MF] T line was stamped
-- at = 0 and party/ride (and the catch-up) dropped it as older than RD.FRESH s: the follower never took the leader's flight.
-- The module is now asked through require when it is not in package.loaded (the same answer as party.lua's clock).
local function clock()
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
    if type(izi) == "table" and type(izi.now) == "function" then
        local ok, t = pcall(izi.now)
        if ok and type(t) == "number" then return t end
    end
    return 0
end

local function safe(f, ...)
    local ok, v = pcall(f, ...)
    if ok then return v end
    return nil
end

-- ---- sending ------------------------------------------------------------------------------------------------------------
--- Queue one line (an MFParty-format line or a "C ..." command); `tag` replaces a waiting line of the same tag.
--- Each entry is whispered to every recipient (pump picks them when the entry reaches the head of the queue).
function M.queue(line, tag)
    if type(line) ~= "string" or line == "" then return false end
    local text = M.TAG .. line:gsub("|", "~")
    if #text > M.MAX then return false end
    for i, e in ipairs(S.queue) do
        if tag and e.tag == tag and not e.started then S.queue[i] = { text = text, tag = tag } return true end
    end
    if #S.queue >= M.QUEUE_MAX then table.remove(S.queue, 1) end
    S.queue[#S.queue + 1] = { text = text, tag = tag }
    return true
end

--- 0.2.85: queue a line AHEAD of the waiting data lines (behind a line already being whispered): the leader's trip line must
--- reach the followers before the ship leaves. A waiting line of the same tag is dropped.
function M.queue_front(line, tag)
    if type(line) ~= "string" or line == "" then return false end
    local text = M.TAG .. line:gsub("|", "~")
    if #text > M.MAX then return false end
    for i = #S.queue, 1, -1 do
        local e = S.queue[i]
        if tag and e.tag == tag and not e.started then table.remove(S.queue, i) end
    end
    if #S.queue >= M.QUEUE_MAX then table.remove(S.queue) end
    local at = (S.queue[1] and S.queue[1].started) and 2 or 1
    table.insert(S.queue, at, { text = text, tag = tag })
    return true
end

--- A member's whisper name: "Name" on my realm, "Name-Realm" across realms (party_member.realm is "" on the same realm).
function M.whisper_name(m)
    if type(m) ~= "table" or type(m.name) ~= "string" or m.name == "" then return nil end
    if type(m.realm) == "string" and m.realm ~= "" then return m.name .. "-" .. m.realm end
    return m.name
end

--- The recipients of my lines: the other online members of the roster, { name = whisper name, key = roster key }.
local function recipients_of(members, me_key)
    local out = {}
    for _, m in ipairs(type(members) == "table" and members or {}) do
        if type(m) == "table" and m.is_self ~= true and m.online ~= false and type(m.key) == "string" and m.key ~= me_key then
            local n = M.whisper_name(m)
            if n then out[#out + 1] = { name = n, key = m.key, bare = m.name } end
        end
    end
    return out
end

--- Does the MFParty addon carry my data lines to `key`? Both this client and that member sent a fresh MFParty line.
local function mfparty_carries(key, now)
    if type(wire.mfparty_fresh) ~= "function" or not S.me_key then return false end
    return wire.mfparty_fresh(S.me_key, now) and wire.mfparty_fresh(key, now)
end

--- 0.3.4: does my own MFParty addon already carry the step's quest work (its echoed G line had a hint)?
local function mfparty_hints(now)
    if not S.me_key or type(wire.get) ~= "function" or not mfparty_carries(S.me_key, now) then return false end
    local o = wire.get(S.me_key)
    return type(o) == "table" and type(o.hint) == "table"
end

--- The whisper targets of a queue entry: a command to one member -> that member; a data line -> every recipient that
--- MFParty does not already reach; a command to everyone -> every recipient.
local function targets_of(e, now)
    local out = {}
    for _, r in ipairs(S.recipients) do
        if e.to ~= nil then
            local t = tostring(e.to):lower()
            if r.bare:lower() == t or r.name:lower() == t or r.key:lower() == wire.key(e.to):lower() then out[#out + 1] = r end
        elseif e.tag == "cmd" or e.tag == "T" or not mfparty_carries(r.key, now)     -- 0.2.85: MFParty has no T line
            or (e.tag == "G" and select(2, tostring(e.text):gsub("~", "")) >= 4 and not mfparty_hints(now)) then          -- 0.3.4: an MFParty before 0.4.1 sends no work
            out[#out + 1] = r
        else
            S.skipped_mfparty = S.skipped_mfparty + 1
        end
    end
    return out
end

local function pump(now)
    if not S.queue[1] or now - S.last_send < M.GAP then return false end
    local input = type(core) == "table" and core.input or nil
    if type(input) ~= "table" or type(input.send_chat_message) ~= "function" then
        if not S.reported.send_api then S.reported.send_api = true trail("whisper: core.input.send_chat_message is missing - no status lines") end
        S.queue = {}
        return false
    end
    local e = S.queue[1]
    if not e.started then
        e.started, e.targets, e.next = true, targets_of(e, now), 1
    end
    local r = e.targets[e.next]
    if r == nil then table.remove(S.queue, 1) return false end     -- nobody (left) to whisper: the line is done
    e.next = e.next + 1
    if e.targets[e.next] == nil then table.remove(S.queue, 1) end
    local ok, v = pcall(input.send_chat_message, e.text, "WHISPER", r.name)
    if not ok then report("send", v) end
    S.last_send = now
    if ok and v == true then S.sent = S.sent + 1 S.whispered = S.whispered + 1 S.last_line = e.text end
    return true
end

-- ---- my own state -------------------------------------------------------------------------------------------------------
local function pct(a, b)
    if type(a) ~= "number" or type(b) ~= "number" or b <= 0 then return 0 end
    return math.max(0, math.min(100, math.floor(a / b * 100 + 0.5)))
end

function M.u_line(player, leading)
    if player == nil then return nil end
    local lvl = safe(function() return player:get_level() end)
    if type(lvl) ~= "number" or lvl < 1 then return nil end
    local xp = pct(safe(function() return player:get_xp() end), safe(function() return player:get_max_xp() end))
    local class = safe(function() return player:get_class() end)
    local map = 0
    if type(core) == "table" and type(core.game_ui) == "table" and type(core.game_ui.get_current_map_id) == "function" then
        map = tonumber(safe(core.game_ui.get_current_map_id)) or 0
    end
    local dead = safe(function() return player:is_dead_or_ghost() end) == true and 1 or 0
    local mana = 0
    local okp, pw = pcall(require, "power")
    if okp and type(pw) == "table" and type(pw.mana_pct) == "function" then mana = math.floor(tonumber(safe(pw.mana_pct, player)) or 0) end
    mana = math.max(0, math.min(100, mana))
    return string.format("U|%d|%d|%d|%d|0|0|%d|%d|%d", lvl, xp, tonumber(class) or 0, math.max(0, math.floor(map)), dead, mana,
        leading and 1 or 0)
end

--- The fields of a U line that force a new line at once: dead and lead.
function M.u_sig(u)
    if type(u) ~= "string" then return nil end
    local f = {}
    for x in u:gmatch("[^|]+") do f[#f + 1] = x end
    return tostring(f[8]) .. tostring(f[10])
end

--- { [quest] = "C" | "c/m,c/m" | "0/0" } of my quest log, or nil when it cannot be read.
function M.read_log()
    local q = type(core) == "table" and core.quests or nil
    if type(q) ~= "table" or type(q.get_quest_log_quest_ids) ~= "function" then return nil end
    local ok, ids = pcall(q.get_quest_log_quest_ids)
    if not ok then report("quest_ids", ids) return nil end
    if type(ids) ~= "table" then return nil end
    local out = {}
    for _, id in ipairs(ids) do
        id = tonumber(id)
        if id and id > 0 then
            if type(q.is_quest_complete) == "function" and safe(q.is_quest_complete, id) == true then
                out[id] = "C"
            else
                local objs = type(q.get_quest_objectives) == "function" and safe(q.get_quest_objectives, id) or nil
                local parts = {}
                for _, o in ipairs(type(objs) == "table" and objs or {}) do
                    if type(o) == "table" then
                        parts[#parts + 1] = string.format("%d/%d", math.max(0, math.floor(tonumber(o.fulfilled) or 0)),
                            math.max(0, math.floor(tonumber(o.required) or 0)))
                    end
                end
                out[id] = #parts > 0 and table.concat(parts, ",") or "0/0"
            end
        end
    end
    return out
end

--- Q lines for `entries` ({ "id:state", ... }): the first carries `first_kind` (S or D), the rest D, each under MAX bytes.
function M.q_lines(entries, first_kind)
    local lines, cur, kind = {}, {}, first_kind
    local room = M.MAX - #M.TAG - 4
    local len = 0
    for _, e in ipairs(entries) do
        if #cur > 0 and len + 1 + #e > room then
            lines[#lines + 1] = "Q|" .. kind .. "|" .. table.concat(cur, ";")
            cur, len, kind = {}, 0, "D"
        end
        cur[#cur + 1] = e
        len = len + (#cur > 1 and 1 or 0) + #e
    end
    if #cur > 0 or kind == "S" then lines[#lines + 1] = "Q|" .. kind .. "|" .. table.concat(cur, ";") end
    return lines
end

local function quest_tick(now)
    if now - S.q_read < M.Q_READ_GAP then return end
    S.q_read = now
    local log = M.read_log()
    if not log then return end
    if S.need_snapshot or S.q_last == nil then
        local entries = {}
        for id, st in pairs(log) do entries[#entries + 1] = { id, st } end
        table.sort(entries, function(a, b) return a[1] < b[1] end)
        local flat = {}
        for _, e in ipairs(entries) do flat[#flat + 1] = e[1] .. ":" .. e[2] end
        for _, l in ipairs(M.q_lines(flat, "S")) do M.queue(l) end
        S.q_last, S.q_pending, S.q_first, S.need_snapshot = log, {}, nil, false
        return
    end
    for id, st in pairs(log) do
        if S.q_last[id] ~= st then S.q_pending[id] = st S.q_first = S.q_first or now end
    end
    for id in pairs(S.q_last) do
        if log[id] == nil then S.q_pending[id] = "-" S.q_first = S.q_first or now end
    end
    S.q_last = log
    if S.q_first and now - S.q_first >= M.Q_DEBOUNCE then
        local ids = {}
        for id in pairs(S.q_pending) do ids[#ids + 1] = id end
        table.sort(ids)
        local flat = {}
        for _, id in ipairs(ids) do flat[#flat + 1] = id .. ":" .. S.q_pending[id] end
        for _, l in ipairs(M.q_lines(flat, "D")) do M.queue(l) end
        S.q_pending, S.q_first = {}, nil
    end
end

local function g_line()
    local ok, ps = pcall(require, "quest/polestar")
    if not ok or type(ps) ~= "table" or type(ps.api) ~= "function" then return nil end
    local ns = safe(ps.api)
    if type(ns) ~= "table" or type(ns.get_guide) ~= "function" then return nil end
    local g = safe(ns.get_guide)
    local gid = type(g) == "table" and tostring(g.id or "") or ""
    local step = type(g) == "table" and tonumber(g.live_step) or nil
    gid = gid:gsub("[%c|~]", "")
    if gid == "" or #gid > 48 or not step or step < 1 then return nil end
    step = math.floor(step)
    -- 0.3.4 (audit C): the step's quest work, so the leader places my step in ITS plan of the guide (party/stephint)
    local okh, sh = pcall(require, "party/stephint")
    local n, work
    if okh and type(sh) == "table" and type(sh.fields) == "function" then
        local okf, a, b = pcall(sh.fields, step)
        if okf then n, work = a, b else report("stephint", a) end
    end
    if n and work then return string.format("G|%s|%d|%s|%s", gid, step, n, work) end
    return string.format("G|%s|%d", gid, step)
end

-- ---- reading ------------------------------------------------------------------------------------------------------------
local function line_text(args)
    local text = args[1]
    if type(text) ~= "string" and type(args[11]) == "number" and type(core) == "table" and type(core.chat) == "table"
        and type(core.chat.get_line_text) == "function" then
        text = safe(core.chat.get_line_text, args[11])
    end
    return type(text) == "string" and text or nil
end

--- Polestar's own party-chat line -> { quest = id, ready = bool, starter = bool } or nil.
function M.parse_polestar(text)
    if type(text) ~= "string" or not text:find("Polestar: ", 1, true) then return nil end
    if text:find("which starts", 1, true) then
        local last
        for id in text:gmatch("|Hquest:(%d+)") do last = tonumber(id) end
        if last then return { quest = last, starter = true } end
        return nil
    end
    local q = tonumber(text:match("|Hquest:(%d+)"))
    if not q then return nil end
    return { quest = q, ready = text:find("is ready to turn in", 1, true) ~= nil }
end

--- One [MF] body from `key` (`sender` as the event gave it): a command is queued for tick, a data line goes to wire.
local function take_mf(body, key, sender, now, source)
    if body:sub(1, 2) == "T~" or body:sub(1, 2) == "T|" then           -- 0.2.85: the leader's trip (party/ride)
        local okr, ride = pcall(require, "party/ride")
        local t = okr and type(ride) == "table" and ride.parse(body:sub(3)) or nil
        if not t then return false end
        local o = wire.record(key, now)
        if not o then return false end
        if t.none then o.trip = nil o.trip_none_at = now else t.at = now o.trip = t o.trip_none_at = nil end
        S.trips = S.trips + 1
        -- 0.2.94 (audit E2: the follower stored no T line and nothing showed why): each change of a member's trip is said once
        local said = t.none and "-" or string.format("%s %.0f %.0f", tostring(t.kind), t.x or 0, t.y or 0)
        S.trip_said = S.trip_said or {}
        if S.trip_said[key] ~= said then
            S.trip_said[key] = said
            trail("whisper: T line from %s (%s): %s", key, tostring(source), said)
        end
        return true
    end
    if body:sub(1, 2) == "P~" then return true end            -- 0.3.3: the leader's promote line, for its own MFParty addon
    local cmd, rest = body:match("^C%s+(%a+)%s*(.*)$")
    if cmd then
        cmd = cmd:lower()
        if not M.COMMANDS[cmd] then return false end
        S.in_cmds[#S.in_cmds + 1] = { kind = cmd, from = key, to = rest ~= "" and rest or nil, at = now }
        if #S.in_cmds > 8 then table.remove(S.in_cmds, 1) end
        return true
    end
    if wire.on_line((body:gsub("~", "|")), sender, now, source) then S.read = S.read + 1 return true end
    return false
end

--- 0.2.94: the roster keys whispers are matched against, for the "not in the party" trail ("none yet" before the first roster)
function M.member_list()
    local out = {}
    for k in pairs(S.member_keys or {}) do out[#out + 1] = tostring(k) end
    table.sort(out)
    return #out > 0 and table.concat(out, ", ") or "none yet"
end

--- CHAT_MSG_WHISPER (0.2.77; event callback: decode and queue only). true = the line is the party's [MF] data and was consumed
--- (events.lua then skips Auto Reply), whether or not it was read; false = an ordinary whisper.
function M.on_whisper(args, now)
    if type(args) ~= "table" then return false end
    local text, sender = line_text(args), args[2]
    if not text or text:sub(1, #M.TAG) ~= M.TAG then return false end
    if type(sender) ~= "string" or sender == "" then return true end
    now = type(now) == "number" and now or clock()
    local key = wire.key(sender)
    if key == "" or (S.me_key and key == S.me_key) then return true end
    if not S.member_keys[key] then
        S.stranger = S.stranger + 1
        if not S.reported["stranger:" .. key] then
            S.reported["stranger:" .. key] = true
            trail("whisper: [MF] line from %s, who is not in the party - ignored (members: %s)", key, M.member_list())
        end
        return true
    end
    take_mf(text:sub(#M.TAG + 1), key, sender, now, "chat")
    return true
end

--- CHAT_MSG_PARTY / CHAT_MSG_PARTY_LEADER (event callback: decode and queue only).
function M.on_party(args, now)
    if type(args) ~= "table" then return false end
    now = type(now) == "number" and now or clock()
    local text, sender = line_text(args), args[2]
    if not text or type(sender) ~= "string" or sender == "" then return false end
    local key = wire.key(sender)
    if key == "" or (S.me_key and key == S.me_key) then return false end
    if text:sub(1, #M.TAG) == M.TAG then
        return take_mf(text:sub(#M.TAG + 1), key, sender, now, "chat")
    end
    if not opt("read_pschat") then return false end
    local p = M.parse_polestar(text)
    if not p then return false end
    local o = wire.record(key, now)
    if not o then return false end
    o.quests = o.quests or {}
    if p.starter then
        o.starters = o.starters or {}
        o.starters[p.quest] = now
    elseif p.ready then
        o.quests[p.quest] = "C"
    elseif o.quests[p.quest] == nil or o.quests[p.quest] == false then
        o.quests[p.quest] = {}
    end
    o.ps_chat_at = now
    S.ps_read = S.ps_read + 1
    return true
end

--- The leader's quest share is about to go out (party/quests share_tick): system lines for PUSH_WINDOW s answer it.
function M.note_push(quest, now)
    if type(quest) == "number" then S.push = { quest = quest, at = now } end
end

--- CHAT_MSG_SYSTEM: an answer to my own share.
function M.on_system(args, now)
    if type(args) ~= "table" or not S.push or not S.me_key then return false end
    now = type(now) == "number" and now or clock()
    if type(now) ~= "number" or now - S.push.at > M.PUSH_WINDOW then return false end
    local text = line_text(args)
    if not text then return false end
    for _, row in ipairs(M.SHARE_LINES) do
        local who = text:match(row[1])
        if who and who ~= "" then
            if wire.put_result(S.me_key, S.push.quest, who, row[2], now) then
                S.results = S.results + 1
                trail("quest share %d: %s answered %s (system chat)", S.push.quest, who, row[2])
                return true
            end
        end
    end
    return false
end

-- ---- commands -----------------------------------------------------------------------------------------------------------
--- Leader: send a command to the party (the Party tab buttons, or automatic "come"). `to` = a member name or nil (everyone).
function M.command(kind, to)
    kind = tostring(kind or ""):lower()
    if not M.COMMANDS[kind] then return false end
    local line = "C " .. kind .. (to and (" " .. tostring(to)) or "")
    local text = M.TAG .. line
    if #text > M.MAX then return false end
    if #S.queue >= M.QUEUE_MAX then table.remove(S.queue, 1) end
    table.insert(S.queue, 1, { text = text, tag = "cmd", to = to })
    S.last_cmd = { kind = kind, to = to, sent = true }
    if kind == "sync" then S.need_snapshot, S.u_sig, S.g_sig = true, nil, nil end
    return true
end

--- PP 0.3.3 (log 2026-12-15 10:53:14-10:53:24: core.party.promote("Mr") answered true and the lead never moved, as the
--- "Mister-Bisket" promotes of 12-14 - the native promote does not take on this client): the leader also whispers
--- "[MF] P~<name>" to the member it promotes. The leader's own MFParty addon (0.4.0+) sees that whisper go out
--- (CHAT_MSG_WHISPER_INFORM) and calls the game's PromoteToLeader for that party member; the member's plugin ignores the line.
--- Without the addon nothing changes (stepsync still confirms the hand-over through is_leader and backs off).
function M.promote(name)
    if type(name) ~= "string" or name == "" or name:find("[|~%c]") then return false end
    local text = M.TAG .. "P~" .. name
    if #text > M.MAX then return false end
    for i = #S.queue, 1, -1 do
        if S.queue[i].tag == "P" and not S.queue[i].started then table.remove(S.queue, i) end
    end
    if #S.queue >= M.QUEUE_MAX then table.remove(S.queue) end
    local at = (S.queue[1] and S.queue[1].started) and 2 or 1
    table.insert(S.queue, at, { text = text, tag = "P", to = name })
    return true
end

--- Follower: the command in force: "wait" | "stop" | "come" | nil.
function M.cmd_active(now)
    local c = S.cmd
    if not c then return nil end
    if type(now) == "number" and now > c["until"] then S.cmd = nil return nil end
    return c.kind
end

local function for_me(to, me)
    if to == nil then return true end
    if type(me) ~= "table" then return false end
    local t = to:lower()
    return (type(me.name) == "string" and me.name:lower() == t) or (type(me.key) == "string" and me.key:lower() == wire.key(to):lower())
end

local function take_commands(ctx)
    local list = S.in_cmds
    S.in_cmds = {}
    if ctx.leading or not opt("chat_cmds") then return end
    local lead = ctx.lead
    for _, c in ipairs(list) do
        if type(lead) == "table" and c.from == lead.key and for_me(c.to, ctx.me) then
            S.last_cmd = { kind = c.kind, from = c.from, at = ctx.now }
            trail("party command from the leader: %s", c.kind)
            if c.kind == "go" then
                S.cmd = nil
            elseif c.kind == "sync" then
                S.need_snapshot, S.u_sig, S.g_sig, S.last_u = true, nil, nil, -1e9
            elseif c.kind == "rest" then
                local okr, rs = pcall(require, "resting")
                if okr and type(rs) == "table" and type(rs.request_full) == "function" then
                    local ok, err = pcall(rs.request_full, "the leader asked to rest")
                    if not ok then report("request_full", err) end
                end
            else
                S.cmd = { kind = c.kind, ["until"] = ctx.now + (M.CMD_TIME[c.kind] or 60) }
            end
        end
    end
end

local function auto_come(ctx)
    if not ctx.leading or type(ctx.dist) ~= "function" then return end
    for _, m in ipairs(ctx.members or {}) do
        if type(m) == "table" and m.is_self ~= true and m.online ~= false and type(m.key) == "string" then
            local d = ctx.dist(m)
            if type(d) == "number" and d > M.COME_FAR then
                S.far_since[m.key] = S.far_since[m.key] or ctx.now
                if ctx.now - S.far_since[m.key] >= M.COME_AFTER and ctx.now - (S.come_at[m.key] or -1e9) >= M.COME_GAP then
                    S.come_at[m.key] = ctx.now
                    M.command("come", m.name)
                    trail("whisper: %s is %.0f yd away - asked to come", tostring(m.name), d)
                end
            else
                S.far_since[m.key] = nil
            end
        end
    end
end

-- ---- 0.2.85: the leader's trip (party/ride) ----------------------------------------------------------------------------------
--- Leader: whisper my live ship / tram / lift trip or flight on a change, and an active one again every ride.RESEND s; one "T|-"
--- when it ends. Sent whatever "chat_status" says: the followers board the same transport from it.
function M.trip_tick(now)
    S.trip_at = now
    local okr, ride = pcall(require, "party/ride")
    if not okr or type(ride) ~= "table" then return end
    local ok, t = pcall(ride.leader_trip)
    if not ok then report("leader_trip", t) t = nil end
    local line = ride.line(t)
    if line == "T|-" and S.t_sig == nil then return end              -- nothing ridden, nothing said yet
    if line ~= S.t_sig or (line ~= "T|-" and now - S.t_at >= ride.RESEND) then
        M.queue_front(line, "T")
        if line ~= S.t_sig then trail("whisper: my trip -> %s", line) end
        S.t_sig, S.t_at = line, now
        if line == "T|-" then S.t_sig = nil end
    end
end

--- 0.2.85: main.lua ends its update before party.tick while an AXIOM trip or a flight runs: the leader's trip line (and the
--- queue) still go out from there (party.trip_pump).
function M.trip_pump(now)
    if type(now) ~= "number" then return false end
    if now - (S.trip_at or -1e9) >= M.STATE_GAP then M.trip_tick(now) end
    return pump(now)
end

-- ---- the tick -----------------------------------------------------------------------------------------------------------
--- ctx = { now, player, me, lead, members, leading, dist = fn(member) -> yards|nil }
function M.tick(ctx)
    if type(ctx) ~= "table" or type(ctx.now) ~= "number" then return false end
    local now = ctx.now
    if type(ctx.me) == "table" then S.me_key = ctx.me.key end
    S.recipients = recipients_of(ctx.members, S.me_key)          -- 0.2.77: the whisper targets, from the party roster
    local keys = {}
    for _, r in ipairs(S.recipients) do keys[r.key] = true end
    for _, m in ipairs(type(ctx.members) == "table" and ctx.members or {}) do
        if type(m) == "table" and type(m.key) == "string" and m.is_self ~= true then keys[m.key] = true end
    end
    S.member_keys = keys
    take_commands(ctx)
    if now - (S.state_at or -1e9) >= M.STATE_GAP and opt("chat_status") then
        S.state_at = now
        local far = false
        for _, m in ipairs(ctx.members or {}) do
            if type(m) == "table" and m.is_self ~= true and m.online ~= false and m.visible == false then far = true end
        end
        local u = M.u_line(ctx.player, ctx.leading)
        local usig = M.u_sig(u)                      -- only death and the lead flag force a line; the rest waits for U_GAP
        if u and (usig ~= S.u_sig or (far and now - S.last_u >= M.U_GAP)) then
            M.queue(u, "U")
            S.u_sig, S.last_u = usig, now
        end
        local g = g_line()
        -- 0.3.4 (audit D): the step is resent every G_GAP s too - stepsync forgets a step older than its STEP_MAX_AGE
        if g and (g ~= S.g_sig or now - (S.g_at or -1e9) >= M.G_GAP) then
            M.queue(g, "G")
            S.g_sig, S.g_at = g, now
        end
        quest_tick(now)
        auto_come(ctx)
    end
    if ctx.leading and now - (S.trip_at or -1e9) >= M.STATE_GAP then M.trip_tick(now) end
    return pump(now)
end

function M.status()
    return { sent = S.sent, read = S.read, ps_read = S.ps_read, results = S.results, last_line = S.last_line,
        last_cmd = S.last_cmd, cmd = S.cmd, waiting = #S.queue, whispered = S.whispered, recipients = #S.recipients,
        skipped_mfparty = S.skipped_mfparty, stranger = S.stranger, trips = S.trips, trip_line = S.t_sig }
end

function M._state() return S end

return M
