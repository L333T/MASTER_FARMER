-- Auto Dungeon's independent delayed whisper responder.
-- Uses the supplied local chat dictionary and one existing game/update loop.

local Router = require("wow_chat_router")
local AutoReply = {}

local MAX_PENDING = 5
local SENDER_COOLDOWN = 20
local MIN_QUEUE_GAP = 1

function AutoReply.new(enabled_reader)
    local self = {}
    local pending = {}
    local pending_by_sender = {}
    local last_sent = {}
    local choice_seed = 0
    local reported = {}

    local function report_once(key, message)
        if reported[key] then return end
        reported[key] = true
        if type(core.log_error) == "function" then
            pcall(core.log_error, "[Auto Dungeon Auto Reply] " .. tostring(message))
        elseif type(core.log) == "function" then
            pcall(core.log, "[Auto Dungeon Auto Reply] " .. tostring(message))
        end
    end

    local function is_enabled()
        local ok, value = pcall(enabled_reader)
        if not ok then
            report_once("enabled", "Could not read the Auto Reply checkbox.")
            return false
        end
        return value == true
    end

    local function clear_pending()
        pending = {}
        pending_by_sender = {}
    end

    local function current_time()
        if type(core.time) ~= "function" then
            report_once("clock_missing", "core.time is unavailable; Auto Reply is paused.")
            return nil
        end
        local ok, value = pcall(core.time)
        if not ok or type(value) ~= "number" then
            report_once("clock_read", "Could not read core.time for Auto Reply.")
            return nil
        end
        return value
    end

    local function is_ignored(name)
        if type(core.social) ~= "table" or type(core.social.is_ignored) ~= "function" then
            report_once("ignore_missing", "core.social.is_ignored is unavailable; Auto Reply is paused.")
            return true
        end
        local ok, value = pcall(core.social.is_ignored, name)
        if not ok or type(value) ~= "boolean" then
            report_once("ignore_read", "Could not check the ignore list; this whisper was skipped.")
            return true
        end
        return value
    end

    local function word_count(text)
        local count = 0
        for _ in text:gmatch("%S+") do count = count + 1 end
        return count
    end

    function self.on_whisper(args)
        if not is_enabled() then clear_pending(); return false end
        if type(args) ~= "table" then return false end

        -- [2] sender "Name-Realm"; [4] is the channel name (docs/API_REQUESTS.md).
        local line_id, target = args[11], args[2]
        if type(line_id) ~= "number" or type(target) ~= "string" or target == "" then return false end
        if type(core.chat) ~= "table" or type(core.chat.is_line_censored) ~= "function"
            or type(core.chat.get_line_text) ~= "function" or type(core.chat.get_line_sender) ~= "function" then
            report_once("chat_missing", "Required core.chat line-reading APIs are unavailable.")
            return false
        end

        local censored_ok, censored = pcall(core.chat.is_line_censored, line_id)
        if not censored_ok then
            report_once("censor_check", "Could not check whether the whisper is censored.")
            return false
        end
        if censored ~= false then return false end

        local text_ok, message = pcall(core.chat.get_line_text, line_id)
        local sender_ok, sender = pcall(core.chat.get_line_sender, line_id)
        if not text_ok or not sender_ok then
            report_once("chat_read", "Could not read the whisper text or sender.")
            return false
        end
        if type(message) ~= "string" or message == "" or type(sender) ~= "string" or sender == "" then return false end
        if is_ignored(sender) then return false end

        local key = string.lower(sender)
        local now = current_time()
        if not now then return false end
        if pending_by_sender[key] or (last_sent[key] and now - last_sent[key] < SENDER_COOLDOWN) then return false end
        if #pending >= MAX_PENDING then return false end

        choice_seed = choice_seed + 1
        local result = Router.suggest(message, choice_seed)
        local reply = type(result) == "table" and result.reply or nil
        if type(reply) ~= "string" or reply == "" or #reply > 255 then return false end

        local due = now + word_count(reply) * 60 / 28
        local tail = pending[#pending]
        if tail and due < tail.due + MIN_QUEUE_GAP then due = tail.due + MIN_QUEUE_GAP end
        pending[#pending + 1] = { key = key, sender = sender, target = target, reply = reply, due = due }
        pending_by_sender[key] = true
        return true
    end

    function self.tick()
        if not is_enabled() then clear_pending(); return false end
        if #pending == 0 then return false end

        local now = current_time()
        if not now then return false end
        local item = pending[1]
        if now < item.due then return false end

        table.remove(pending, 1)
        pending_by_sender[item.key] = nil
        if is_ignored(item.sender) then return false end
        if type(core.input) ~= "table" or type(core.input.send_chat_message) ~= "function" then
            report_once("send_missing", "core.input.send_chat_message is unavailable.")
            return false
        end
        local ok, reached = pcall(core.input.send_chat_message, item.reply, "WHISPER", item.target)
        if not ok then
            report_once("send_error", "The whisper send call raised an error: " .. tostring(reached))
            return false
        end
        if reached == true then
            last_sent[item.key] = now
        elseif reached == false then
            report_once("send_refused", "The whisper send call was not reached.")
        end
        return reached == true
    end

    function self.clear()
        clear_pending()
        last_sent = {}
        choice_seed = 0
    end

    function self.queue_size()
        return #pending
    end

    return self
end

return AutoReply
