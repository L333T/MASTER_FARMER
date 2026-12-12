-- Automatically suggest and send delayed replies to incoming whispers.
-- Chat callbacks are routed through events.lua; the existing main update loop
-- pumps the queue so this module registers no additional native callbacks.

local Router = require("wow_chat_router")
local AutoReply = {}

local MAX_QUEUE = 5
local SENDER_COOLDOWN = 20
local QUEUE_GAP = 1

local queue = {}
local queued_senders = {}
local last_sent = {}
local sequence = 0
local warned = {}

-- The Settings checkbox lives in gui.lua. Under the plain scripts-folder loader a module loaded with require is not
-- necessarily listed in package.loaded, so the lookup falls back to require("gui") (the loader caches it) and keeps what
-- it found. A miss is not an error while the product is still loading: nothing is reported for GUI_QUIET seconds after
-- this file was loaded, and a failed lookup is retried at most every GUI_RETRY seconds.
local GUI_QUIET = 10
local GUI_RETRY = 2
local gui_cache = nil
local gui_next_try = nil
local loaded_at = nil
do
    local ok, value = pcall(function() return core.time() end)
    if ok and type(value) == "number" then loaded_at = value end
end

local function product_name()
    local ok, identity = pcall(require, "version")
    if ok and type(identity) == "table" and type(identity.name) == "string" and identity.name ~= "" then
        return identity.name
    end
    return "Master Farmer"
end

local function report_once(key, message)
    if warned[key] then return end
    warned[key] = true
    local tag = "[" .. product_name() .. " Auto Reply] "
    local log = package.loaded["actlog"]
    if type(log) == "table" and type(log.console_error) == "function" then
        pcall(log.console_error, tag .. tostring(message))
    elseif type(core) == "table" and type(core.log_error) == "function" then
        pcall(core.log_error, tag .. tostring(message))
    end
end

local function clock()
    if type(core) ~= "table" or type(core.time) ~= "function" then return nil end
    local ok, value = pcall(core.time)
    if ok and type(value) == "number" then return value end
    return nil
end

local function usable(gui)
    return type(gui) == "table" and type(gui.is_on) == "function"
end

local function find_gui()
    local gui = package.loaded["gui"]
    if usable(gui) then
        gui_cache = gui
        return gui
    end
    if usable(gui_cache) then return gui_cache end
    local t = clock()
    if t and gui_next_try and t < gui_next_try then return nil end
    if t then gui_next_try = t + GUI_RETRY end
    local ok, mod = pcall(require, "gui")
    if ok and usable(mod) then
        gui_cache = mod
        return mod
    end
    return nil
end

local function enabled()
    local gui = find_gui()
    if not gui then
        local t = clock()
        if t == nil or loaded_at == nil or t - loaded_at >= GUI_QUIET then
            report_once("gui", "Settings checkbox is unavailable; auto replies are paused.")
        end
        return false
    end
    local ok, value = pcall(gui.is_on, "mfz_auto_reply")
    if not ok then
        report_once("gui_read", "Could not read the Auto Reply setting: " .. tostring(value))
        return false
    end
    return value == true
end

local function now()
    if type(core) ~= "table" or type(core.time) ~= "function" then
        report_once("clock", "core.time is unavailable; auto replies are paused.")
        return nil
    end
    local ok, value = pcall(core.time)
    if not ok or type(value) ~= "number" then
        report_once("clock_read", "Could not read core.time for the reply queue.")
        return nil
    end
    return value
end

local function ignored(name)
    if type(core) ~= "table" or type(core.social) ~= "table"
        or type(core.social.is_ignored) ~= "function" then
        report_once("ignore_api", "core.social.is_ignored is unavailable; auto replies are paused.")
        return true
    end
    local ok, value = pcall(core.social.is_ignored, name)
    if not ok or type(value) ~= "boolean" then
        report_once("ignore_read", "Could not check the ignore list; auto replies are paused for this message.")
        return true
    end
    return value
end

-- Phase 3 (D11, user 2026-12-12 "Ignore and decline"): Polestar Group Finder's whispers to strangers on the same quest
-- (Polestar/Quests/GroupFinder.lua defaults: inviteMsg "Hi! I'm on {quests} too, I've sent you an invite.", askMsg "Hi! I'm on
-- {quests} too, could you invite me to your group?", announceMsg "LFG {quests}, whisper me!") get no reply.
AutoReply.GROUP_FINDER = { "^Hi! I'm on .+ too", "^LFG .+, whisper me!" }
function AutoReply.group_finder(text)
    if type(text) ~= "string" then return false end
    for _, p in ipairs(AutoReply.GROUP_FINDER) do
        if text:find(p) then return true end
    end
    return false
end

local function word_count(text)
    local count = 0
    for _ in text:gmatch("%S+") do count = count + 1 end
    return count
end

local function sender_key(name)
    return string.lower(name)
end

local function clear_queue()
    queue = {}
    queued_senders = {}
end

function AutoReply.on_whisper(args)
    if not enabled() then
        clear_queue()
        return false
    end
    if type(args) ~= "table" then return false end

    -- Client payload order (1-based): [2] sender "Name-Realm", [4] channel name
    -- (not a player on a whisper), [11] line id. The core.input stub comment names
    -- args[4] as the target; see docs/API_REQUESTS.md.
    local line_id = args[11]
    local target = args[2]
    if type(line_id) ~= "number" or type(target) ~= "string" or target == "" then
        return false
    end
    if type(core) ~= "table" or type(core.chat) ~= "table"
        or type(core.chat.is_line_censored) ~= "function"
        or type(core.chat.get_line_text) ~= "function"
        or type(core.chat.get_line_sender) ~= "function" then
        report_once("chat_api", "Required core.chat line-reading APIs are unavailable.")
        return false
    end

    local ok, censored = pcall(core.chat.is_line_censored, line_id)
    if not ok then
        report_once("censor_check", "Could not check whether an incoming whisper is censored.")
        return false
    end
    if censored ~= false then return false end -- Unknown or censored lines are never auto-revealed.

    local text_ok, text = pcall(core.chat.get_line_text, line_id)
    local sender_ok, name = pcall(core.chat.get_line_sender, line_id)
    if not text_ok or not sender_ok then
        report_once("chat_read", "Could not read an incoming whisper line or sender.")
        return false
    end
    if type(text) ~= "string" or text == "" or type(name) ~= "string" or name == "" then
        return false
    end
    if ignored(name) then return false end
    if AutoReply.group_finder(text) then return false end      -- Phase 3 (D11)

    local key = sender_key(name)
    local current_time = now()
    if not current_time then return false end
    if queued_senders[key] or (last_sent[key] and current_time - last_sent[key] < SENDER_COOLDOWN) then
        return false
    end
    if #queue >= MAX_QUEUE then return false end

    sequence = sequence + 1
    local suggestion = Router.suggest(text, sequence)
    local reply = type(suggestion) == "table" and suggestion.reply or nil
    if type(reply) ~= "string" or reply == "" or #reply > 255 then return false end

    local delay = word_count(reply) * 60 / 28
    local due = current_time + delay
    local tail = queue[#queue]
    if tail and due < tail.due_at + QUEUE_GAP then
        due = tail.due_at + QUEUE_GAP
    end
    queue[#queue + 1] = {
        sender = name,
        sender_key = key,
        target = target,
        reply = reply,
        due_at = due,
    }
    queued_senders[key] = true
    return true
end

function AutoReply.tick()
    if not enabled() then
        clear_queue()
        return false
    end
    if #queue == 0 then return false end

    local current_time = now()
    if not current_time then return false end
    local item = queue[1]
    if current_time < item.due_at then return false end

    table.remove(queue, 1)
    queued_senders[item.sender_key] = nil
    if ignored(item.sender) then return false end

    if type(core.input) ~= "table" or type(core.input.send_chat_message) ~= "function" then
        report_once("send_api", "core.input.send_chat_message is unavailable.")
        return false
    end
    local ok, reached = pcall(core.input.send_chat_message, item.reply, "WHISPER", item.target)
    if not ok then
        report_once("send_error", "The chat send call raised an error: " .. tostring(reached))
        return false
    end
    if reached == true then
        last_sent[item.sender_key] = current_time
    else
        report_once("send_refused", "The chat send call was not reached.")
    end
    return reached == true
end

function AutoReply.clear()
    clear_queue()
    last_sent = {}
    sequence = 0
end

function AutoReply.queue_size()
    return #queue
end

return AutoReply
