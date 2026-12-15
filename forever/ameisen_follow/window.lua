-- ============================================================================
-- Auto BG - window.lua
-- The control window in the Master Farmer theme (ui.lua): logo header, tabs,
-- a Status panel and the Start / Pause / Stop actions.
-- ============================================================================
-- While running, a compact popup shows this session's timer and counters.
-- Stop returns to settings; X requests Stop and closes only after the update
-- has stopped the product. The launcher stays hidden until explicit close.
-- 3.12.0 (user 2026-12-10: "Edit GUI Theme to match the polestar_questing, use the
-- correct amount of tabs"): ui.lua is Polestar Questing's window (tools/sync_auto_bg_ui.py:
-- the Forever products' native_chrome theme, 960 x 695 fitted to the screen, the built-in
-- typeface), and six tabs fill its tab bar (it always draws six slots; four left two blank):
--   General       overview of the run, Auto Load / Auto Start, Anti-AFK
--   Battleground  the battlemaster (Set Battlemaster from Target), the queue, accept delay,
--                 team and match clock
--   Spells        the PvP rotation for this class and spec, and one toggle per
--                 spell permission (rotation conditions still apply)
--   Combat        trinkets, the off-mesh approach A*, combat ranges
--   Settings      the window, AXIOM and client notes
--   Navigation    3.11.0: AXIOM travel to the quickest battlemaster for the side
--                 and battleground (bmtravel.lua); Auto BG stopped only; Mount over
-- The menu widgets (menu.lua) are embedded with ui:adopt - one widget, one
-- id, one saved value for both the menu and this window. Like the menu, it
-- makes NO game calls: a click queues an action (menu.push_action) that the
-- update tick runs; the Status panel shows strings cached on the last update.
-- ============================================================================

---@type color
local color = require("common/color")
---@type vec2
local vec2 = require("common/geometry/vector_2")
local enums = require("common/enums")

local ui = require("ui")
local menu = require("menu")
local spells = require("spells")
local talent_popup = require("talent_popup")
local bmtravel = require("bmtravel")
local L = require("locale")            -- 3.27.0: display language (Korean client support)

local window = {}

local VERSION = "3.27.0"
local FONT_SMALL = enums.window_enums.font_id.FONT_SMALL
local ROW = 32
local GAP = 7

-- 3.18.0 (user 2026-12-13: "adjust the look to match the polestar_party GUI"): Polestar Party's
-- tab palette (gui.lua class tab / mini pop-up): gold text, muted grey, blue section heads
local COL_TEXT = color.new(232, 222, 196, 255)   -- Polestar gold (spell names, values)
local COL_MUTE = color.new(150, 142, 128, 255)   -- Polestar mute (labels, notes)
local COL_ON   = color.new(90, 210, 110, 255)    -- Polestar ok_col
local COL_OFF  = color.new(230, 120, 120, 255)   -- Polestar stopped red
local COL_HEAD = color.new(96, 150, 235, 255)    -- Polestar section head blue
local COL_WARN = color.new(220, 176, 56, 255)    -- Polestar warn

local TABS = {
    { id = "general",  label = "General" },
    { id = "bg",       label = "Battleground" },
    { id = "spells",   label = "Spells" },
    { id = "combat",   label = "Combat" },
    { id = "settings", label = "Settings" },
    { id = "nav",      label = "Navigation" },
}
local WIN_W, WIN_H = 960, 695            -- 3.12.0: Polestar Questing's window, fitted by the framework

local mf = ui.new({
    native_chrome = true,
    font = "",                           -- the built-in typeface, as Polestar Questing
    id = "auto_bg_mf_window",
    name = "MASTER FARMER",
    version = VERSION,
    header_text = "Auto BG - WoW Forever battlegrounds",
    subtitle = "Auto BG - WoW Forever battlegrounds",
    footer = "Contact Us On Discord: 1stblizz",
    header_hints = {
        { key = "Middle mouse", command = "Stop" },
        { key = "Battlemaster", command = "Battleground tab" },
    },
    size = { w = WIN_W, h = WIN_H },
    fit_to_screen = true,
    restore_label = "Auto BG",
    close_tooltip = "Stops Auto BG and closes the product.",
    position = { x = 80, y = 180 },
    nav = "top",
    product = "Auto BG (WoW Forever)",
    tabs = TABS,
    on_close = function()
        -- 2.99.0: Stop is queued for the update tick; unload force-stops Sentinel.
        menu.push_action("bg_stop")
        if type(MASTER_FARMER) == "table" and type(MASTER_FARMER.close) == "function" then
            pcall(MASTER_FARMER.close)
            return
        end
        menu.set_show_window(false)
    end,
})
window.ui = mf

-- ------------------------------------------------------------- widgets ---
local W = menu.widgets()
mf:adopt("checkbox", "auto_bg_auto_start", W.auto_start, { tab = "general", label = "Auto Load / Auto Start",
    tooltip = "After Master Farmer loads Auto BG: wait at least 30 seconds and 10 seconds of stable player, spellbook and AXIOM readiness. Stop cancels this load. Enable the product card Auto Load in Master Farmer as well." })
mf:adopt("combobox", "auto_bg_battleground", W.battleground, { tab = "bg", label = "Battleground",
    items = menu.BATTLEGROUNDS, tooltip = "The battleground Join Battle queues for" })
mf:adopt("slider_int", "auto_bg_accept_wait", W.accept_wait, { tab = "bg", label = "Accept Delay (s)",
    min = 0, max = 60, tooltip = "Seconds the Enter Battle pop-up waits before it is accepted. 0 = at once" })
mf:adopt("checkbox", "auto_bg_anti_afk", W.anti_afk, { tab = "general", label = "Anti-AFK",
    tooltip = "Clears the AFK status every 30 s (core.input.clear_afk) while Auto BG runs. No key is pressed" })
-- Completed matches leave after shutdown and a continuous idle hold; no manual exit toggle.

mf:adopt("checkbox", "auto_bg_trinkets", W.trinkets, { tab = "combat", label = "Use Trinkets",
    tooltip = "On-use trinkets in combat; the PvP trinket breaks crowd control" })
mf:adopt("checkbox", "auto_bg_approach_astar", W.astar, { tab = "combat", label = "Approach A* (Off-Mesh Enemies)",
    tooltip = "When AXIOM cannot reach an enemy player within 15 yards (off its navmesh), search a short local path with game raycasts and close in through AXIOM" })
-- 2.11.3: no Attack within (yd) slider - pathing into casting range is hardcoded (pvp.lua APPROACH)
-- 2.29.0: no Follow distance slider - the bot moves with the raid pack (pvp.lua RAID PACK)
mf:adopt("slider_int", "auto_bg_mount_yd", W.mount_over, { tab = "nav", label = "Mount Over (yd)",
    min = 30, max = 150, tooltip = "Mount before walking farther than this" })
-- 3.11.0 Navigation tab
mf:adopt("combobox", "auto_bg_nav_bg", W.nav_bg, { tab = "nav", label = "Battleground",
    items = bmtravel.BATTLEGROUNDS, tooltip = "Whose battlemaster to travel to. Same as queue: the Battleground tab's choice" })
mf:adopt("combobox", "auto_bg_nav_faction", W.nav_faction, { tab = "nav", label = "Faction",
    items = bmtravel.FACTIONS, tooltip = "Alliance: Stormwind, Ironforge, Darnassus. Horde: Orgrimmar, Undercity, Thunder Bluff. Auto reads the character's race" })
mf:adopt("checkbox", "auto_bg_nav_set_bm", W.nav_set_bm, { tab = "nav", label = "Set as Battlemaster on arrival",
    tooltip = "On arrival the battlemaster becomes Auto BG's, so Start queues there without targeting it" })
mf:adopt("checkbox", "auto_bg_show_window", W.show_win, { tab = "settings", label = "Show Window",
    tooltip = "The Auto BG window. Hidden, it comes back from the Core menu entry Auto BG (WoW Forever)" })
-- 3.27.0 (docs/FOREVER_AUTO_BG_KOREAN_PLAN.md): the display language. No declared API reports the game's
-- text language, so the player picks it; saved by the client under its own id like every other box.
mf:adopt("combobox", "auto_bg_language", W.language, { tab = "settings", label = "Language",
    items = L.LABELS, tooltip = "Language of the Auto BG window, pop-ups and raid message" })

-- 3.27.0: every adopted widget's label / tooltip key (and its items, for the boxes), applied in place
-- when the language changes (window.apply_locale) - ids, saved values and indices are untouched.
window.WIDGET_KEYS = {
    auto_bg_auto_start = { "w.auto_start", "w.auto_start_tip" },
    auto_bg_battleground = { "w.battleground", "w.battleground_tip", menu.BATTLEGROUND_KEYS },
    auto_bg_accept_wait = { "w.accept", "w.accept_tip" },
    auto_bg_anti_afk = { "w.anti_afk", "w.anti_afk_tip" },
    auto_bg_trinkets = { "w.trinkets", "w.trinkets_tip" },
    auto_bg_approach_astar = { "w.astar", "w.astar_tip" },
    auto_bg_mount_yd = { "w.mount_over", "w.mount_over_tip" },
    auto_bg_nav_bg = { "w.nav_bg", "w.nav_bg_tip", bmtravel.BG_LABEL_KEYS },
    auto_bg_nav_faction = { "w.nav_faction", "w.nav_faction_tip", bmtravel.FACTION_KEYS },
    auto_bg_nav_set_bm = { "w.nav_set_bm", "w.nav_set_bm_tip" },
    auto_bg_show_window = { "w.show_window", "w.show_window_tip" },
    auto_bg_language = { "w.language", "w.language_tip" },
}
window.TAB_KEYS = { general = "tab.general", bg = "tab.bg", spells = "tab.spells", combat = "tab.combat",
    settings = "tab.settings", nav = "tab.nav" }
window.STATUS_KEYS = { "gen.state", "gen.bm", "gen.rotation", "gen.nav", "gen.battles" }

-- ---------------------------------------------------------- custom draws --
-- 3.27.0: the value after "Label: ", in the display language (L.note: English unchanged)
local function after_colon(s) return L.note((tostring(s or "-"):gsub("^[^:]*:%s*", ""))) end
local function text(win, x, y, c, s)
    if type(s) ~= "string" or s == "" then return end
    pcall(function() win:render_text(FONT_SMALL, vec2.new(x, y), c, s) end)
end

--- 3.13.0: text cut to `width` px on whole UTF-8 characters, measured and drawn with the same
--- font and size (get_text_size_custom / render_text_custom_size).
local function fit_text(win, s, size, width, font)
    s = tostring(s or "")
    font = font or FONT_SMALL
    local ok, out = pcall(function()
        local function wide(str) return win:get_text_size_custom(font, size, str).x > width end
        if not wide(s) then return s end
        while #s > 0 and wide(s .. "...") do
            local i = #s
            while i > 1 and s:byte(i) >= 128 and s:byte(i) < 192 do i = i - 1 end
            s = s:sub(1, i - 1)
        end
        return s .. "..."
    end)
    return ok and out or s
end
local function text_fit(win, x, y, c, s, size, width)
    s = fit_text(win, s, size, width)
    pcall(function() win:render_text_custom_size(FONT_SMALL, vec2.new(x, y), c, size, s) end)
end

-- 3.26.0: the battleground info table (data/bg_info.lua). Returns the height drawn.
-- Kept on `window` (no new top-level locals: the build's 60-upvalue limit).
window.BG_INFO_COLS = {      -- { header key, share of the width }
    { "info.col_bg", 0.21 }, { "info.col_level", 0.08 }, { "info.col_format", 0.09 }, { "info.col_win", 0.36 },
    { "info.col_marks", 0.12 }, { "info.col_rank", 0.14 },
}
function window.bg_info_cells(r)
    return { L.t_or("bg." .. tostring(r.key), r.name), r.level_text or tostring(r.min_level), r.format,
        L.t_or("info.win." .. tostring(r.key), r.win),
        string.format("%d / %d", r.marks_win or 0, r.marks_loss or 0),
        r.rank and L.t("info.yes", r.rank_win or 0, r.rank_loss or 0) or L.t("info.no") }
end
function window.bg_info_table(win, x, y, w, level)
    local y0 = y
    local okr, rows = pcall(require, "data/bg_info")
    if not okr or type(rows) ~= "table" then return 0 end
    local cols = window.BG_INFO_COLS
    text(win, x + 2, y + 6, COL_HEAD, L.t("info.title"))
    y = y + 28
    local cx, acc = {}, 0
    for i, c in ipairs(cols) do cx[i] = x + 2 + math.floor(acc * w) acc = acc + c[2] end
    for i, c in ipairs(cols) do text_fit(win, cx[i], y, COL_MUTE, L.t(c[1]), 15, math.floor(c[2] * w) - 6) end
    y = y + 22
    for _, r in ipairs(rows) do
        local open = type(level) ~= "number" or level >= (r.min_level or 0)
        local cells = window.bg_info_cells(r)
        for i, c in ipairs(cols) do
            text_fit(win, cx[i], y, open and COL_TEXT or COL_MUTE, cells[i], 15, math.floor(c[2] * w) - 6)
        end
        y = y + 22
    end
    if type(level) == "number" then
        text(win, x + 2, y + 2, COL_MUTE, L.t("info.grey", level))
        y = y + 22
    end
    return y + 8 - y0
end

mf:on_tab("bg", function(win, x, y, w, h, self)
    local y0 = y
    local st = menu.status()
    if self:draw_action(win, { label = L.t("bgtab.set_bm"), style = "start" }, x, y + 4, 280, ROW) then
        menu.push_action("bg_set_bm")
    end
    text(win, x + 296, y + 12, st.bm_set and COL_ON or COL_OFF, L.note(st.bm))
    y = y + ROW + GAP + 6
    text(win, x + 2, y, COL_MUTE, L.t("bgtab.help1"))
    text(win, x + 2, y + 18, COL_MUTE, L.t("bgtab.help2"))
    y = y + 48
    -- 2.57.0 (user: "Add this API into auto_bg so the player knows which saved
    -- routes to use"): the team from core.game_ui.get_battlefield_arena_faction
    -- and the saved set it selects. Green once the game has answered.
    text(win, x + 2, y + 4, st.team_known and COL_ON or COL_MUTE, L.note(tostring(st.team or "Team: -")))
    y = y + 22
    -- 2.59.0: the match clock (core.game_ui.get_battlefield_run_time - nil on
    -- Retail, so "-" when the client does not answer), and how the last one ended.
    local clock = st.clock and L.t("bgtab.clock", tostring(st.clock)) or L.t("bgtab.clock_none")
    text(win, x + 2, y + 4, st.clock and COL_ON or COL_MUTE, clock)
    text(win, x + 236, y + 4, COL_MUTE, L.t("bgtab.last", L.note(tostring(st.outcome or "-")))
        .. (st.ran and ("  (" .. tostring(st.ran) .. ")") or ""))
    y = y + ROW
    -- 3.26.0 (user 2026-12-15: "Add the following information for the available battlegrounds"):
    -- data/bg_info.lua - level, format, win condition, marks and rank points per battleground.
    -- A battleground above the character's level is greyed (status.player_level, no game call here).
    y = y + window.bg_info_table(win, x, y, w, st.player_level)
    -- 3.13.0 (user: "Add previous NPC battle masters into the 'Battleground' Tab"): the
    -- battlemasters set before (bg.history, newest first). Use makes one current again;
    -- Forget drops it from the list. Both are queued actions run on the update tick.
    text(win, x + 2, y + 6, COL_HEAD, L.t("bgtab.prev"))
    y = y + 28
    local hist = st.bm_history or {}
    if #hist == 0 then
        text(win, x + 2, y, COL_MUTE, L.t("bgtab.prev_none"))
        y = y + 24
    end
    local use_w, forget_w = 90, 90
    for i = 1, #hist do
        local row = hist[i]
        local bx = x + w - use_w - forget_w - 8
        text_fit(win, x + 2, y + 7, row.current and COL_ON or COL_TEXT,
            row.label .. (row.current and L.t("bgtab.current") or ""), 15, bx - x - 12)
        if not row.current and self:draw_action(win, { label = L.t("bgtab.use"), style = "start" }, bx, y + 2, use_w, ROW - 4) then
            menu.push_action("bm_use:" .. i)
        end
        if self:draw_action(win, { label = L.t("bgtab.forget") }, bx + use_w + 8, y + 2, forget_w, ROW - 4) then
            menu.push_action("bm_forget:" .. i)
        end
        y = y + ROW
    end
    -- 3.14.0 (user: "Add the city battlemaster list to the Battleground tab too"): the side's
    -- three cities, one button per battleground (data/battlemasters.lua). A click travels there
    -- with AXIOM (bmtravel, the Navigation tab's trip) and sets that battlemaster on arrival -
    -- its map is read there. Auto BG must be stopped; the side is the Navigation tab's Faction.
    y = y + 10
    text(win, x + 2, y + 6, COL_HEAD, L.t("bgtab.cities"))
    local side = st.bm_side
    text(win, x + 190, y + 7, COL_MUTE, side == "H" and L.t("faction.horde") or side == "A" and L.t("faction.alliance")
        or L.t("bgtab.side_unknown"))
    y = y + 28
    if side ~= "A" and side ~= "H" then return y - y0 end
    
    local city_w, gap = 130, 6
    for _, c in ipairs(bmtravel.cities(side)) do
        text(win, x + 2, y + 8, COL_TEXT, L.t_or("city." .. tostring(c.city), c.city))
        local n = math.max(1, #c.rows)
        local bw = math.floor((w - city_w - gap * (n - 1)) / n)
        for j, r in ipairs(c.rows) do
            local bx = x + city_w + (j - 1) * (bw + gap)
            local here = st.bm_npc == r.npc
            -- the label in the theme's own button font and size (ui.lua draw_action), cut to the button
            local th = self.theme or {}
            local label = fit_text(win, L.t_or("bg.short." .. tostring(r.bg), tostring(r.bg)) .. ": " .. r.name, th.small_font_size or 16, bw - 12, th.font_small)
            if self:draw_action(win, { label = label, style = here and "start" or nil },
                bx, y + 2, bw, ROW - 4) then
                menu.push_action("bm_go:" .. tostring(r.npc))
            end
        end
        y = y + ROW
    end
    text_fit(win, x + 2, y + 6, st.trip_active and COL_ON or COL_MUTE,
        st.trip_active and (L.note(tostring(st.trip_status)) .. (st.trip_progress and ("  |  " .. tostring(st.trip_progress)) or ""))
            or L.t("bgtab.city_hint"),
        15, w - 4)
    return y + 30 - y0
end)

-- 3.18.0: Polestar Party's spell list - one row per spell: a tick box, the name, on / off at the
-- right, the row lit under the mouse; a click on the row toggles it (queued action, as before)
local SPELL_ROW, SPELL_HEAD = 22, 24
mf:on_tab("spells", function(win, x, y, w, h, self)
    local y0 = y
    local st = menu.status()
    local rows = spells.rotation_rows()
    local ticked = 0
    for i = 1, #rows do if spells.enabled(rows[i]) then ticked = ticked + 1 end end
    text(win, x + 10, y + 6, st.dedicated and COL_ON or COL_WARN,
        after_colon(st.spec) .. (#rows > 0 and L.t("spells.count", ticked, #rows) or ""))
    if self:draw_action(win, { label = L.t("spells.rescan") }, x + w - 190, y, 180, 28) then
        menu.push_action("rescan")
    end
    text(win, x + 10, y + 26, COL_MUTE, L.t("spells.help"))
    y = y + 50
    if #rows == 0 then
        text(win, x + 10, y, COL_WARN, L.t("spells.none"))
        return y + 24 - y0
    end
    local function draw_rows(list)
        for i = 1, #list do
            local fam = list[i]
            local on = spells.enabled(fam)
            local rmin, rmax = vec2.new(x + 10, y), vec2.new(x + w - 10, y + SPELL_ROW - 2)
            if self:rect_hovered(win, rmin, rmax) then
                pcall(function() win:render_rect_filled(rmin, rmax, color.new(52, 58, 72, 120), 3.0) end)
            end
            local bmin, bmax = vec2.new(x + 16, y + 3), vec2.new(x + 28, y + 15)
            pcall(function()
                win:render_rect_filled(bmin, bmax, on and color.new(90, 210, 110, 220) or color.new(38, 40, 48, 220), 2.0)
                win:render_rect(bmin, bmax, color.new(120, 130, 150, 220), 2.0, 1.0)
            end)
            text(win, x + 36, y + 2, on and COL_TEXT or COL_MUTE, tostring(fam.display or fam.name))
            text(win, x + w - 52, y + 2, on and COL_ON or COL_MUTE, on and L.t("spells.on") or L.t("spells.off"))
            if self:rect_clicked(win, rmin, rmax) then menu.push_action("spell:" .. tostring(fam.key)) end
            y = y + SPELL_ROW
        end
    end
    -- 2.11.0: a Shaman's book is drawn in groups. Other classes stay one list.
    local sections = spells.sections()
    if sections then
        for si = 1, #sections do
            text(win, x + 10, y + 2, COL_HEAD, string.format("%s  (%d)", L.t_or("group." .. sections[si].title, sections[si].title), #sections[si].rows))
            y = y + SPELL_HEAD
            draw_rows(sections[si].rows)
            y = y + 6
        end
        return y - y0
    end
    draw_rows(rows)
    return y - y0
end)

mf:on_tab("nav", function(win, x, y, w, h, self)
    local y0 = y
    local st = menu.status()
    local busy = st.trip_active == true
    if self:draw_action(win, { label = L.t("nav.travel"), style = "start" }, x, y + 4, 260, ROW) then
        menu.push_action("nav_go")
    end
    if self:draw_action(win, { label = L.t("nav.stop"), style = busy and "stop" or nil }, x + 272, y + 4, 160, ROW) then
        menu.push_action("nav_stop")
    end
    y = y + ROW + GAP + 6
    text(win, x + 2, y, busy and COL_ON or COL_TEXT, L.note(tostring(st.trip_status or bmtravel.status)))
    y = y + 20
    if st.trip_target then
        text(win, x + 2, y, COL_HEAD, L.t("nav.dest", tostring(st.trip_target)))
        y = y + 20
    end
    if st.trip_progress then
        text(win, x + 2, y, COL_MUTE, tostring(st.trip_progress))
        y = y + 20
    end
    y = y + 8
    text(win, x + 2, y, COL_MUTE, L.t("nav.help1"))
    text(win, x + 2, y + 18, COL_MUTE, L.t("nav.help2"))
    text(win, x + 2, y + 36, COL_MUTE, L.t("nav.help3"))
    y = y + 66
    -- 3.25.0 MOUNTS: the game's mount list (mount.lua M.scan_list on the update tick), one tick box
    -- per mount, only one ticked; a click queues "mount_pick:<mount_id>" (main.lua)
    local mrows = require("mount").mount_rows()
    text(win, x + 2, y, COL_HEAD, L.t("nav.mounts", #mrows))
    if self:draw_action(win, { label = L.t("nav.rescan_mounts") }, x + w - 190, y - 6, 180, 28) then
        menu.push_action("mount_rescan")
    end
    text(win, x + 2, y + 20, COL_MUTE, L.t("nav.mount_help"))
    y = y + 44
    if #mrows == 0 then
        text(win, x + 10, y, COL_WARN, L.t("nav.no_mount"))
        return y + 24 - y0
    end
    for i = 1, #mrows do
        local row = mrows[i]
        local okb, on = pcall(function() return row.box and row.box:get_state() end)
        on = okb and on == true
        local rmin, rmax = vec2.new(x + 10, y), vec2.new(x + w - 10, y + SPELL_ROW - 2)
        if self:rect_hovered(win, rmin, rmax) then
            pcall(function() win:render_rect_filled(rmin, rmax, color.new(52, 58, 72, 120), 3.0) end)
        end
        local bmin, bmax = vec2.new(x + 16, y + 3), vec2.new(x + 28, y + 15)
        pcall(function()
            win:render_rect_filled(bmin, bmax, on and color.new(90, 210, 110, 220) or color.new(38, 40, 48, 220), 2.0)
            win:render_rect(bmin, bmax, color.new(120, 130, 150, 220), 2.0, 1.0)
        end)
        text_fit(win, x + 36, y + 2, on and COL_TEXT or COL_MUTE, tostring(row.name), 15, w - 170)
        local note = on and L.t("nav.in_use") or (row.usable and "" or L.t("nav.not_usable"))
        text(win, x + w - 120, y + 2, on and COL_ON or COL_MUTE, note)
        if self:rect_clicked(win, rmin, rmax) then menu.push_action("mount_pick:" .. tostring(row.mount_id)) end
        y = y + SPELL_ROW
    end
    return y + 6 - y0
end)

mf:on_tab("general", function(win, x, y, w, h, self)
    local y0 = y
    local st = menu.status()
    text(win, x + 2, y + 6, COL_ON, L.note(st.autostart_note or "Auto Start disabled"))
    y = y + 32
    local rows = {
        { L.t("gen.state"), after_colon(st.state), COL_TEXT },
        { L.t("gen.bm"), after_colon(st.bm), st.bm_set and COL_ON or COL_OFF },
        { L.t("gen.bg"), L.t(menu.BATTLEGROUND_KEYS[menu.battleground_index()] or "bg.wsg"), COL_TEXT },
        { L.t("gen.rotation"), after_colon(st.spec), st.dedicated and COL_ON or COL_HEAD },
        { L.t("gen.nav"), after_colon(st.nav), st.nav_ok and COL_ON or COL_OFF },
        { L.t("gen.battles"), after_colon(st.score), COL_TEXT },
    }
    for i = 1, #rows do
        text(win, x + 2, y, COL_MUTE, rows[i][1])
        text(win, x + 150, y, rows[i][3], rows[i][2])
        y = y + 22
    end
    y = y + 8
    text(win, x + 2, y, COL_MUTE, L.t("gen.help1"))
    text(win, x + 2, y + 18, COL_MUTE, L.t("gen.help2"))
    return y + 44 - y0
end)

mf:on_tab("combat", function(win, x, y, w, h, self)
    text(win, x + 2, y + 6, COL_MUTE, L.t("combat.help1"))
    text(win, x + 2, y + 24, COL_MUTE, L.t("combat.help2"))
    return 48
end)

mf:on_tab("settings", function(win, x, y, w, h, self)
    text(win, x + 2, y + 6, COL_MUTE, L.t("settings.help1"))
    text(win, x + 2, y + 24, COL_MUTE, L.t("settings.help2"))
    return 48
end)

-- --------------------------------------------------- status / actions ---

mf:set_status({
    { label = "State",        value = function() return after_colon(menu.status().state) end },
    { label = "Battlemaster", value = function() return after_colon(menu.status().bm) end,
      color = function() return menu.status().bm_set and COL_ON or COL_OFF end },
    { label = "Rotation",     value = function() return after_colon(menu.status().spec) end },
    { label = "Navigation",   value = function() return after_colon(menu.status().nav) end,
      color = function() return menu.status().nav_ok and COL_ON or COL_OFF end },
    { label = "Battles",      value = function() return after_colon(menu.status().score) end },
})
mf:set_actions({
    { id = "a_start", label = "Start",  style = "start", on_click = function() menu.push_action("bg_start") end },
    { id = "a_pause", label = "Pause",  style = "pause", on_click = function() menu.push_action("bg_pause") end },
    { id = "a_stop",  label = "Stop",   style = "stop",  on_click = function() menu.push_action("bg_stop") end },
})

-- ------------------------------------------------------------ stats pop-up --
-- 3.18.0 (user 2026-12-13: "Edit the pop-up window to a smaller size, and scales correctly when
-- game window is smaller"): Polestar Party's mini status window - 236 x 132 at a 1080 p game
-- window, shrunk with the window (never grown: the 2.72 rule made it LARGER on small screens),
-- kept on screen. Stop (red) and GUI (blue, the main window beside the pop-up) as in Polestar;
-- X stops Auto BG and closes the product as before.
local POP_W, POP_H = 236, 132
local POP_REF_W, POP_REF_H = 1920, 1080          -- the screen the base size is drawn for
local POP_MIN_SCALE = 0.7                        -- below this the 14 px text stops being readable
local pop = { win = core.menu.window("auto_bg_stats_popup"), on = false, was_running = false, shown = false,
    closing = false, show_main = false, forced = false }
pcall(function() pop.win:set_initial_size(vec2.new(POP_W, POP_H)) end)
pcall(function() pop.win:set_initial_position(vec2.new(80, 40)) end)    -- clear of the main window
window.pop = pop

--- The pop-up's scale for this screen: 1 at 1920 x 1080 and above, smaller with the game window.
function window.pop_scale(screen)
    local sx = screen and tonumber(screen.x) or nil
    local sy = screen and tonumber(screen.y) or nil
    if not sx or not sy or sx <= 0 or sy <= 0 or sx ~= sx or sy ~= sy then return 1 end
    return math.max(POP_MIN_SCALE, math.min(1, sx / POP_REF_W, sy / POP_REF_H))
end

local function fmt_elapsed(sec)
    sec = math.max(0, math.floor(sec or 0))
    return string.format("%02d:%02d:%02d", math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60)
end

local function hide_pop()
    if pop.win and pop.shown then
        pcall(function() pop.win:set_visibility(false) end)
        pop.shown = false
    end
end

local function restore_main()
    pop.on, pop.show_main = false, false
    hide_pop()
    menu.set_show_window(true)
end

--- Keep the pop-up's title on screen (a saved spot from a larger game window): force it back once.
local function keep_on_screen(win, screen, w, h)
    if pop.forced then
        pcall(function() win:stop_forcing_position() end)
        pop.forced = false
    end
    if not screen or type(screen.x) ~= "number" or screen.x < 200 or screen.y < 200 then return end
    local okp, p = pcall(function() return win:get_position() end)
    if not okp or type(p) ~= "table" or type(p.x) ~= "number" then return end
    if p.x >= 0 and p.y >= 0 and p.x + w <= screen.x and p.y + h <= screen.y then return end
    local nx = math.max(0, math.min(p.x, screen.x - w))
    local ny = math.max(0, math.min(p.y, screen.y - h))
    pcall(function() win:force_next_begin_window_pos(vec2.new(nx, ny)) end)
    pop.forced = true
end

local function draw_pop()
    local WE = enums.window_enums
    local win = pop.win
    if not pop.shown then
        pcall(function() win:set_visibility(true) end)
        pop.shown = true
    end
    -- Popup-local scale; never change the player's global WoW uiScale CVar.
    local ok_screen, screen = pcall(core.graphics.get_screen_size)
    if not ok_screen then screen = nil end
    local scale = window.pop_scale(screen)
    local function px(v) return math.floor(v * scale + 0.5) end
    local function pos(x, y) return vec2.new(px(x), px(y)) end
    keep_on_screen(win, screen, px(POP_W), px(POP_H))
    pcall(function() win:force_window_size(pos(POP_W, POP_H)) end)
    pcall(function() win:set_next_window_padding(vec2.new(0, 0)) end)
    local st = menu.status()
    local c = st.counts or { kills = 0, deaths = 0, joined = 0, played = 0, won = 0, total = {} }
    local okt, t = pcall(core.time)
    local elapsed = c.since and okt and fmt_elapsed(t - c.since) or "00:00:00"
    local close, stop, gui = false, false, false
    local TS = 14                                    -- base text size (Polestar's small font)
    local function label(x, y, col, value, size)
        win:render_text_custom_size(FONT_SMALL, pos(x, y), col, (size or TS) * scale, tostring(value))
    end
    local function wide(value, size) return win:get_text_size_custom(FONT_SMALL, (size or TS) * scale, value).x / scale end
    local function fit(value, width)
        value = tostring(value or "-")
        if wide(value) <= width then return value end
        while #value > 0 and wide(value .. "...") > width do
            -- Trim one UTF-8 codepoint, keeping localized player names valid.
            local start = #value
            while start > 1 and value:byte(start) >= 128 and value:byte(start) < 192 do start = start - 1 end
            value = value:sub(1, start - 1)
        end
        return value .. "..."
    end
    local function button(x0, y0, x1, y1, fill, lit, edge, text_s)
        local bmin, bmax = pos(x0, y0), pos(x1, y1)
        local hover = win:is_mouse_hovering_rect(bmin, bmax) == true
        win:render_rect_filled(bmin, bmax, hover and lit or fill, 4.0 * scale)
        win:render_rect(bmin, bmax, edge, 4.0 * scale, 1.0)
        label((x0 + x1) / 2 - wide(text_s) / 2, y0 + 5, COL_TEXT, text_s)
        return win:is_rect_clicked(bmin, bmax) == true
    end
    win:begin(WE.window_resizing_flags.NO_RESIZE, false,
        color.new(22, 24, 30, 240), color.new(96, 150, 235, 200), WE.window_cross_visuals.NO_CROSS,
        function()
            label(10, 6, COL_MUTE, "Master Farmer - Auto BG")
            close = button(POP_W - 32, 5, POP_W - 8, 25, color.new(19, 53, 70, 255), color.new(107, 47, 56, 255),
                color.new(96, 150, 235, 200), "X")
            label(10, 28, COL_MUTE, L.t("pop.run_time"))
            label(86, 28, st.running and COL_ON or COL_OFF, elapsed)
            label(10, 46, COL_TEXT, fit(st.player_name or L.t("pop.player"), POP_W - 20))
            label(10, 64, COL_MUTE, fit(L.note(st.state_short or "-"), POP_W - 20))
            label(10, 82, COL_MUTE, L.t("pop.won_lost"))
            local wins, losses = tostring(c.won or 0), tostring(c.lost or 0)
            local x = 86
            label(x, 82, COL_ON, wins)
            x = x + wide(wins) + 3
            label(x, 82, COL_MUTE, "-")
            x = x + wide("-") + 3
            label(x, 82, COL_OFF, losses)
            stop = button(10, 102, POP_W / 2 - 4, POP_H - 6, color.new(160, 50, 50, 230), color.new(200, 70, 70, 240),
                color.new(230, 120, 120, 255), L.t("pop.stop"))
            gui = button(POP_W / 2 + 4, 102, POP_W - 10, POP_H - 6, color.new(19, 53, 70, 255), color.new(37, 98, 127, 255),
                color.new(96, 150, 235, 200), pop.show_main and L.t("pop.hide_gui") or L.t("pop.gui"))
        end)
    if close then
        pop.closing = true
        menu.push_action("bg_stop")
    elseif stop then
        menu.push_action("bg_stop") -- settings return only after the update stops Auto BG
    elseif gui then
        pop.show_main = not pop.show_main      -- the main window beside the pop-up; nothing is stopped
    end
end

--- True while the pop-up has the screen (the main window minimized).
local function pop_tick()
    local running = menu.status().running == true
    if running and not pop.was_running then
        pop.on = true
    elseif not running and pop.was_running and pop.on then
        restore_main()
    end
    pop.was_running = running
    if not pop.on then
        hide_pop()
        return false
    end
    draw_pop()
    if pop.show_main then return false end      -- 3.18.0: GUI button - the main window is drawn as well
    mf:set_visible(false)
    return true
end

---render_window callback body.
--- 3.13.0: run the window's queued clicks (update callback only - ui.lua Menu:run_deferred).
function window.run_deferred()
    mf:run_deferred()
end

--- 3.27.0: tab, header, widget, status and close-button texts in the display language, refreshed
--- in place once per language change (no widget is created again; ids and saved values stay).
window.loc_gen = -1
function window.apply_locale()
    if window.loc_gen == L.gen then return false end
    window.loc_gen = L.gen
    local tabs = {}
    for i = 1, #TABS do tabs[i] = { id = TABS[i].id, label = L.t(window.TAB_KEYS[TABS[i].id] or TABS[i].id) } end
    pcall(function() mf:set_tabs(tabs) end)
    mf.header_text = L.t("win.header")
    mf.subtitle = L.t("win.header")
    mf.header_hints = { { key = L.t("win.hint_mmb"), command = L.t("win.hint_stop") },
        { key = L.t("win.hint_bm"), command = L.t("win.hint_bg_tab") } }
    mf.status_title = L.t("win.status")
    if type(mf.config) == "table" then
        mf.config.close_tooltip = L.t("win.close_tip")
        mf.config.minimize_word = L.t("win.minimize")
    end
    local els = type(mf.elements) == "table" and mf.elements or {}
    for id, keys in pairs(window.WIDGET_KEYS) do
        local rec = els[id]
        if rec then
            rec.label, rec.tooltip = L.t(keys[1]), L.t(keys[2])
            if keys[3] then rec.items = L.list(keys[3]) end
        end
    end
    local items = type(mf.status_items) == "table" and mf.status_items or {}
    for i = 1, #items do
        if window.STATUS_KEYS[i] then items[i].label = L.t(window.STATUS_KEYS[i]) end
    end
    return true
end

function window.render()
    pcall(window.apply_locale)
    if pop_tick() then
        talent_popup.observe(nil, true)
        return
    end
    if not pop.on then talent_popup.render() else talent_popup.observe(nil, true) end
    if not menu.show_window() and not pop.show_main then
        mf:set_visible(false)
        return
    end
    mf:set_visible(true)
    mf.width, mf.height = WIN_W, WIN_H        -- 3.12.0: as Polestar; the framework fits it (fit_to_screen)
    -- 3.13.0: the action labels follow the run (as Auto Dungeon): Running / Resume
    local st = menu.status()
    local start_btn, pause_btn = mf.actions and mf.actions[1], mf.actions and mf.actions[2]
    if start_btn then start_btn.label = (st.running and not st.paused) and L.t("act.running") or L.t("act.start") end
    if pause_btn then pause_btn.label = st.paused and L.t("act.resume") or L.t("act.pause") end
    local stop_btn = mf.actions and mf.actions[3]
    if stop_btn then stop_btn.label = L.t("act.stop") end
    mf:draw()
end

-- Called on update after queued Stop has completed, never from render.
function window.after_update(running)
    if not pop.closing or running then return end
    pop.closing, pop.on, pop.was_running, pop.show_main = false, false, false, false
    mf:set_visible(false)
    hide_pop()
    menu.set_show_window(false)
    if type(MASTER_FARMER) == "table" and type(MASTER_FARMER.close) == "function" then
        pcall(MASTER_FARMER.close)
    end
end

--- True while a text field of the window has the keyboard (none in Auto BG's window).
function window.typing()
    return type(mf.is_id_field_focused) == "function" and mf:is_id_field_focused() == true
end

return window
