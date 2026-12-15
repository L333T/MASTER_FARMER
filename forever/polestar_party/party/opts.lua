-- ============================================================================
-- Master Farmer - Polestar Party
-- opts: the Party tab's one logic switch, the role choice and the leader name (required as "party/opts")
-- ============================================================================
-- Phase 3 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md (user 2026-12-12, D7: "Implement a Extra source that is coded into
-- the Polestar Party Questing. Edit the Polestar Party Questing 'Party' tab adding all required UI elements that can dictate the
-- Leader or Follower enable/disable required party logic that a companion addon would provide").
--
-- 0.2.77 (user 2026-12-13: "simplify the checkbox options for leader and follower use a single checkbox to enable all of the
-- logic"): ONE checkbox, M.LOGIC_ID "Enable Party Logic (Leader and Follower)", replaces the twelve Phase 3 switches AND the
-- Party mode button. gui.sync_party_logic (update tick) keeps it equal to this character's settings.party_mode(): each settings
-- load copies the saved mode into the box, a click on the box writes the mode back. Which half runs - leader or follower - is
-- chosen by the Role (Auto = the game group's leader) as before; every key below answers the one box.
--   opts.on(key)          -> boolean   the box for a known key (true while the GUI is not loaded: tests, early ticks); an
--                                      unknown key is true
--   opts.role()           -> "auto" | "leader" | "follower"
--   opts.leader_name()    -> string    "" when none; kept in this character's settings file (a text_input keeps no free text)
--   opts.set_leader_name(text) -> true | false, why
-- ============================================================================

local M = {}

M.ROLE_ID = "mfpp_party_role"
M.ROLES = { "Auto", "Leader", "Follower" }
M.ROLE_KEYS = { "auto", "leader", "follower" }
M.LEADER_INPUT_ID = "mfpp_party_leader_input"
M.NAME_MAX = 48

M.LOGIC_ID = "mfpp_party_logic"
M.LOGIC_LABEL = "Enable Party Logic (Leader and Follower)"
M.LOGIC_TIP = "On: the party quests together. The leader guides, waits for followers, shares the step's quests and sends "
    .. "commands; followers follow, assist the leader's target, accept shared quests and obey commands. Every client whispers "
    .. "its status to the other party members (names read from the party) and reads Polestar's and MFParty's party data. "
    .. "Invites from outside the party are declined. Off: questing alone, exactly as Polestar Questing. Saved per character."
-- the keys the party modules ask (each was a box of its own before 0.2.77); all follow M.LOGIC_ID
M.KEYS = { chat_status = true, chat_cmds = true, read_pswire = true, read_pschat = true, lead_wait = true, lead_hold = true,
    lead_share = true, fol_follow = true, fol_assist = true, fol_accept = true, decline = true, mfparty = true,
    step_lead = true }       -- 0.2.89: the member behind in the Polestar guide leads (party/stepsync)

local name = ""

local function gui_mod()
    local g = package.loaded["gui"]
    return type(g) == "table" and g or nil
end

function M.on(key)
    if not M.KEYS[key] then return true end
    local g = gui_mod()
    if not g or type(g.get_menu) ~= "function" then return true end
    local okm, menu = pcall(g.get_menu)
    if not okm or type(menu) ~= "table" or type(menu.get) ~= "function" then return true end
    local ok, v = pcall(menu.get, menu, M.LOGIC_ID)
    if ok and type(v) == "boolean" then return v end
    return true
end

function M.role()
    local g = gui_mod()
    local i = 1
    if g and type(g.combo) == "function" then
        local ok, v = pcall(g.combo, M.ROLE_ID, 1)
        if ok and type(v) == "number" then i = v end
    end
    return M.ROLE_KEYS[i] or "auto"
end

function M.leader_name()
    return name
end

--- A character name, "Name" or "Name-Realm": no digits or control characters, at most NAME_MAX bytes; "" clears it.
function M.set_leader_name(text)
    text = (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
    if #text > M.NAME_MAX or text:find("[%c%d|]") then
        return false, "not a character name"
    end
    if text == name then return true end
    name = text
    local okS, s = pcall(require, "settings")
    if okS and type(s) == "table" and type(s.mark_dirty) == "function" then s.mark_dirty() end
    return true
end

function M._set_name_raw(v) name = tostring(v or "") end

do  -- this character's leader name, in its settings file (settings.lua providers: key=value lines)
    local okS, s = pcall(require, "settings")
    if okS and type(s) == "table" and type(s.register) == "function" then
        s.register("party_leader_name", function() return name end, function(v) name = tostring(v or "") end)
    end
end

function M.reset() name = "" end

return M
