-- ============================================================================
-- Auto BG - chat.lua
-- Messages sent in a battleground raid (2.47.0)
-- ============================================================================
-- Only the once-per-match RAID rogue-count announcement is sent.
-- 2. THE ROGUE COUNT. ONE announcement per match, ANNOUNCE_AT s after the gates
--    open (no Preparation aura - the same "battle running" mark wsg_tracks uses).
--    It reports the enemy ROGUES SEEN, not a true roster: a plugin only knows the
--    enemies that came inside the scan, so every enemy player met is remembered by
--    guid for the match and the rogues among them are counted. The message says
--    "seen" for that reason - it is a floor, never a guess at the full raid.
-- ============================================================================

local ilog = require("ialog")

local C = {}

C.ON = true                   -- kill switch
C.ANNOUNCE_AT = 300.0         -- s after the gates open: the one rogue count (5 min)
local ROGUE = 4               -- WoW class id (role.lua: [4] = melee, Warrior / Rogue)

local st = { key = nil, seen = {}, rogues = 0, enemies = 0, start_t = nil, announced = false }
C._st = st

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

--- One guarded method call on a unit; nil when it is not there or it threw.
function C._ask(unit, name)
    if unit == nil then return nil end
    local ok, v = pcall(function() return unit[name](unit) end)
    if ok then return v end
    return nil
end

--- Send one line. True when the call was reached (see the header: not delivery).
local function send(message, chat_type)
    if not C.ON then return false end
    local f = core.input and core.input.send_chat_message
    if type(f) ~= "function" then return false end         -- an older client: stay silent
    local ok, sent = pcall(f, message, chat_type)
    return ok and sent == true
end
C._send = send

--- A new match wipes everything remembered (guids, the count, the announcement).
--- `key` is the caller's match key; nil clears.
function C.match(key)
    if st.key == key then return end
    st.key, st.seen, st.rogues, st.enemies = key, {}, 0, 0
    st.start_t, st.announced = nil, false
end

--- Every enemy player seen is remembered once, by guid, with its class.
function C.see(enemies)
    if type(enemies) ~= "table" then return end
    for _, e in ipairs(enemies) do
        local g = e and e.guid ~= nil and tostring(e.guid) or nil
        if g and st.seen[g] == nil then
            local cid = tonumber(e.class_id) or -1
            st.seen[g] = cid
            st.enemies = st.enemies + 1
            if cid == ROGUE then st.rogues = st.rogues + 1 end
        end
    end
end

--- Every tick in the battleground. `gates_open` false while Preparation is up:
--- the 5 minutes are counted from the moment it clears, not from the loading screen.
--- True on the tick the announcement went out.
function C.tick(t, gates_open, enemies)
    if not C.ON or st.key == nil then return false end
    t = t or now()
    C.see(enemies)
    if not gates_open then return false end
    st.start_t = st.start_t or t
    if st.announced or t - st.start_t < C.ANNOUNCE_AT then return false end
    st.announced = true                                    -- once per match, sent or not
    -- 3.27.0: in the display language (locale.lua chat.rogues); same timing, channel and counts
    local msg = require("locale").t("chat.rogues", st.rogues, st.enemies)
    if not send(msg, "RAID") then
        ilog.write("chat_announce_fail", 60, "the rogue count could not be sent")
        return false
    end
    ilog.info("announced to the raid after %.0f min: %d rogue(s) of %d enemies seen",
        C.ANNOUNCE_AT / 60, st.rogues, st.enemies)
    return true
end

--- { rogues, enemies, announced } - the GUI / tests read this.
function C.status()
    return { rogues = st.rogues, enemies = st.enemies, announced = st.announced }
end

return C
