-- ============================================================================
-- Master Farmer - Polestar Questing
-- Game events - the confirmations the client holds open until answered
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- WHY THIS FILE EXISTS
--   Four game events are not notifications. They report an action the engine
--   has WITHHELD and is holding open until something answers it. Nothing times
--   them out. A plugin that never registers them simply stalls at the point
--   the client asked a question.
--
--   The bot was answering one of the four and ignoring the rest:
--
--     AUTOEQUIP_BIND_CONFIRM  answered already, by polling
--     EQUIP_BIND_CONFIRM      answered already, by polling
--     LOOT_BIND_CONFIRM       NOT ANSWERED - see below
--     CONFIRM_BINDER          not answered, never fired either
--
-- THE ONE THAT COST SOMETHING
--   Looting a bind-on-pickup item raises LOOT_BIND_CONFIRM and holds that slot
--   open. The bot never answered, so the slot never completed: every BoP drop
--   was left on the corpse while loot.lua burned its three attempts and gave
--   up. On a levelling grind bot that is precisely the loot worth having -
--   greens, blues, quest items.
--
--   The equip pair is different: core.game_ui.get_pending_equip_slot() latches
--   the value, so equip.lua could answer it by polling and does. There is NO
--   equivalent reader for the loot slot. The event is the only place the slot
--   number exists, which is why this file has to exist rather than being a
--   nicety.
--
-- THE OFF-BY-ONE
--   LOOT_BIND_CONFIRM reports WoW's 1-BASED loot slot. confirm_loot_slot takes
--   the 0-BASED index that loot_item and every get_loot_* reader use. Passing
--   args[1] straight through confirms the slot AFTER the one that asked - so a
--   naive forward is not a no-op, it accepts the wrong item.
--
-- WHAT IS DELIBERATELY NOT REGISTERED
--   Rotations poll game_object for active spells and auras. The cast success
--   handler below only tracks player mining progress when auto-loot is enabled.
--
-- REGISTERING ONCE
--   "Each plugin has a maximum number of callbacks; exceeding it raises a Lua
--   error, so register once." This plugin hot-reloads by clearing
--   package.loaded, which re-runs every module - so a module-local guard would
--   reset on each reload and register again until the cap blew. The guard
--   lives on _G.MasterFarmer_Quest, which survives a reload, and the
--   handler table is re-read through it so a reload still picks up new code.
-- ============================================================================

local events = {}

local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- HANDLERS
-- ----------------------------------------------------------------------------
-- One function per event name, the dispatch shape the documentation uses.
local handlers = {}

-- audit E3: the bind / equip confirmations are FLAGS here; the update tick
-- answers them (events.answer_pending, main.lua) only while the bot is started
-- - never inside the event callback, never for a prompt the player handles
-- while the bot is stopped.
local pending = { loot_slot = nil, equip_slot = nil, binder = false }
events.pending = pending

--- A bind-on-pickup item is waiting on us. Answer it, or it stays on the corpse.
function handlers.UNIT_SPELLCAST_SUCCEEDED(args)
    if not args or args[1] ~= "player" then return end
    local gathering = package.loaded["gathering"]
    if gathering then gathering.spell_succeeded(args[3]) end
    -- 0.1.63: kite.lua takes its next slowed step only after a landed cast
    local kite = package.loaded["kite"]
    if type(kite) == "table" and type(kite.cast_done) == "function" then pcall(kite.cast_done) end
end

function handlers.LOOT_BIND_CONFIRM(args)
    local slot = args and args[1]
    if type(slot) ~= "number" then
        return
    end
    -- 1-based from the event, 0-based into the call. See the note above.
    local zero_based = slot - 1
    if zero_based < 0 then
        return
    end
    pending.loot_slot = zero_based
end

--- The equip confirms. equip.lua also answers these by polling the latched
--- slot; answering on the edge as well just means the upgrade goes on a frame
--- earlier, and equip_pending_item on an already-answered slot is harmless.
local function confirm_equip(args)
    local slot = args and args[1]
    if type(slot) ~= "number" or slot < 0 then
        return
    end
    pending.equip_slot = slot
end

handlers.AUTOEQUIP_BIND_CONFIRM = confirm_equip
handlers.EQUIP_BIND_CONFIRM = confirm_equip
handlers.CHAT_MSG_WHISPER = function(args)
    -- Polestar Party 0.2.77: the party's [MF] whispers (party/pchat) are consumed first - Auto Reply never answers them
    if require("party/pchat").on_whisper(args) == true then return end
    local reply = package.loaded["auto_reply"]
    if type(reply) == "table" and type(reply.on_whisper) == "function" then
        reply.on_whisper(args)
    end
end
-- Polestar Party: the MFParty addon's hidden messages (args: prefix, message, channel, "Name-Realm"). The handler only
-- decodes and records (party/wire.lua is pure); consumers read the record later in the tick.
handlers.CHAT_MSG_ADDON = function(args)
    -- Phase 3 (D7): MFParty only while "Use MFParty addon data when present" is on; Polestar's own messages (party/pswire)
    local okO, opts = pcall(require, "party/opts")
    if not (okO and type(opts) == "table" and opts.on("mfparty") == false) then
        local wire = require("party/wire")
        wire.on_addon(args)
    end
    require("party/pswire").on_addon(args)
end
-- Phase 3 (D7, D11): [MF] lines of older clients and Polestar's own lines in party chat (party/pchat; 0.2.77: our own status
-- and commands go by whisper, CHAT_MSG_WHISPER above), the answers to the leader's quest share in system
-- chat, and group invites from strangers (party/strangers). Each handler only decodes and queues.
handlers.CHAT_MSG_PARTY = function(args) require("party/pchat").on_party(args) end
handlers.CHAT_MSG_PARTY_LEADER = function(args) require("party/pchat").on_party(args) end
do
    local prev = handlers.CHAT_MSG_SYSTEM
    handlers.CHAT_MSG_SYSTEM = function(args)
        local ok, err = true, nil
        if prev then ok, err = pcall(prev, args) end
        require("party/pchat").on_system(args)
        if not ok then error(err, 0) end
    end
end
handlers.PARTY_INVITE_REQUEST = function(args) require("party/strangers").on_invite(args) end
-- 1.2.160: loot still tradeable with the group ("will make this item
-- non-tradeable", core 2.252+), released by the same call.
handlers.EQUIP_BIND_TRADEABLE_CONFIRM = confirm_equip

--- The innkeeper bind prompt (a guide "home" step binds the hearthstone, and
--- longstuck.lua uses it). Audit E4/E3: answered from the update tick while
--- the bot is started, never inside this event callback.
function handlers.CONFIRM_BINDER(args)
    -- 1.2.160: Forever too. It was left to the player there (2.123.0, when the
    -- call did nothing); the live stub: confirm_binder works on every client
    -- since the 2026-10-06 core.
    pending.binder = true
end

--- audit E3: one pending confirmation answered per update tick (main.lua calls
--- it while the bot is started). True when it answered one.
function events.answer_pending()
    if pending.loot_slot ~= nil then
        local slot = pending.loot_slot
        pending.loot_slot = nil
        require("actlog").console(string.format("[Master Farmer - Polestar Party] Confirming bind-on-pickup loot, slot %d.", slot + 1))
        safe(function() return core.input.confirm_loot_slot(slot) end)
        return true
    end
    if pending.equip_slot ~= nil then
        local slot = pending.equip_slot
        pending.equip_slot = nil
        safe(function() return core.input.equip_pending_item(slot) end)
        return true
    end
    if pending.binder then
        pending.binder = false
        require("actlog").console("[Master Farmer - Polestar Party] Confirming binder.")
        if safe(function() return core.input.confirm_binder() end) == false then
            require("actlog").console("[Master Farmer - Polestar Party] Could not confirm the innkeeper bind - answer it yourself.")
        end
        return true
    end
    return false
end

-- ----------------------------------------------------------------------------
-- NPC WINDOW EDGES
-- ----------------------------------------------------------------------------
-- core.input.interact_with_object only dispatches; whether the NPC answered
-- arrives as one of these events. Each records the izi.now() time it fired,
-- so the quest dialog can ask "has a frame opened since I interacted" and
-- "did the turn-in land" instead of guessing from timers. Arguments are not
-- read except UI_ERROR_MESSAGE, whose args[3] is the client's string id.
local ok_izi, izi = pcall(require, "common/izi_sdk")

local function now()
    if ok_izi and type(izi) == "table" and type(izi.now) == "function" then
        local t = safe(function() return izi.now() end)
        if type(t) == "number" then return t end
    end
    return 0
end

local ui = { seq = 0 }
events.ui = ui

local WINDOW_EVENTS = {
    "GOSSIP_SHOW", "GOSSIP_CLOSED",
    "QUEST_GREETING", "QUEST_DETAIL", "QUEST_PROGRESS", "QUEST_COMPLETE",
    "QUEST_FINISHED", "QUEST_ACCEPTED", "QUEST_TURNED_IN",
    "MERCHANT_SHOW", "MERCHANT_CLOSED", "TRAINER_SHOW", "TRAINER_CLOSED",
    "TAXIMAP_OPENED", "TAXIMAP_CLOSED",
    "PLAYER_INTERACTION_MANAGER_FRAME_SHOW",
}

for i = 1, #WINDOW_EVENTS do
    local name = WINDOW_EVENTS[i]
    handlers[name] = function()
        ui[name] = now()
        ui.seq = ui.seq + 1
    end
end

-- QUIET EDGES (2.264.0): recorded, but they do not move ui.seq - the quest
-- dialog reads seq as "a window changed", and QUEST_LOG_UPDATE fires on
-- every bag and objective change. quest/guide.lua re-reads the old guide on the
-- quest ones at once instead of waiting for its 0.25 s window; the loot and
-- item-text pair tell an object goal that its click opened something.
local QUIET_EVENTS = {
    "QUEST_LOG_UPDATE", "QUEST_ITEM_UPDATE",
    "LOOT_OPENED", "LOOT_CLOSED", "ITEM_TEXT_BEGIN", "ITEM_TEXT_CLOSED",
    "PLAYER_INTERACTION_MANAGER_FRAME_HIDE",
}
for i = 1, #QUIET_EVENTS do
    local name = QUIET_EVENTS[i]
    handlers[name] = function()
        ui[name] = now()
    end
end

-- The quest events after which the guide's step / goals may have changed.
local QUEST_CHANGE = { "QUEST_LOG_UPDATE", "QUEST_ITEM_UPDATE", "QUEST_ACCEPTED", "QUEST_TURNED_IN", "QUEST_FINISHED" }

--- izi.now() time of the latest quest-state event, or nil.
function events.quest_change_at()
    local best = nil
    for i = 1, #QUEST_CHANGE do
        local t = ui[QUEST_CHANGE[i]]
        if type(t) == "number" and (best == nil or t > best) then best = t end
    end
    return best
end

-- 2.264.0: the string id is the same on every version and language
-- (args[3], nil on clients too old to send it); the text is the fallback.
local TOO_FAR_IDS = {
    ERR_USE_TOO_FAR = true, ERR_OUT_OF_RANGE = true, ERR_TOO_FAR_TO_INTERACT = true,
    ERR_LOOT_TOO_FAR = true, ERR_TOO_FAR_TO_ATTACK = true,
}

local function guard_duplicate_starter(args)
    local id, text = args and args[3], args and args[2]
    if id == "ERR_QUEST_ALREADY_ON" or id == "ERR_QUEST_ALREADY_ON2"
        or (type(text) == "string" and text:lower():find("already on that quest", 1, true)) then
        local bagstart = package.loaded["quest/bagstart"]
        if bagstart then bagstart.already_on_quest() end
    end
end

handlers.UI_INFO_MESSAGE = guard_duplicate_starter
-- 0.1.93 / Party 0.2.75 (Phase 4, I29): the mail frame for mailtake.lua
handlers.MAIL_SHOW = function()
    local mt = package.loaded["mailtake"]
    if type(mt) == "table" and type(mt.on_mail_show) == "function" then pcall(mt.on_mail_show) end
end
handlers.MAIL_CLOSED = function()
    local mt = package.loaded["mailtake"]
    if type(mt) == "table" and type(mt.on_mail_closed) == "function" then pcall(mt.on_mail_closed) end
end

function handlers.UI_ERROR_MESSAGE(args)
    ui.UI_ERROR_MESSAGE = now()
    ui.error_id = args and args[3]
    ui.error_text = args and args[2]
    ui.seq = ui.seq + 1
    local id = type(ui.error_id) == "string" and ui.error_id or nil
    local text = type(ui.error_text) == "string" and string.lower(ui.error_text) or ""
    guard_duplicate_starter(args)
    -- 1.2.29: the client's error lines are kept in the action log (rate limited by actlog)
    do
        local oka, al = pcall(require, "actlog")
        if oka and type(al) == "table" and type(al.event) == "function" then
            local lt = nil
            if text:find("while moving", 1, true) then       -- 1.2.42: what the cast gate saw when the client refused
                local oks, sc = pcall(require, "spellcheck")
                lt = oks and type(sc) == "table" and sc.last_try or nil
            end
            pcall(al.event, "event", "ui_error", tostring(ui.error_text or ""), { id = ui.error_id, gate = lt })
        end
    end
    -- 1.2.50: "You are facing the wrong way!" / "Target needs to be in front of you." (56 in the logs)
    if id == "ERR_BADATTACKFACING" or id == "SPELL_FAILED_UNIT_NOT_INFRONT" or id == "ERR_ATTACK_PREVENTED_BY_MECHANIC_FACING"
        or text:find("facing the wrong way", 1, true) or text:find("needs to be in front", 1, true) then
        ui.face_err_at = ui.UI_ERROR_MESSAGE
    end
    -- 0.1.66 (log 2026-12-09: 54 "Can't do that while stunned", 61 "Can't do that while moving" - the same cast sent again every
    -- 0.3 s while is_stunned / is_moving read false): the client's own refusal holds new casts a moment (spellcheck.core_castable)
    if id == "ERR_STUNNED" or text:find("while stunned", 1, true) then ui.stun_err_at = ui.UI_ERROR_MESSAGE end
    if id == "SPELL_FAILED_MOVING" or text:find("while moving", 1, true) then ui.move_err_at = ui.UI_ERROR_MESSAGE end
    -- 1.2.48: "There is no loot." (43 in the logs): the corpse is empty - loot.frame stops bursting at it
    if id == "ERR_NO_LOOT" or text:find("there is no loot", 1, true) then
        ui.no_loot_at = ui.UI_ERROR_MESSAGE
    end
    -- 0.1.87 / 0.2.69: "You need to be standing up to loot something!" (17 in 2 s, log 2026-12-11 21:41:31) - loot.frame stands up
    if id == "ERR_LOOT_NOTSTANDING" or text:find("standing up to loot", 1, true) then
        ui.stand_err_at = ui.UI_ERROR_MESSAGE
    end
    -- 0.1.88 / Party 0.2.70: "Missing reagent: Intact Elemental Bracer" (8 in the 2026-12-12 05:34 log) - the item goal waits
    if id == "SPELL_FAILED_REAGENTS" or text:find("missing reagent", 1, true) then
        ui.reagent_err_at = ui.UI_ERROR_MESSAGE
        -- 0.1.89: the reagent's name, as the client wrote it ("Missing reagent: Intact Elemental Bracer")
        ui.reagent_name = type(ui.error_text) == "string" and ui.error_text:match("[Rr]eagent:%s*(.-)%s*$") or nil
    end
    -- 0.1.18: "A more powerful spell is already active" (917 in the 2026-12-06 13:50 log): smart.lua holds that buff
    if id == "SPELL_FAILED_AURA_BOUNCED" or text:find("more powerful spell", 1, true) then
        ui.stronger_at = ui.UI_ERROR_MESSAGE
    end
    -- Full bags (2.160.0): quest/npc.lua sends the bot to a vendor on it.
    if id == "ERR_INV_FULL" or id == "ERR_BAG_FULL"
        or text:find("inventory is full", 1, true) or text:find("bags are full", 1, true)
        or text:find("inventory full", 1, true) then
        ui.inv_full_at = ui.UI_ERROR_MESSAGE
        -- 0.1.89 (log 2026-12-12 10:29: "Inventory is full." x5 with 6-7 free slots): the free slots and the bot's last item / loot /
        -- written with the error, so the next log shows what the client refused
        do
            local el, bg, al = package.loaded["errorlog"], package.loaded["bags"], package.loaded["actlog"]
            local oki, iz = pcall(require, "common/izi_sdk")
            local me = oki and type(iz) == "table" and type(iz.me) == "function" and select(2, pcall(iz.me)) or nil
            local free = (type(bg) == "table" and type(bg.free_slots) == "function" and me) and select(2, pcall(bg.free_slots, me)) or nil
            local function ago(k)
                local d = type(al) == "table" and type(al.since) == "function" and select(2, pcall(al.since, k)) or nil
                return type(d) == "number" and string.format("%.1f s ago", d) or "never"
            end
            if type(el) == "table" and type(el.trail) == "function" then
                pcall(el.trail, "bags", "client: inventory full - %s free slot(s) read; last item use %s, last loot %s, last object use %s",
                    tostring(free), ago("use_item"), ago("loot_item"), ago("use_object"))
            end
        end
    end
    -- 3.8.0: mount refusals back mounting off (the 1-60 product's events.lua)
    local mt = package.loaded["movement/mount"]
    if mt and type(mt.on_error) == "function" then pcall(mt.on_error, ui.error_text) end
    -- Interaction refused for distance: the caller closes in before the next try.
    if (id and TOO_FAR_IDS[id]) or (not id and text:find("too far", 1, true)) then
        ui.too_far_at = ui.UI_ERROR_MESSAGE
    end
    -- 2.311.0: "Target not in line of sight" - line of sight is the game's
    -- answer now, never a ray (movement/range.lua). The target it was about
    -- is the player's target at this moment.
    if (id and id:find("LINE_OF_SIGHT", 1, true)) or text:find("line of sight", 1, true) then
        ui.los_fail_at = ui.UI_ERROR_MESSAGE
        ui.los_fail_guid = safe(function()
            local me = core.object_manager.get_local_player()
            local t = me and me:get_target()
            return t and t:get_guid()
        end)
    end
end

--- 2.311.0: the guid the client last refused as out of line of sight, and when.
function events.los_failed()
    return ui.los_fail_guid, ui.los_fail_at
end

--- Did the client refuse something as too far away at or after time `t`?
function events.too_far_since(t)
    local at = ui.too_far_at
    return type(at) == "number" and type(t) == "number" and at >= t
end

--- Did the client say the bags are full at or after time `t`? The second
--- return is the event time so vendor logic can distinguish a fresh refusal
--- from one that happened before the last trip.
---@return boolean found
---@return number|nil event_time
function events.inventory_full_since(t)
    local at = ui.inv_full_at
    local found = type(at) == "number" and type(t) == "number" and at >= t
    return found, found and at or nil
end

--- 1.2.50: did the client refuse an action for facing at or after time `t`?
function events.face_error_since(t)
    local at = ui.face_err_at
    return type(at) == "number" and type(t) == "number" and at >= t
end

--- 0.1.66: when the client last refused a cast "while stunned" / "while moving" (event time, nil when never).
function events.stun_error_at() return ui.stun_err_at end
function events.move_error_at() return ui.move_err_at end

--- 1.2.48: did the client say "There is no loot." at or after time `t`?
function events.no_loot_since(t)
    local at = ui.no_loot_at
    return type(at) == "number" and type(t) == "number" and at >= t
end

--- 1.2.48: the client's latest error line: text, time (nil text when none).
function events.last_ui_error()
    return ui.error_text, ui.UI_ERROR_MESSAGE
end

--- Did `name` fire at or after time `t`?
--- 0.1.89: the reagent named by the last "Missing reagent: <name>" error, or nil.
function events.reagent_name()
    local n = ui.reagent_name
    return type(n) == "string" and n ~= "" and n or nil
end

function events.since(name, t)
    local at = ui[name]
    return type(at) == "number" and type(t) == "number" and at >= t
end

--- Did any NPC window open at or after time `t`? Returns the event name.
local OPEN_EVENTS = {
    "GOSSIP_SHOW", "QUEST_GREETING", "QUEST_DETAIL", "QUEST_PROGRESS",
    "QUEST_COMPLETE", "MERCHANT_SHOW", "TRAINER_SHOW", "TAXIMAP_OPENED",
    -- Every current Blizzard client also sends this for any NPC window;
    -- last, so the specific name wins when both arrived.
    "PLAYER_INTERACTION_MANAGER_FRAME_SHOW",
}
function events.opened_since(t)
    for i = 1, #OPEN_EVENTS do
        if events.since(OPEN_EVENTS[i], t) then
            return OPEN_EVENTS[i]
        end
    end
    return nil
end

--- A counter that moves whenever any NPC window event fires.
function events.seq()
    return ui.seq
end

--- True once any window event has been delivered this session: the core
--- pumps them. Older cores do not, and callers fall back to timers.
function events.live()
    return ui.seq > 0
end

-- 1.7.5 (game-event payload handling): these
-- events only set flags; movement/nav stops the walk on the next update.
local navflags = { stop = nil, in_combat = false }
events.navflags = navflags
handlers.PLAYER_REGEN_DISABLED = function() navflags.in_combat = true end
-- 0.1.47: a standing changed - avoidance.lua reads the reputations again (hostile neutral towns, the player's side)
handlers.UPDATE_FACTION = function()
    local av = package.loaded["avoidance"]
    if type(av) == "table" and type(av.faction_changed) == "function" then av.faction_changed() end
end
handlers.PLAYER_REGEN_ENABLED = function() navflags.in_combat = false end
handlers.PLAYER_DEAD = function() navflags.stop = "player died" end
-- 1.7.32: the game's own "your corpse is in reach" (the Resurrect button) -
-- UNVERIFIED, not in the Core_Api events list; death.lua also stops by distance
navflags.corpse_in_range = false
handlers.CORPSE_IN_RANGE = function() navflags.corpse_in_range = true end
handlers.CORPSE_OUT_OF_RANGE = function() navflags.corpse_in_range = false end
-- 1.27.0 (user: "always accept resurrection"): another player offers a resurrect -
-- death.lua answers it (core.input.answer_resurrect(true)) on the next update
navflags.res_request = false
handlers.RESURRECT_REQUEST = function() navflags.res_request = true end
-- audit M4 (2026-11-28): the spirit healer's "resurrect here for durability" prompt
-- (live stub: a prompt event, released by core.input.accept_xp_loss) - death.lua answers it
navflags.xp_loss = false
handlers.CONFIRM_XP_LOSS = function() navflags.xp_loss = true end
handlers.PLAYER_ENTERING_WORLD = function() navflags.stop = "loading screen" navflags.in_combat = false end

-- 1.9.2: the player's melee swings from the combat log (swingtimer.lua) - the
-- swing time is stored, nothing else happens in the event callback
-- 0.1.77: combatcheck.on_combat_log - the player's own IMMUNE misses (one spell against one GUID) and SPELL_INTERRUPTs
-- (interrupt attribution); it compares strings and stores a time, nothing else
do
    local ok_st, st = pcall(require, "swingtimer")
    local swing = ok_st and type(st) == "table" and type(st.on_combat_log) == "function" and st or nil
    handlers.COMBAT_LOG_EVENT_UNFILTERED = function(args)
        if swing then swing.on_combat_log(args) end
        local sh = package.loaded["rotations/shaman"]
        if sh and type(sh.on_combat_log) == "function" then sh.on_combat_log(args) end
        local ck = package.loaded["combatcheck"]
        if type(ck) == "table" and type(ck.on_combat_log) == "function" then ck.on_combat_log(args) end
    end
end

-- Polestar Party: the party lifecycle events (party/lifecycle.lua). Each entry runs the handler already in this table (if any:
-- QUEST_DETAIL, PLAYER_DEAD, PLAYER_ENTERING_WORLD keep their own work) and then hands the event to party/lifecycle, which only
-- QUEUES; the update tick (party.lua) acts on it. With the party mode Off lifecycle.handle takes nothing. Follow-up F: no
-- party-invite event entry any more (the group is formed in the game before Start; the product never answers an invite).
-- Entries in the existing table: no second callback is registered.
do
    local PARTY_EVENTS = { "GROUP_ROSTER_UPDATE", "GROUP_JOINED", "GROUP_LEFT", "PLAYER_LEAVING_WORLD",
        "PLAYER_ENTERING_WORLD", "PLAYER_DEAD", "PLAYER_ALIVE", "QUEST_DETAIL", "QUEST_ACCEPT_CONFIRM" }
    for i = 1, #PARTY_EVENTS do
        local name = PARTY_EVENTS[i]
        local prev = handlers[name]
        handlers[name] = function(args)
            local ok, err = true, nil
            if prev then ok, err = pcall(prev, args) end
            require("party/lifecycle").handle(name, args)
            if not ok then error(err, 0) end
        end
    end
end

-- 0.1.87 / 0.2.69: group-loot rolls (lootroll.lua queues; loot.tick answers). Entries in the existing table: no second callback.
do
    local ROLL_EVENTS = { "START_LOOT_ROLL", "CONFIRM_LOOT_ROLL" }
    for i = 1, #ROLL_EVENTS do
        local name = ROLL_EVENTS[i]
        local prev = handlers[name]
        handlers[name] = function(args)
            local ok, err = true, nil
            if prev then ok, err = pcall(prev, args) end
            local okl, lr = pcall(require, "lootroll")
            if okl and type(lr) == "table" and type(lr.on_event) == "function" then lr.on_event(name, args) end
            if not ok then error(err, 0) end
        end
    end
end

events.handlers = handlers

-- ----------------------------------------------------------------------------
-- REGISTRATION
-- ----------------------------------------------------------------------------
local NS = require("product_session")

--- Dispatch one event. Reads the handler table off the namespace rather than
--- the upvalue, so the callback registered by an earlier load still runs the
--- CURRENT code after a hot reload.
local function dispatch(event_name, args)
    local live = NS.event_handlers
    if type(live) ~= "table" then
        return
    end
    -- 0.1.35 (audit PERF-04): of the combat log only PARTY_KILL counts for the stats, so every
    -- other combat-log event (many per frame in a big pull) skips the stats call and its clock read
    if event_name == "PLAYER_DEAD" or event_name == "QUEST_TURNED_IN"
        or (event_name == "COMBAT_LOG_EVENT_UNFILTERED" and type(args) == "table" and args[2] == "PARTY_KILL") then
        local stats = package.loaded["run_stats"]
        if stats then stats.event(event_name, args, now()) end
    end
    local handler = live[event_name]
    if not handler then
        return
    end
    local ok, err = pcall(handler, args)
    if not ok then
        -- Polestar Questing 0.1.34 (audit API-04): report a failing handler once per event name
        events._reported = events._reported or {}
        if not events._reported[event_name] then
            events._reported[event_name] = true
            require("actlog").console_error("[Master Farmer - Polestar Party] game event " .. tostring(event_name)
                .. ": " .. tostring(err) .. " (reported once)")
            local el = package.loaded["errorlog"]
            if type(el) == "table" and type(el.error) == "function" then
                pcall(el.error, "event " .. tostring(event_name), err)
            end
        end
    end
end

--- audit L5 (2026-11-28): the game-event callback is registered once, at file scope in
--- main.lua (AGENTS 8.3), with events.dispatch. install() only hands it the handler table.
events.dispatch = dispatch
function events.install()
    NS.event_handlers = handlers
    return true
end

return events
