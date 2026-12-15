-- Exit policy (3.0.0, last known good): confirmed result -> release once ->
-- stop-only drain -> ten continuous observed idle seconds -> one exclusive
-- leave_battlefield request -> world-transfer events -> confirmed outside ->
-- requeue. No retries. If the slot is already empty (the game is removing
-- the player — session 2026-11-02 18-01), the call is skipped. If the API
-- is missing, automatic removal is the fallback.
-- ============================================================================
-- Auto BG - bg.lua
-- The battleground loop: battlemaster -> queue -> accept -> fight -> leave ->
-- queue again, until Stop.
-- ============================================================================
-- BATTLEMASTER (Battleground tab "Set Battlemaster from Target"): target the
-- battlemaster NPC and press the button - its npc id, name, position and map
-- are saved (scripts_data, per character set). That NPC decides which
-- battleground is queued.
--
-- STATES (the queue slots 1..3 come from core.game_ui.get_battlefield_status):
--   in_bg     a slot is "active" (or the instance type is "pvp"): pvp.lua fights
--             and regroups. Dead: release the spirit, wait at the graveyard for
--             the spirit healer's resurrection (a player's resurrect is
--             accepted), then on with the fight.
--   leaving   winner confirmed: release, drain, hold, then one exclusive
--             leave_battlefield. Outside, settle and requeue.
--   invited   a slot is "confirm": accept_battlefield_port(slot, true).
--   queued    a slot is "queued": stand and wait.
--   to_npc    not queued: walk to the battlemaster (mount over the Mount yd),
--   talk      within TALK_YD, a POLLED sequence (2.0.1 - the window events
--             alone were missed when the window was already open, and the
--             bot stood at the NPC): interact -> GOSSIP_S later, the gossip
--             page (is_gossip_frame_shown / get_gossip_options) -> its
--             battleground option -> JOIN_S later join_battlefield ("Join
--             Battle") -> QUEUE_WAIT s for the status to read "queued", else
--             again from the interact.
--             2.0.2: join_battlefield takes the BATTLEGROUND ID (2 Warsong
--             Gulch, 3 Arathi Basin, 1 Alterac Valley, 7 Eye of the Storm -
--             the Battleground tab's choice), not a list position: 2.0.1
--             tried 0 (nothing) and 1 (queued Alterac Valley, not WSG).
--             Every change of the three queue slots is logged.
--             GOSSIP_SHOW / BATTLEFIELDS_SHOW only speed the steps up.
-- World death (outside a battleground): release, then the corpse is the
-- player's own business - Auto BG waits.
-- Core API only. Queue/accept support depends on the client. One exclusive
-- leave_battlefield after the idle hold, never during an already-started
-- removal and never retried.
-- ============================================================================

local follow = require("follow")
local bgnav = require("bgnav")
local mount = require("mount")
local pvp = require("pvp")
local ilog = require("ialog")

local M = {}
local m = follow.m

local TALK_YD = 5.0
local GOSSIP_S = 0.8          -- s after the interact before reading the gossip page
local JOIN_S = 0.8            -- s after the gossip pick before Join Battle
local QUEUE_WAIT = 5.0        -- s after Join Battle for the status to read "queued"
-- 2.65.0: the queue gives up being eager. After QUEUE_EAGER tries in a row
-- (Deserter, the wrong level or faction, a battlemaster that will not talk)
-- the next try waits QUEUE_BACKOFF_S; a battlemaster not in sight within
-- BM_LOST_S at its spot counts as a failed try instead of waiting forever.
local QUEUE_EAGER = 4
local QUEUE_BACKOFF_S = 60.0
local BM_LOST_S = 15.0
local ACCEPT_S = 3.0
local RELEASE_S = 3.0
-- Loading/entry protection also covers automatic removal. Leaving-world stays
-- quiet until an entering-world event, then the normal settling window applies.
local QUIET_S = 8.0
local SETTLE_S = 3.0
-- Continuous observed idle is required; an unresolved drain never times out
-- into the wait-for-removal phase.
local OVER_HOLD_S = 10.0
local OUTSIDE_STABLE_S = 3.0
-- Invite acceptance remains armed separately from completed-match exit.
local PORT_ARM_S = 0.5
local SLOTS = 3

local DIR = (type(MASTER_FARMER) == "table" and MASTER_FARMER.data_dir) or "intelligent_ally"
local FILE = DIR .. "/auto_bg.txt"
local STATS_FILE = DIR .. "/auto_bg_stats.txt"   -- 2.0.1: the pop-up's all-time totals
local HISTORY_FILE = DIR .. "/auto_bg_bm_history.txt"   -- 3.13.0: the battlemasters used before

local opts = {
    requeue = function() return true end,
    battleground_id = function() return 2 end,          -- 2.0.2: Warsong Gulch
    leave_now = function() return false end,              -- compatibility only; exclusive leave is automatic
    avoid = function() return false end,
    battleground_name = function() return "Warsong Gulch" end,
    mount_over = function() return 60 end,
    accept_wait = function() return 0 end,                -- 2.64.0: s the invite waits before accept
}
-- 2.64.0 (user: port from Desktop\BG\bg_movement.lua accept_delay): the Enter Battle invite
-- waits accept_wait s from the moment it shows before accept_battlefield_port. Capped at
-- ACCEPT_WAIT_MAX so a large value never runs into the invite's own expiry.
local ACCEPT_WAIT_MAX = 60
function M.bind(o) for k, v in pairs(o) do opts[k] = v end end

local st = {
    running = false, paused = false, state = "stopped", note = "Stopped",
    bm = nil, loaded = false,
    history = {},                -- 3.13.0: previous battlemasters, newest first (HISTORY_MAX)
    talk_t = -1e9, join_t = -1e9, accept_t = -1e9, talk_step = "interact", step_t = -1e9, tries = 0, release_t = -1e9, ended_t = nil, left_t = -1e9,
    gossip_open = false, window_open = false, matches = 0, wins = 0, losses = 0,
    -- 2.0.1: the stats pop-up - this session and all time (saved)
    kills = 0, deaths = 0, joined = 0, dead_seen = false, was_in_bg = false, since = nil,
    team = nil,                 -- 2.57.0: our side this match (0 Horde / 1 Alliance)
    outcome = nil,              -- 2.58.0: how the last match ended, in words
    ran = nil,                  -- 2.59.0: how long it ran, "12:34" or nil
    total = { kills = 0, deaths = 0, joined = 0, played = 0, won = 0 }, total_loaded = false,
}
M.stats = { joins = 0, accepts = 0, leaves = 0, releases = 0 }

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

-- ------------------------------------------------------------------ stats --
local function ensure_dir()
    local acc = nil
    for part in DIR:gmatch("[^/]+") do
        acc = acc and (acc .. "/" .. part) or part
        pcall(core.create_data_folder, acc)
    end
end

local function load_totals()
    if st.total_loaded then return end
    st.total_loaded = true
    local ok, data = pcall(core.read_data_file, STATS_FILE)
    if not ok or type(data) ~= "string" then return end
    local k, d, j, p, w = data:match("STATS|(%d+)|(%d+)|(%d+)|(%d+)|(%d+)")
    if k then
        st.total = { kills = tonumber(k), deaths = tonumber(d), joined = tonumber(j), played = tonumber(p), won = tonumber(w) }
    end
end

local function save_totals()
    local tt = st.total
    pcall(function()
        ensure_dir()
        core.create_data_file(STATS_FILE)
        core.write_data_file(STATS_FILE, string.format("STATS|%d|%d|%d|%d|%d", tt.kills, tt.deaths, tt.joined, tt.played, tt.won))
    end)
end

local function count(key)
    load_totals()
    st[key] = st[key] + 1
    st.total[key] = st.total[key] + 1
    save_totals()
end

pvp.on_kill = function() count("kills") end

--- Session and all-time counts for the stats pop-up.
function M.counts()
    load_totals()
    return {
        kills = st.kills, deaths = st.deaths, joined = st.joined, played = st.matches, won = st.wins, lost = st.losses,
        total = st.total, since = st.since,
    }
end

-- ------------------------------------------------------------ battlemaster --
M.HISTORY_MAX = 8
local BM_PATTERN = "BM|(%d+)|([^|\n]*)|([%-%d%.]+)|([%-%d%.]+)|([%-%d%.]+)|(%-?%d+)"

local function bm_line(b)
    return string.format("BM|%d|%s|%.2f|%.2f|%.2f|%d", tonumber(b.npc_id) or 0,
        (tostring(b.name or "Battlemaster"):gsub("[|\r\n]", "")), b.x, b.y, b.z, tonumber(b.map) or 0)
end

local function parse_bm(id, name, x, y, z, map)
    return { npc_id = tonumber(id), name = name, x = tonumber(x), y = tonumber(y), z = tonumber(z), map = tonumber(map) }
end

local function save()
    if not st.bm then return end
    local b = st.bm
    pcall(function()
        local acc = nil
        for part in DIR:gmatch("[^/]+") do
            acc = acc and (acc .. "/" .. part) or part
            pcall(core.create_data_folder, acc)
        end
        ensure_dir()
        core.create_data_file(FILE)
        core.write_data_file(FILE, bm_line(b))
    end)
end

-- 3.13.0 (user 2026-12-10: "Add previous NPC battle masters into the 'Battleground' Tab"): every
-- battlemaster set (from the target or on a Navigation tab arrival) goes to the front of a saved
-- list, so one used before can be made current again without walking up to it and targeting it.
-- One file, rewritten whole: core.create_data_file empties it and core.write_data_file appends,
-- so the list is written in a single write after the create.
--- The same battlemaster: the same npc on the same map, or (npc unknown) the same spot.
local function same_bm(a, b)
    if (tonumber(a.map) or 0) ~= (tonumber(b.map) or 0) then return false end
    if (tonumber(a.npc_id) or 0) > 0 and (tonumber(b.npc_id) or 0) > 0 then return tonumber(a.npc_id) == tonumber(b.npc_id) end
    return math.abs(a.x - b.x) < 3 and math.abs(a.y - b.y) < 3 and math.abs(a.z - b.z) < 5
end

local function save_history()
    local lines = {}
    for i = 1, #st.history do lines[i] = bm_line(st.history[i]) end
    local ok, err = pcall(function()
        ensure_dir()
        local created = core.create_data_file(HISTORY_FILE)
        if created == false then error("could not create " .. HISTORY_FILE) end
        core.write_data_file(HISTORY_FILE, table.concat(lines, "\n"))
    end)
    if not ok and not st.history_err then
        st.history_err = true
        ilog.info("battlemaster history not saved: %s", tostring(err))
    end
end

--- Put `b` at the front of the history (a copy), without duplicates, at most HISTORY_MAX.
local function remember(b)
    if type(b) ~= "table" or type(b.x) ~= "number" then return end
    local row = { npc_id = b.npc_id, name = b.name, x = b.x, y = b.y, z = b.z, map = b.map }
    local list = { row }
    for _, h in ipairs(st.history) do
        if not same_bm(h, row) and #list < M.HISTORY_MAX then list[#list + 1] = h end
    end
    st.history = list
    save_history()
end

function M.load()
    if st.loaded then return end
    st.loaded = true
    local okh, hist = pcall(core.read_data_file, HISTORY_FILE)
    if okh and type(hist) == "string" then
        for id, name, x, y, z, map in hist:gmatch(BM_PATTERN) do
            if #st.history < M.HISTORY_MAX then st.history[#st.history + 1] = parse_bm(id, name, x, y, z, map) end
        end
    end
    local ok, data = pcall(core.read_data_file, FILE)
    if not ok or type(data) ~= "string" then return end
    local id, name, x, y, z, map = data:match(BM_PATTERN)
    if id then
        st.bm = parse_bm(id, name, x, y, z, map)
        -- a battlemaster saved before 3.13.0 starts the list
        local listed = false
        for _, h in ipairs(st.history) do if same_bm(h, st.bm) then listed = true break end end
        if not listed then remember(st.bm) end
    end
end

--- 3.13.0: the previous battlemasters, newest first (copies; read-only for the caller).
function M.history()
    local out = {}
    for i, h in ipairs(st.history) do
        out[i] = { npc_id = h.npc_id, name = h.name, x = h.x, y = h.y, z = h.z, map = h.map,
            current = st.bm ~= nil and same_bm(h, st.bm) }
    end
    return out
end

--- 3.13.0: make history entry `i` the battlemaster again. Returns ok, message.
function M.use_history(i)
    local h = st.history[tonumber(i) or 0]
    if not h then return false, "That battlemaster is no longer in the list" end
    st.bm = { npc_id = h.npc_id, name = h.name, x = h.x, y = h.y, z = h.z, map = h.map }
    save()
    remember(st.bm)
    ilog.info("battlemaster set from the history: %s (npc %s) map %s", tostring(st.bm.name),
        tostring(st.bm.npc_id), tostring(st.bm.map))
    return true, "Battlemaster: " .. tostring(st.bm.name)
end

--- 3.13.0: drop history entry `i` (the current battlemaster stays set).
function M.forget_history(i)
    i = tonumber(i) or 0
    if not st.history[i] then return false end
    table.remove(st.history, i)
    save_history()
    return true
end

--- Save the current target as the battlemaster. Returns ok, message.
function M.set_battlemaster(me)
    me = me or follow.me()
    local t = me and m(me, "get_target")
    if not t or m(t, "is_valid") ~= true then return false, "Target the battlemaster NPC first" end
    if m(t, "is_player") == true then return false, "That is a player - target the battlemaster NPC" end
    local p = m(t, "get_position")
    if not p then return false, "Cannot read the NPC's position" end
    local okm, map = pcall(core.get_map_id)
    st.bm = { npc_id = m(t, "get_npc_id") or 0, name = tostring(m(t, "get_name") or "Battlemaster"),
        x = p.x, y = p.y, z = p.z, map = (okm and tonumber(map)) or 0 }
    save()
    remember(st.bm)
    ilog.info("battlemaster set: %s (npc %s) at %.1f %.1f %.1f map %s", st.bm.name, tostring(st.bm.npc_id),
        p.x, p.y, p.z, tostring(st.bm.map))
    return true, "Battlemaster: " .. st.bm.name
end

--- 3.11.0: save a battlemaster from the Navigation tab's data (bmtravel.lua) on
--- arrival - no target needed. The map is read now, as set_battlemaster does,
--- so the to_npc map check compares like with like.
function M.set_battlemaster_record(row)
    if type(row) ~= "table" or type(row.x) ~= "number" or type(row.y) ~= "number" then return false end
    local okm, map = pcall(core.get_map_id)
    st.bm = { npc_id = tonumber(row.npc) or 0, name = tostring(row.name or "Battlemaster"),
        x = row.x, y = row.y, z = tonumber(row.z) or 0, map = (okm and tonumber(map)) or 0 }
    save()
    remember(st.bm)
    ilog.info("battlemaster set from the Navigation tab: %s (npc %s) at %.1f %.1f %.1f map %s", st.bm.name,
        tostring(st.bm.npc_id), st.bm.x, st.bm.y, st.bm.z, tostring(st.bm.map))
    return true
end

function M.battlemaster() return st.bm end


-- ------------------------------------------------------------------ queue --
--- slot, status of the most advanced queue slot ("active" > "confirm" > "queued").
--- 2.14.0 (review: three slot reads, then three more for the log, then again for
--- in_battleground): the slots are read once per update time and shared.
local slot_cache = { t = nil, list = {} }
-- ----------------------------------------------------------------------------
-- 2.58.0: WHICH BATTLEFIELD FUNCTIONS THIS CLIENT ACTUALLY HAS
-- ----------------------------------------------------------------------------
-- The whole battlefield section of core.game_ui is version-dependent, and the
-- halves are not interchangeable. Declared in the stub does NOT mean answered
-- here - all eleven are declared.
--
--   WORK on Retail, TBC Classic, MoP Classic and Forever - the three this
--   product uses, and the only ones it may use:
--     get_battlefield_status(index)      "confirm" / "queued" / "active" /
--                                        "error" / "none"
--     get_battlefield_winner()           nil in progress, 0 Horde, 1 Alliance,
--                                        2 TIE
--     get_battlefield_arena_faction()    0 Horde, 1 Alliance (our TEAM's side)
--
--   ALWAYS 0 on TBC Classic and MoP Classic (so useless here - a dead read
--   looks exactly like "the match has not started"):
--     get_battlefield_state(), get_active_match_state()
--
--   nil or EMPTY on TBC Classic and MoP Classic (Retail / Forever only):
--     get_active_match_winner(), get_score_info(index),
--     get_match_pvp_stat_column(id), get_match_pvp_stat_columns(),
--     get_active_match_personal_rated_info()
--
--   TBC Classic / MoP Classic / Forever only (nil on Retail), unused here:
--     get_battlefield_run_time()         ms since the battle started
--
-- And on Classic Era, Titan (China) and the private-server clients (Vanilla
-- 1.14 / TBC 2.5.3) EVERY one of them answers nil. in_battleground() still
-- works there, because core.get_instance_type is not part of this section -
-- but nothing can be queued and the match end cannot be read, so the API
-- check below says so once instead of looking like a bot that will not start.
-- tests/test_battlefield_api.lua fails the build if any product reaches for
-- one of the six that do not answer on this client.
local api_warned = false
local api_t = nil

--- 2.58.0: has this client got the battlefield API at all? get_battlefield_status
--- answers a STRING on every client that has it ("none" when not queued), so a
--- non-string from every slot means the section is not exposed. Checked over
--- API_GRACE s, because a loading screen answers nothing either.
local API_GRACE = 15.0
local function check_api(t, list)
    if api_warned then return end
    for i = 1, SLOTS do
        if type(list[i]) == "string" and list[i] ~= "?" then api_t = nil return end
    end
    api_t = api_t or t
    if t - api_t < API_GRACE then return end
    api_warned = true
    ilog.info("this client does not expose the battlefield queue API "
        .. "(core.game_ui.get_battlefield_status answered nothing for %.0f s): queueing and the "
        .. "match-end read are unavailable. Classic Era, Titan and the private-server builds "
        .. "(Vanilla 1.14 / TBC 2.5.3) return nil for the whole battlefield section.", API_GRACE)
end
M._api_warned = function() return api_warned end

local function read_slots()
    local tn = now()
    if slot_cache.t == tn then return slot_cache.list end
    local list = {}
    for i = 1, SLOTS do
        local ok, s = pcall(core.game_ui.get_battlefield_status, i)
        list[i] = ok and s or "?"
    end
    slot_cache.t, slot_cache.list = tn, list
    check_api(tn, list)                             -- 2.58.0
    return list
end
M._read_slots = read_slots

function M.queue_status()
    local rank = { active = 3, confirm = 2, queued = 1 }
    local best, best_s = nil, "none"
    local list = read_slots()
    for i = 1, SLOTS do
        local s = list[i]
        if st.outside_confirmed and s == "active" then s = "none" end
        if type(s) == "string" and rank[s] and (not best or rank[s] > rank[best_s]) then best, best_s = i, s end
    end
    return best, best_s
end

--- 2.30.0: Sentinel is not quiet yet - a query of ours is still out (v0.24 retries a
--- refused one for ~6 s; navsm drops a query from its count after 8 s), or the client is
--- not idle (navigating / awaiting a path / recovering). The reason, or nil.
local function sentinel_busy()
    local nv = package.loaded["navsm"]
    if type(nv) ~= "table" then return nil end
    local okq, n = pcall(nv.queries_out)
    if okq and type(n) == "number" and n > 0 then return string.format("%d AXIOM quer%s out", n, n == 1 and "y" or "ies") end
    local S = package.loaded["axiom"]
    local c = type(nv.client) == "function" and nv.client() or nil
    if c and type(S) == "table" then
        local st_ = S.state(c)
        if st_ == "navigating" or S.path_pending(c) then return "AXIOM still navigating" end
    end
    return nil
end
M._sentinel_busy = sentinel_busy

--- 2.66.0: what is still in flight, in words, or nil when everything is quiet.
--- READ ONLY - nothing is stopped, sent or cleared from here. The end-of-match
--- hold needs to know when the release has taken effect WITHOUT performing an
--- action to find out: a stop re-sent beside leave_battlefield is the signature
--- of every exit crash in this file (21:13, 21:38, 15:32, 12:28, 06:01).
local function busy_now(me)
    if m(me, "is_valid") ~= true then return "player unavailable" end
    local nv = package.loaded["navsm"]
    if nv and type(nv.release_pending) == "function" and nv.release_pending() then
        return "movement-handler releases awaiting render"
    end
    local nav_busy = sentinel_busy()
    if nav_busy then return nav_busy end
    if bgnav.walking() then return "a walk of ours is still running" end
    local cm = package.loaded["combatmove"]
    if cm and cm.active() then return "the combat mover is still running" end
    local nv = package.loaded["navsm"]
    if type(nv) == "table" and type(nv._stop_req) == "function" then
        local okr, r = pcall(nv._stop_req)
        if okr and r then return "a deferred stop is still queued" end
    end
    if m(me, "is_moving") == true then return "the player is still moving" end
    if m(me, "is_casting_spell") == true or m(me, "is_channelling_spell") == true then
        return "a cast is still going out"
    end
    return nil
end
M._busy_now = busy_now

--- Clear battleground references once at release, before the quiet interval.
--- No cache clear, key release or navigation stop shares the native leave frame.
-- The launcher delegates common/* requires to its parent environment, so
-- those modules need not appear in this product's private package.loaded.
local function loaded_helper(path)
    local hit = package.loaded[path]
    if type(hit) == "table" then return hit end
    local sense = package.loaded["sense"]
    if sense and type(sense.loaded) == "function" then
        hit = sense.loaded(path)
        if type(hit) == "table" then return hit end
    end
    local paths = package.loaded["bgpaths"]
    if path == "common/utility/evade_helper" and paths and type(paths.loaded_evade) == "function" then
        return paths.loaded_evade()
    end
end
local function drop_bg_state()
    local done = {}
    local inp = core.input
    if type(inp) == "table" and type(inp.clear_target) == "function" then
        local ok, r = pcall(inp.clear_target)
        done[#done + 1] = (ok and r == true) and "target cleared" or "target: no ClearTarget"
    end
    local nv = package.loaded["navsm"]
    if type(nv) == "table" and type(nv.clear_zones) == "function" then
        local ok, r = pcall(nv.clear_zones)
        done[#done + 1] = (ok and r == true) and "AXIOM zones cleared" or "AXIOM zones: no obstacle:clear"
    end
    local ev = loaded_helper("common/utility/evade_helper")
    if type(ev) == "table" and type(ev.clear_cache) == "function" then
        local ok = pcall(ev.clear_cache, ev)
        done[#done + 1] = ok and "evade cache cleared" or "evade cache clear FAILED"
    end
    local ph = loaded_helper("common/utility/pvp_helper")                 -- 2.13.8
    if type(ph) == "table" and type(ph.clear_all_trinket_history) == "function" then
        local ok = pcall(ph.clear_all_trinket_history, ph)
        done[#done + 1] = ok and "trinket history cleared" or "trinket history clear FAILED"
    end
    return #done > 0 and table.concat(done, ", ") or "nothing held"
end
M._drop_bg_state = drop_bg_state

--- 2.3.1: stop every walk the safe way (deferred while young) and report
--- whether the player has stood still, not casting, for SETTLE_S.
--- 2.30.0 (crash 2026-10-25 12:28, right after leave_battlefield on 2.29.0, a Sentinel
--- query refused 4 s before): Sentinel quiet too (sentinel_busy) - no query of ours out,
--- the client idle - for the whole SETTLE_S.
local function settled(me, t)
    bgnav.stop()
    local cm = package.loaded["combatmove"]
    if cm then pcall(cm.stop) end
    local nav_busy = sentinel_busy()
    if nav_busy and st.settle_why ~= nav_busy then
        st.settle_why = nav_busy
        ilog.write("settle_nav", 5, "standing still before the port: waiting - %s", nav_busy)
    end
    local busy = bgnav.walking() or (cm and cm.active()) or m(me, "is_moving") == true or nav_busy ~= nil
        or m(me, "is_casting_spell") == true or m(me, "is_channelling_spell") == true
    -- a gap in the polling (another state ran meanwhile) starts the count again
    if busy or t - (st.settle_seen or -1e9) > 1.0 then st.still_since = nil end
    st.settle_seen = t
    if busy then return false end
    st.still_since = st.still_since or t
    return (t - st.still_since) >= SETTLE_S
end
M.settled = settled

--- 2.12.4 phase 1: release everything before a port call. True once armed PORT_ARM_S.
local function port_ready(t, why)
    if not st.arm_t then
        st.arm_t = t
        pvp.reset()
        bgnav.stop(true)                      -- follow off, walk stopped, look / pause released, keys up
        pcall(function() require("bgpaths").flush(true) end)   -- files written before, never during
        -- 2.13.8: pvp_helper keeps each enemy trinket user (a game object) - dropped
        -- before the battleground's objects are freed (its documented BG reset)
        local ph = loaded_helper("common/utility/pvp_helper")
        if type(ph) == "table" and type(ph.clear_all_trinket_history) == "function" then
            pcall(ph.clear_all_trinket_history, ph)
        end
        ilog.info("%s: movement and drawing released - the call goes out in %.1f s", why, PORT_ARM_S)
        return false
    end
    return t - st.arm_t >= PORT_ARM_S
end

--- 2.13.7: the match is over (the winner was read) - the path memory stops recording.
function M.match_over() return st.match_over == true end
function M.exit_phase() return st.exit_phase end
--- 2.66.0: true through the end-of-match SILENCE phase - main.lua performs no
--- travel or combat action while it is, including movement_handler render.
function M.silent() return st.match_over == true and st.hold_t ~= nil end
--- 2.64.1: which battleground of this session we are in (1, 2, ...) - a per-match key.
function M.match_no() return st.joined or 0 end

--- True from the arm through the quiet window: no drawing, no render pump, nothing
--- else run after bg.tick (main.lua).
function M.porting(t)
    return st.running and (st.arm_t ~= nil or M.quiet(t))
end

local function in_battleground()
    local _, s = M.queue_status()
    if s == "active" then return true end
    local ok, it = pcall(core.get_instance_type)
    return ok and it == "pvp"
end
M.in_battleground = in_battleground

-- ----------------------------------------------------------------------------
-- 2.57.0: our team, and the saved routes that go with it
-- ----------------------------------------------------------------------------
-- User: "Add this API into auto_bg so the player knows which saved routes to
-- use". core.game_ui.get_battlefield_arena_faction answers 0 = Horde,
-- 1 = Alliance, nil when it is unavailable or we are not in a match (it wraps
-- GetBattlefieldArenaFaction, and it is the team's side, not the character's
-- race). Every saved set in this product that depends on which end of the
-- field we start from is already picked by it - wsg_tracks_A.txt /
-- wsg_tracks_H.txt (wsg_record), the WSG track replay (wsg_tracks) and the
-- live WSG mesh (wsg_mesh) all key on it - so it is also the honest answer to
-- "which saved routes am I on". The recorded path graph and the stuck zones
-- (paths_* / stuck_*) are NOT keyed by side; they are shared.

--- 0 = Horde, 1 = Alliance, nil = unavailable or not in a match.
function M.team()
    if not in_battleground() then return nil end
    local ok, f = pcall(core.game_ui.get_battlefield_arena_faction)
    if not ok then return nil end
    if f == 0 or f == 1 then return f end
    return nil
end

--- "Alliance" / "Horde" / nil.
function M.team_name(f)
    if f == nil then f = M.team() end
    if f == 1 then return "Alliance" end
    if f == 0 then return "Horde" end
    return nil
end

--- "A" / "H" / nil - the letter the side's saved route files are named with.
function M.team_tag(f)
    if f == nil then f = M.team() end
    if f == 1 then return "A" end
    if f == 0 then return "H" end
    return nil
end

--- 2.58.0: how the match ended, in words. `winner` is get_battlefield_winner's
--- answer (0 Horde, 1 Alliance, 2 tie) and `fac` our side, so a win and a loss
--- are told apart by our team's side, never by the character's race.
function M.outcome_name(winner, fac)
    if winner == 2 then return "tie" end
    if winner ~= 0 and winner ~= 1 then return "unknown (winner " .. tostring(winner) .. ")" end
    local who = (winner == 1) and "Alliance" or "Horde"
    if fac ~= 0 and fac ~= 1 then return who .. " won (our side unknown)" end
    return who .. " won - " .. ((fac == winner) and "we won" or "we lost")
end

--- 2.58.0: the last match's outcome in words, or nil before one ends.
function M.outcome() return st.outcome end

--- 2.59.0: how long the last match ran ("12:34"), or nil.
function M.ran() return st.ran end

-- ----------------------------------------------------------------------------
-- 2.59.0: the match clock
-- ----------------------------------------------------------------------------
-- core.game_ui.get_battlefield_run_time is milliseconds since the battle
-- started. It is the one function in the battlefield section that answers here
-- and was unused. It works on TBC Classic, MoP Classic and Forever and is
-- **nil on Retail**, so every reader has to take nil for an answer - there is
-- no fallback clock, the window and the log just say "-".
--
-- A negative answer is dropped rather than shown as a countdown: the reference
-- says "time elapsed since the battlefield started" and says nothing about
-- what it reads during the gates-closed phase, so a negative value is not
-- guessed at.

--- Seconds since the battle started, or nil (not in a match / Retail / no answer).
function M.run_time()
    if not in_battleground() then return nil end
    local ok, ms = pcall(core.game_ui.get_battlefield_run_time)
    if not ok or type(ms) ~= "number" or ms < 0 then return nil end
    return ms / 1000
end

--- "12:34" since the battle started, or nil.
function M.clock()
    local s = M.run_time()
    if s == nil then return nil end
    local mins = math.floor(s / 60)
    return string.format("%d:%02d", mins, math.floor(s - mins * 60))
end

--- One line for the window: the side, the saved set it selects, and the fact
--- that the recorded path memory is shared by both sides.
function M.team_routes()
    local f = M.team()
    local tag = M.team_tag(f)
    if not tag then
        if not in_battleground() then return "Team: - (not in a battleground)" end
        return "Team: unknown - the side's saved routes are off this match"
    end
    return string.format("Team: %s - saved routes wsg_tracks_%s.txt (recorded paths and stuck zones are shared)",
        tostring(M.team_name(f)), tag)
end

local BM_SCAN_S = 0.5             -- 2.14.0: the battlemaster scan, not every tick
local bm_cache = { t = -1e9, unit = nil }
local function bm_unit()
    if not st.bm then return nil end
    local tn = now()
    if tn - bm_cache.t < BM_SCAN_S and (bm_cache.unit == nil or m(bm_cache.unit, "is_valid") == true) then
        return bm_cache.unit
    end
    bm_cache.t, bm_cache.unit = tn, nil
    local ok, list = pcall(core.object_manager.get_visible_objects)
    if not ok or type(list) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if u and m(u, "is_player") ~= true then
            local id = m(u, "get_npc_id")
            if (st.bm.npc_id and st.bm.npc_id > 0 and id == st.bm.npc_id) or m(u, "get_name") == st.bm.name then
                local p = m(u, "get_position")
                if p then
                    local d = math.sqrt((p.x - st.bm.x) ^ 2 + (p.y - st.bm.y) ^ 2)
                    if not best_d or d < best_d then best, best_d = u, d end
                end
            end
        end
    end
    bm_cache.unit = best
    return best
end

--- A gossip page from the battlemaster: take its battleground option.
local function pick_gossip()
    local ok, opts_list = pcall(core.quests.get_gossip_options)
    if not ok or type(opts_list) ~= "table" then return false end
    for _, o in ipairs(opts_list) do
        local name, kind = string.lower(tostring(o.name or "")), string.lower(tostring(o.gossip_type or ""))
        -- 3.27.0: gossip_type first (structured), then the option text in English or Korean (locale WORDS)
        if kind:find("battle", 1, true) or require("locale").has_word(name, "gossip") then
            pcall(core.quests.select_gossip_option, o.gossip_option_id)
            ilog.info("battlemaster gossip: %s", tostring(o.name))
            return true
        end
    end
    if #opts_list == 1 then
        pcall(core.quests.select_gossip_option, opts_list[1].gossip_option_id)
        return true
    end
    return false
end

local function join(t)
    st.join_t = t
    local id = tonumber(opts.battleground_id()) or 2
    pcall(core.input.join_battlefield, id, 0)
    M.stats.joins = M.stats.joins + 1
    ilog.info("Join Battle: %s - join_battlefield(%d) at %s (try %d)", tostring(opts.battleground_name()), id,
        st.bm and st.bm.name or "?", st.tries + 1)
end

-- 2.0.2: every change of the three queue slots goes to the log
local last_slots = ""
local function log_slots()
    local parts, list = {}, read_slots()            -- 2.14.0: the shared read
    for i = 1, SLOTS do parts[i] = tostring(list[i]) end
    local line = table.concat(parts, " / ")
    if line ~= last_slots then
        last_slots = line
        ilog.info("queue slots: %s", line)
    end
end

M._pick_gossip = pick_gossip          -- 3.27.0: read by the tests (Korean gossip)

local function gossip_shown()
    local ok, shown = pcall(core.quests.is_gossip_frame_shown)
    if ok and shown == true then return true end
    local ok2, list = pcall(core.quests.get_gossip_options)
    return st.gossip_open or (ok2 and type(list) == "table" and #list > 0)
end

--- One step of the talk sequence (interact -> gossip -> Join Battle -> wait).
local function talk_step(unit, t)
    local step = st.talk_step
    if step == "interact" then
        if t - st.step_t < 1.0 then return end
        if (st.tries or 0) >= QUEUE_EAGER and t - (st.try_t or -1e9) < QUEUE_BACKOFF_S then return end
        if not unit then
            st.lost_t = st.lost_t or t
            if t - st.lost_t >= BM_LOST_S then
                st.lost_t = nil
                st.tries, st.try_t = (st.tries or 0) + 1, t
                ilog.info("%s not in sight at its spot for %.0f s - counted as a failed try", st.bm.name, BM_LOST_S)
            end
            return
        end
        st.lost_t = nil
        pcall(core.input.interact_with_object, unit)
        st.talk_step, st.step_t = "gossip", t
        ilog.info("talk to %s", st.bm.name)
    elseif step == "gossip" then
        if t - st.step_t < GOSSIP_S and not st.gossip_open and not st.window_open then return end
        if not st.window_open and gossip_shown() then pick_gossip() end
        st.talk_step, st.step_t = "join", t
    elseif step == "join" then
        if t - st.step_t < JOIN_S and not st.window_open then return end
        join(t)
        st.talk_step, st.step_t = "wait", t
    elseif step == "wait" then
        if t - st.step_t < QUEUE_WAIT then return end
        st.tries, st.try_t = st.tries + 1, t
        if st.tries >= QUEUE_EAGER then
            ilog.info("not queued %.0f s after Join Battle (try %d) - Deserter, level or faction? next try in %.0f s",
                QUEUE_WAIT, st.tries, QUEUE_BACKOFF_S)
        else
            ilog.info("not queued %.0f s after Join Battle - trying again", QUEUE_WAIT)
        end
        st.talk_step, st.step_t = "interact", -1e9
    end
end

-- --------------------------------------------------------------- events --
--- 2.0.1: the window state is tracked even while stopped (a window opened
--- before Start was never seen, and the bot waited for it forever).
function M.on_event(name, args)
    if name == "GOSSIP_SHOW" then
        st.gossip_open = true
        if st.running and st.state == "talk" and st.talk_step == "gossip" then st.step_t = -1e9 end
    elseif name == "GOSSIP_CLOSED" then
        st.gossip_open = false
    elseif name == "BATTLEFIELDS_SHOW" then
        st.window_open = true
        if st.running and st.state == "talk" and (st.talk_step == "gossip" or st.talk_step == "join") then
            st.talk_step, st.step_t = "join", -1e9
        end
    elseif name == "BATTLEFIELDS_CLOSED" then
        st.window_open = false
    elseif name == "PLAYER_LEAVING_WORLD" then
        -- Flags only: no unit reads, input or navigation stops during world teardown.
        st.world_leaving = true
        if st.match_over then st.exit_phase = "world_transfer" end
        st.arm_t = nil
    elseif name == "PLAYER_ENTERING_WORLD" then
        st.world_leaving = false
        st.outside_since, st.outside_confirmed, st.outside_seen = nil, nil, nil
        if st.match_over then st.exit_phase = "settling" end
        if st.running then st.quiet_until = now() + QUIET_S end
        -- 2.65.0: a loading screen closes both frames without a CLOSED event
        st.gossip_open, st.window_open = false, false
    elseif not st.running or st.match_over or M.quiet() then
        return
    elseif name == "UI_ERROR_MESSAGE" then
        -- 2.0.4: a mount refused indoors backs off (mount.lua), args { type, message, string_id }
        local text = type(args) == "table" and (args[2] or args[1]) or nil
        pcall(mount.on_error, tostring(text or ""))
        pcall(function() require("pvp_rot").on_error(tostring(text or "")) end)     -- 2.1.0: line of sight
    elseif name == "RESURRECT_REQUEST" then
        -- core.input.answer_resurrect(accept) -> accepted: "True when the call was reached"
        -- (live core.lua). 3.11.1 (API audit): logged as accepted only on that true - a
        -- pcall success alone also covered a false answer. Otherwise the spirit healer.
        local fn = core.input and core.input.answer_resurrect
        local okr, reached = false, false
        if type(fn) == "function" then okr, reached = pcall(fn, true) end
        if okr and reached == true then
            ilog.info("resurrect from a player accepted")
        else
            ilog.write("res_none", 60, "resurrect from a player offered - no accept call on this client (spirit healer instead)")
        end
    end
end

-- ------------------------------------------------------------------- tick --
local function set(state, note)
    if st.state ~= state then ilog.info("state: %s -> %s (%s)", st.state, state, tostring(note)) end
    st.state, st.note = state, note or state
end

local function dead_tick(me, t, in_bg)
    if m(me, "is_ghost") ~= true then
        if t - st.release_t >= RELEASE_S then
            st.release_t = t
            pcall(core.input.release_spirit)
            M.stats.releases = M.stats.releases + 1
        end
        set("dead", "Dead - releasing spirit")
        return
    end
    bgnav.stop()
    set("graveyard", in_bg and "At the graveyard - waiting for the spirit healer" or "Dead outside a battleground - waiting")
end

--- True while Auto BG must make no game call (a battleground loading screen).
function M.quiet(t)
    t = t or now()
    return st.running and (st.world_leaving == true or t < (st.quiet_until or 0))
end

--- Count a finished match once (played, won, totals, outcome, run time).
--- 2.65.0: its own function, called the tick the winner is first read, dead or alive.
local function count_match(winner)
    st.counted = true
    st.matches = st.matches + 1
    load_totals()
    st.total.played = st.total.played + 1
    local okf, fac = pcall(core.game_ui.get_battlefield_arena_faction)
    if okf and winner ~= nil and fac == winner then
        st.wins = st.wins + 1
        st.total.won = st.total.won + 1
    elseif okf and (fac == 0 or fac == 1) and (winner == 0 or winner == 1) then
        st.losses = st.losses + 1
    end
    save_totals()
    -- 2.13.9: no path file written here (2.3.6 exit) - bgpaths.leave writes it
    -- once the player stands outside the battleground again
    -- 2.58.0: get_battlefield_winner answers 2 for a TIE as well as 0 Horde /
    -- 1 Alliance. A tie already counted as played-and-not-won (2 never equals
    -- our side), which is right for a win rate; it was logged as a bare "2".
    st.outcome = M.outcome_name(winner, okf and fac or nil)
    -- 2.59.0: how long it ran (get_battlefield_run_time; nil on Retail).
    -- Worth having in the log on this product in particular - every exit
    -- crash in this file is dated by how far into the match it happened.
    st.ran = M.clock()
    ilog.info("battleground over - %s - after %s - stopping actions before leaving",
        tostring(st.outcome), st.ran or "an unknown time (no run time on this client)")
end

function M.tick(t)
    t = t or now()
    if not st.running or st.paused then return end
    if M.quiet(t) then return end
    M.load()
    local me = follow.me()
    if not me then return end
    log_slots()
    local slot, status = M.queue_status()
    local in_bg = status == "active" or in_battleground()
    -- Queue slots may retain "active" after transfer. A valid player and stable
    -- non-PvP instance readings override that stale slot only for a finished match.
    if st.match_over then
        local ok, instance = pcall(core.get_instance_type)
        if ok and (instance == "none" or instance == "party" or instance == "raid")
            and m(me, "is_valid") == true then
            if st.outside_seen and t - st.outside_seen > 1 then st.outside_since = nil end
            st.outside_seen = t
            st.outside_since = st.outside_since or t
            if t - st.outside_since >= OUTSIDE_STABLE_S then
                st.outside_confirmed = true
                slot, status = M.queue_status()
                in_bg = false
            else
                return set("leaving", "Outside battlefield - confirming transfer")
            end
        else
            st.outside_since, st.outside_confirmed, st.outside_seen = nil, nil, nil
            -- A missing slot is not evidence of exit while the instance remains PvP.
            in_bg = true
        end
    end
    if status == "confirm" then                -- 2.64.0: when the invite first showed
        if st.confirm_t == nil then st.confirm_t = t end
    else
        st.confirm_t = nil
        -- 2.65.0: the invite went away during the arm (Enter Battle clicked by
        -- hand, or it expired): the accept arm is void. Left set, M.porting()
        -- stayed true for the whole match and main.lua ran nothing but bg.tick.
        if not st.match_over then st.arm_t = nil end
    end

    if in_bg and not st.was_in_bg then
        count("joined")
        ilog.info("entered battleground #%d (session)", st.joined)
    end
    st.was_in_bg = in_bg
    -- 2.57.0: the side can take a moment to answer after the loading screen, so
    -- it is read every tick until it does and logged once per match.
    if in_bg then
        if st.team == nil then
            st.team = M.team()
            if st.team ~= nil then
                ilog.info("%s (get_battlefield_arena_faction = %d)", M.team_routes(), st.team)
            end
        end
    else
        st.team = nil
    end
    -- 2.65.0: the winner is read BEFORE the death branch - a match that ended
    -- while we were dead or a ghost returned through dead_tick every tick and
    -- was never counted, left, or seen by the Re-queue-off stop.
    local winner = nil
    if in_bg and not st.match_over then
        local okw, w = pcall(core.game_ui.get_battlefield_winner)
        if okw and (w == 0 or w == 1 or w == 2) then winner, st.match_over = w, true end
        if st.match_over and not st.counted then count_match(winner) end
    end
    if not st.match_over and follow.player_dead(me) then
        if in_bg and m(me, "is_ghost") == true then st.graveyard_ghost = true end
        if not st.dead_seen then
            st.dead_seen = true
            count("deaths")
        end
        return dead_tick(me, t, in_bg)
    end
    if st.graveyard_ghost and not follow.player_dead(me) then
        if in_bg and not st.match_over then
            local nv = package.loaded["navsm"]
            if nv and type(nv.graveyard_exit) == "function" then
                nv.graveyard_exit(m(me, "get_position"), M.team(), t)
            end
        end
        st.graveyard_ghost = nil
    end
    st.dead_seen = false

    if in_bg then
        if st.match_over then
            st.over_t = st.over_t or t
            if not st.quiesce_t then
                st.quiesce_t = t
                st.exit_phase = "release"
                local nv = package.loaded["navsm"]
                -- Invalidate asynchronous answers on this update, before cleanup.
                -- Waiting for the next main update leaves a callback race window.
                if nv then nv.set_render_ok(false, true) end
                ilog.info("match-end release beginning (async replies blocked)")
                if nv and type(nv.graveyard_exit) == "function" then nv.graveyard_exit(nil) end
                require("actions").set_exit_lock(true)
                bgnav.stop(true)
                pcall(core.input.stop_attack)
                local cm = package.loaded["combatmove"]
                if cm then pcall(cm.stop) end
                pcall(pvp.reset)
                pcall(function() require("afk").reset() end) -- release any pending nudge before draining
                local dropped = drop_bg_state()
                ilog.info("battle complete: release once (%s); draining before one leave request", dropped)
            end
            if st.leave_t ~= nil then
                st.exit_phase = st.exit_phase == "leave_requested" and "leave_requested" or "await_removal"
                local elapsed = t - st.leave_t
                ilog.write("exit_pending", 30, "exit still pending %.0f s after the single leave request; no unsafe retries", elapsed)
                return set("leaving", elapsed >= 30
                    and "Exit not confirmed - use Leave Battlefield manually; automatic retries disabled"
                    or "Battle over - exit requested; waiting for transfer or game removal")
            end
            -- A suspended update/player read cannot count as observed idle time.
            if st.exit_seen and t - st.exit_seen > 1.0 then st.hold_t = nil end
            st.exit_seen = t
            -- Read-only checks run throughout the hold, not just on its first frame.
            local why = busy_now(me)
            if why then
                st.hold_t = nil
                st.exit_phase = "drain"
                ilog.write("drain_stop", 5, "waiting for safe exit: %s", why)
                return set("leaving", "Battle over - stopping every action")
            end
            if not st.hold_t then
                st.hold_t = t
                st.exit_phase = "quiet"
                ilog.info("actions stopped; observing %.0f idle seconds before leave request", OVER_HOLD_S)
            end
            local held = t - st.hold_t
            if held < OVER_HOLD_S then
                return set("leaving", string.format("Battle over - holding %.1f s (no actions)", OVER_HOLD_S - held))
            end
            -- 18-01-22: slots already none while instance still read PvP, then
            -- leave_battlefield ran during unload and the client closed.
            if status ~= "active" then
                st.leave_t = t
                st.exit_phase = "await_removal"
                ilog.info("idle hold complete (%.1f s); already leaving (slot %s); leave_battlefield not called",
                    held, tostring(status))
                return set("leaving", "Battle over - waiting for game removal")
            end
            local leave = core.input.leave_battlefield
            if type(leave) ~= "function" then
                st.leave_t = t
                st.exit_phase = "await_removal"
                ilog.write("leave_unavailable", 30, "leave_battlefield unavailable; waiting for automatic game removal")
                return set("leaving", "Battle over - leave API unavailable; waiting for game removal")
            end
            -- Charge the exclusive action before native entry. Nil is the documented
            -- return, not proof of departure. Flags precede the call for re-entrant events.
            local accepted = require("actions").leave_exclusive(function()
                st.leave_t = t
                st.exit_phase = "leave_requested"
                st.quiet_until = t + QUIET_S
                set("leaving", "Battle over - leave requested; waiting for transfer")
                ilog.info("leave_battlefield: one request after %.1f idle seconds; quiet for %.0f s", held, QUIET_S)
                leave()
            end)
            if st.leave_t ~= nil and not accepted then
                ilog.info("leave_battlefield raised an error; no retry, waiting for automatic removal")
            end
            return

        end
        local what = pvp.tick(me, t)
        set("in_bg", pvp.note())
        return what
    end
    -- out of the battleground
    if st.match_over then
        M.stats.leaves = M.stats.leaves + 1 -- confirmed removal, never a request count
        st.match_over, st.leave_tries, st.leave_t = false, 0, nil
        require("actions").set_exit_lock(false)
        st.over_t, st.quiesce_t, st.hold_t, st.drain_why = nil, nil, nil, nil   -- 2.44.0 / 2.66.0: the next match holds again
        st.exit_phase, st.exit_seen = nil, nil
        ilog.info("exit confirmed outside battleground; normal flow resumes")

    end
    st.ended_t, st.counted, st.over_t, st.leave_t = nil, false, nil, nil
    st.quiesce_t, st.hold_t, st.drain_why = nil, nil, nil        -- 2.66.0: the exit hold

    if status == "confirm" then
        if not settled(me, t) then
            st.arm_t = nil
            return set("invited", "Battleground ready - standing still first")
        end
        local wait = math.min(math.max(tonumber(opts.accept_wait()) or 0, 0), ACCEPT_WAIT_MAX)
        local waited = t - (st.confirm_t or t)
        if waited < wait then
            st.arm_t = nil
            return set("invited", string.format("Battleground ready - accepting in %.0f s", wait - waited))
        end
        if t - st.accept_t >= ACCEPT_S then
            if not port_ready(t, "accept_battlefield_port") then
                return set("invited", "Battleground ready - movement and drawing released first")
            end
            st.arm_t = nil
            st.accept_t = t
            ilog.info("accept_battlefield_port(%d) - quiet for %.0f s (loading screen)", slot, QUIET_S)
            st.quiet_until = t + QUIET_S
            do                                    -- 2.30.0: Sentinel answers dropped through the port
                local nv = package.loaded["navsm"]
                if type(nv) == "table" and type(nv.set_render_ok) == "function" then pcall(nv.set_render_ok, false) end
            end
            pcall(core.input.accept_battlefield_port, slot, true)
            M.stats.accepts = M.stats.accepts + 1
        end
        set("invited", "Battleground ready - entering")
        return
    end
    if status == "queued" then
        st.arm_t = nil
        bgnav.stop()
        st.tries, st.try_t, st.talk_step = 0, nil, "interact"
        set("queued", "In the queue - waiting")
        return
    end
    if t - st.left_t < 5 then return set("leaving", "Leaving the battleground") end

    if not st.bm then return set("no_npc", "Set the battlemaster: target it, press Set Battlemaster") end
    -- 2.65.0: the saved battlemaster's map was never compared - after a hearth
    -- the bot walked toward the other map's coordinates
    local okmap, cur_map = pcall(core.get_map_id)
    cur_map = okmap and tonumber(cur_map) or nil
    if cur_map and (st.bm.map or 0) ~= 0 and cur_map ~= st.bm.map then
        bgnav.stop()
        return set("no_npc", string.format("%s is on another map (%s, here %s) - go there or set a new battlemaster",
            st.bm.name, tostring(st.bm.map), tostring(cur_map)))
    end
    local mp = m(me, "get_position")
    if not mp then return end
    local unit = bm_unit()
    local up = unit and m(unit, "get_position") or st.bm
    local d = math.sqrt((up.x - mp.x) ^ 2 + (up.y - mp.y) ^ 2 + ((up.z or mp.z) - mp.z) ^ 2)
    if d > TALK_YD then
        -- 3.16.0: mounting is AXIOM's mount_here on this walk (navsm / mount.want_ride)
        bgnav.go({ x = up.x, y = up.y, z = up.z }, "battlemaster", t)
        return set("to_npc", string.format("To %s  %.0f yd", st.bm.name, d))
    end
    bgnav.stop()
    mount.dismount(me)
    if st.state ~= "talk" then st.talk_step, st.step_t = "interact", -1e9 end
    set("talk", "Queueing at " .. st.bm.name)
    talk_step(unit, t)
end

function M.start()
    st.running, st.paused = true, false
    -- 2.15.0: always the input driver; avoidance from the box (navsm writes it)
    bgnav.claim(opts.avoid())
    st.since = st.since or now()
    M.load()
    set("starting", "Starting")
    pcall(function() require("navsm").set_active(true) end)        -- 2.10.3: nav settings while running
    ilog.info("Auto BG started")
end

function M.stop()
    st.graveyard_ghost = nil
    local nv = package.loaded["navsm"]
    if nv and type(nv.graveyard_exit) == "function" then nv.graveyard_exit(nil) end
    st.running, st.paused = false, false
    st.exit_phase, st.exit_seen, st.outside_since = nil, nil, nil
    st.arm_t = nil                                                   -- 2.12.4
    -- 2.64.1 (audit): Stop inside the end-of-match hold left match_over set, and M.tick
    -- returns at once while stopped, so nothing cleared it - main.lua then skipped the
    -- window, rescan and role updates for the rest of the session. `counted` stays: a
    -- Start again inside the same finished match reads the winner again and must not
    -- count it twice (it is cleared once we are out, as before).
    st.match_over, st.over_t, st.leave_tries = false, nil, 0
    -- Preserve a started wait-for-removal across Stop/Start in the same match.
    require("actions").set_exit_lock(false)
    st.quiesce_t, st.hold_t, st.drain_why = nil, nil, nil        -- 2.66.0: the exit hold
    st.confirm_t = nil                                               -- 2.64.0
    -- 2.65.0: the window flags were only cleared by their CLOSED events; a missed
    -- one skipped the gossip pick (or kept gossip_shown() true) on every later try
    st.gossip_open, st.window_open = false, false
    st.tries, st.try_t, st.lost_t = 0, nil, nil
    pcall(function() require("afk").reset() end)                  -- 2.3.1: release a nudge in progress
    bgnav.stop(true)
    bgnav.release()                                                  -- 2.3.0
    pcall(function() require("navsm").set_active(false) end)       -- 2.10.3: the user's nav menu values back
    pvp.reset()
    mount.reset()
    pcall(function() core.input.stop_attack() end)
    set("stopped", "Stopped")
end

function M.toggle_pause()
    if not st.running then return end
    st.paused = not st.paused
    if st.match_over then st.hold_t = nil end
    if st.paused then
        bgnav.stop()
        pcall(function() require("afk").reset() end)               -- audit 2026-10-17: no key held on pause
    end
    st.note = st.paused and "Paused" or st.note
end

function M.running() return st.running end
function M.paused() return st.paused end
function M.state() return st.state end
function M.note() return st.note end
function M.matches() return st.matches, st.wins end

return M
