-- ============================================================================
-- Master Farmer - Polestar Party
-- Per-character settings, saved to scripts_data/
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Party
-- ============================================================================
-- WHAT THIS IS FOR, AND WHAT IT IS NOT FOR
--   core.menu elements already persist. Every checkbox, slider and combobox in
--   this plugin is created as core.menu.checkbox(default, id) and the loader
--   stores it against that id, so those come back on their own and are NOT
--   written here - duplicating them would mean two copies that disagree.
--
--   What does not survive is the state held in plain Lua tables, because it is
--   discovered at runtime and has no element behind it:
--
--     the chosen grind route   a route list that only exists after the
--                              catalog loads
--     the buff toggles         a spell list that only exists after the
--                              spellbook scan
--
--   Those are what this file keeps.
--
-- KEYED ON THE CHARACTER, NOT THE ACCOUNT
--   One file per GUID, and the GUID is also written inside it. The filename
--   alone would be enough in the normal case, but a file that gets copied or
--   renamed would then be applied to the wrong character, and a bot that
--   silently loads another character's route is worse than one that loads
--   nothing. The inside copy is checked before anything is applied.
--
-- THE FORMAT IS LINES, NOT LUA
--   `key=value`, one per line, with newlines and backslashes escaped in the
--   value. Reading a settings file must never be able to execute anything:
--   this file is on disk where other programs can edit it, and load()ing it
--   would turn "restore my settings" into "run whatever is in that file".
--   A line the parser does not understand is skipped, not fatal.
--
-- WRITING IS DEBOUNCED
--   Settings change on a click; a write is a disk hit. Changes mark the state
--   dirty and the tick flushes at most once every SAVE_GAP seconds, plus once
--   more when the bot stops.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

local settings = {}

local FOLDER = "mfpp"
local SAVE_GAP = 4.0
local FORMAT = 1

local loaded_for = nil       -- guid whose file has been applied
local load_seq = 0           -- counts the loads (one per character, one per reset + load); see settings.load_id
local dirty = false
local last_save = -1e9
local folder_ready = false
local warned = false         -- one warning per failing stretch

-- key -> { get = fun():string|nil, set = fun(value:string) }
local providers = {}
local order = {}

local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- ESCAPING
-- ----------------------------------------------------------------------------
-- A value may contain anything a spell name may contain. Newlines would break
-- the line format and backslashes would break the unescaping, so both are
-- encoded; nothing else needs to be.
local function escape(v)
    v = tostring(v or "")
    v = v:gsub("\\", "\\\\")
    v = v:gsub("\n", "\\n")
    v = v:gsub("\r", "")
    return v
end

local function unescape(v)
    local out = {}
    local i = 1
    local n = #v
    while i <= n do
        local c = v:sub(i, i)
        if c == "\\" and i < n then
            local nxt = v:sub(i + 1, i + 1)
            if nxt == "n" then
                out[#out + 1] = "\n"
                i = i + 2
            elseif nxt == "\\" then
                out[#out + 1] = "\\"
                i = i + 2
            else
                out[#out + 1] = nxt
                i = i + 2
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    return table.concat(out)
end

-- ----------------------------------------------------------------------------
-- IDENTITY
-- ----------------------------------------------------------------------------
--- The character's GUID, or nil while the player object is not ready.
local function guid_of(player)
    if not player then
        return nil
    end
    local g = safe(function() return player:get_guid() end)
    if type(g) == "string" and g ~= "" then
        return g
    end
    return nil
end

--- A GUID is "Player-970-0002FD41". Anything outside that shape is not put
--- into a path: a filename is the one place a surprising string becomes a
--- request to write somewhere unintended.
local function file_for(guid)
    local safe_name = tostring(guid):gsub("[^%w%-_]", "_")
    return FOLDER .. "/" .. safe_name .. ".txt"
end

-- ----------------------------------------------------------------------------
-- REGISTRATION
-- ----------------------------------------------------------------------------
--- Register one persisted value.
---
--- `get` returns a string to store, or nil to store nothing for this key.
--- `set` receives the stored string on load. Both are wrapped, so a provider
--- that throws costs its own key and not the whole file.
function settings.register(key, get, set)
    if type(key) ~= "string" or key == "" then
        return
    end
    if type(get) ~= "function" or type(set) ~= "function" then
        return
    end
    if not providers[key] then
        order[#order + 1] = key
    end
    providers[key] = { get = get, set = set }
end

--- Something changed; write it out on the next flush.
function settings.mark_dirty()
    dirty = true
end

-- ----------------------------------------------------------------------------
-- SERIALISE
-- ----------------------------------------------------------------------------
local function serialise(guid)
    local lines = {
        "# Master Farmer - Polestar Party settings. Rewritten automatically.",
        "format=" .. tostring(FORMAT),
        "guid=" .. escape(guid),
    }
    for i = 1, #order do
        local key = order[i]
        local p = providers[key]
        if p then
            local value = safe(p.get)
            if type(value) == "string" and value ~= "" then
                lines[#lines + 1] = key .. "=" .. escape(value)
            end
        end
    end
    return table.concat(lines, "\n") .. "\n"
end

local function parse(text)
    local out = {}
    if type(text) ~= "string" then
        return out
    end
    for line in text:gmatch("[^\n]+") do
        if line:sub(1, 1) ~= "#" then
            local k, v = line:match("^([%w_]+)=(.*)$")
            if k then
                out[k] = unescape(v)
            end
        end
    end
    return out
end

-- ----------------------------------------------------------------------------
-- LOAD / SAVE
-- ----------------------------------------------------------------------------
local function ensure_folder()
    if folder_ready then
        return
    end
    folder_ready = true
    pcall(function() core.create_data_folder(FOLDER) end)
end

--- Read this character's file and apply it. Returns true when something was
--- applied, false when there was nothing to apply.
function settings.load(player)
    local guid = guid_of(player)
    if not guid then
        return false
    end
    if loaded_for == guid then
        return false
    end
    loaded_for = guid          -- one attempt per character, success or not
    load_seq = load_seq + 1
    settings.dns_clear()       -- this character's Do Not Sell list only (an empty list is not written)
    do   -- 2026-12-10: this character's Defensive Spell Cast % values only (castpct.lua)
        local okc, cp = pcall(require, "castpct")
        if okc and type(cp) == "table" and type(cp.clear) == "function" then cp.clear() end
    end

    ensure_folder()
    local path = file_for(guid)

    local size = safe(function() return core.get_data_file_size(path) end)
    if type(size) ~= "number" or size <= 0 then
        require("actlog").console("[Master Farmer - Polestar Party] No saved settings for this character yet.")
        return false
    end

    local text = safe(function() return core.read_data_file(path) end)
    if type(text) ~= "string" or text == "" then
        return false
    end

    local data = parse(text)

    -- The GUID inside the file has to match. A copied or renamed file would
    -- otherwise apply another character's route and buffs to this one.
    if data.guid ~= guid then
        require("actlog").console_warn(string.format(
            "[Master Farmer - Polestar Party] %s belongs to %s, not this character. Ignoring it.",
            path, tostring(data.guid)))
        return false
    end

    local applied = 0
    for i = 1, #order do
        local key = order[i]
        local value = data[key]
        if value ~= nil and providers[key] then
            local ok = pcall(providers[key].set, value)
            if ok then
                applied = applied + 1
            else
                require("actlog").console_warn("[Master Farmer - Polestar Party] settings: could not apply " .. key)
            end
        end
    end

    require("actlog").console(string.format("[Master Farmer - Polestar Party] Restored %d setting group(s) for this character.", applied))
    dirty = false
    return applied > 0
end

--- Write one character's file now (by GUID). 0.1.32 (audit API-01): create_data_file returns a boolean (core.lua.txt:732,
--- "True when the file was created or emptied") - a false answer is a failed save, and the file must be EXACTLY the body's
--- size afterwards (a larger file means the old contents were not emptied).
local function save_guid(guid)
    ensure_folder()
    local path = file_for(guid)
    local body = serialise(guid)

    -- create_data_file creates the file, or empties it when it exists;
    -- write_data_file appends and never creates (audit F4) - so this pair
    -- replaces the file's contents every time.
    local created_ok, created = pcall(core.create_data_file, path)
    local ok = created_ok and created == true
    if ok then
        ok = pcall(core.write_data_file, path, body)
    end
    -- 1.2.197: write_data_file answers nothing, so the file's size is the proof
    if ok then
        local size = safe(function() return core.get_data_file_size(path) end)
        if type(size) == "number" and size ~= #body then ok = false end
    end
    last_save = izi.now()               -- a failure retries after SAVE_GAP, not every tick
    if ok then
        dirty = false
        warned = false
        return true
    end
    if not warned then
        warned = true
        require("actlog").console_warn("[Master Farmer - Polestar Party] could not write " .. path)
    end
    return false
end

--- Write this character's file now.
function settings.save(player)
    local guid = guid_of(player)
    if not guid then
        return false
    end
    -- 0.1.32 (audit ST-01): the values in memory belong to loaded_for; never write them under another character's GUID.
    if loaded_for ~= nil and loaded_for ~= guid then
        return false
    end
    return save_guid(guid)
end

--- Flush unsaved changes for the character whose file is loaded (stop, unload, character swap).
function settings.flush()
    if dirty and loaded_for ~= nil then
        return save_guid(loaded_for)
    end
    return true
end

--- Load once, then flush when something changed. Cheap enough for every tick.
function settings.tick(player)
    if not player then
        return
    end
    -- 0.1.32 (audit ST-01): a character swap without a reload. Flush the old character's changes under ITS GUID, then
    -- read the new character's file, so the new character never runs with (or saves) the old one's route, buffs, list
    -- and follow distance.
    local guid = guid_of(player)
    if guid and loaded_for ~= nil and loaded_for ~= guid then
        settings.flush()
        settings.reset()
    end
    if loaded_for == nil then
        settings.load(player)
        return
    end
    if not dirty then
        return
    end
    local now = izi.now()
    if (now - last_save) < SAVE_GAP then
        return
    end
    settings.save(player)
end

-- ----------------------------------------------------------------------------
-- POLESTAR PARTY (party.lua, party/gui_party.lua)
-- ----------------------------------------------------------------------------
--   party_mode     0 Off (default: the product is exactly Polestar Questing's solo
--                  run), 1 On (party questing).
--   0.2.49: party_leash_max (the leash slider, 10..20 yd) is removed - every
--                  follow / wait distance is fixed in party/constants. An old
--                  party_leash_max= (or party_leash=) line in a file is skipped like
--                  any unknown key.
-- Follow-up F: the invite list (party_invites) is gone - the group and its leader
-- are formed in the game before Start. An old "party_invites=" line in a file is
-- skipped like any unknown key.
-- The getters read a Lua table only: no core call (party mode Off is exactly solo).
local party = { mode = 0 }

--- 0 Off or 1 On.
function settings.party_mode()
    return party.mode
end

--- Set the party mode; true when `v` is 0 or 1, false (nothing changed) otherwise.
function settings.set_party_mode(v)
    v = tonumber(v)
    if v ~= 0 and v ~= 1 then return false end
    if v ~= party.mode then
        party.mode = v
        dirty = true
    end
    return true
end

settings.register("party_mode", function() return tostring(party.mode) end,
    function(v) local n = tonumber(v) if n == 0 or n == 1 then party.mode = n end end)

-- ----------------------------------------------------------------------------
-- DO NOT SELL LIST (Vendor tab, dns.lua; vendor.is_protected reads it)
-- ----------------------------------------------------------------------------
--   dns_list   item ids, a comma list in the order they were added. Whole numbers
--              1..2147483647, no duplicates, at most DNS_MAX. Kept in this file:
--              a core.menu text_input saves a whole number only, never a list.
-- A file edited by hand is cleaned on load (bad pieces dropped, duplicates
-- dropped, the first DNS_MAX kept). Every character starts from an empty list
-- when its file is read, so a swap never carries the last character's list.
settings.DNS_MAX = 300
local DNS_ID_MAX = 2147483647
local dns = { ids = {}, set = {}, rev = 0 }

--- A valid item id from a number or a string of digits, or nil.
local function dns_id(v)
    if type(v) == "string" then
        if not v:match("^%s*%d+%s*$") then return nil end
        v = tonumber(v)
    end
    if type(v) ~= "number" or v ~= v or v < 1 or v > DNS_ID_MAX or math.floor(v) ~= v then return nil end
    return v
end

local function dns_fill(text)
    dns.ids, dns.set = {}, {}
    for piece in tostring(text or ""):gmatch("[^,]+") do
        local id = dns_id(piece)
        if id and not dns.set[id] and #dns.ids < settings.DNS_MAX then
            dns.ids[#dns.ids + 1] = id
            dns.set[id] = true
        end
    end
    dns.rev = dns.rev + 1
end

--- The list: a new array of ids, in the order they were added.
function settings.dns_list()
    local out = {}
    for i = 1, #dns.ids do out[i] = dns.ids[i] end
    return out
end

--- Is item_id on the list? (one table read: cheap for every sell test)
function settings.dns_has(item_id)
    return dns.set[item_id] == true
end

--- Changes every time the list changes (the Vendor tab rebuilds its rows on a change only).
function settings.dns_rev()
    return dns.rev
end

--- Add an id. true, or false and the reason.
function settings.dns_add(v)
    local id = dns_id(v)
    if not id then return false, "not an item id (a whole number from 1 to " .. DNS_ID_MAX .. ")" end
    if dns.set[id] then return false, "already on the list" end
    if #dns.ids >= settings.DNS_MAX then return false, "the list is full (" .. settings.DNS_MAX .. " items)" end
    dns.ids[#dns.ids + 1] = id
    dns.set[id] = true
    dns.rev = dns.rev + 1
    dirty = true
    return true
end

--- Remove an id. true when it was on the list.
function settings.dns_remove(v)
    local id = dns_id(v)
    if not id or not dns.set[id] then return false end
    dns.set[id] = nil
    for i = #dns.ids, 1, -1 do
        if dns.ids[i] == id then table.remove(dns.ids, i) end
    end
    dns.rev = dns.rev + 1
    dirty = true
    return true
end

--- True once this character's file was read (or found missing): the Vendor tab adds nothing before it, since the load
--- replaces the list.
function settings.dns_ready()
    return loaded_for ~= nil
end

--- Empty the list without marking the file dirty (settings.load, before a character's file is applied).
function settings.dns_clear()
    dns_fill("")
end

settings.register("dns_list", function() return table.concat(dns.ids, ",") end, dns_fill)

--- True once this character's file was read (or found missing). The Party tab waits for it: a control used before the load
--- would be overwritten by the file.
function settings.is_loaded()
    return loaded_for ~= nil
end

--- Which load the current values come from: it changes every time a character's file is read (a swap, or a reset and reload).
--- A control that copied a value into a native box compares it with this, so it refills whichever tab was drawn at the swap.
function settings.load_id()
    return load_seq
end

--- Forget which character was loaded, so a character swap re-reads.
function settings.reset()
    loaded_for = nil
    dirty = false
    warned = false
end

--- The file this character would use, for a status line.
function settings.path_for(player)
    local guid = guid_of(player)
    if not guid then
        return nil
    end
    return file_for(guid)
end

return settings
