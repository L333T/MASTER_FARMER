-- ============================================================================
-- Master Farmer - Polestar Party
-- quests: shared-quest holdings (DO / ASSIST), accepting a shared quest, and the optional product-side share
-- (required as "party/quests")
-- ============================================================================
-- Unlike the pure party modules this one calls Sylvanas core, always through pcall (a missing function on an older core is
-- skipped quietly, a throwing one is reported ONCE per place through errorlog.error, else core.log_error). The only clock is the
-- `now` argument, except on_event, which has none and reads the product clock (izi.now, then core.time) to date a queued offer.
--
--   quests.configure(opts)      opts.product_share (default FALSE; party.lua sets it, see PRODUCT SHARE: probe A9 has not shown that select_quest_log_entry +
--                               quest_log_push_quest shares), opts.step_quest = function() -> quest_id|nil, the quest the live
--                               Polestar step is about. Unknown keys are ignored; only the keys given are changed.
--   quests.holdings(me, leader, now)      -> Holding[]
--   quests.member_has(member, quest_id [, now]) -> true | false | nil   (nil = unknown; now defaults to the product clock)
--   quests.leader_holds(leader, quest_id) -> true | false | nil   (the Task 8 plan context's leader_holds reader)
--   quests.on_event(event, args)          -> boolean   only QUEUES "QUEST_DETAIL" / "QUEST_ACCEPT_CONFIRM"; false for any other event
--   quests.tick(now, leader)              -> "accepted" | "confirmed" | nil   sends at most ONE answer per call
--   quests.share_tick(now, me, leader, members) -> quest_id | nil   product-side share, only with opts.product_share
--   quests.product_share()                -> boolean   the current product_share option
--   quests.note_share(now)                a push or a leader quest change was seen: opens the shared-quest window
--   quests.objective_targets(holding)     -> Targets
--   quests.stats()                        -> copy of the counters
--   quests.reset()
--
-- HOLDINGS  (one per quest in MY log, in log order, then the log-less ones by quest id)
--   Holding = { quest_id, mode = "DO"|"ASSIST", complete: boolean, no_log: true|nil, blocked: "full"|nil }
--   complete   core.quests.is_quest_complete(id), the game's own answer; when that call is missing, throws or answers a
--              non-boolean: true when the quest has objectives and every one is finished.
--   mode       "ASSIST" when core.quests.is_quest_flagged_completed(id) is true, or when the LEADER's wire result for me on that
--              quest is a FRESH "done"; otherwise "DO". Only an exact fresh "done" counts (Review Focus 1): a missing, stale or
--              unknown reason, and ok / full / far / on / invalid / low / class / race are never "done". Only the leader's results
--              are read, and only through wire.result(leader.key, id, me.key, now, RESULT_MAX_AGE).
--   log-less   a quest the leader holds (member_has(leader, id) == true) that is not in my log:
--                * a fresh "done" for me -> { mode = "ASSIST", complete = false, no_log = true }
--                * a fresh "full" for me (my log was full when the leader pushed it) -> { mode = "DO", complete = false,
--                  no_log = true, blocked = "full" }. It NEVER produces ASSIST. `blocked` is the string "full" (truthy; party/plan
--                  documents it as boolean|nil and does not read it). A log-less DO entry is not something to walk to: Task 12
--                  must not turn a `no_log` entry into a "do" action.
--   `blocked` is set only on a log-less entry: a quest that is in my log is no longer blocked, whatever an old push said.
--
-- QUEST-LOG SOURCES for ANOTHER member (member_has), in order, the first one that answers wins:
--   (0.2.59, user 2026-12-11: "use Polestar Addon's and LibForeverData addon for all data sources": the quest database addon's
--   get_party_quests is no longer asked.)
--   1. the member's wire Q lines (party/wire): an entry counts/"C" -> true, false -> false; an id with no entry is false when a
--      full snapshot (Q|S) arrived at most C.Q_SNAPSHOT_TRUST seconds ago, and falls through (to 2, else unknown) when only
--      deltas arrived or the snapshot is older. Task 13 harness: a Q|D lost after a snapshot left a follower 30 yd from the
--      leader reading "the leader does not hold it" for a whole quest; the silence of an old snapshot is not knowledge, the
--      in-range query is. An explicit "left the log" entry stays false at any age.
--   2. core.quests.is_unit_on_quest(member.unit, id): IN RANGE ONLY (a valid member.unit), then true / false.
--   For the local player (member.is_self) the answer is my own log (get_quest_log_quest_ids).
--
-- ACCEPTING  (the offer is identified, never guessed)
--   core.quests.get_open_quest_info() names the quest the open detail panel shows: { title, quest_id }, quest_id 0 on the rare
--   panel the client cannot attach an id to; nil when no panel is open. QUEST_ACCEPT_CONFIRM carries (name, quest_title,
--   quest_id "where the client sends it") and core.quests.get_accept_confirmation() has no id (name, title, log_full).
--   on_event only queues (one entry per kind, the newest wins). tick answers, one native answer per tick, never from the event:
--     identified quest id: accept only when ANY source above says the leader holds it (a wire Q line, the in-range
--       query; one source's "not held" never overrides another's "held": a lagging wire record must not refuse a quest the
--       game already shows) and the leader is not me, or id == step_quest().
--     not identified (no id, 0, or the API missing): accept only when the leader's snapshot is non-empty AND the shared-quest
--       window is open: a push result from the leader or a change of the leader's quest set was seen by tick/note_share within
--       SHARE_WINDOW seconds (the first look at a leader is a baseline and opens nothing).
--     anything else is ignored and counted in stats().
--   QUEST_DETAIL -> core.quests.accept_quest().  QUEST_ACCEPT_CONFIRM -> core.quests.confirm_accept_quest() (not when
--   get_accept_confirmation() says the popup is gone or log_full: confirm sends nothing while the log is full).
--   A queued entry older than SHARE_WINDOW seconds is dropped (stats.expired); a detail entry whose panel is not open yet waits.
--
-- PRODUCT SHARE (opts.product_share, default false)
--   Only the leader pushes, the quest of the live Polestar step (step_quest()) first (0.2.39). party.lua turns this on by itself
--   on a leader when no member runs MFParty (no fresh U line from anyone for C.MFPARTY_GRACE s) and off once one arrives, so
--   the two never both push. For a quest in my log, not complete, that at least one other member does not hold (member_has not
--   true and no fresh "done"/"on" result), once per quest per member set: find the log index (get_quest_log_title), then
--   select_quest_log_entry(index) + quest_log_push_quest(). At most one push per call and per PUSH_GAP seconds.
--
-- 0.2.66 (user 2026-12-11: "Implement Sylvanas API quest logic to use along side the Sylvanas Polestar addon API ... for auto
-- sharing, receiving, and other needed logic"):
--   * POLESTAR STEP QUESTS (quests.step_quests): the quest ids of the live Polestar step's open goals and of the along goals
--     (core.addons.polestar.get_current_step().goals / get_along_goals(), status not "done" / "skipped" / "na", quest_id > 0),
--     read at most every STEP_READ_GAP s. RECEIVING: an offer for one of MY step's quests is accepted too (each client runs the
--     same guide). SHARING: the leader pushes its step's quests first, then the step_quest(), then the rest of its log.
--   * RETRIED PUSHES: a quest is pushed to a member set again every PUSH_RETRY s, at most PUSH_TRIES times, while a member still
--     lacks it (member_has, the in-range is_unit_on_quest included): a member who was out of range, mounted or in a dialog at the
--     first push gets it later. Before, one push per member set, forever.
--   * COLLAPSED HEADERS: core.quests.expand_quest_header(0) every EXPAND_GAP s from tick (the stub: get_quest_log_quest_ids and
--     the log-index walk only see rows the quest log shows).
--   * LOG FULL: a party-quest popup refused for a full log is written to the session log once per quest title
--     (quests.blocked() names the last one for party.lua's note).
--   core.quests.get_reward_experience is NOT in the selected stub (docs/API_REQUESTS.md) and is not used.
--
-- Targets = { quest_id, objectives = { index, ... } (the unfinished ones), by_objective = { [index] = shim record },
--             npc_ids = {}, object_ids = {}, item_ids = {}, spawns = { { map, x, y, z, npc_id|object_id }, ... } }
--   The id lists and spawns are the union over every unfinished objective (ids and spawns de-duplicated). Empty lists when the
--   quest is not in my log or the shim knows nothing. Delegates to shim.objective_targets(quest_id, objective_index).
-- ============================================================================

local C = require("party/constants")
local wire = require("party/wire")

local quests = {}

local PUSH_GAP = 2           -- seconds between two product-side pushes
-- 0.2.71 (log 2026-12-12 09:09-09:11: 17 quests x 3 tries every few minutes from the level 28 leader, no offer ever reached the level
-- 36 follower; user 2026-12-12: "current step's quests only; a share with no offer within 10 s is not retried for that member for 30
-- minutes"): only the Polestar step's quests are pushed (no log fallback), and a member still lacking one is pushed again after 30 min
local PUSH_RETRY = 1800      -- 0.2.66: seconds before the same quest is pushed again to a member set that still lacks it (0.2.71: 30 min)
local PUSH_TRIES = 3         -- 0.2.66: pushes of one quest per member set
local EXPAND_GAP = 30        -- 0.2.66: seconds between two expand_quest_header(0) calls
local STEP_READ_GAP = 1      -- 0.2.66: seconds between two reads of the Polestar step's quests
quests.PUSH_RETRY, quests.PUSH_TRIES, quests.EXPAND_GAP = PUSH_RETRY, PUSH_TRIES, EXPAND_GAP

local opts = { product_share = false, step_quest = nil }
local queue = {}             -- { kind = "detail"|"confirm", at, name, title, quest_id }
local stats = {}
local reported = {}
local window_at = nil        -- last time a push or a leader quest change was seen
local last_sig, last_leader = nil, nil
local pushed = {}            -- quest id -> { sig = member set signature, n = pushes, at = last push } (0.2.66)
local last_push_at = nil
local extra = { expand_at = nil, step = nil, step_at = nil, blocked = nil, said = {} }   -- 0.2.66

local function zero_stats()
    stats = { queued = 0, accepted = 0, confirmed = 0, expired = 0, ignored_other_quest = 0, ignored_unidentified = 0,
        no_popup = 0, log_full = 0, pushed = 0, share_no_index = 0, expanded = 0, party_offers = 0, ignored_done = 0,
        ignored_escort = 0, ignored_closes_guide = 0, box_off = 0 }
end
zero_stats()

-- ---- plumbing ------------------------------------------------------------------------------------------------------------
--- Report an error once per place (AGENTS.md section 4: not every frame).
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] quests " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        local ok = pcall(errorlog.error, "quests." .. where, tostring(err))
        if ok then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, msg) end
end

local function clock()
    local izi = (package.loaded["common/izi_sdk"] or select(2, pcall(require, "common/izi_sdk")))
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

local function quests_api()
    return type(core) == "table" and type(core.quests) == "table" and core.quests or nil
end

--- Call core.quests[name](...) guarded. Returns ok, value: ok is false when the function is missing (older core, nothing
--- reported) or threw (reported once).
local function qcall(name, ...)
    local api = quests_api()
    local fn = api and api[name]
    if type(fn) ~= "function" then return false, nil end
    local ok, value = pcall(fn, ...)
    if not ok then report(name, value) return false, nil end
    return true, value
end

local function positive_int(n)
    n = tonumber(n)
    return n and n > 0 and n == math.floor(n) and n or nil
end

--- Game objects come from the client as userdata (tests use tables): both can be indexed.
local function unit_valid(unit)
    local t = type(unit)
    if t ~= "table" and t ~= "userdata" then return false end
    local okf, fn = pcall(function() return unit.is_valid end)
    if not okf then report("unit.is_valid", fn) return false end
    if type(fn) ~= "function" then return false end
    local ok, v = pcall(fn, unit)
    if not ok then report("unit.is_valid", v) return false end
    return v == true
end

-- ---- my own log ----------------------------------------------------------------------------------------------------------
--- The quest ids of my log in log order, nil when the call is missing or failed.
local function own_ids()
    local ok, ids = qcall("get_quest_log_quest_ids")
    if not ok or type(ids) ~= "table" then return nil end
    local out = {}
    for _, id in ipairs(ids) do
        id = positive_int(id)
        if id then out[#out + 1] = id end
    end
    return out
end

--- 0.2.88 (follower log 2026-12-14: "turnin 1437" all session): a quest with NO objectives - none in the game's list and none in
--- Polestar_QuestDB (a delivery / "find this person" quest such as Vahlarriel's Search) - is done once it is in the log: it is
--- handed in at its finish giver. The game's is_quest_complete is not relied on for it.
local function no_objectives(id)
    local okc, objs = qcall("get_quest_objectives", id)
    if okc and type(objs) == "table" and #objs > 0 then return false end
    local okm, shim = pcall(require, "data/shim")
    if not okm or type(shim) ~= "table" or type(shim.quest) ~= "function" then return false end
    local okq, rec = pcall(shim.quest, id)
    if not okq or type(rec) ~= "table" or type(rec.objectives) ~= "table" then return false end
    return #rec.objectives == 0
end
quests._no_objectives = no_objectives

local function is_complete(id)
    local ok, v = qcall("is_quest_complete", id)
    if ok and v == true then return true end
    if no_objectives(id) then return true end
    if ok and type(v) == "boolean" then return v end
    local okc, objs = qcall("get_quest_objectives", id)
    if not okc or type(objs) ~= "table" or #objs == 0 then return false end
    for _, o in ipairs(objs) do
        if type(o) ~= "table" or o.finished ~= true then return false end
    end
    return true
end

local function flagged_completed(id)
    local ok, v = qcall("is_quest_flagged_completed", id)
    return ok and v == true
end

-- ---- another member's quest log ------------------------------------------------------------------------------------------
local function wire_record(member)
    return type(member.key) == "string" and wire.get(member.key) or nil
end

--- member_has, see the header.
function quests.member_has(member, quest_id, now)
    quest_id = positive_int(quest_id)
    if type(member) ~= "table" or not quest_id then return nil end
    if member.is_self == true then
        local ids = own_ids()
        if not ids then return nil end
        for _, id in ipairs(ids) do if id == quest_id then return true end end
        return false
    end
    local o = wire_record(member)
    if o and type(o.quests) == "table" then
        local entry = o.quests[quest_id]
        if entry ~= nil and entry ~= false then return true end
        if entry == false then return false end
        if o.quests_snapshot == true and type(o.snapshot_at) == "number" then
            if type(now) ~= "number" then now = clock() end
            if now - o.snapshot_at <= C.Q_SNAPSHOT_TRUST then return false end
        end
    end
    if unit_valid(member.unit) then
        local ok, v = qcall("is_unit_on_quest", member.unit, quest_id)
        if ok and type(v) == "boolean" then return v end
    end
    return nil
end

--- Phase 3 (I23): Polestar's "2D" message says the member handed the quest in (party/pswire): never shared or waited for again.
function quests.member_done(member, quest_id)
    if type(member) ~= "table" or member.is_self == true then return false end
    local o = wire_record(member)
    return o ~= nil and type(o.handed_in) == "table" and o.handed_in[quest_id] ~= nil
end

function quests.leader_holds(leader, quest_id)
    return quests.member_has(leader, quest_id)
end

--- Does ANY source say this (other) member holds the quest? The wire Q lines, the in-range query: each is asked on
--- its own and a source that says "not held" never overrides another's "held" (a lagging wire record must not refuse a quest
--- the game already shows). Used to accept an offer, not by member_has's ordered answer.
local function held_by_any(member, quest_id)
    if type(member) ~= "table" or member.is_self == true then return false end
    local o = wire_record(member)
    if o and type(o.quests) == "table" then
        local entry = o.quests[quest_id]
        if entry ~= nil and entry ~= false then return true end
    end
    if unit_valid(member.unit) then
        local ok, v = qcall("is_unit_on_quest", member.unit, quest_id)
        if ok and v == true then return true end
    end
    return false
end

--- The set { [id] = true } of the quests a member holds, from the source that can list them (the wire Q
--- lines; is_unit_on_quest answers one id at a time and cannot list), or nil.
local function snapshot(member)
    if type(member) ~= "table" then return nil end
    if member.is_self == true then
        local ids = own_ids()
        if not ids then return nil end
        local set = {}
        for _, id in ipairs(ids) do set[id] = true end
        return set
    end
    local o = wire_record(member)
    if o and type(o.quests) == "table" and (o.quests_snapshot == true or next(o.quests) ~= nil) then
        local set = {}
        for id, entry in pairs(o.quests) do
            if entry ~= false then set[id] = true end
        end
        return set
    end
    return nil
end

-- ---- holdings ------------------------------------------------------------------------------------------------------------
local function fresh_result(leader, quest_id, me, now)
    if type(leader) ~= "table" or type(leader.key) ~= "string" or type(me) ~= "table" or type(me.key) ~= "string" then return nil end
    if leader.key == me.key then return nil end
    return wire.result(leader.key, quest_id, me.key, now, C.RESULT_MAX_AGE)
end

function quests.holdings(me, leader, now)
    local out = {}
    if type(me) ~= "table" then return out end
    local ids = own_ids() or {}
    local in_log = {}
    for _, id in ipairs(ids) do
        in_log[id] = true
        local assist = flagged_completed(id) or fresh_result(leader, id, me, now) == "done"
        out[#out + 1] = { quest_id = id, mode = assist and "ASSIST" or "DO", complete = is_complete(id) }
    end
    -- quests the leader holds that I do not: the leader's results about me name them
    local lo = type(leader) == "table" and type(leader.key) == "string" and leader.key ~= me.key and wire.get(leader.key) or nil
    if lo and type(lo.results) == "table" then
        local extra = {}
        for id in pairs(lo.results) do
            if not in_log[id] then extra[#extra + 1] = id end
        end
        table.sort(extra)
        for _, id in ipairs(extra) do
            local reason = fresh_result(leader, id, me, now)
            if (reason == "done" or reason == "full") and quests.member_has(leader, id) == true then
                if reason == "done" then
                    out[#out + 1] = { quest_id = id, mode = "ASSIST", complete = false, no_log = true }
                else
                    out[#out + 1] = { quest_id = id, mode = "DO", complete = false, no_log = true, blocked = "full" }
                end
            end
        end
    end
    return out
end

--- PICKUPS: the quests the leader holds that I do not hold and have not done (my log, flagged completed), sorted by id. The
--- follower walks to each one's start NPC and accepts it (party.lua "accept"). A quest the leader's push already reported for me
--- ("done", "full", ...) is the push's business and is left out. Unknown leader log = empty.
function quests.missing(me, leader, now)
    local out = {}
    if type(me) ~= "table" or type(leader) ~= "table" or leader.key == me.key then return out end
    local set = snapshot(leader)
    if not set then return out end
    local mine = {}
    for _, id in ipairs(own_ids() or {}) do mine[id] = true end
    for id in pairs(set) do
        if not mine[id] and not flagged_completed(id) and fresh_result(leader, id, me, now) == nil then
            out[#out + 1] = id
        end
    end
    table.sort(out)
    return out
end

-- ---- the shared-quest window ---------------------------------------------------------------------------------------------
--- A signature of what the leader holds and of the newest push result it reported: it changes when the leader gets a quest, drops
--- one, or pushes one.
local function leader_signature(leader)
    local set = snapshot(leader)
    local newest = 0
    local o = type(leader) == "table" and type(leader.key) == "string" and wire.get(leader.key) or nil
    if o and type(o.result_at) == "table" then
        for _, stamps in pairs(o.result_at) do
            for _, at in pairs(stamps) do
                if type(at) == "number" and at > newest then newest = at end
            end
        end
    end
    if not set and newest == 0 then return nil end
    local ids = {}
    for id in pairs(set or {}) do ids[#ids + 1] = id end
    table.sort(ids)
    return table.concat(ids, ",") .. "|" .. tostring(newest)
end

function quests.note_share(now)
    if type(now) == "number" then window_at = now end
end

local function window_open(now)
    return window_at ~= nil and now - window_at <= C.SHARE_WINDOW
end

local function watch_leader(now, leader)
    if type(leader) ~= "table" or leader.is_self == true or type(leader.key) ~= "string" then
        last_sig, last_leader = nil, nil
        return
    end
    if last_leader ~= leader.key then last_sig, last_leader = nil, leader.key end
    local sig = leader_signature(leader)
    if sig == nil then return end
    if last_sig ~= nil and sig ~= last_sig then window_at = now end
    last_sig = sig
end

-- ---- accepting -----------------------------------------------------------------------------------------------------------
function quests.configure(o)
    if type(o) ~= "table" then return end
    if o.product_share ~= nil then opts.product_share = o.product_share == true end
    if o.step_quest ~= nil then opts.step_quest = type(o.step_quest) == "function" and o.step_quest or nil end
end

-- 0.2.69 (user 2026-12-11: "Quests not being accepted by follower from leader correctly"; logs 21:32: the leader pushed
-- every quest 3 times, the follower answered none and logged nothing): the API names no sharer for an offer, but in a party a
-- quest panel this client did not open itself - no interact / use_object / item use for OWN_OFFER_S s and no gossip window -
-- can only be a party member's push. Such an offer is accepted (not a quest already flagged completed); every decision is logged.
quests.OWN_OFFER_S = 12
quests.OWN_CALLS = { "interact", "use_object", "use_item", "use_container_item" }

--- "own" (this client talked to an NPC / object / item just now), "party" (a member's push) or "unknown" (actlog cannot tell:
--- the old rules decide).
function quests.offer_origin()
    local al = package.loaded["actlog"]
    if type(al) ~= "table" or type(al.since) ~= "function" then return "unknown" end
    local ok, d = pcall(al.since, quests.OWN_CALLS)
    if not ok then return "unknown" end
    if type(d) == "number" and d <= quests.OWN_OFFER_S then return "own" end
    local okg, gossip = qcall("is_gossip_frame_shown")
    if okg and gossip == true then return "own" end
    return "party"
end

function quests.on_event(event, args)
    if event ~= "QUEST_DETAIL" and event ~= "QUEST_ACCEPT_CONFIRM" then return false end
    args = type(args) == "table" and args or {}
    local entry = { at = clock(), origin = quests.offer_origin() }
    if event == "QUEST_DETAIL" then
        entry.kind = "detail"
    else
        entry.kind = "confirm"
        entry.name, entry.title, entry.quest_id = args[1], args[2], positive_int(args[3])
    end
    for i = #queue, 1, -1 do
        if queue[i].kind == entry.kind then table.remove(queue, i) end
    end
    queue[#queue + 1] = entry
    stats.queued = stats.queued + 1
    return true
end

local function step_quest()
    if type(opts.step_quest) ~= "function" then return nil end
    local ok, id = pcall(opts.step_quest)
    if not ok then report("step_quest", id) return nil end
    return positive_int(id)
end

-- ---- 0.2.66: the Polestar step's quests ----------------------------------------------------------------------------------
local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

local OPEN_GOAL = { active = true, pending = true }
local function add_goals(goals, list, seen)
    for _, g in ipairs(type(goals) == "table" and goals or {}) do
        local id = type(g) == "table" and OPEN_GOAL[g.status] and positive_int(g.quest_id) or nil
        if id and not seen[id] then seen[id] = true list[#list + 1] = id end
    end
end

--- The quest ids of the live Polestar step's open goals, then of the along goals (core.addons.polestar, live stub core.lua),
--- in guide order, de-duplicated; {} when Polestar is not loaded. Read at most every STEP_READ_GAP s.
function quests.step_quests(now)
    now = type(now) == "number" and now or clock()
    if extra.step and extra.step_at and now >= extra.step_at and now - extra.step_at < STEP_READ_GAP then return extra.step end
    local list, seen = {}, {}
    local ps = type(core) == "table" and type(core.addons) == "table" and core.addons.polestar or nil
    if type(ps) == "table" and type(ps.is_loaded) == "function" then
        local okl, loaded = pcall(ps.is_loaded)
        if not okl then report("polestar.is_loaded", loaded) end
        if okl and loaded == true then
            if type(ps.get_current_step) == "function" then
                local ok, step = pcall(ps.get_current_step)
                if not ok then report("polestar.get_current_step", step)
                elseif type(step) == "table" then add_goals(step.goals, list, seen) end
            end
            if type(ps.get_along_goals) == "function" then
                local ok, along = pcall(ps.get_along_goals)
                if not ok then report("polestar.get_along_goals", along) else add_goals(along, list, seen) end
            end
        end
    end
    extra.step, extra.step_at = list, now
    return list
end

local function in_list(list, id)
    for _, v in ipairs(list or {}) do if v == id then return true end end
    return false
end

--- Collapsed quest-log headers hide quests from the log readers: expand them all, at most every EXPAND_GAP s.
local function ensure_expanded(now)
    if extra.expand_at and now >= extra.expand_at and now - extra.expand_at < EXPAND_GAP then return end
    extra.expand_at = now
    if qcall("expand_quest_header", 0) then stats.expanded = stats.expanded + 1 end
end

--- The last quest a full log kept out: { title, at } or nil.
function quests.blocked()
    return extra.blocked
end

--- Is an offer for `quest_id` (nil = not identified) something to accept? true, or false with the stat to count.
--- Phase 1 (docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md): an offer no rule may take, whoever pushed it - an escort quest
--- (user 2026-12-12 D1: "Always skip") or one whose taking closes a quest my guide accepts in its next steps (QuestDB exclusive
--- set / Codex closedBy, I8). The reason key, or nil.
function quests.refused(quest_id)
    if not quest_id then return nil end
    local okq, pq = pcall(require, "quest/psquests")
    if not okq or type(pq) ~= "table" then return nil end
    if pq.is_escort(quest_id) then return "ignored_escort" end
    local okp, ps = pcall(require, "quest/polestar")
    local ahead = okp and type(ps) == "table" and type(ps.accepts_ahead) == "function" and ps.accepts_ahead() or {}
    for _, x in ipairs(pq.closes(quest_id)) do
        if ahead[x] and x ~= quest_id and not flagged_completed(x) then return "ignored_closes_guide", x end
    end
    return nil
end

local function allowed(quest_id, leader, now, origin)
    -- Phase 3 (D7): "Follower: accept shared quests" off (party.lua sets quests.accept_off on a follower)
    if quests.accept_off == true then return false, "box_off" end
    local usable_leader = type(leader) == "table" and leader.is_self ~= true
    local refused = quests.refused(quest_id)
    if refused then return false, refused end
    if origin == "party" then                                                  -- 0.2.69: a member's push
        if quest_id and flagged_completed(quest_id) then return false, "ignored_done" end
        stats.party_offers = stats.party_offers + 1
        return true
    end
    if quest_id then
        if quest_id == step_quest() then return true end
        if in_list(quests.step_quests(now), quest_id) then return true end      -- 0.2.66: my own Polestar step needs it
        if usable_leader and held_by_any(leader, quest_id) then return true end
        return false, "ignored_other_quest"
    end
    if usable_leader and window_open(now) then
        local set = snapshot(leader)
        if set and next(set) ~= nil then return true end
    end
    return false, "ignored_unidentified"
end

--- What the open detail panel shows: "none" (an API that says no panel is open), "unknown" (the API is missing, or the panel
--- has no id), or "ok", id.
local function open_offer()
    local api = quests_api()
    if not api or type(api.get_open_quest_info) ~= "function" then return "unknown" end
    local ok, info = pcall(api.get_open_quest_info)
    if not ok then report("get_open_quest_info", info) return "unknown" end
    if type(info) ~= "table" then return "none" end
    local id = positive_int(info.quest_id)
    if id then return "ok", id end
    return "unknown"
end

function quests.tick(now, leader)
    if type(now) ~= "number" then return nil end
    ensure_expanded(now)                                                        -- 0.2.66
    watch_leader(now, leader)
    local i = 1
    while i <= #queue do
        local e = queue[i]
        if now - e.at > C.SHARE_WINDOW then
            table.remove(queue, i)
            stats.expired = stats.expired + 1
            trail("quest offer (%s, %s) expired - no quest panel within %d s", e.kind, tostring(e.origin), C.SHARE_WINDOW)
        elseif e.kind == "detail" then
            local status, id = open_offer()
            if status == "none" then
                i = i + 1                           -- the panel is not open (yet): wait for it, within SHARE_WINDOW
            else
                table.remove(queue, i)
                local ok, why = allowed(id, leader, now, e.origin)
                if ok then
                    local called = qcall("accept_quest")
                    trail("quest offer %s (%s): %s", tostring(id), tostring(e.origin), called and "accepted" or "accept_quest failed")
                    if called then stats.accepted = stats.accepted + 1 return "accepted" end
                else
                    stats[why] = stats[why] + 1
                    trail("quest offer %s (%s): not taken - %s", tostring(id), tostring(e.origin), tostring(why))
                end
            end
        else
            table.remove(queue, i)
            local api = quests_api()
            local conf
            local have_conf = api and type(api.get_accept_confirmation) == "function"
            if have_conf then
                local _, c = qcall("get_accept_confirmation")
                conf = c
            end
            if have_conf and type(conf) ~= "table" then
                stats.no_popup = stats.no_popup + 1
            elseif type(conf) == "table" and conf.log_full == true then
                stats.log_full = stats.log_full + 1
                -- 0.2.66: said once per quest title; party.lua shows quests.blocked() as its note
                local title = tostring(conf.title ~= "" and conf.title or e.title or "?")
                extra.blocked = { title = title, at = now }
                if not extra.said[title] then
                    extra.said[title] = true
                    trail("quest log full - cannot take the party quest %s (free a slot)", title)
                end
            else
                local ok, why = allowed(e.quest_id, leader, now, e.origin)
                if ok then
                    local called = qcall("confirm_accept_quest")
                    trail("quest confirm %s (%s): %s", tostring(e.quest_id), tostring(e.origin), called and "confirmed" or "confirm failed")
                    if called then stats.confirmed = stats.confirmed + 1 return "confirmed" end
                else
                    stats[why] = stats[why] + 1
                    trail("quest confirm %s (%s): not taken - %s", tostring(e.quest_id), tostring(e.origin), tostring(why))
                end
            end
        end
    end
    return nil
end

-- ---- product-side share --------------------------------------------------------------------------------------------------
local function log_index(quest_id)
    local okn, n = qcall("get_num_quest_log_entries")
    n = okn and positive_int(n) or nil
    if not n then return nil end
    for i = 1, n do
        local ok, entry = qcall("get_quest_log_title", i)
        if ok and type(entry) == "table" and entry.is_header ~= true and positive_int(entry.quest_id) == quest_id then
            return i
        end
    end
    return nil
end

function quests.share_tick(now, me, leader, members)
    if opts.product_share ~= true or type(now) ~= "number" then return nil end
    if type(me) ~= "table" or type(leader) ~= "table" or type(me.key) ~= "string" or me.key ~= leader.key then return nil end
    if type(members) ~= "table" then return nil end
    if last_push_at and now - last_push_at < PUSH_GAP then return nil end
    local others, keys = {}, {}
    for _, m in ipairs(members) do
        if type(m) == "table" and m.is_self ~= true and m.key ~= me.key and m.online ~= false and m.held ~= true then
            others[#others + 1] = m
            keys[#keys + 1] = m.key
        end
    end
    if #others == 0 then return nil end
    table.sort(keys)
    local sig = table.concat(keys, ",")
    -- 0.2.39 (user: "share the quests the leader is currently using"): the quest of the live Polestar step goes first
    -- 0.2.66: the Polestar step's open goals and the along goals first (quests.step_quests), then step_quest(), then the log
    local order, step = {}, nil
    if type(opts.step_quest) == "function" then
        local oks, q = pcall(opts.step_quest)
        if not oks then report("step_quest", q) else step = positive_int(q) end
    end
    local ids = own_ids() or {}
    local mine, placed = {}, {}
    for _, id in ipairs(ids) do mine[id] = true end
    for _, id in ipairs(quests.step_quests(now)) do
        if mine[id] and not placed[id] then placed[id] = true order[#order + 1] = id end
    end
    if step and mine[step] and not placed[step] then placed[step] = true order[#order + 1] = step end
    for _, id in ipairs(order) do
        local rec = pushed[id]
        if rec and rec.sig ~= sig then rec = nil end
        local due = rec == nil or (rec.n < PUSH_TRIES and now - rec.at >= PUSH_RETRY)
        if due and not is_complete(id) then
            local lacking = false
            for _, m in ipairs(others) do
                local res = wire.result(me.key, id, m.key, now, C.RESULT_MAX_AGE)
                if quests.member_has(m, id, now) ~= true and res ~= "done" and res ~= "on" and not quests.member_done(m, id) then
                    lacking = true
                    break
                end
            end
            if lacking then
                local index = log_index(id)
                if not index then
                    pushed[id] = { sig = sig, n = PUSH_TRIES, at = now }
                    stats.share_no_index = stats.share_no_index + 1
                else
                    local okc = qcall("select_quest_log_entry", index)
                    local okp = okc and qcall("quest_log_push_quest")
                    pushed[id] = { sig = sig, n = (rec and rec.n or 0) + 1, at = now }
                    if okp then
                        last_push_at = now
                        stats.pushed = stats.pushed + 1
                        trail("shared quest %d with the party (try %d of %d)", id, pushed[id].n, PUSH_TRIES)
                        return id
                    end
                end
            end
        end
    end
    return nil
end

function quests.product_share()
    return opts.product_share == true
end

-- ---- objective targets ---------------------------------------------------------------------------------------------------
local function add_unique(list, seen, id)
    if id ~= nil and not seen[id] then seen[id] = true list[#list + 1] = id end
end

function quests.objective_targets(holding)
    local out = { quest_id = type(holding) == "table" and holding.quest_id or nil, objectives = {}, by_objective = {},
        npc_ids = {}, object_ids = {}, item_ids = {}, spawns = {} }
    local id = type(holding) == "table" and positive_int(holding.quest_id) or nil
    if not id then return out end
    local ok, objs = qcall("get_quest_objectives", id)
    if not ok or type(objs) ~= "table" then return out end
    local okr, shim = pcall(require, "data/shim")
    if not okr or type(shim) ~= "table" or type(shim.objective_targets) ~= "function" then
        if not okr then report("shim", shim) end
        return out
    end
    local seen_npc, seen_obj, seen_item, seen_spawn = {}, {}, {}, {}
    for index, o in ipairs(objs) do
        if type(o) == "table" and o.finished ~= true then
            local okt, t = pcall(shim.objective_targets, id, index)
            if not okt then report("objective_targets", t) end
            if okt and type(t) == "table" then
                out.objectives[#out.objectives + 1] = index
                out.by_objective[index] = t
                for _, v in ipairs(t.npc_ids or {}) do add_unique(out.npc_ids, seen_npc, v) end
                for _, v in ipairs(t.object_ids or {}) do add_unique(out.object_ids, seen_obj, v) end
                for _, v in ipairs(t.item_ids or {}) do add_unique(out.item_ids, seen_item, v) end
                for _, s in ipairs(t.spawns or {}) do
                    local key = tostring(s.map) .. ":" .. tostring(s.x) .. ":" .. tostring(s.y) .. ":" .. tostring(s.z)
                    if not seen_spawn[key] then seen_spawn[key] = true out.spawns[#out.spawns + 1] = s end
                end
            end
        end
    end
    return out
end

function quests.stats()
    local copy = {}
    for k, v in pairs(stats) do copy[k] = v end
    copy.pending = #queue
    return copy
end

function quests.reset()
    opts = { product_share = false, step_quest = nil }
    queue = {}
    reported = {}
    window_at, last_sig, last_leader, last_push_at = nil, nil, nil, nil
    pushed = {}
    extra = { expand_at = nil, step = nil, step_at = nil, blocked = nil, said = {} }
    zero_stats()
end

return quests
