-- ============================================================================
-- Master Farmer - Polestar Party
-- lifecycle: the party's own state and the group events (required as "party/lifecycle")
-- ============================================================================
-- Event handlers only QUEUE (events.lua forwards the events below, one dispatch-table entry each, no second callback). The
-- update tick (party.lua) reads the result through lifecycle.tick and lifecycle.observe.
--
-- Follow-up F (2026-12-05, user: "Simplify the Party logic. The party invite and leader will be set before the Polestar Group
-- plugin is ran, and will remain the leader."): the group is formed in the game before Start, so the invite flow (accepting /
-- declining PARTY_INVITE_REQUEST, sending invites, the party_invites list, the DISCOVER state) and the FORM pause (the member
-- set had to be unchanged for ROSTER_STABLE seconds before the leader election was trusted) are gone.
--
--   lifecycle.EVENTS                 the event names events.lua forwards here
--   lifecycle.handle(event, args)    -> boolean   queues; true when the event was taken. Never calls the game. With the party
--                                       mode Off (settings.party_mode() ~= 1) nothing is taken: the product is exactly solo.
--       GROUP_ROSTER_UPDATE, GROUP_JOINED, GROUP_LEFT   the roster changed (party.lua re-reads it, and the leader, every tick)
--       PLAYER_LEAVING_WORLD          a loading screen begins: PAUSED, the roster is not read (an empty read would end the party)
--       PLAYER_ENTERING_WORLD         the loading screen is over: the roster is read again (RECOVER for that tick)
--       PLAYER_DEAD / PLAYER_ALIVE    RECOVER while dead
--       QUEST_DETAIL, QUEST_ACCEPT_CONFIRM   forwarded to party/quests.on_event (which only queues)
--   lifecycle.tick(now)              -> state     PAUSED during a loading screen
--   lifecycle.observe(members, now)  -> state     the roster as party/roster read it this tick (self first)
--   lifecycle.state()                -> "INIT"|"SOLO"|"ACTIVE"|"RECOVER"|"PAUSED"
--   lifecycle.paused()               -> boolean
--   lifecycle.take_quest_event()     -> boolean   a quest offer was queued since the last call (party.lua then ticks quests at once)
--   lifecycle.reset()
--
-- States:
--   INIT      nothing seen yet
--   SOLO      no other member
--   ACTIVE    other members: party/plan runs
--   RECOVER   the tick right after a loading screen, and while the player is dead: party/plan runs (it knows "recover")
--   PAUSED    between PLAYER_LEAVING_WORLD and PLAYER_ENTERING_WORLD
-- An empty party read is held by party/roster for EMPTY_READ_GRACE seconds, so one empty frame never leaves ACTIVE, and the last
-- member leaving gives SOLO within that grace.
-- ============================================================================

local lifecycle = {}

lifecycle.EVENTS = { "GROUP_ROSTER_UPDATE", "GROUP_JOINED", "GROUP_LEFT", "PLAYER_LEAVING_WORLD", "PLAYER_ENTERING_WORLD",
    "PLAYER_DEAD", "PLAYER_ALIVE", "QUEST_DETAIL", "QUEST_ACCEPT_CONFIRM" }

local S

local function new_state()
    return { state = "INIT", paused = false, reread = false, dead = false, quest_event = false }
end
S = new_state()

local function mode_on()
    local s = package.loaded["settings"]
    if type(s) ~= "table" then
        local ok, mod = pcall(require, "settings")
        s = ok and mod or nil
    end
    return type(s) == "table" and type(s.party_mode) == "function" and s.party_mode() == 1
end

-- ---- events (queue only) ----------------------------------------------------------------------------------------------------
local HANDLED = {}
for _, n in ipairs(lifecycle.EVENTS) do HANDLED[n] = true end

function lifecycle.handle(event, args)
    if not HANDLED[event] or not mode_on() then return false end
    args = type(args) == "table" and args or {}
    if event == "QUEST_DETAIL" or event == "QUEST_ACCEPT_CONFIRM" then
        local quests = require("party/quests")
        local queued = quests.on_event(event, args)
        if queued then S.quest_event = true end
        return queued == true
    elseif event == "PLAYER_LEAVING_WORLD" then
        S.paused = true
    elseif event == "PLAYER_ENTERING_WORLD" then
        S.paused = false
        S.reread = true
    elseif event == "PLAYER_DEAD" then
        S.dead = true
    elseif event == "PLAYER_ALIVE" then
        S.dead = false
    end
    return true                        -- GROUP_*: party.lua reads the roster every tick anyway
end

-- ---- tick / observe ---------------------------------------------------------------------------------------------------------
function lifecycle.tick(now)
    if S.paused then S.state = "PAUSED" end
    return S.state
end

function lifecycle.observe(members, now)
    if S.paused then
        S.state = "PAUSED"
        return S.state
    end
    local others = 0
    for _, m in ipairs(type(members) == "table" and members or {}) do
        if type(m) == "table" and m.key and not m.is_self then others = others + 1 end
    end
    local reread = S.reread
    S.reread = false
    if others == 0 then
        S.state = "SOLO"
    elseif reread or S.dead then
        S.state = "RECOVER"
    else
        S.state = "ACTIVE"
    end
    return S.state
end

function lifecycle.state()
    return S.state
end

function lifecycle.paused()
    return S.paused == true
end

function lifecycle.take_quest_event()
    local q = S.quest_event
    S.quest_event = false
    return q == true
end

function lifecycle.reset()
    S = new_state()
end

return lifecycle
