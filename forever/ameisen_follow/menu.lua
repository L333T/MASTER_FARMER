-- ============================================================================
-- Auto BG - menu.lua
-- Widgets (created once at load, stable ids) and click flags.
-- ============================================================================
-- The render_menu callback ONLY draws widgets and raises flags on a click: it
-- never calls the player, the object manager or the nav client (game calls in
-- takes the actions and runs them; the status lines are strings cached on the
-- previous update (menu.set_status). window.lua embeds the same widgets.
-- ============================================================================

---@type color
local color = require("common/color")

local spells = require("spells")
local L = require("locale")       -- 3.27.0: display language

local menu = {}

-- 2.0.2: the battleground to queue, by the game's battleground id
-- (BattlemasterList: 1 Alterac Valley, 2 Warsong Gulch, 3 Arathi Basin,
-- 7 Eye of the Storm) - join_battlefield takes this id, not a list position.
menu.BATTLEGROUNDS = { "Warsong Gulch", "Arathi Basin", "Alterac Valley", "Eye of the Storm" }
menu.BATTLEGROUND_IDS = { 2, 3, 1, 7 }
-- 3.27.0: the boxes SHOW these keys in the display language; BATTLEGROUNDS stays the English
-- name the product logs and decides with (the saved value is the index, unchanged).
menu.BATTLEGROUND_KEYS = { "bg.wsg", "bg.ab", "bg.av", "bg.eots" }

local w = {
    tree       = core.menu.tree_node(),
    bg_tree    = core.menu.tree_node(),
    spell_tree = core.menu.tree_node(),
    show_win   = core.menu.checkbox(true, "auto_bg_show_window"),
    mount_over = core.menu.slider_int(30, 150, 60, "auto_bg_mount_yd"),
    battleground = core.menu.combobox(1, "auto_bg_battleground"),
    auto_start = core.menu.checkbox(false, "auto_bg_auto_start"),
    accept_wait = core.menu.slider_int(0, 60, 0, "auto_bg_accept_wait"),  -- 2.64.0: s before Enter Battle
    trinkets  = core.menu.checkbox(true, "auto_bg_trinkets"),
    -- 2.3.1: on by default (user), a new id so the 2.2.x "off" is not kept
    leave_now  = core.menu.checkbox(false, "auto_bg_leave_bg"),
    anti_afk   = core.menu.checkbox(true, "auto_bg_anti_afk"),
    -- 2.15.0: no "Old walker driver" box - Auto BG always walks on the input driver
    avoid      = core.menu.checkbox(false, "auto_bg_avoid"),         -- 2.4.0: object avoidance; 2.16.0: off by default
    astar      = core.menu.checkbox(true, "auto_bg_approach_astar"), -- 2.40.0: local A* approach for an off-mesh enemy
    set_bm     = core.menu.button("auto_bg_set_bm"),
    start      = core.menu.button("auto_bg_start"),
    stop       = core.menu.button("auto_bg_stop"),
    pause      = core.menu.button("auto_bg_pause"),
    rescan     = core.menu.button("auto_bg_rescan"),
    st_state   = core.menu.header(),
    st_bm      = core.menu.header(),
    st_spec    = core.menu.header(),
    st_nav     = core.menu.header(),
    st_score   = core.menu.header(),
    -- 3.11.0 Navigation tab (bmtravel.lua): the quickest battlemaster by AXIOM
    nav_bg     = core.menu.combobox(1, "auto_bg_nav_bg"),
    nav_faction = core.menu.combobox(1, "auto_bg_nav_faction"),
    nav_set_bm = core.menu.checkbox(true, "auto_bg_nav_set_bm"),
    -- 3.27.0 (docs/FOREVER_AUTO_BG_KOREAN_PLAN.md): display language, 1 English, 2 Korean (locale.lua L.IDS)
    language   = core.menu.combobox(1, "auto_bg_language"),
}

local COL_TEXT = color.new(225, 225, 225, 255)
local COL_OK   = color.new(90, 210, 110, 255)
local COL_BAD  = color.new(230, 90, 80, 255)
local COL_HEAD = color.new(240, 210, 70, 255)

local automatic = { engage = 50, attack = 36, follow = 10 }
local actions = {}
local action_values = {}

local status = {
    state = "State: stopped", bm = "Battlemaster: not set", spec = "PvP rotation: -",
    nav = "AXIOM: not checked yet", nav_ok = false, score = "Battles: 0",
    team = "Team: -", team_known = false,        -- 2.57.0
    clock = nil, outcome = nil, ran = nil,       -- 2.58.0 / 2.59.0
    running = false, paused = false, bm_set = false, dedicated = false,
}

local function get(widget, kind, default)
    local ok, v = pcall(function() return widget:get() end)
    return (ok and type(v) == kind) and v or default
end
local function state_of(widget, default)
    local ok, v = pcall(function() return widget:get_state() end)
    if ok and type(v) == "boolean" then return v end
    return default
end
local function set(widget, v) pcall(function() widget:set(v) end) end

function menu.engage_yd() return automatic.engage end
function menu.mount_over() return get(w.mount_over, "number", 60) end
function menu.follow_yd() return automatic.follow end
function menu.attack_yd() return automatic.attack end
function menu.battleground_index() return get(w.battleground, "number", 1) end
function menu.battleground_id() return menu.BATTLEGROUND_IDS[menu.battleground_index()] or 2 end
function menu.battleground_name() return menu.BATTLEGROUNDS[menu.battleground_index()] or "Warsong Gulch" end
function menu.requeue() return true end -- runs continuously until the user stops
function menu.auto_start() return state_of(w.auto_start, false) end
function menu.accept_wait() return get(w.accept_wait, "number", 0) end
function menu.trinkets() return state_of(w.trinkets, true) end
function menu.leave_now() return false end -- legacy checkbox ignored; completed matches use the exclusive leave
function menu.anti_afk() return state_of(w.anti_afk, true) end
function menu.avoid() return state_of(w.avoid, false) end
function menu.approach_astar() return state_of(w.astar, true) end
function menu.show_window() return state_of(w.show_win, true) end
function menu.nav_bg_index() return get(w.nav_bg, "number", 1) end
function menu.nav_faction_index() return get(w.nav_faction, "number", 1) end
function menu.nav_set_bm() return state_of(w.nav_set_bm, true) end
function menu.language_index() return get(w.language, "number", 1) end
function menu.set_show_window(v) set(w.show_win, v == true) end
--- Automatic combat values from role.lua; mount is a separate travel preference.
function menu.set_distances(d)
    if d.engage then automatic.engage = d.engage end
    if d.attack then automatic.attack = d.attack end
    if d.follow then automatic.follow = d.follow end
    if d.mount then set(w.mount_over, d.mount) end
end

--- Queue an action (menu buttons, window.lua). Run on the update tick.
function menu.push_action(name, value)
    actions[#actions + 1] = name
    if value ~= nil then action_values[name] = value end
end
function menu.take_actions()
    local a = actions
    actions = {}
    return a
end
function menu.action_value(name) return action_values[name] end

function menu.status() return status end

--- 3.27.0: the queue box's items in the display language (rebuilt when the language changes).
local bg_items, bg_items_gen = nil, -1
function menu.battleground_items()
    if bg_items_gen ~= L.gen or not bg_items then bg_items, bg_items_gen = L.list(menu.BATTLEGROUND_KEYS), L.gen end
    return bg_items
end
function menu.set_status(s) for k, v in pairs(s) do status[k] = v end end
function menu.widgets() return w end

-- --------------------------------------------------------------- render ---
local function clicked(btn, label)
    local hit = false
    pcall(function()
        local r = btn:render(label)
        hit = r == true or btn:is_clicked() == true
    end)
    return hit
end

--- 2.65.0: the one Core-menu entry, and only while the window is hidden.
--- Unticking "Show window" (or closing the window outside the launcher) hid it
--- with no way back short of a reload - there is no render_menu tree (2.5.0,
--- user: "Remove the Core menu options"). While the window shows, the Core
--- menu stays empty as before.
function menu.render_reopen()
    if menu.show_window() then return end
    w.tree:render(L.t("menu.title"), function()
        w.show_win:render(L.t("menu.show"), L.t("menu.reopen_tip"))
        w.language:render(L.t("w.language"), L.LABELS, L.t("w.language_tip"))
    end)
end

function menu.render()
    w.tree:render(L.t("menu.title"), function()
        w.show_win:render(L.t("menu.show"), L.t("menu.show_tip"))
        w.language:render(L.t("w.language"), L.LABELS, L.t("w.language_tip"))
        if status.running then
            if clicked(w.stop, L.t("act.stop")) then menu.push_action("bg_stop") end
            if clicked(w.pause, status.paused and L.t("act.resume") or L.t("act.pause")) then menu.push_action("bg_pause") end
        else
            if clicked(w.start, L.t("act.start")) then menu.push_action("bg_start") end
        end
        w.st_state:render(L.note(status.state), COL_TEXT)
        w.st_bm:render(L.note(status.bm), status.bm_set and COL_OK or COL_BAD)
        w.st_spec:render(L.note(status.spec), status.dedicated and COL_OK or COL_HEAD)
        w.st_nav:render(L.note(status.nav), status.nav_ok and COL_OK or COL_BAD)
        w.st_score:render(L.note(status.score), COL_TEXT)
        w.bg_tree:render(L.t("menu.bg_tree"), function()
            if clicked(w.set_bm, L.t("bgtab.set_bm")) then menu.push_action("bg_set_bm") end
            w.battleground:render(L.t("w.battleground"), menu.battleground_items(), L.t("w.battleground_tip"))
            w.auto_start:render(L.t("w.auto_start"), L.t("menu.auto_start_tip"))
            w.accept_wait:render(L.t("menu.accept"), L.t("w.accept_tip"))
            w.trinkets:render(L.t("menu.trinkets"), L.t("w.trinkets_tip"))
            w.astar:render(L.t("menu.astar"), L.t("menu.astar_tip"))
            w.anti_afk:render(L.t("w.anti_afk"), L.t("menu.anti_afk_tip"))
            -- 2.29.0: no Follow distance - the bot moves with the raid pack (pvp.lua RAID PACK)
            w.mount_over:render(L.t("menu.mount_over"), L.t("w.mount_over_tip"))
        end)
        w.spell_tree:render(L.t("menu.spell_tree"), function()
            if clicked(w.rescan, L.t("spells.rescan")) then menu.push_action("rescan") end
            local rows = spells.rotation_rows()
            for i = 1, #rows do
                local fam = rows[i]
                if fam.box then pcall(function() fam.box:render(fam.display or fam.name, L.t("menu.spell_tip")) end) end
            end
        end)
    end)
end

return menu
