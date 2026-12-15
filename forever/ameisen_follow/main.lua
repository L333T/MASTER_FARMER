-- ============================================================================
-- Auto BG (TBC Anniversary) - main.lua
-- Callbacks, tick order and unload. (Was Intelligent Ally until 2.0.0.)
-- ============================================================================
-- Update tick, in order:
--   1. queued menu / window actions (start, stop, pause, battlemaster, spells)
--   2. spells.tick     spellbook scan (the Spells tab boxes)
--   3. bg.tick         battlemaster -> queue -> accept -> pvp.tick in the
--                      battleground -> leave -> queue again; death handling
--   4. cached status strings and the draw cache
-- Registered callbacks: update, render, render_menu, render_window (the
-- control window, window.lua), game_event (all removed by the launcher on
-- UNLOAD). Middle mouse stops, like the menu's Stop. Core API only.
-- ============================================================================

local follow = require("follow")
local spells = require("spells")
local menu   = require("menu")
local draw   = require("draw")
local window = require("window")
local talent_popup = require("talent_popup")
local bg     = require("bg")
local bgnav  = require("bgnav")
local navsm = require("navsm")         -- 2.7.0: the movement state machine
local afk    = require("afk")                -- 2.3.1: anti-AFK
local pvp    = require("pvp")
local spec   = require("spec")
local role   = require("role")        -- 2.6.0: menu defaults by class / spec
local H      = require("pvp_rot")
local ilog   = require("ialog")
local bgpaths = require("bgpaths")    -- 2.12.0: battleground path memory (graph + stuck cells)
local bmtravel = require("bmtravel")  -- 3.11.0: Navigation tab - AXIOM trip to the quickest battlemaster

local logged = {}
--- 2.14.0 (review: the first error of a callback hid every later, different one):
--- each distinct message once per callback, at most 20 per callback.
-- 2.60.0: an error from an obfuscated build carries no usable line (always :1)
-- and names only the file the tick entered through, so the message alone could
-- not place the 2026-10-28 46:24 "Invalid game object!". The context the bot
-- already knows goes in beside it: the last spell it cast and at whom, the
-- state, and how far into the match it happened. Every part is pcall'd - an
-- error handler may not raise one of its own.
local function error_context()
    local bits = {}
    local okl, last = pcall(function() return H.last end)
    if okl and type(last) == "string" and last ~= "" then
        local okt, who = pcall(function() return H.last_target_guid end)
        bits[#bits + 1] = "last cast " .. last .. ((okt and who) and (" -> " .. tostring(who)) or "")
    end
    local oks, state = pcall(bg.state)
    if oks and state then bits[#bits + 1] = "state " .. tostring(state) end
    local okc, clock = pcall(bg.clock)
    if okc and clock then bits[#bits + 1] = "match " .. tostring(clock) end
    local okb, inbg = pcall(bg.in_battleground)
    if okb then bits[#bits + 1] = inbg and "in a battleground" or "outside" end
    if #bits == 0 then return "" end
    return "   [" .. table.concat(bits, ", ") .. "]"
end

local function log_error_once(where, err)
    local msg = tostring(err)
    local seen = logged[where]
    if not seen then seen = { n = 0 } logged[where] = seen end
    if seen[msg] or seen.n >= 20 then return end
    seen[msg], seen.n = true, seen.n + 1
    local okc, ctx = pcall(error_context)
    core.log_error("[Auto BG] " .. where .. " error: " .. msg .. ((okc and ctx) or ""))
end

local function now()
    local ok, t = pcall(core.time)
    if ok and type(t) == "number" then return t end
    return 0
end

bg.bind({ requeue = menu.requeue, battleground_id = menu.battleground_id, battleground_name = menu.battleground_name,
    mount_over = menu.mount_over, leave_now = menu.leave_now, avoid = menu.avoid, accept_wait = menu.accept_wait })
pvp.bind({ engage = menu.engage_yd, mount_over = menu.mount_over, follow_yd = menu.follow_yd })   -- 2.11.3: no attack_yd (hardcoded)
require("mount").bind_over(menu.mount_over)   -- 3.16.0: the ride decision for AXIOM's mount = true walks
H.opts.trinkets = menu.trinkets

-- Middle mouse = Stop (0x04), polled on the update tick.
local MMB = 0x04
local mmb_was = false
local function mmb_pressed()
    local ok, down = pcall(core.input.is_key_pressed, MMB)
    local d = ok and down == true
    local hit = d and not mmb_was
    mmb_was = d
    return hit
end

local auto_start = { deadline = now() + 30, ready_since = nil, cancelled = false, fired = false }

local ACTIONS = {
    -- 3.11.0: Start / Stop end a Navigation tab trip first (one walk owner at a time)
    bg_start  = function() bmtravel.cancel("Auto BG started - its own walk takes over.") bg.start() end,
    bg_stop   = function() bmtravel.cancel("Travel stopped.") bg.stop() end,
    nav_go    = function()
        bmtravel.start({ faction = menu.nav_faction_index(), bg = menu.nav_bg_index(),
            queue_name = menu.battleground_name(), queue_id = menu.battleground_id(), running = bg.running() })
    end,
    nav_stop  = function() bmtravel.cancel("Travel stopped.") end,
    bg_pause  = function() bg.toggle_pause() end,
    bg_set_bm = function()
        local ok, msg = bg.set_battlemaster(follow.me())
        core.log("[Auto BG] " .. tostring(msg))
        if not ok then menu.set_status({ bm = "Battlemaster: " .. tostring(msg), bm_set = false }) end
    end,
    rescan    = function() spells.request_rescan() end,
}

local function run_action(name)
    if name == "bg_start" or name == "bg_stop" or name == "bg_pause" then
        auto_start.cancelled, auto_start.ready_since = true, nil
    end
    local fn = ACTIONS[name]
    if not fn and type(name) == "string" and name:sub(1, 6) == "spell:" then
        fn = function() spells.toggle(name:sub(7)) end
    end
    -- 3.13.0: the Battleground tab's previous battlemasters (bg.history): Use / Forget row i
    if not fn and type(name) == "string" and name:sub(1, 7) == "bm_use:" then
        fn = function()
            local ok, msg = bg.use_history(tonumber(name:sub(8)))
            core.log("[Auto BG] " .. tostring(msg))
        end
    end
    -- 3.14.0: the Battleground tab's city list - AXIOM travel to that battlemaster, set on arrival
    if not fn and type(name) == "string" and name:sub(1, 6) == "bm_go:" then
        fn = function()
            local row = bmtravel.row_by_npc(name:sub(7))
            if row then bmtravel.start({ row = row, running = bg.running() }) end
        end
    end
    -- 3.25.0: the Navigation tab's mount list - tick one mount (every other one is unticked)
    if not fn and type(name) == "string" and name:sub(1, 11) == "mount_pick:" then
        fn = function() require("mount").choose(name:sub(12)) end
    end
    if not fn and name == "mount_rescan" then fn = function() require("mount").request_list() end end
    if not fn and type(name) == "string" and name:sub(1, 10) == "bm_forget:" then
        fn = function() bg.forget_history(tonumber(name:sub(11))) end
    end
    if fn then
        local ok, err = pcall(fn)
        if not ok then log_error_once("action " .. tostring(name), err) end
    end
end

-- 3.13.0: "Name - City, Battleground" for a battlemaster in data/battlemasters.lua (by npc id),
-- else "Name (npc id, map n)". Built once per npc.
local BG_LABEL = { wsg = "Warsong Gulch", ab = "Arathi Basin", av = "Alterac Valley", di = "Darkspear Islands" }
local bm_labels = {}
local function bm_label(h)
    local key = tostring(h.npc_id) .. "|" .. tostring(h.map) .. "|" .. tostring(h.name)
    if bm_labels[key] then return bm_labels[key] end
    local label = string.format("%s (npc %s, map %s)", tostring(h.name), tostring(h.npc_id), tostring(h.map))
    local ok, rows = pcall(require, "data/battlemasters")
    if ok and type(rows) == "table" then
        for _, r in ipairs(rows) do
            if r.npc == tonumber(h.npc_id) then
                label = string.format("%s - %s, %s", tostring(h.name), tostring(r.city), BG_LABEL[r.bg] or tostring(r.bg))
                break
            end
        end
    end
    bm_labels[key] = label
    return label
end

local function history_rows()
    local out = {}
    local okh, list = pcall(bg.history)
    if not okh or type(list) ~= "table" then return out end
    for i, h in ipairs(list) do out[i] = { label = bm_label(h), current = h.current == true } end
    return out
end

local function refresh(me)
    local b = bg.battlemaster()
    local _, dedicated, which = nil, false, "generic"
    if me then
        local cid, sp = spec.get(me)
        _, dedicated, which = H.rotation_for(cid, sp)
    end
    local played, won = bg.matches()
    -- 2.57.0: which side we are on, and so which saved routes are in play
    local okt, team_text = pcall(bg.team_routes)
    -- 2.59.0: the match clock (get_battlefield_run_time; nil on Retail)
    local okc, clock = pcall(bg.clock)
    local okn, nav_text, nav_ok = pcall(navsm.nav_status)
    if not okn then nav_text, nav_ok = "AXIOM: unknown", false end
    menu.set_status({
        state = "State: " .. (bg.paused() and "paused" or bg.note()),
        bm = b and string.format("Battlemaster: %s (npc %s)", tostring(b.name), tostring(b.npc_id)) or "Battlemaster: not set",
        bm_set = b ~= nil,
        bm_history = history_rows(),                    -- 3.13.0: the Battleground tab's list
        -- 3.14.0: the city list - the side (Navigation tab's Faction box, Auto = race) and the current npc
        bm_side = me and bmtravel.side(me, menu.nav_faction_index()) or false,
        bm_npc = b and tonumber(b.npc_id) or false,
        spec = "PvP rotation: " .. (me and spec.label(me) or "-") .. (dedicated and "  (dedicated)" or "  (generic spellbook rotation)"),
        dedicated = dedicated,
        role = role.role(),
        nav = nav_text, nav_ok = nav_ok,                 -- 2.22.0: Sentinel (navsm.nav_status)
        -- 2.58.0: the last match's outcome in words (a tie is its own answer -
         -- get_battlefield_winner returns 2 for one)
        score = string.format("Battles: %d played, %d won, %d kills%s   last cast: %s", played, won, pvp.kills(),
            bg.outcome() and ("   last: " .. tostring(bg.outcome())) or "",
            H.last ~= "" and H.last or "-"),
        team = (okt and type(team_text) == "string") and team_text or "Team: -",
        trip_status = bmtravel.status, trip_target = bmtravel.target or false,      -- 3.11.0
        trip_progress = bmtravel.progress or false, trip_active = bmtravel.active(),
        team_known = okt and bg.team() ~= nil,
        -- `false`, never nil: menu.set_status MERGES, and a nil in this table is
         -- simply an absent key - it would leave the last clock on screen for the
         -- rest of the session once the client stopped answering (Retail: always).
        clock = (okc and type(clock) == "string") and clock or false,
        outcome = bg.outcome(), ran = bg.ran(),      -- 2.58.0 / 2.59.0: the last match
        running = bg.running(), paused = bg.paused(),
        counts = bg.counts(),           -- 2.0.1: the stats pop-up (read on render, no game call)
        state_short = bg.paused() and "Paused" or bg.note(),
        player_name = me and follow.m(me, "get_name") or "Player",
        player_level = me and tonumber(follow.m(me, "get_level")) or false,    -- 3.26.0: the BG info table
        battleground = menu.battleground_name(),
        queue_state = select(2, bg.queue_status()),
    })
    local tgt = pvp.target()
    local ally = pvp.allies()[1]
    draw.cache(bg.running(), tgt and follow.m(tgt, "get_position") or nil,
        ally and follow.m(ally.unit, "get_position") or nil,
        bg.running() and string.format("AUTO BG  |  %s  |  MMB TO STOP", string.upper(bg.state())) or "")
end

--- 2.0.3: a player the game answers for (not a loading screen).
local function player_ready()
    local me = follow.me()
    return me ~= nil and follow.m(me, "is_valid") == true
end

local function tick_auto_start(t)
    local note
    if auto_start.cancelled then note = "Auto Start cancelled for this load"
    elseif auto_start.fired then note = "Auto Start completed"
    elseif not menu.auto_start() then
        auto_start.ready_since = nil
        auto_start.deadline = t + 30
        note = "Auto Start disabled"
    elseif bg.running() then
        auto_start.cancelled = true
        note = "Auto BG already started"
    elseif bmtravel.active() then
        auto_start.ready_since = nil       -- 3.11.0: never start under a Navigation tab trip
        note = "Auto Start: waiting for the Navigation trip"
    else
        bg.load() -- restore the saved battlemaster before considering readiness
        local _, nav_ready = navsm.nav_status()
        local ready = player_ready() and not bg.quiet(t) and spells.generation() > 0 and nav_ready
        if not ready then
            auto_start.ready_since = nil
            note = "Auto Start: waiting for player, spellbook and AXIOM"
        else
            auto_start.ready_since = auto_start.ready_since or t
            local left = math.ceil(math.max(auto_start.deadline - t, 10 - (t - auto_start.ready_since), 0))
            if left > 0 then note = "Auto Start in " .. left .. " s"
            else
                auto_start.fired = true -- one attempt per load; Stop never re-arms it
                bg.start()
                note = "Auto Start completed"
                ilog.info("Auto Start: initialization delay and stable readiness completed")
            end
        end
    end
    menu.set_status({ autostart_note = note })
end

local function on_update()
    require("actions").begin_frame(not (bg.quiet() or bg.match_over()))
    local t = now()
    -- 3.27.0: the display language (Settings tab Language box); read here, applied by window / menu on draw
    pcall(function() require("locale").set_index(menu.language_index()) end)
    -- LOADING SCREEN (2.0.3): right after leave_battlefield / accept_battlefield_port
    -- nothing at all is read or sent; after that, nothing until the player reads valid.
    -- clicks first: Stop / Pause work during a loading screen too
    -- 3.13.0 (user: "Fix Start button"): the 3.12.0 window (Polestar's ui.lua) queues a button's
    -- on_click (Start / Pause / Stop, the close cross) for Menu:run_deferred on the update tick;
    -- nothing ran that queue, so those clicks were dropped. Run it before the actions are taken.
    pcall(window.run_deferred)
    local acts = menu.take_actions()
    local quiet = bg.quiet(t) or not player_ready()
    if quiet then auto_start.ready_since = nil end
    for i = 1, #acts do
        if (not quiet and not bg.match_over()) or acts[i] == "bg_stop" or acts[i] == "bg_pause" then run_action(acts[i]) end
    end
    window.after_update(bg.running())
    -- 2.12.4: from the port arm on (bg.porting) nothing is drawn and the handler is not pumped
    local porting = bg.porting and bg.porting(t)
    pcall(navsm.set_render_ok, not (quiet or porting or bg.match_over()), quiet or porting or bg.match_over())    -- 2.7.1: no movement_handler render pump while loading
    pcall(navsm.set_astar, menu.approach_astar())         -- 2.40.0: Settings box "Approach A*"
    if porting then draw.cache(false) end
    if bg.quiet(t) then
        draw.cache(false)
        menu.set_status({ state = "State: loading screen - waiting", state_short = "Loading screen - waiting",
            running = bg.running(), paused = bg.paused() })
        return
    end
    if not player_ready() then
        draw.cache(false)
        return
    end
    if mmb_pressed() then run_action("bg_stop") end
    -- 2.56.0: the spellbook rescan is an action too - not through the leave hold
    if not bg.match_over() then spells.tick(t) end
    if not bg.match_over() then require("mount").list_tick(t) end   -- 3.25.0: the mount list
    if not bg.match_over() then tick_auto_start(t) end
    -- Drain deferred movement releases, then stop all movement ticks throughout
    -- the completed-match quiet period and world-transfer wait.
    local silent = type(bg.silent) == "function" and bg.silent() == true
    -- 3.11.0: the Navigation tab trip (Auto BG stopped). While it runs, navsm's
    -- tick is skipped: its map watch stops the walk on a map change, and a trip
    -- crosses continents (travel_to: ships, zeppelins, the tram).
    local trip_on = false
    if not bg.match_over() then
        local okt, on = pcall(bmtravel.tick, t, { running = bg.running(), set_bm = menu.nav_set_bm(),
            on_arrive = function(row)
                if bg.set_battlemaster_record(row) then
                    menu.set_status({ bm = "Battlemaster: " .. tostring(row.name), bm_set = true })
                end
            end })
        if not okt then log_error_once("navigation tab", on) end
        trip_on = okt and on == true
    end
    if bg.match_over() then
        if not silent then navsm.drain(t) end
    elseif not trip_on then
        bgnav.tick(t)
    end
    bg.tick(t)
    -- A world transfer suppresses all remaining product work this update.
    if bg.porting(t) then
        bgpaths.stop_listening()
        draw.cache(false)
        pcall(navsm.set_render_ok, false, true)
        menu.set_status({ state = "State: " .. tostring(bg.note()), state_short = tostring(bg.note()),
            running = bg.running(), paused = bg.paused() })
        return
    end
    -- Match-end handling owns release, the idle hold, and the one leave request.
    -- No anti-AFK, recording, role tick, combat drawing or new travel here.
    if bg.match_over() then
        bgpaths.stop_listening()
        -- 2.66.0: nothing drawn from the match end either (the world rings and the
        -- target / ally circles are read from a cache refresh() no longer updates)
        draw.cache(false)
        menu.set_status({ state = "State: " .. tostring(bg.note()), state_short = tostring(bg.note()),
            running = bg.running(), paused = bg.paused() })
        return
    end
    -- 2.11.0; 2.13.7: no recording once the match is over (written then, see bg.lua)
    if bg.in_battleground() and not bg.match_over() then bgpaths.tick(follow.me(), t)
    elseif not bg.in_battleground() then pcall(bgpaths.leave) end
    -- 2.3.1: anti-AFK while running (not while our walk runs or at the battlemaster's window)
    if bg.running() and not bg.paused() and menu.anti_afk() then
        afk.tick(t, follow.me(), bgnav.walking() or navsm.client_busy() or bg.state() == "talk")       -- 2.7.0: no key while the client is busy
    end
    pcall(role.tick, follow.me(), menu)     -- Automatic combat distances from the current class/spec
    refresh(follow.me())
    pcall(talent_popup.observe, follow.me(), bg.running())
end

core.register_on_update_callback(function()
    local ok, err = pcall(on_update)
    require("actions").end_frame()
    if not ok then log_error_once("update", err) end
end)

core.register_on_render_callback(function()
    if bg.quiet() then return end
    if bg.match_over() then
        if not bg.silent() and player_ready() then pcall(navsm.drain_render) end
        return
    end
    pcall(navsm.on_render)             -- 2.7.0: movement_handler:on_render() (its own pump only)
    local ok, err = pcall(draw.render)
    if not ok then log_error_once("render", err) end
end)

-- 2.5.0 (user: "Remove the Core menu options"): no render_menu tree - every
-- option is in the Auto BG window (the widgets stay: they hold the saved values)
menu.set_show_window(true)          -- a load always shows the window
-- 2.65.0: a hidden window can be brought back from the Core menu (the entry
-- shows only while the window is hidden)
if type(core.register_on_render_menu_callback) == "function" then
    core.register_on_render_menu_callback(function()
        local ok, err = pcall(menu.render_reopen)
        if not ok then log_error_once("menu", err) end
    end)
end

if type(core.register_on_render_window_callback) == "function" then
    core.register_on_render_window_callback(function()
        if bg.quiet() then return end
        local ok, err = pcall(window.render)
        if not ok then log_error_once("window", err) end
    end)
end

core.register_on_game_event_callback(function(name, args)
    local ok, err = pcall(bg.on_event, name, args)
    if not ok then log_error_once("game_event", err) end
    if bg.quiet() or bg.match_over() then
        pcall(navsm.set_render_ok, false, true)
        draw.cache(false)
        return
    end
    pcall(navsm.on_event, name)
end)

core.log("[Auto BG] loaded - set the battlemaster (Battleground tab), then Start")
ilog.info("Auto BG 3.25.0 loaded (Axiom Navigation) - log %s", tostring(ilog.path()))

return {
    on_unload = function()
        pcall(bgpaths.stop_listening)
        pcall(bmtravel.cancel)             -- 3.11.0: our Navigation tab trip only
        pcall(require("axiom").stop_event_watch)
        pcall(bg.stop)
        pcall(navsm.stop_all, "unload")    -- 2.7.0: follow off, walk stopped, keys up, look unlocked
        pcall(bgpaths.flush)               -- 2.11.0: write the battleground paths
        pcall(follow.stop)
    end,
}
