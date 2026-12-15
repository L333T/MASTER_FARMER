-- ============================================================================
-- Master Farmer - Polestar Party
-- pswire: Polestar's own hidden party messages (prefix "Polestar") into party/wire's records (required as "party/pswire")
-- ============================================================================
-- Phase 3 (I23) of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md. Every party member running Polestar sends them on the PARTY
-- addon channel once the members answered its hello (Polestar/Quests/Party.lua:6-82). CHAT_MSG_ADDON: args[1] prefix,
-- args[2] message, args[3] channel, args[4] sender (core.lua.txt:146-151). Read while "Read Polestar's party messages" is on:
--   1|<quests>  1S|<quests>  1R|<quests>   progress ("33:5/8,0/1;60:-"; "33:-" left the log, "33:" no objectives); S / R replace
--   1P|<step>|<ver>|<pack>|<packVer>|<guide>  the live step (0: none)
--   2U|<level>|<xp %>|<class>|<race>|<ver>    level and XP
--   2D|<quest>,<quest>,...                    quests handed in around the live step
-- Positions, health and mana are not in them (get_party_members gives positions; party/pchat the rest).
--
-- PROBE (U5): whether the event fires for a prefix another addon registered is not documented. For PROBE_TIME s after the first
-- party tick every CHAT_MSG_ADDON prefix seen is counted; the list is logged once ("pswire probe: ..."), so one session log
-- answers U5. The decoder is wired either way: it only acts when "Polestar" lines arrive.
-- ============================================================================

local wire = require("party/wire")

local M = {}

M.PREFIX = "Polestar"
M.MAX = 255
M.PROBE_TIME = 120

local S

function M.reset()
    S = { decoded = 0, bad = 0, probe_from = nil, probe = {}, probe_said = false, kinds = {} }
end
M.reset()

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

local function split(text, sep)
    local out = {}
    for f in (text .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do out[#out + 1] = f end
    return out
end

--- "33:5/8,0/1;60:-;61:" -> { [33] = {{5,8},{0,1}}, [60] = false, [61] = {} } or nil when malformed.
function M.quest_body(body)
    if type(body) ~= "string" then return nil end
    local out = {}
    if body == "" then return out end
    for entry in (body .. ";"):gmatch("([^;]*);") do
        local id, state = entry:match("^(%d+):(.*)$")
        id = tonumber(id)
        if not id or #entry > 200 then return nil end
        if state == "-" then
            out[id] = false
        elseif state == "" then
            out[id] = {}
        else
            local counts = {}
            for pair in (state .. ","):gmatch("([^,]*),") do
                local c, m = pair:match("^(%d+)/(%d+)$")
                if not c then return nil end
                counts[#counts + 1] = { tonumber(c), tonumber(m) }
            end
            out[id] = counts
        end
    end
    return out
end

--- One message -> kind, data | nil.
function M.decode(text)
    if type(text) ~= "string" or #text > M.MAX or #text < 2 or text:find("[%z\1-\31]") then return nil end
    local head, rest = text:match("^(%d%a?)|(.*)$")
    if not head then return nil end
    if head == "1" or head == "1S" or head == "1R" then
        local q = M.quest_body(rest)
        if not q then return nil end
        return "Q", { quests = q, replace = head ~= "1" }
    elseif head == "1P" then
        local f = split(rest, "|")
        local step = tonumber(f[1])
        if not step or #f < 5 then return nil end
        return "P", { step = step, guide = f[5] }
    elseif head == "2U" then
        local f = split(rest, "|")
        local lvl, xp, class = tonumber(f[1]), tonumber(f[2]), tonumber(f[3])
        if not lvl or lvl < 1 or not xp then return nil end
        return "U", { level = lvl, xp = xp, class_id = class }
    elseif head == "2D" then
        local ids = {}
        for id in rest:gmatch("%d+") do ids[#ids + 1] = tonumber(id) end
        return "D", { quests = ids }
    end
    return nil
end

local function on(key)
    local ok, o = pcall(require, "party/opts")
    if not ok or type(o) ~= "table" then return true end
    local okv, v = pcall(o.on, key)
    return not okv or v ~= false
end

--- The probe clock starts at the first party tick (party.lua calls M.start(now) every tick; only the first counts).
function M.start(now)
    if S.probe_from == nil and type(now) == "number" then S.probe_from = now end
    if S.probe_from and not S.probe_said and type(now) == "number" and now - S.probe_from >= M.PROBE_TIME then
        S.probe_said = true
        local list = {}
        for p, n in pairs(S.probe) do list[#list + 1] = string.format("%s x%d", p, n) end
        table.sort(list)
        trail("pswire probe (U5): CHAT_MSG_ADDON prefixes in %d s: %s; Polestar lines decoded %d", M.PROBE_TIME,
            #list > 0 and table.concat(list, ", ") or "none", S.decoded)
    end
end

--- CHAT_MSG_ADDON (event callback: decode and store only).
function M.on_addon(args, now)
    if type(args) ~= "table" then return false end
    local prefix = args[1]
    if type(prefix) == "string" and S.probe_from and not S.probe_said then
        S.probe[prefix] = (S.probe[prefix] or 0) + 1
    end
    if prefix ~= M.PREFIX or not on("read_pswire") then return false end
    local sender = args[4]
    if type(sender) ~= "string" or sender == "" then return false end
    local kind, d = M.decode(args[2])
    if not kind then S.bad = S.bad + 1 return false end
    local o = wire.record(sender, now)
    if not o then return false end
    o.quests = o.quests or {}
    if kind == "Q" then
        -- 0.3.4 (audit E): Polestar writes a quest without objectives as "33:" ({}: no completion marker), MFParty as "C"
        -- when it is ready to hand in. While the member's MFParty is fresh its "C" stands: an empty Polestar entry never
        -- turns a ready quest back into an open one (party.lua wire_complete).
        local before = o.quests
        local keep_c = type(wire.mfparty_fresh) == "function" and wire.mfparty_fresh(wire.key(sender), o.at)
        if d.replace then
            o.quests = {}
            o.quests_snapshot = true
            o.snapshot_at = o.at
        end
        for id, v in pairs(d.quests) do
            if keep_c and type(v) == "table" and #v == 0 and before[id] == "C" then
                o.quests[id] = "C"
            else
                o.quests[id] = v
            end
        end
    elseif kind == "P" then
        -- 0.3.4 (audit D): "1P|0" (no live step) clears the member's step instead of leaving the last one standing
        if type(wire.set_step) == "function" then wire.set_step(o, d.guide, d.step, nil, o.at)
        elseif d.step >= 1 and d.guide ~= "" then o.guide_id, o.step, o.step_at = d.guide, d.step, o.at end
    elseif kind == "U" then
        o.level, o.xp, o.ps_u_at = d.level, d.xp, o.at
        if d.class_id then o.class_id = d.class_id end
    elseif kind == "D" then
        o.handed_in = o.handed_in or {}
        for _, id in ipairs(d.quests) do o.handed_in[id] = o.at end
    end
    o.ps_at = o.at
    S.decoded = S.decoded + 1
    S.kinds[kind] = (S.kinds[kind] or 0) + 1
    return true
end

function M.status()
    return { decoded = S.decoded, bad = S.bad, probe_done = S.probe_said }
end

return M
