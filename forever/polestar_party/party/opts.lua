-- ============================================================================
-- Master Farmer - Polestar Party
-- opts: the Party tab's switches, the role choice and the leader name (required as "party/opts")
-- ============================================================================
-- Phase 3 of docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md (user 2026-12-12, D7: "Implement a Extra source that is coded into
-- the Polestar Party Questing. Edit the Polestar Party Questing 'Party' tab adding all required UI elements that can dictate the
-- Leader or Follower enable/disable required party logic that a companion addon would provide").
--
-- gui.lua creates the elements (core.menu.checkbox / combobox, ids M.BOXES[i].id and M.ROLE_ID: saved by the loader). This file
-- only READS them, through gui.is_on / gui.combo, so every party module asks one place:
--   opts.on(key)          -> boolean   a Party tab switch (default on while the GUI is not loaded: tests, early ticks)
--   opts.role()           -> "auto" | "leader" | "follower"
--   opts.leader_name()    -> string    "" when none; kept in this character's settings file (a text_input keeps no free text)
--   opts.set_leader_name(text) -> true | false, why
-- A box off means that logic does not run on this client.
-- ============================================================================

local M = {}

M.ROLE_ID = "mfpp_party_role"
M.ROLES = { "Auto", "Leader", "Follower" }
M.ROLE_KEYS = { "auto", "leader", "follower" }
M.LEADER_INPUT_ID = "mfpp_party_leader_input"
M.NAME_MAX = 48

-- key, element id, label, tooltip; all on by default
M.BOXES = {
    { key = "chat_status", id = "mfpp_pc_status", label = "Post status in party chat",
      tip = "Each client posts compact [MF] lines in party chat: its level / health / mana while a member is out of range, quest progress, its Polestar step and the leader's commands. Replaces the MFParty addon." },
    { key = "chat_cmds", id = "mfpp_pc_cmds", label = "Accept party commands",
      tip = "A follower acts on the leader's [MF] C lines: come, wait, go, rest, sync, stop. The leader's buttons below (or a typed line) send them." },
    { key = "read_pswire", id = "mfpp_pc_pswire", label = "Read Polestar's party messages",
      tip = "Read the hidden 'Polestar' addon messages members running Polestar send (quest progress, live step, level, hand-ins)." },
    { key = "read_pschat", id = "mfpp_pc_pschat", label = "Read Polestar's party-chat lines",
      tip = "Read Polestar's '{rt1} Polestar:' party chat lines (objective counts, ready to turn in, a looted quest starter)." },
    { key = "lead_wait", id = "mfpp_pl_wait", label = "Leader: wait for followers",
      tip = "The leader waits for a follower who is far, dead, resting, looting or handing in. Off: the leader goes on (it still helps a follower in combat)." },
    { key = "lead_hold", id = "mfpp_pl_hold", label = "Leader: follow Polestar's group hold",
      tip = "While Polestar holds the step 'For <member>:', the leader helps that member and never skips the step." },
    { key = "lead_share", id = "mfpp_pl_share", label = "Leader: share step quests",
      tip = "The leader shares the Polestar step's quests with members who lack them." },
    { key = "fol_follow", id = "mfpp_pf_follow", label = "Follower: follow the leader",
      tip = "The follower follows and catches up with the leader. Off: this client quests on its own Polestar guide." },
    { key = "fol_assist", id = "mfpp_pf_assist", label = "Follower: assist the leader's target",
      tip = "The follower attacks the leader's target first." },
    { key = "fol_accept", id = "mfpp_pf_accept", label = "Follower: accept shared quests",
      tip = "The follower accepts quests and escort confirmations its party offers." },
    { key = "decline", id = "mfpp_p_decline", label = "Decline invites from outside the party",
      tip = "While the bot runs, a group invite from a player who is not in your party is declined (Polestar Group Finder strangers included). Form the group before Start." },
    { key = "mfparty", id = "mfpp_p_mfparty", label = "Use MFParty addon data when present",
      tip = "Read the MFParty companion addon's hidden messages too. Not needed any more: the party chat lines carry the same data." },
}
M.BY_KEY = {}
for _, b in ipairs(M.BOXES) do M.BY_KEY[b.key] = b end

local name = ""

local function gui_mod()
    local g = package.loaded["gui"]
    return type(g) == "table" and g or nil
end

function M.on(key)
    local b = M.BY_KEY[key]
    if not b then return true end
    local g = gui_mod()
    if not g or type(g.get_menu) ~= "function" then return true end
    local okm, menu = pcall(g.get_menu)
    if not okm or type(menu) ~= "table" or type(menu.get) ~= "function" then return true end
    local ok, v = pcall(menu.get, menu, b.id)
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
