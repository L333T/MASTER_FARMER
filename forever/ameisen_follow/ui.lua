-- SOURCE: forever/zygor_forever/ui.lua 96185 bytes adler32 d7090681 (tools/sync_auto_bg_ui.py via sync_auto_dungeon_ui.py)
-- ============================================================================
-- Reusable Sylvanas Menu UI
-- ============================================================================
-- Configuration-driven window framework for Project Sylvanas plugins.
-- Uses only verified core.menu.window / core.menu.* / assets_helper APIs.
-- Consuming projects supply name, logo, tabs, controls, and theme overrides.
-- Authors: BLIZZ - Anthonyk
-- Version: 4.0.0
-- Folder: Zygor_Forever
--
-- AUTO BG COPY (3.12.0, tools/sync_auto_bg_ui.py) OF THE AUTO DUNGEON COPY (2026-11-27, user: "it should use the theme like all the other products"):
-- products_src/forever/zygor_forever/ui.lua (the Forever products' native_chrome
-- theme), with only these changes:
--   * the spell book is read lazily (no spell-gated controls here) and the
--     Zygor action log is replaced by core.log / core.log_error;
--   * always native_chrome (the Forever products' theme), headed
--     "Auto BG / <version>";
--   * Menu:adopt registers an element the product already created (saved
--     setting ids are unchanged);
--   * text boxes are drawn with render_custom at a measured offset (the native
--     text_input does not paint in this window - mf_route_tool 4.15.1) and
--     buttons as themed launcher buttons, each with its own row.
-- ============================================================================

---@type color
local color = require("common/color")

---@type vec2
local vec2 = require("common/geometry/vector_2")

---@type enums
local enums = require("common/enums")

---@type assets_helper
local assets_helper = require("common/utility/assets_helper")

---@type izi_api
local izi = require("common/izi_sdk")
-- Read lazily: only spell-gated controls use it, and Auto BG has none.
local spellbook = setmetatable({}, { __index = function(_, key)
    local ok, mod = pcall(require, "spellbook")
    local fn = ok and type(mod) == "table" and mod[key] or nil
    return type(fn) == "function" and fn or function() return false end
end })

local function ui_log(message)
    pcall(core.log, tostring(message))
end
local function ui_log_error(message)
    pcall(core.log_error or core.log, tostring(message))
end

-- Shared BLIZZ pack. Register once at file scope — never inside a render callback.
-- The PS zip stores files under an inner mf_assets/ folder:
--   mf_assets/logo.png
--   mf_assets/ManlineSlabs-pgPVy.otf
-- Virtual path is pack folder + zip entry. mf_assets\logo.png is NOT an entry
-- and assets_helper logs ERR "missing entry in zip pack" if we request it.
local ASSETS_FOLDER = "mf_assets"
local ASSETS_URL = "ps/1789782531580V1HQ-mf_assets.zip"
local ASSETS_ZIP_FILE = "mf_assets.zip"
local LOGO_VIRTUAL = "mf_assets\\mf_assets\\logo.png"
local FONT_VIRTUAL = "mf_assets\\mf_assets\\ManlineSlabs-pgPVy.otf"

-- Native Master Farmer theme uses only the banner image and built-in fonts.

local ui = {}

local WE = enums.window_enums
local FONT_SMALL = WE.font_id.FONT_SMALL
local FONT_NORMAL = WE.font_id.FONT_NORMAL
local FONT_BIG = WE.font_id.FONT_BIG

-- ---------------------------------------------------------------------------
-- Theme
-- ---------------------------------------------------------------------------

local function col(r, g, b, a)
    return color.new(r, g, b, a or 255)
end

function ui.default_theme()
    return {
        bg_window        = col(12,11,19,242),
        bg_header        = col(25,23,37,248),
        bg_panel         = col(25,23,37,248),
        bg_panel_alt     = col(39,34,57,245),
        bg_nav           = col(18,16,28,245),
        bg_tab           = col(25,23,37,248),
        bg_tab_hover     = col(46,38,64,255),
        bg_tab_active    = col(61,47,84,255),
        bg_input         = col(16,14,24,255),
        bg_row           = col(23,21,34,235),
        bg_row_hover     = col(39,34,57,245),

        border_window    = col(187,158,246,220),
        border_panel     = col(187,158,246,140),
        border_header    = col(187,158,246,170),
        border_tab       = col(103,85,140,160),

        text_primary     = col(250,248,255,255),
        text_secondary   = col(199,194,213,255),
        text_header      = col(221,202,255,255),
        text_dim         = col(160,154,177,255),
        text_on          = col(90, 210, 110, 255),
        text_off         = col(210, 78, 78, 255),

        accent           = col(201,176,255,255),
        accent_active    = col(221,202,255,255),
        accent_hover     = col(214,190,255,255),

        button_start     = col(32, 118, 48, 255),
        button_start_hi  = col(48, 150, 64, 255),
        button_pause     = col(32, 118, 48, 255),
        button_pause_hi  = col(48, 150, 64, 255),
        button_stop      = col(156, 36, 36, 255),
        button_stop_hi   = col(190, 50, 50, 255),
        button_neutral   = col(39,34,57,245),
        button_neutral_hi = col(61,47,84,255),

        success          = col(80, 200, 90, 255),
        warning          = col(220, 176, 56, 255),
        danger           = col(210, 70, 70, 255),

        font             = FONT_NORMAL,
        font_small       = FONT_SMALL,
        font_big         = FONT_BIG,
        font_title       = WE.font_id.FONT_SEMI_BIG or FONT_BIG,
        font_section     = FONT_NORMAL,

        header_font_size = 28,
        section_font_size = 18,
        normal_font_size = 18,
        small_font_size  = 16,

        left_margin      = 21,
        top_margin       = 14,
        header_height    = 132,
        footer_height    = 36,
        nav_height       = 38,
        nav_width        = 147,
        panel_gap        = 16,
        control_gap      = 7,
        section_gap      = 14,
        control_width    = 368,
        row_height       = 39,
        button_height    = 38,
        border_thickness = 1.0,
        rounding         = 8.0,
    }
end

local function copy_theme(src)
    local out = {}
    for k, v in pairs(src) do
        out[k] = v
    end
    return out
end

local function apply_theme_overrides(base, overrides)
    if type(overrides) ~= "table" then
        return base
    end
    for k, v in pairs(overrides) do
        base[k] = v
    end
    return base
end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function safe(fn)
    local ok, result = pcall(fn)
    if ok then
        return result
    end
    return nil
end

local function size_of(win, text)
    local sz = safe(function()
        return win:get_text_size(text)
    end)
    if sz and type(sz.x) == "number" then
        return sz
    end
    return vec2.new(#tostring(text or "") * 7, 16)
end

--- Polestar Questing 0.1.34 (audit API-09): text cut to fit, on whole UTF-8 characters
--- (a byte cut could split an accented or CJK name), with "..." appended; fits(s) says
--- whether s is narrow enough. No 8-byte floor: only "..." is left when nothing fits.
function ui.cut_text(text, fits)
    local cut = #text
    while cut > 0 do
        cut = cut - 1
        while cut > 0 do
            local b = text:byte(cut + 1)
            if not b or b < 128 or b >= 192 then break end
            cut = cut - 1
        end
        if fits(text:sub(1, cut) .. "...") then break end
    end
    return text:sub(1, cut) .. "..."
end

local function size_of_font(win, font, font_size, text)
    if type(font_size) == "number" and font_size > 0 then
        local sz = safe(function()
            return win:get_text_size_custom(font, font_size, text)
        end)
        if sz and type(sz.x) == "number" then
            return sz
        end
    end
    return size_of(win, text)
end

local function key_display_name(code)
    if type(code) ~= "number" or code <= 0 then
        return "Unbound"
    end
    if code >= 997 and code <= 1005 then
        return "Numpad " .. tostring(code - 996)
    end
    if code == 1006 then
        return "Numpad 0"
    end
    if code >= 96 and code <= 105 then
        if code == 96 then
            return "Numpad 0"
        end
        return "Numpad " .. tostring(code - 96)
    end
    return "Key " .. tostring(code)
end

local function draw_text(win, font, pos, colr, text, font_size)
    if type(text) ~= "string" or text == "" then
        return
    end
    if type(font_size) == "number" and font_size > 0 then
        local ok = pcall(function()
            win:render_text_custom_size(font, pos, colr, font_size, text)
        end)
        if ok then
            return
        end
    end
    win:render_text(font, pos, colr, text)
end

local function draw_rect(win, pmin, pmax, fill, border, rounding, thickness)
    local r = rounding or 4.0
    win:render_rect_filled(pmin, pmax, fill, r)
    if border then
        win:render_rect(pmin, pmax, border, r, thickness or 1.0)
    end
end

-- 1.2.194: a clip rect hides a scrolled-out row but does not stop its clicks
-- (a row under the Start / Stop buttons was toggled with them). While a scroll
-- area is drawn, every hit test is cut to the part of the rect that shows.
local hit_clip = nil            -- { x0, y0, x1, y1 } or nil (no scroll area)

local function visible_rect(pmin, pmax)
    local c = hit_clip
    if not c then return pmin, pmax end
    local x0, y0 = math.max(pmin.x, c[1]), math.max(pmin.y, c[2])
    local x1, y1 = math.min(pmax.x, c[3]), math.min(pmax.y, c[4])
    if x1 <= x0 or y1 <= y0 then return nil end
    return vec2.new(x0, y0), vec2.new(x1, y1)
end

local function hovered(win, pmin, pmax)
    local a, b = visible_rect(pmin, pmax)
    return a ~= nil and win:is_mouse_hovering_rect(a, b) == true
end

local function clicked(win, pmin, pmax)
    pmin, pmax = visible_rect(pmin, pmax)
    if not pmin then return false end
    if win:is_rect_clicked(pmin, pmax) then
        pcall(function()
            win:is_mouse_hovering_rect_block_movement(pmin, pmax)
        end)
        return true
    end
    return false
end

local function block_drag(win, pmin, pmax)
    pmin, pmax = visible_rect(pmin, pmax)
    if not pmin then return end
    pcall(function()
        win:is_mouse_hovering_rect_block_movement(pmin, pmax)
    end)
end

local function resolve_bool(elem)
    if not elem then
        return false
    end
    local state = safe(function()
        return elem:get_state()
    end)
    if type(state) == "boolean" then
        return state
    end
    state = safe(function()
        return elem:get()
    end)
    return state == true
end

local function resolve_number(elem, fallback)
    if not elem then
        return fallback
    end
    local value = safe(function()
        return elem:get()
    end)
    if type(value) == "number" then
        return value
    end
    return fallback
end

local function resolve_text(elem)
    if not elem then
        return ""
    end
    local text = safe(function()
        return elem:get_text()
    end)
    if type(text) == "string" then
        return text
    end
    text = safe(function()
        return elem:get()
    end)
    if type(text) == "string" then
        return text
    end
    return ""
end

local function set_bool(elem, value)
    if not elem then
        return
    end
    pcall(function()
        elem:set(value == true)
    end)
end

local function call_value(value)
    if type(value) == "function" then
        local result = safe(value)
        if result == nil then
            return ""
        end
        return tostring(result)
    end
    if value == nil then
        return ""
    end
    return tostring(value)
end

-- ---------------------------------------------------------------------------
-- Custom font / logo from mf_assets ZIP (assets_helper auto-download).
-- Logo: load_local_data -> load_texture -> core.graphics.draw_texture(..., true)
-- inside window:begin. Screen-space top_left = window:get_position() + header offset.
-- Do not use draw_local_texture here — that helper draws the background layer, so
-- logo.png lands on the game screen instead of the GUI window.
-- Font: load_local_data -> core.graphics.load_font. Never cache a failed load.
-- Empty data means the ZIP is still landing — retry next frame.
-- ---------------------------------------------------------------------------

local _assets_logged = false

-- 2.61.0: strings handed to the native texture / font loaders are KEPT.
-- Since 2.21.0 main.lua runs a garbage-collector step every frame; the logo
-- is uploaded from the Lua string's memory, and once that string had been
-- collected the logo came out blank.
local _asset_keep = {}

-- Logo steps also go to the MASTER_FARMER_ERRORS session log, so a missing
-- logo says why in a file we can read.
local function elog(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.info) == "function" then
        pcall(el.info, fmt, ...)
    end
end

local function looks_like_html(data)
    if type(data) ~= "string" or data == "" then
        return false
    end
    local prefix = string.lower(string.sub(data, 1, 80))
    if string.find(prefix, "<!doctype", 1, true) then
        return true
    end
    if string.find(prefix, "<html", 1, true) then
        return true
    end
    return false
end

local function usable_bytes(data)
    if type(data) ~= "string" or data == "" then
        return false
    end
    if looks_like_html(data) then
        return false
    end
    return true
end

local function resolve_pack_path(path)
    local normalized = string.gsub(path or "", "/", "\\")
    if normalized == "mf_assets\\logo.png" then
        return LOGO_VIRTUAL
    end
    if normalized == "mf_assets\\ManlineSlabs-pgPVy.otf" then
        return FONT_VIRTUAL
    end
    if normalized == "" then
        return LOGO_VIRTUAL
    end
    return normalized
end

local function pack_path_list(path)
    return { resolve_pack_path(path) }
end

local function load_pack_bytes(path)
    local list = pack_path_list(path)
    for i = 1, #list do
        local candidate = list[i]
        local data = safe(function()
            return assets_helper:load_local_data(candidate, "")
        end)
        if usable_bytes(data) then
            return data
        end
        data = safe(function()
            return izi.load_local_data(candidate, "")
        end)
        if usable_bytes(data) then
            return data
        end
        data = safe(function()
            return core.read_data_file(candidate)
        end)
        if usable_bytes(data) then
            return data
        end
        data = safe(function()
            return core.read_data_file(string.gsub(candidate, "\\", "/"))
        end)
        if usable_bytes(data) then
            return data
        end
    end
    return nil
end

local function load_custom_font(path, size)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    -- live stub: core.graphics.load_font font_size must be > 0 and <= 200
    if type(size) ~= "number" or size <= 0 or size > 200 then
        return nil
    end
    local data = load_pack_bytes(path)
    if not data then
        return nil
    end
    local font_id = safe(function()
        return core.graphics.load_font(data, size)
    end)
    if type(font_id) == "number" and font_id ~= 0 then
        _asset_keep["font" .. tostring(size)] = data
        return font_id
    end
    return nil
end

local function log_assets_once()
    if _assets_logged then
        return
    end
    local zip_size = safe(function()
        return core.get_data_file_size(ASSETS_ZIP_FILE)
    end) or 0
    local hashed_size = safe(function()
        return core.get_data_file_size("1789782531580V1HQ-mf_assets.zip")
    end) or 0
    local listing = safe(function()
        return core.read_dir(ASSETS_FOLDER)
    end)
    local listed = "-"
    if type(listing) == "table" then
        listed = table.concat(listing, ",")
    end
    local logo = load_pack_bytes(LOGO_VIRTUAL)
    local font = load_pack_bytes(FONT_VIRTUAL)
    if zip_size == 0 and hashed_size == 0 and not logo and not font and listed == "-" then
        return
    end
    _assets_logged = true
    ui_log(string.format(
        "[MFG] assets zip=%s hashed=%s dir=%s logo=%s font=%s",
        tostring(zip_size),
        tostring(hashed_size),
        listed,
        tostring(logo and #logo or 0),
        tostring(font and #font or 0)
    ))
end

-- ---------------------------------------------------------------------------
-- Instance
-- ---------------------------------------------------------------------------

local Menu = {}
Menu.__index = Menu

function ui.new(config)
    config = config or {}
    local self = setmetatable({}, Menu)

    self.config = config
    self.config.native_chrome = true           -- the Forever products' theme
    self.id = config.id or "sylvanas_ui_window"
    self.name = config.name or "Project"
    self.version = config.version or "1.0"
    self.subtitle = config.subtitle or ""
    self.logo = config.logo or LOGO_VIRTUAL
    self.logo_width = config.logo_width or 280
    self.logo_height = config.logo_height or 64
    self.header_text = config.header_text or ""
    self.font_path = config.font or config.font_path or FONT_VIRTUAL
    self.footer = config.footer or ""
    self.nav_style = config.nav or "top"
    self.product = config.product           -- PRODUCT SKIN: name in the header
    self.tab_groups = config.tab_groups     -- PRODUCT SKIN: tabs shown as one

    local size_w, size_h = 1100, 640
    if type(config.size) == "table" then
        size_w = config.size.w or config.size.x or size_w
        size_h = config.size.h or config.size.y or size_h
    end
    local pos_x, pos_y = 80, 180
    if type(config.position) == "table" then
        pos_x = config.position.x or pos_x
        pos_y = config.position.y or pos_y
    end

    self.width = size_w
    self.height = size_h

    self.theme = apply_theme_overrides(copy_theme(ui.default_theme()), config.theme)
    self._font_title_id = nil
    self._font_section_id = nil
    self._next_font_try = 0
    self._logo_tex = nil
    self._next_logo_try = 0
    self._ever_open = false

    self.window = core.menu.window(self.id)
    self.window:set_initial_size(vec2.new(size_w, size_h))
    self.window:set_initial_position(vec2.new(pos_x, pos_y))
    self.window:set_visibility(true)
    pcall(function()
        self.window:set_corner_rounding(self.theme.rounding or 4.0)
    end)

    self.tab_store = core.menu.slider_int(1, 32, 1, self.id .. "_active_tab")
    self.elements = {}
    self.order = {}
    self.tabs = {}
    self.tab_draw = {}
    self.tab_head = {}              -- 1.75.0: drawn ABOVE a tab's controls (fixed-position buttons)
    self._tab_head_h = {}
    self.status_items = config.status or {}
    self.actions = config.actions or {}
    self.header_hints = config.header_hints or {}
    self.on_close = config.on_close
    self.visible = true
    self.minimized = false
    self._closed = false
    self._tab_scroll = {}
    self._tab_custom_h = {}
    self._scroll_drag = nil
    self.popups = {}
    self._player_class_id = nil
    self.tools_popup_active = false
    self._dd_open = {}
    self._dd_scroll = {}

    if type(config.tabs) == "table" then
        for i = 1, #config.tabs do
            local tab = config.tabs[i]
            if type(tab) == "table" and tab.id then
                self.tabs[#self.tabs + 1] = {
                    id = tab.id,
                    label = tab.label or tab.id,
                }
            elseif type(tab) == "string" then
                self.tabs[#self.tabs + 1] = { id = tab, label = tab }
            end
        end
    end

    return self
end

function Menu:retry_font()
    if type(self.font_path) ~= "string" or self.font_path == "" then
        return
    end
    if self._font_title_id and self._font_section_id then
        return
    end
    local now = core.time()
    if type(now) == "number" and now < (self._next_font_try or 0) then
        return
    end
    self._next_font_try = (type(now) == "number" and now or 0) + 0.50

    local title_size = self.theme.header_font_size or 18
    local section_size = self.theme.section_font_size or 18
    if not self._font_title_id then
        local loaded_title = load_custom_font(self.font_path, title_size)
        if loaded_title then
            self._font_title_id = loaded_title
            self.theme.font_title = loaded_title
        end
    end
    if not self._font_section_id then
        local loaded_section = load_custom_font(self.font_path, section_size)
        if loaded_section then
            self._font_section_id = loaded_section
            self.theme.font_section = loaded_section
        end
    end
end

---Cache a GPU texture from ZIP / scripts_data bytes. Failures are not sticky.
-- LOGO (2.60.0). The texture id was only kept when type(id) == "number";
-- whatever else the native hands back was thrown away every half second and
-- the logo never drew. Any non-nil id is kept now (as FB_Fury does), and a
-- load that fails says why, once.
local _logo_warned = {}
local function logo_warn(key, text)
    if _logo_warned[key] then return end
    _logo_warned[key] = true
    ui_log("[Auto BG] Logo: " .. text)
    elog("logo: %s", text)
end

-- ---------------------------------------------------------------------------
-- MASTER FARMER BANNER (header logo). Downloaded once from the Master Farmer
-- artwork repo (the launcher's own source) and cached in scripts_data next to
-- the launcher's artwork; the mf_assets zip logo is only the fallback.
-- ---------------------------------------------------------------------------
-- The game emblem (left of the banner) comes the same way: icon_forever.png
-- on WoW Forever, icon_retail.png on every other client.
local ART_URL = "https://raw.githubusercontent.com/L333T/master-farmer-assets/main/gui/"
local BANNER_DIR = "master_farmer/gui_v3"
local remote_art = {}      -- file name -> { bytes, asked }

local function art_bytes(name)
    local r = remote_art[name]
    if not r then
        r = { bytes = nil, asked = false }
        remote_art[name] = r
    end
    if r.bytes then return r.bytes end
    local path = BANNER_DIR .. "/" .. name
    local cached = safe(function() return core.read_data_file(path) end)
    if usable_bytes(cached) and #cached > 1000 then
        r.bytes = cached
        return cached
    end
    if not r.asked and type(core.http_get) == "function" then
        r.asked = true
        -- audit F5: the download (and the file write in its callback) is queued
        -- for the update tick, never sent from the render pass
        ui.defer(function()
            pcall(core.http_get, ART_URL .. name, function(code, _, data)
                if tonumber(code) ~= 200 or not usable_bytes(data) then return end
                r.bytes = data
                pcall(core.create_data_folder, "master_farmer")
                pcall(core.create_data_folder, BANNER_DIR)
                -- write_data_file appends: only write into a file create_data_file has just emptied
                local okc, created = pcall(core.create_data_file, path)
                if okc and created == true then
                    pcall(core.write_data_file, path, data)
                elseif not r.save_reported then
                    r.save_reported = true
                    ui_log_error("[Auto BG] artwork not cached: could not create " .. path)
                end
            end)
        end)
    end
    return nil
end

local function banner_bytes()
    return art_bytes("logo_master_farmer.png")
end

--- The emblem for this client: Forever, else retail.
local function game_icon_name()
    local mf = MASTER_FARMER     -- the launcher puts it in the plugin environment
    if type(mf) == "table" and mf.version_id == "forever" then return "icon_forever.png" end
    -- audit V2: gamever.lua is the only version reader (is_forever also knows the beta)
    local okg, gamever = pcall(require, "gamever")
    if okg and type(gamever) == "table" and gamever.is_forever() then return "icon_forever.png" end
    return "icon_retail.png"
end

--- The game emblem as a texture (cached once it decodes).
local game_icon = { tex = nil, next_try = 0 }
local function game_icon_tex()
    if game_icon.tex then return game_icon.tex end
    local now = safe(core.time) or 0
    if now < game_icon.next_try then return nil end
    game_icon.next_try = now + 0.5
    local bytes = art_bytes(game_icon_name())
    if not bytes then return nil end
    local id = nil
    local ok = pcall(function() id = core.graphics.load_texture(bytes) end)
    if ok and id ~= nil then
        _asset_keep.game_icon = bytes
        game_icon.tex = id
    end
    return game_icon.tex
end

--- Draw the game emblem at window-local (x, y), `size` square.
local function draw_game_icon(win, x, y, size)
    local id = game_icon_tex()
    if id == nil or size < 4 then return false end
    local sx, sy = x, y
    local origin = safe(function() return win:get_position() end)
    if origin and type(origin.x) == "number" and type(origin.y) == "number" then
        sx, sy = origin.x + x, origin.y + y
    end
    local pos = vec2.new(sx, sy)
    local tint = color.white(255)
    local ok = pcall(function() core.graphics.draw_texture(id, pos, size, size, tint, true) end)
    if not ok then
        ok = pcall(function() core.graphics.draw_texture_rect(id, pos, size, size, 0, 0, 1, 1, tint, true) end)
    end
    return ok
end

function Menu:ensure_logo()
    if self._logo_tex and self._logo_tex.id ~= nil then
        return self._logo_tex
    end
    local now = core.time()
    if type(now) == "number" and now < (self._next_logo_try or 0) then
        return nil
    end
    -- 3.0.0: back off - 0.5 s for the first 20 tries, then every 10 s
    self._logo_tries = (self._logo_tries or 0) + 1
    self._next_logo_try = (type(now) == "number" and now or 0) + ((self._logo_tries <= 20) and 0.50 or 10)

    local bytes = banner_bytes()
    if not bytes and not self.config.native_chrome then bytes=load_pack_bytes(resolve_pack_path(self.logo)) end
    if type(bytes) ~= "string" then
        logo_warn("read", "could not read " .. tostring(resolve_pack_path(self.logo))
            .. " from scripts_data (assets pack not downloaded yet?) - retrying.")
        return nil
    end

    local tex_id, w, h = nil, nil, nil
    local ok = pcall(function()
        tex_id, w, h = core.graphics.load_texture(bytes)
    end)
    if not ok or tex_id == nil then
        logo_warn("decode", string.format("core.graphics.load_texture rejected the %d-byte image - retrying.", #bytes))
    end
    if ok and tex_id ~= nil then
        _asset_keep.logo = bytes
        elog("logo: texture loaded - id %s (%s), %sx%s, %d bytes",
            tostring(tex_id), type(tex_id), tostring(w), tostring(h), #bytes)
        self._logo_tex = {
            bytes = bytes,
            id = tex_id,
            w = (type(w) == "number" and w > 0) and w or self.logo_width,
            h = (type(h) == "number" and h > 0) and h or self.logo_height,
        }
        return self._logo_tex
    end
    return nil
end

---Draw logo.png on the current window draw list, not the screen background.
---core.graphics.draw_texture always takes a screen-space top_left; is_for_window
---true only selects the window draw list. Header lx/ly are window-local, so they
---must be offset by win:get_position() or the PNG appears on the game screen.
function Menu:draw_logo_texture(win, lx, ly, dw, dh)
    if type(dw) ~= "number" or type(dh) ~= "number" or dw < 1 or dh < 1 then
        return false
    end
    if not self.config.native_chrome then log_assets_once() end

    local logo = self:ensure_logo()
    if not logo or logo.id == nil then
        return false
    end

    local sx, sy = lx, ly
    local origin = safe(function()
        return win:get_position()
    end)
    if origin and type(origin.x) == "number" and type(origin.y) == "number" then
        sx = origin.x + lx
        sy = origin.y + ly
    end

    local pos = vec2.new(sx, sy)
    local tint = color.white(255)
    local ok = pcall(function()
        core.graphics.draw_texture(logo.id, pos, dw, dh, tint, true)
    end)
    if not ok then
        -- The call FB_Fury draws its window logo with.
        ok = pcall(function()
            core.graphics.draw_texture_rect(logo.id, pos, dw, dh, 0, 0, 1, 1, tint, true)
        end)
        if not ok then
            logo_warn("draw", "draw_texture and draw_texture_rect both failed.")
        end
    end
    if ok and not _logo_warned.first_draw then
        _logo_warned.first_draw = true
        elog("logo: first draw at %.0f,%.0f size %dx%d", sx, sy, dw, dh)
    end
    return ok == true
end

local function store_element(self, kind, id, element, opts)
    opts = opts or {}
    local record = {
        kind = kind,
        id = id,
        element = element,
        label = opts.label or id,
        tooltip = opts.tooltip,
        tab = opts.tab,
        min = opts.min,
        max = opts.max,
        items = opts.items,
        width = opts.width,
        style = opts.style,
        on_click = opts.on_click,
        column = opts.column or 1,
        class_id = opts.class_id,
        race_id = opts.race_id,
        spell = opts.spell,
        -- A function: the control is only shown while it returns true
        -- (e.g. the Eat / Drink sliders only while Eat / Drink is ticked).
        visible_if = type(opts.visible_if) == "function" and opts.visible_if or nil,
        skip_draw = opts.skip_draw == true,
    }
    self.elements[id] = record
    self.order[#self.order + 1] = record
    return element
end

--- Register an element the product created itself (core.menu.*), so its saved
--- id and value stay as they are. kind: checkbox / slider_int / text_input ...
function Menu:adopt(kind, id, element, opts)
    opts = opts or {}
    return store_element(self, kind, id, element, opts)
end

function Menu:checkbox(id, default_value, opts)
    opts = opts or {}
    local element = core.menu.checkbox(default_value == true, id)
    return store_element(self, "checkbox", id, element, opts)
end

function Menu:slider_int(id, min_value, max_value, default_value, opts)
    opts = opts or {}
    opts.min = min_value
    opts.max = max_value
    local element = core.menu.slider_int(min_value, max_value, default_value, id)
    return store_element(self, "slider_int", id, element, opts)
end

function Menu:slider_float(id, min_value, max_value, default_value, opts)
    opts = opts or {}
    opts.min = min_value
    opts.max = max_value
    local element = core.menu.slider_float(min_value, max_value, default_value, id)
    return store_element(self, "slider_float", id, element, opts)
end

function Menu:text_input(id, save_input, opts)
    opts = opts or {}
    local element = core.menu.text_input(id, save_input ~= false)
    return store_element(self, "text_input", id, element, opts)
end

function Menu:combobox(id, default_index, items, opts)
    opts = opts or {}
    opts.items = items or {}
    local element = core.menu.combobox(default_index or 1, id)
    return store_element(self, "combobox", id, element, opts)
end

function Menu:keybind(id, default_key, initial_toggle, opts)
    opts = opts or {}
    local element = core.menu.keybind(default_key, initial_toggle == true, id)
    return store_element(self, "keybind", id, element, opts)
end

function Menu:button(id, opts)
    opts = opts or {}
    local element = core.menu.button(id)
    return store_element(self, "button", id, element, opts)
end

function Menu:element(id)
    local record = self.elements[id]
    return record and record.element or nil
end

function Menu:get(id)
    local record = self.elements[id]
    if not record or not record.element then
        return nil
    end
    if record.kind == "checkbox" or record.kind == "keybind" then
        return resolve_bool(record.element)
    end
    if record.kind == "text_input" then
        return resolve_text(record.element)
    end
    return resolve_number(record.element, nil)
end

function Menu:set(id, value)
    local record = self.elements[id]
    if not record or not record.element then
        return
    end
    if record.kind == "checkbox" then
        set_bool(record.element, value)
        return
    end
    pcall(function()
        record.element:set(value)
    end)
end

function Menu:set_combobox_items(id, items)
    local record = self.elements[id]
    if not record then
        return
    end
    record.items = items or {}
    pcall(function()
        record.element:set_items(record.items)
    end)
end

--- The order of a tab's rows: control ids, with "#Text" for a heading.
function Menu:set_layout(tab_id, entries)
    self.layouts = self.layouts or {}
    self.layouts[tab_id] = entries
end

--- The rows a tab draws, in order: control records and { kind = "heading" }.
function Menu:tab_rows(tab_id)
    local rows, placed = {}, {}
    local function visible(record)
        return record.tab == tab_id and not record.skip_draw and self:control_visible(record)
    end
    local layout = self.layouts and self.layouts[tab_id]
    if layout then
        local heading = nil
        for _, entry in ipairs(layout) do
            if entry:sub(1, 1) == "#" then
                heading = entry:sub(2)
            else
                local record = self.elements[entry]
                if record then
                    placed[record] = true
                    if visible(record) then
                        if heading then rows[#rows + 1] = { kind = "heading", label = heading } end
                        heading = nil
                        rows[#rows + 1] = record
                    end
                end
            end
        end
    end
    for i = 1, #self.order do
        local record = self.order[i]
        if not placed[record] and visible(record) then rows[#rows + 1] = record end
    end
    return rows
end

local HEADING_H = 20

function Menu:on_tab(tab_id, fn)
    self.tab_draw[tab_id] = fn
end

--- 1.75.0: a block drawn at the TOP of a tab, before its controls. fn(win, x, y, w, h, menu) returns the
--- height it used. The Questing tab's buttons (Skip Goal, Vendor ...) used to be drawn after the tab's
--- controls, so they sat below the visible part of the panel (user: "the Vendor button isn't shown").
function Menu:on_tab_head(tab_id, fn)
    self.tab_head[tab_id] = fn
end

function Menu:set_player_class(class_id)
    if type(class_id) == "number" then
        self._player_class_id = class_id
    end
end

--- Racials are per race, so a racial control carries race_id the same way a
--- class spell carries class_id. Without this every race's racials would show
--- on every character.
function Menu:set_player_race(race_id)
    if type(race_id) == "number" then
        self._player_race_id = race_id
    end
end

function Menu:player_race()
    return self._player_race_id
end

function Menu:player_class()
    return self._player_class_id
end

function Menu:control_visible(record)
    if type(record) ~= "table" then
        return false
    end
    if record.tab == nil then
        return false
    end
    if type(record.class_id) == "number" then
        if self._player_class_id ~= record.class_id then
            return false
        end
    end
    if type(record.race_id) == "number" then
        if self._player_race_id ~= record.race_id then
            return false
        end
    end
    if record.spell ~= nil then
        if not spellbook.ready() then
            return false
        end
        if not spellbook.spell_known(record.spell) then
            return false
        end
    end
    if record.visible_if then
        local ok, show = pcall(record.visible_if)
        if not ok or show ~= true then
            return false
        end
    end
    return true
end

---Themed child window (Barney popup-window pattern). Unique id per plugin version.
function Menu:add_popup(spec)
    spec = spec or {}
    if type(spec.id) ~= "string" or spec.id == "" then
        return nil
    end
    local width = spec.w or spec.width or 420
    local height = spec.h or spec.height or 480
    local px = spec.x or 870
    local py = spec.y or 48
    local win_id = self.id .. "_popup_" .. spec.id
    local win = core.menu.window(win_id)
    win:set_initial_size(vec2.new(width, height))
    -- Sub-window position is relative to the parent window.
    win:set_initial_position(vec2.new(px, py))
    pcall(function()
        win:set_visibility(false)
    end)
    pcall(function()
        win:set_corner_rounding(self.theme.rounding or 4.0)
    end)
    local popup = {
        id = spec.id,
        title = spec.title or spec.id,
        tab = spec.tab or spec.id,
        width = width,
        height = height,
        window = win,
        open = false,
        ever_open = false,
        on_open = spec.on_open,
    }
    self.popups[#self.popups + 1] = popup
    return popup
end

function Menu:find_popup(id)
    for i = 1, #self.popups do
        if self.popups[i].id == id then
            return self.popups[i]
        end
    end
    return nil
end

function Menu:open_popup(id)
    -- Existing Vendor shortcuts now select its main tab, preserving callers.
    if id=="vendor" then
        for index,tab in ipairs(self.tabs) do
            if tab.id==id then
                self.tab_store:set(index)
                self:close_popups()
                return
            end
        end
    end
    local popup = self:find_popup(id)
    if not popup then
        return
    end
    popup.open = true
    pcall(function()
        popup.window:set_visibility(true)
    end)
    pcall(function()
        popup.window:set_focus()
    end)
    if type(popup.on_open) == "function" then
        pcall(popup.on_open)
    end
end

function Menu:close_popup(id)
    local popup = self:find_popup(id)
    if not popup then
        return
    end
    popup.open = false
    pcall(function()
        popup.window:set_visibility(false)
    end)
end

function Menu:close_popups()
    for i = 1, #self.popups do
        local popup = self.popups[i]
        popup.open = false
        pcall(function()
            popup.window:set_visibility(false)
        end)
    end
end

function Menu:is_popup_open(id)
    local popup = self:find_popup(id)
    return popup ~= nil and popup.open == true
end

--- Hit tests for rows a tab draws itself: they respect the scroll area.
function Menu:rect_hovered(win, pmin, pmax)
    return hovered(win, pmin, pmax)
end

function Menu:block_rect_drag(win, pmin, pmax)
    block_drag(win, pmin, pmax)
end

function Menu:rect_clicked(win, pmin, pmax)
    local a, b = visible_rect(pmin, pmax)
    return a ~= nil and win:is_rect_clicked(a, b) == true
end

---Example-style hover/click rect, painted with the BLIZZ gold theme.
function Menu:draw_launcher(win, x, y, w, h, label)
    local t = self.theme
    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + w, y + h)
    local is_hover = hovered(win, pmin, pmax)
    local fill = is_hover and t.bg_tab_hover or t.bg_tab
    local border = is_hover and t.border_header or t.border_panel
    draw_rect(win, pmin, pmax, fill, border, t.rounding, 1.0)
    local text = label or ""
    local sz = size_of_font(win, t.font_small, t.small_font_size, text)
    draw_text(
        win,
        t.font_small,
        vec2.new(x + math.floor((w - sz.x) * 0.5), y + math.floor((h - sz.y) * 0.5)),
        t.text_header,
        text,
        t.small_font_size
    )
    block_drag(win, pmin, pmax)
    return clicked(win, pmin, pmax)
end

---Themed dropdown (custom window; core.menu.combobox does not paint inside these popups).
function Menu:draw_dropdown(win, id, x, y, width, label, items, index)
    items = items or {}
    if type(index) ~= "number" or index < 1 then
        index = 1
    end
    if #items > 0 and index > #items then
        index = #items
    end
    self._dd_open = self._dd_open or {}
    self._dd_scroll = self._dd_scroll or {}
    local t = self.theme
    local now = izi.now()
    draw_text(win, t.font_small, vec2.new(x, y), t.text_secondary, label or "", t.small_font_size)
    local fy = y + 16
    local fh = 30
    local pmin = vec2.new(x, fy)
    local pmax = vec2.new(x + width, fy + fh)
    local is_hover = hovered(win, pmin, pmax)
    local is_open = self._dd_open[id] == true
    local painted = pcall(function()
        win:render_dropdown_field(
            pmin,
            pmax,
            t.bg_input,
            t.bg_tab_hover,
            t.border_header,
            t.rounding or 4.0,
            is_hover and 1.0 or 0.0,
            is_open and 1.0 or 0.0,
            now,
            1.0
        )
    end)
    if painted ~= true then
        local fill = is_hover and t.bg_tab_hover or t.bg_input
        local border = is_open and t.border_header or t.border_panel
        draw_rect(win, pmin, pmax, fill, border, t.rounding, 1.0)
    end
    local shown = items[index] or "(no paths)"
    local text_sz = size_of_font(win, t.font_small, t.small_font_size, shown)
    local max_text_w = width - 28
    if text_sz.x > max_text_w then
        shown = ui.cut_text(shown, function(s)
            return size_of_font(win, t.font_small, t.small_font_size, s).x <= max_text_w
        end)
    end
    draw_text(
        win,
        t.font_small,
        vec2.new(x + 10, fy + math.floor((fh - text_sz.y) * 0.5)),
        t.text_header,
        shown,
        t.small_font_size
    )
    local chev = is_open and "^" or "v"
    local chev_sz = size_of_font(win, t.font_small, t.small_font_size, chev)
    draw_text(
        win,
        t.font_small,
        vec2.new(x + width - chev_sz.x - 10, fy + math.floor((fh - chev_sz.y) * 0.5)),
        t.text_header,
        chev,
        t.small_font_size
    )
    block_drag(win, pmin, pmax)
    if clicked(win, pmin, pmax) then
        if is_open then
            self._dd_open[id] = false
        else
            for key, _ in pairs(self._dd_open) do
                self._dd_open[key] = false
            end
            self._dd_open[id] = true
            self._dd_scroll[id] = 0
        end
        is_open = self._dd_open[id] == true
    end
    if self._dd_open[id] == true then
        local vis = 18
        if vis > #items then
            vis = #items
        end
        if vis < 1 then
            vis = 1
        end
        local row_h = 24
        local list_h = vis * row_h + 8
        local pop_pos = vec2.new(x, fy + fh + 2)
        local outer_clip = hit_clip
        local still = win:begin_popup(
            t.bg_window,
            t.border_window,
            vec2.new(width, list_h),
            pop_pos,
            false,
            false,
            function()
                hit_clip = nil
                if #items == 0 then
                    draw_text(win, t.font_small, vec2.new(8, 8), t.text_secondary, "(no paths)", t.small_font_size)
                    return
                end
                local scroll = self._dd_scroll[id] or 0
                if scroll < 0 then
                    scroll = 0
                end
                local max_scroll = #items - vis
                if max_scroll < 0 then
                    max_scroll = 0
                end
                local wheel = safe(function()
                    return core.get_mouse_wheel_delta()
                end)
                if type(wheel) == "number" and wheel ~= 0 then
                    local step = wheel
                    if math.abs(step) >= 10 then
                        step = step / 120
                    end
                    scroll = scroll - math.floor(step)
                end
                if scroll < 0 then
                    scroll = 0
                end
                if scroll > max_scroll then
                    scroll = max_scroll
                end
                self._dd_scroll[id] = scroll
                local row_y = 4
                local last = scroll + vis
                if last > #items then
                    last = #items
                end
                for i = scroll + 1, last do
                    local name = items[i] or ""
                    if self:draw_launcher(win, 4, row_y, width - 8, row_h - 2, name) then
                        index = i
                        self._dd_open[id] = false
                    end
                    row_y = row_y + row_h
                end
            end
        )
        if still ~= true then
            self._dd_open[id] = false
        end
        hit_clip = outer_clip
    end
    return index, fy + fh + 8
end

---Inline begin_popup (closes on outside click). Used from Mode as a panel picker.
function Menu:draw_panel_picker_popup(win, pos)
    if self.tools_popup_active ~= true then
        return
    end
    local t = self.theme
    local size = vec2.new(250, 210)
    local start = pos or vec2.new(24, 90)
    local still_open = win:begin_popup(
        t.bg_window,
        t.border_window,
        size,
        start,
        false,
        false,
        function()
            local title = "Open Panel"
            local title_x = safe(function()
                return win:get_text_centered_x_pos(title)
            end) or 70
            pcall(function()
                win:add_menu_element_pos_offset(vec2.new(title_x, 8))
                win:add_text_on_dynamic_pos(t.text_header, title)
                win:add_separator(6.0, 6.0, 6.0, 0.0, t.border_window)
            end)
            local items = {
                { id = "path", label = "Load Profile" },
                { id = "quest", label = "Quests" },
                { id = "vendor", label = "Vendor" },
                { id = "grind", label = "Grind" },
            }
            local row_y = 44
            for i = 1, #items do
                if self:draw_launcher(win, 16, row_y, 218, 32, items[i].label) then
                    self:open_popup(items[i].id)
                    self.tools_popup_active = false
                end
                row_y = row_y + 38
            end
        end
    )
    if still_open ~= true then
        self.tools_popup_active = false
    end
end

function Menu:set_status(items)
    self.status_items = items or {}
end

function Menu:set_actions(items)
    self.actions = items or {}
end

function Menu:set_tabs(tabs)
    self.tabs = {}
    if type(tabs) ~= "table" then
        return
    end
    for i = 1, #tabs do
        local tab = tabs[i]
        if type(tab) == "table" and tab.id then
            self.tabs[#self.tabs + 1] = {
                id = tab.id,
                label = tab.label or tab.id,
            }
        end
    end
end

function Menu:active_tab()
    local index = resolve_number(self.tab_store, 1)
    if index < 1 then
        index = 1
    end
    if index > #self.tabs and #self.tabs > 0 then
        index = #self.tabs
    end
    local tab = self.tabs[index]
    return tab and tab.id or nil, index
end

function Menu:set_active_tab(tab_id)
    for i = 1, #self.tabs do
        if self.tabs[i].id == tab_id then
            pcall(function()
                self.tab_store:set(i)
            end)
            return
        end
    end
end

-- ---------------------------------------------------------------------------
-- Layout
-- ---------------------------------------------------------------------------

function Menu:layout_metrics(win)
    local t = self.theme
    local size = safe(function()
        return win:get_size()
    end)
    local w = (size and size.x) or self.width
    local h = (size and size.y) or self.height
    local left = t.left_margin
    local header_h = t.header_height
    local footer_h = t.footer_height
    local nav_h = t.nav_height
    local nav_w = t.nav_width
    local top_nav = self.nav_style ~= "left"
    local content_x = left
    local content_y = header_h + (top_nav and (nav_h + 10) or 10)
    if not top_nav then
        content_x = left + nav_w + t.panel_gap
    end
    local content_w = w - content_x - left
    local content_h = h - content_y - footer_h - 8
    return {
        w = w,
        h = h,
        left = left,
        header_h = header_h,
        footer_h = footer_h,
        nav_h = nav_h,
        nav_w = nav_w,
        top_nav = top_nav,
        content_x = content_x,
        content_y = content_y,
        content_w = content_w,
        content_h = content_h,
    }
end

-- ---------------------------------------------------------------------------
-- Chrome
-- ---------------------------------------------------------------------------

function Menu:draw_header(win, m)
    local t = self.theme
    local pmin = vec2.new(0, 0)
    local pmax = vec2.new(m.w, m.header_h)
    draw_rect(win, pmin, pmax, t.bg_header, t.border_header, 0.0, t.border_thickness)

    if self.config.native_chrome then
        local logo_w,logo_h=300,98
        self:draw_logo_texture(win,math.floor((m.w-logo_w)/2),6,logo_w,logo_h)
        draw_text(win,t.font,vec2.new(t.left_margin,20),t.text_header,"MASTER FARMER",20)
        draw_text(win,t.font_small,vec2.new(t.left_margin,49),t.text_secondary,"Auto BG / "..self.version,16)
        local name=self.product or self.subtitle
        local title_size=size_of_font(win,t.font,18,name)
        draw_text(win,t.font,vec2.new((m.w-title_size.x)/2,108),t.text_header,name,18)
        for i,hint in ipairs(self.header_hints) do
            draw_text(win,t.font_small,vec2.new(m.w-280,14+(i-1)*23),t.text_secondary,hint.key.."  "..hint.command,15)
        end
        return
    end
    local pad = t.left_margin
    local tag = self.header_text
    if type(tag) ~= "string" or tag == "" or tag == "MASTER FARMER" then
        tag = self.subtitle
    end
    if type(tag) ~= "string" or tag == "" then
        tag = self.name
    end
    if tag == "MASTER FARMER" then
        tag = self.subtitle ~= "" and self.subtitle or ""
    end
    if tag ~= "" then
        draw_text(win, t.font_small, vec2.new(pad, 18), t.text_secondary, tag, t.small_font_size)
    end

    local title = "MASTER FARMER"
    local title_font = t.font_title or t.font_big
    local title_size = t.header_font_size
    local title_sz = size_of_font(win, title_font, title_size, title)
    local tx = math.floor((m.w - title_sz.x) * 0.5)
    local ty = math.floor((m.header_h - title_sz.y) * 0.5)
    draw_text(win, title_font, vec2.new(tx, ty), t.text_header, title, title_size)
end

function Menu:draw_nav(win, m)
    local t = self.theme
    local active_id = self:active_tab()
    local y = m.header_h + 6
    local x = t.left_margin
    local gap = 8
    local slots = math.max(6, #self.tabs)
    local avail = m.w - (t.left_margin * 2) - ((slots - 1) * gap)
    local tab_w = math.floor(avail / slots)
    if tab_w < 48 then
        tab_w = 48
    end
    for i = 1, slots do
        local tab = self.tabs[i]
        local pmin = vec2.new(x, y)
        local pmax = vec2.new(x + tab_w, y + t.nav_height)
        local fill = t.bg_tab
        local border = t.border_tab
        local text_col = t.text_secondary
        local label = ""
        if tab then
            label = tab.label or ""
            local is_active = tab.id == active_id
            local is_hover = hovered(win, pmin, pmax)
            if is_active then
                fill = t.bg_tab_active
                border = t.accent
                text_col = t.text_primary
            elseif is_hover then
                fill = t.bg_tab_hover
                text_col = t.text_primary
            end
            block_drag(win, pmin, pmax)
            if clicked(win, pmin, pmax) then
                pcall(function()
                    self.tab_store:set(i)
                end)
            end
        end
        draw_rect(win, pmin, pmax, fill, border, t.rounding, 1.0)
        if label ~= "" then
            local sz = size_of_font(win, t.font, t.normal_font_size, label)
            local tx = x + math.floor((tab_w - sz.x) * 0.5)
            local ty = y + math.floor((t.nav_height - sz.y) * 0.5)
            draw_text(win, t.font, vec2.new(tx, ty), text_col, label, t.normal_font_size)
        end
        x = x + tab_w + gap
    end
end

function Menu:draw_panel(win, x, y, w, h, title)
    local t = self.theme
    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + w, y + h)
    draw_rect(win, pmin, pmax, t.bg_panel, t.border_panel, t.rounding, 1.0)

    if title and title ~= "" then
        local head_h = 28
        local head_max = vec2.new(x + w, y + head_h)
        pcall(function()
            win:render_section_header(
                pmin,
                head_max,
                t.bg_panel_alt,
                t.bg_panel,
                t.text_header,
                1.0,
                t.rounding,
                0.0,
                0.0,
                core.time(),
                1.0
            )
        end)
        local sz = size_of_font(win, t.font_section, t.section_font_size, title)
        local ty = y + math.floor((head_h - sz.y) * 0.5)
        draw_text(win, t.font_section, vec2.new(x + 10, ty), t.text_header, title, t.section_font_size)
        win:render_line(vec2.new(x + 8, y + head_h), vec2.new(x + w - 8, y + head_h), t.border_panel, 1.0)
        return y + head_h + 8
    end
    return y + 10
end

-- 2026-10-28 (user: "GUI options not showing, GUI window size is too small to
-- show all settings" -> "Scroll both panels"): the window is pinned to the
-- artwork (mf_skin.fit + force_window_size, NO_RESIZE: 1260 x 703 at 1080p), so
-- a panel cannot grow to fit its content. The left panel has always scrolled
-- (draw_tab_scroll_area); this one drew its rows from inner_y downwards with no
-- clamp and no scroll, so anything past the panel height was drawn outside it.
-- Same machinery as the left panel now - wheel, thumb, clip - under its own key.
local STATUS_SCROLL = "__status"

function Menu:draw_status(win, x, y, w, h, title)
    local inner_y = self:draw_panel(win, x, y, w, h, title or "Status")
    local t = self.theme
    local row_h = 22
    local bar_w = 8
    local view_y = inner_y + 6
    local view_h = (y + h) - view_y - 6
    local view_w = w - bar_w - 4
    local rows = 0
    local shown = {}
    for i = 1, #self.status_items do
        local item = self.status_items[i]
        if type(item) == "table" and (type(item.shown) ~= "function" or safe(item.shown) ~= false) then
            shown[#shown + 1] = item
            rows = rows + 1
        end
    end
    local max_scroll = math.max(0, (rows * row_h) - view_h)
    local scroll = self._tab_scroll[STATUS_SCROLL] or 0

    local pmin = vec2.new(x, view_y)
    local pmax = vec2.new(x + w, view_y + view_h)
    block_drag(win, pmin, pmax)
    if hovered(win, pmin, pmax) and self._scroll_drag ~= STATUS_SCROLL then
        local wheel = safe(function()
            return core.get_mouse_wheel_delta()
        end)
        if type(wheel) == "number" and wheel ~= 0 then
            local step = wheel
            if math.abs(step) >= 10 then
                step = step / 120
            end
            scroll = scroll - (step * 36)
        end
    end
    if scroll < 0 then scroll = 0 end
    if scroll > max_scroll then scroll = max_scroll end
    if max_scroll > 0 then
        scroll = self:draw_scroll_thumb(win, x + w - bar_w, view_y, bar_w, view_h, scroll, max_scroll, STATUS_SCROLL)
            or scroll
        if scroll < 0 then scroll = 0 end
        if scroll > max_scroll then scroll = max_scroll end
    end
    self._tab_scroll[STATUS_SCROLL] = scroll

    local clipped = pcall(function()
        win:push_clip_rect(vec2.new(x, view_y), vec2.new(x + view_w, view_y + view_h), true)
    end)
    local row_y = view_y - scroll
    for i = 1, #shown do
        local item = shown[i]
        do
            local label = tostring(item.label or item.key or "")
            local value = call_value(item.value)
            local value_color = item.color
            if type(value_color) == "function" then
                value_color = safe(value_color)
            end
            if not value_color then
                value_color = t.text_primary
            end
            local label_sz = size_of_font(win, t.font_small, t.small_font_size, label)
            local value_sz = size_of_font(win, t.font_small, t.small_font_size, value)
            -- 1.2.198: a long value ran left over its label
            local full, room = value, view_w - 6 - 12 - label_sz.x - 12
            if value_sz.x > room then
                local cut = value
                repeat
                    cut = cut:gsub("[%z\1-\127\194-\244][\128-\191]*$", "")
                    value = cut .. "..."
                    value_sz = size_of_font(win, t.font_small, t.small_font_size, value)
                until value_sz.x <= room or cut == ""
            end
            local ty = row_y + math.floor((row_h - label_sz.y) * 0.5)
            if value ~= full and row_y >= view_y and row_y + row_h <= view_y + view_h
                and hovered(win, vec2.new(x, row_y), vec2.new(x + view_w, row_y + row_h)) then
                pcall(function() win:render_tooltip_text_only(full, t.text_primary) end)
            end
            draw_text(win, t.font_small, vec2.new(x + 12, ty), t.text_secondary, label, t.small_font_size)
            draw_text(win, t.font_small, vec2.new(x + view_w - 6 - value_sz.x, ty), value_color, value, t.small_font_size)
            row_y = row_y + row_h
        end
    end
    if clipped then
        pcall(function()
            win:pop_clip_rect()
        end)
    end
end

-- ============================================================================
-- DEFERRED CLICKS (3.0.0)
-- ============================================================================
-- Every click handler runs on the UPDATE tick, never inside the render pass:
-- a game call made while drawing can take WoW Forever down (Sentinel docs),
-- and Start / Stop / Save / toggles all reach the game. A click is queued here
-- and Menu:run_deferred() (called first thing on each update) carries it out.
local deferred = {}

--- Queue `fn` for the next update tick (render-safe).
function Menu:defer(fn)
    if type(fn) == "function" and #deferred < 32 then deferred[#deferred + 1] = fn end
end

--- audit F5: the same queue for work a render-pass lookup must not do itself
--- (an http_get, a data-file write) - run on the next update tick.
function ui.defer(fn)
    Menu.defer(nil, fn)
end

--- Run the queued clicks (update callback only).
function Menu:run_deferred()
    if #deferred == 0 then return end
    local list = deferred
    deferred = {}
    for i = 1, #list do pcall(list[i]) end
end

function Menu:draw_action(win, spec, x, y, w, h)
    local t = self.theme
    local style = spec.style or "neutral"
    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + w, y + h)
    local is_hover = hovered(win, pmin, pmax)
    local base = t.button_neutral
    local elev = t.button_neutral_hi
    local accent = t.border_panel
    if style == "start" or style == "primary" then
        base = t.button_start
        elev = t.button_start_hi
        accent = t.success
    elseif style == "pause" or style == "secondary" then
        base = t.button_pause
        elev = t.button_pause_hi
        accent = t.warning
    elseif style == "stop" or style == "danger" then
        base = t.button_stop
        elev = t.button_stop_hi
        accent = t.danger
    end
    local fill = is_hover and elev or base
    local painted = pcall(function()
        win:render_button_face(
            pmin,
            pmax,
            base,
            elev,
            accent,
            t.rounding,
            is_hover and 1.0 or 0.0,
            0.0,
            core.time(),
            1.0,
            1.0
        )
    end)
    if not painted then
        draw_rect(win, pmin, pmax, fill, accent, t.rounding, 1.0)
    end
    local label = spec.label or "Action"
    local sz = size_of_font(win, t.font_small, t.small_font_size, label)
    draw_text(win, t.font_small, vec2.new(x + math.floor((w - sz.x) * 0.5), y + math.floor((h - sz.y) * 0.5)), t.text_primary, label, t.small_font_size)
    block_drag(win, pmin, pmax)
    if clicked(win, pmin, pmax) then
        if type(spec.on_click) == "function" then
            self:defer(spec.on_click)
        end
        return true
    end
    return false
end

function Menu:draw_actions(win, x, y, w)
    if type(self.actions) ~= "table" or #self.actions == 0 then
        self.actions = {
            { label = "Start", style = "start" },
            { label = "Pause", style = "pause" },
            { label = "Stop", style = "stop" },
        }
    end
    local t = self.theme
    local gap = 10
    local count = #self.actions
    local btn_w = math.floor((w - ((count - 1) * gap)) / count)
    local btn_h = t.button_height or 34
    local ax = x
    for i = 1, count do
        self:draw_action(win, self.actions[i], ax, y, btn_w, btn_h)
        ax = ax + btn_w + gap
    end
    return y + btn_h + 6
end

function Menu:draw_footer(win, m)
    local t = self.theme
    local y = m.h - m.footer_h
    local pmin = vec2.new(0, y)
    local pmax = vec2.new(m.w, m.h)
    draw_rect(win, pmin, pmax, t.bg_header, t.border_header, 0.0, t.border_thickness)
    local text = self.footer
    if text == "" then
        text = self.name .. "  v" .. tostring(self.version)
    end
    local sz = size_of_font(win, t.font_small, t.small_font_size, text)
    local tx = math.floor((m.w - sz.x) * 0.5)
    if tx < t.left_margin then
        tx = t.left_margin
    end
    local ty = y + math.floor((m.footer_h - sz.y) * 0.5)
    draw_text(win, t.font_small, vec2.new(tx, ty), t.text_secondary, text, t.small_font_size)
end

-- ---------------------------------------------------------------------------
-- Controls
-- ---------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- SLIDER ROW (2.58.0)
-- ----------------------------------------------------------------------------
-- Native slider widgets never appeared. They draw at the window's dynamic
-- cursor (add_menu_element_pos_offset / begin_group, per the SDK's own UI
-- example), and this menu lays every control out by absolute coordinates,
-- rendering natives inside begin_window_sub_context under pcall - which
-- failed silently. Sliders are drawn here instead, with the same primitives
-- as the checkbox rows that do show, and write through the native element's
-- set() so the value is still persisted and gui.slider() still reads it.
--
-- There is no mouse-position read in this API, so the bar is SLIDER_ZONES
-- click zones: clicking anywhere on it jumps to that value. The - / + boxes
-- step finely.
local SLIDER_ZONES = 20

local function slider_value(record)
    local v = resolve_number(record.element, nil)
    if type(v) ~= "number" then
        v = tonumber(record.min) or 0
    end
    return v
end

local function slider_set(record, v)
    local lo, hi = tonumber(record.min) or 0, tonumber(record.max) or 100
    if v < lo then v = lo end
    if v > hi then v = hi end
    if record.kind == "slider_int" then
        v = math.floor(v + 0.5)
    end
    pcall(function() record.element:set(v) end)
end

function Menu:draw_slider_row(win, record, x, y, width)
    local t = self.theme
    local h = 40
    local lo, hi = tonumber(record.min) or 0, tonumber(record.max) or 100
    if hi <= lo then hi = lo + 1 end
    local v = slider_value(record)
    local is_int = record.kind == "slider_int"

    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + width, y + h)
    local is_hover = hovered(win, pmin, pmax)
    draw_rect(win, pmin, pmax, is_hover and t.bg_row_hover or t.bg_row, t.border_panel, 3.0, 1.0)

    -- label and value
    local value_text = is_int and tostring(math.floor(v + 0.5)) or string.format("%.2f", v)
    local label_sz = size_of_font(win, t.font_small, t.small_font_size, record.label)
    local value_sz = size_of_font(win, t.font_small, t.small_font_size, value_text)
    draw_text(win, t.font_small, vec2.new(x + 10, y + 4), t.text_primary, record.label, t.small_font_size)
    draw_text(win, t.font_small, vec2.new(x + width - value_sz.x - 10, y + 4), t.text_on, value_text, t.small_font_size)

    -- - / + boxes and the bar between them
    local box = 16
    local by = y + h - box - 5
    local minus_min, minus_max = vec2.new(x + 8, by), vec2.new(x + 8 + box, by + box)
    local plus_min, plus_max = vec2.new(x + width - 8 - box, by), vec2.new(x + width - 8, by + box)
    local bar_x0, bar_x1 = x + 8 + box + 8, x + width - 8 - box - 8
    local bar_y0, bar_y1 = by + 4, by + box - 4
    if bar_x1 <= bar_x0 then bar_x1 = bar_x0 + 1 end

    draw_rect(win, minus_min, minus_max, t.bg_input, t.border_panel, 2.0, 1.0)
    draw_rect(win, plus_min, plus_max, t.bg_input, t.border_panel, 2.0, 1.0)
    draw_text(win, t.font_small, vec2.new(minus_min.x + 5, by + 1), t.text_primary, "-", t.small_font_size)
    draw_text(win, t.font_small, vec2.new(plus_min.x + 4, by + 1), t.text_primary, "+", t.small_font_size)

    draw_rect(win, vec2.new(bar_x0, bar_y0), vec2.new(bar_x1, bar_y1), t.bg_input, t.border_panel, 3.0, 1.0)
    local frac = (v - lo) / (hi - lo)
    if frac < 0 then frac = 0 end
    if frac > 1 then frac = 1 end
    local fill_x = bar_x0 + (bar_x1 - bar_x0) * frac
    if fill_x > bar_x0 + 1 then
        pcall(function()
            win:render_rect_filled(vec2.new(bar_x0, bar_y0), vec2.new(fill_x, bar_y1), t.accent, 3.0)
        end)
    end
    -- the knob
    pcall(function()
        win:render_rect_filled(vec2.new(fill_x - 3, by + 1), vec2.new(fill_x + 3, by + box - 1), t.text_on, 2.0)
    end)

    if record.tooltip and is_hover then
        pcall(function()
            win:render_tooltip_text_only(record.tooltip, t.text_primary)
        end)
    end
    block_drag(win, pmin, pmax)

    -- clicks
    local step = is_int and math.max(1, math.floor((hi - lo) / 50 + 0.5)) or (hi - lo) / 50
    if clicked(win, minus_min, minus_max) then
        slider_set(record, v - step)
    elseif clicked(win, plus_min, plus_max) then
        slider_set(record, v + step)
    else
        local zone_w = (bar_x1 - bar_x0) / SLIDER_ZONES
        for k = 1, SLIDER_ZONES do
            local z0 = bar_x0 + zone_w * (k - 1)
            if clicked(win, vec2.new(z0, by), vec2.new(z0 + zone_w, by + box)) then
                slider_set(record, lo + (hi - lo) * (k - 1) / (SLIDER_ZONES - 1))
                break
            end
        end
    end
    return y + h + t.control_gap
end

function Menu:draw_checkbox_row(win, record, x, y, width)
    local t = self.theme
    local on = resolve_bool(record.element)
    local h = t.row_height or 30
    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + width, y + h)
    local is_hover = hovered(win, pmin, pmax)
    local fill = t.bg_row
    local border = t.border_panel
    local text_col = t.text_off
    if on then
        fill = t.bg_tab_active
        border = t.accent
        text_col = t.text_on
    end
    if is_hover then
        fill = on and t.bg_tab_hover or t.bg_row_hover
    end
    draw_rect(win, pmin, pmax, fill, border, 3.0, 1.0)

    local stripe = on and t.text_on or t.text_off
    win:render_rect_filled(vec2.new(x, y), vec2.new(x + 3, y + h), stripe, 1.0)

    local box = 14
    local bx = x + 10
    local by = y + math.floor((h - box) * 0.5)
    draw_rect(win, vec2.new(bx, by), vec2.new(bx + box, by + box), on and t.accent or t.bg_input, border, 2.0, 1.0)
    if on then
        win:render_line(vec2.new(bx + 3, by + 7), vec2.new(bx + 6, by + 11), t.text_primary, 2.0)
        win:render_line(vec2.new(bx + 6, by + 11), vec2.new(bx + 11, by + 3), t.text_primary, 2.0)
    end

    local label_sz = size_of_font(win, t.font_small, t.small_font_size, record.label)
    local status = on and "ON" or "OFF"
    local status_sz = size_of_font(win, t.font_small, t.small_font_size, status)
    local ty = y + math.floor((h - label_sz.y) * 0.5)
    draw_text(win, t.font_small, vec2.new(bx + box + 10, ty), on and t.text_primary or t.text_secondary, record.label, t.small_font_size)
    draw_text(win, t.font_small, vec2.new(x + width - status_sz.x - 10, ty), text_col, status, t.small_font_size)

    if record.tooltip and is_hover then
        pcall(function()
            win:render_tooltip_text_only(record.tooltip, t.text_primary)
        end)
    end
    block_drag(win, pmin, pmax)
    if clicked(win, pmin, pmax) then
        set_bool(record.element, not on)
    end
    return y + h + t.control_gap
end

-- 1.2.195: a combobox as a "<  choice  >" row. The native widget does not
-- paint at this window's coordinates (see the slider rows), and a pop-up list
-- would lie over the rows below it.
function Menu:draw_choice_row(win, record, x, y, width)
    local t = self.theme
    local h = 40
    local items = record.items or {}
    local count = #items
    local index = math.floor(resolve_number(record.element, 1) or 1)
    if index < 1 or index > count then index = 1 end

    local pmin, pmax = vec2.new(x, y), vec2.new(x + width, y + h)
    local is_hover = hovered(win, pmin, pmax)
    draw_rect(win, pmin, pmax, is_hover and t.bg_row_hover or t.bg_row, t.border_panel, 3.0, 1.0)
    draw_text(win, t.font_small, vec2.new(x + 10, y + 4), t.text_primary, record.label, t.small_font_size)

    local box = 16
    local by = y + h - box - 5
    local prev_min, prev_max = vec2.new(x + 8, by), vec2.new(x + 8 + box, by + box)
    local next_min, next_max = vec2.new(x + width - 8 - box, by), vec2.new(x + width - 8, by + box)
    draw_rect(win, prev_min, prev_max, t.bg_input, t.border_panel, 2.0, 1.0)
    draw_rect(win, next_min, next_max, t.bg_input, t.border_panel, 2.0, 1.0)
    draw_text(win, t.font_small, vec2.new(prev_min.x + 4, by + 1), t.text_primary, "<", t.small_font_size)
    draw_text(win, t.font_small, vec2.new(next_min.x + 4, by + 1), t.text_primary, ">", t.small_font_size)
    local value = tostring(items[index] or "-")
    local size = size_of_font(win, t.font_small, t.small_font_size, value)
    draw_text(win, t.font_small, vec2.new(x + math.floor((width - size.x) * 0.5), by + 1), t.text_on, value,
        t.small_font_size)

    if record.tooltip and is_hover then
        pcall(function() win:render_tooltip_text_only(record.tooltip, t.text_primary) end)
    end
    block_drag(win, pmin, pmax)
    if count > 0 then
        local step = (clicked(win, prev_min, prev_max) and -1) or (clicked(win, next_min, next_max) and 1) or 0
        if step ~= 0 then
            pcall(function() record.element:set((index - 1 + step) % count + 1) end)
        end
    end
    return y + h + t.control_gap
end

local function resolve_keybind_bool(elem)
    if not elem then
        return false
    end
    local state = safe(function()
        return elem:get_toggle_state()
    end)
    if type(state) == "boolean" then
        return state
    end
    return resolve_bool(elem)
end

function Menu:draw_keybind_row(win, record, x, y, width)
    local t = self.theme
    local elem = record.element
    local on = resolve_keybind_bool(elem)
    local code = 0
    if elem then
        local got = safe(function()
            return elem:get_key_code()
        end)
        if type(got) == "number" then
            code = got
        end
    end
    local h = t.row_height or 30
    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + width, y + h)
    local is_hover = hovered(win, pmin, pmax)
    local fill = t.bg_row
    local border = t.border_panel
    local text_col = t.text_off
    if on then
        fill = t.bg_tab_active
        border = t.accent
        text_col = t.text_on
    end
    if is_hover then
        fill = on and t.bg_tab_hover or t.bg_row_hover
    end
    draw_rect(win, pmin, pmax, fill, border, 3.0, 1.0)

    local stripe = on and t.text_on or t.text_off
    win:render_rect_filled(vec2.new(x, y), vec2.new(x + 3, y + h), stripe, 1.0)

    local key_name = key_display_name(code)
    local status = on and "ON" or "OFF"
    local label_sz = size_of_font(win, t.font_small, t.small_font_size, record.label)
    local status_sz = size_of_font(win, t.font_small, t.small_font_size, status)
    local key_sz = size_of_font(win, t.font_small, t.small_font_size, key_name)
    local ty = y + math.floor((h - label_sz.y) * 0.5)
    draw_text(win, t.font_small, vec2.new(x + 12, ty), on and t.text_primary or t.text_secondary, record.label, t.small_font_size)

    local pill_h = h - 10
    local pill_w = math.max(88, key_sz.x + 18)
    local pill_x = x + width - status_sz.x - 18 - pill_w
    local pill_y = y + math.floor((h - pill_h) * 0.5)
    local pill_min = vec2.new(pill_x, pill_y)
    local pill_max = vec2.new(pill_x + pill_w, pill_y + pill_h)
    local pill_ok = pcall(function()
        win:render_keybind_pill(
            pill_min,
            pill_max,
            t.bg_input,
            t.bg_tab_hover,
            on and t.accent or t.border_panel,
            4.0,
            is_hover and 1.0 or 0.0,
            0.0,
            core.time(),
            1.0
        )
    end)
    if not pill_ok then
        draw_rect(win, pill_min, pill_max, t.bg_input, on and t.accent or t.border_panel, 4.0, 1.0)
    end
    local key_ty = pill_y + math.floor((pill_h - key_sz.y) * 0.5)
    draw_text(win, t.font_small, vec2.new(pill_x + math.floor((pill_w - key_sz.x) * 0.5), key_ty), t.text_primary, key_name, t.small_font_size)
    draw_text(win, t.font_small, vec2.new(x + width - status_sz.x - 10, ty), text_col, status, t.small_font_size)

    local tip = record.tooltip
    if type(tip) ~= "string" or tip == "" then
        tip = "Click to toggle. Numpad keys also toggle this."
    end
    if is_hover then
        pcall(function()
            win:render_tooltip_text_only(tip, t.text_primary)
        end)
    end
    block_drag(win, pmin, pmax)
    if clicked(win, pmin, pmax) and elem then
        pcall(function()
            elem:set_toggle_state(not on)
        end)
    end
    return y + h + t.control_gap
end

-- A text box row: label, the box (render_custom at a measured offset - the
-- native text_input does not paint here), Paste.
local input_sizes = {}
local input_errors = {}   -- elements whose render_custom error was already logged
function Menu:draw_text_input_row(win, record, x, y, width)
    local t = self.theme
    local h = 34
    local element = record.element
    local label_w = math.floor(width * 0.38)
    local paste_w = 64
    local box_x, box_w = x + label_w, width - label_w - paste_w - 8
    local label_sz = size_of_font(win, t.font_small, t.small_font_size, record.label)
    draw_text(win, t.font_small, vec2.new(x + 4, y + math.floor((h - label_sz.y) * 0.5)), t.text_primary,
        record.label, t.small_font_size)
    local sizes = input_sizes[element] or { width = 0, height = 4 }
    input_sizes[element] = sizes
    pcall(function()
        local cursor = win:get_current_context_dynamic_drawing_offset()
        win:set_current_context_dynamic_drawing_offset(vec2.new(box_x, y + 2))
        win:push_font(t.font)
        element:render_custom("", record.tooltip or "Type here", t.bg_input, t.border_panel, t.bg_tab_active,
            t.text_primary, sizes.width, sizes.height)
        win:pop_font()
        win:set_current_context_dynamic_drawing_offset(cursor)
    end)
    local bounds = safe(function() return element:get_widget_bounds() end)
    if bounds and bounds.min and bounds.max then
        local bw, bh = bounds.max.x - bounds.min.x, bounds.max.y - bounds.min.y
        if bw > 0 and bh > 0 then
            sizes.width = math.max(-1000, math.min(1000, sizes.width + box_w - bw))
            sizes.height = math.max(-100, math.min(100, sizes.height + (h - 4) - bh))
        end
    end
    block_drag(win, vec2.new(box_x, y), vec2.new(box_x + box_w, y + h))
    if self:draw_launcher(win, x + width - paste_w, y + 2, paste_w, h - 4, "Paste") then
        self:defer(function()
            local text = safe(function() return win:get_clipboard_text() end)
            if type(text) == "string" then
                pcall(function() element:set_buffer(text:sub(1, 512)) end)
            end
        end)
    end
    if record.tooltip and hovered(win, vec2.new(x, y), vec2.new(box_x, y + h)) then
        pcall(function() win:render_tooltip_text_only(record.tooltip, t.text_primary) end)
    end
    return y + h + t.control_gap
end

function Menu:render_native_at(win, record, x, y, width)
    local element = record.element
    if not element then
        return y + 28
    end
    if record.kind == "text_input" then
        return self:draw_text_input_row(win, record, x, y, width)
    end
    if record.kind == "button" then
        local bh = self.theme.button_height or 32
        if self:draw_launcher(win, x, y, width, bh, record.label) and type(record.on_click) == "function" then
            self:defer(record.on_click)
        end
        return y + bh + self.theme.control_gap
    end
    -- Sliders, comboboxes, checkboxes and keybinds are drawn by render_tab_controls'
    -- own rows; a native element:render inside this custom window is never used.
    return y + 28 + self.theme.control_gap
end

function Menu:tab_content_height(tab_id)
    local t = self.theme
    local row = t.row_height or 30
    local gap = t.control_gap or 7
    local h = 20
    local rows = self:tab_rows(tab_id)
    for i = 1, #rows do
        local kind = rows[i].kind
        if kind == "heading" then
            h = h + HEADING_H + gap
        elseif kind == "slider_int" or kind == "slider_float" or kind == "combobox" then
            h = h + 40 + gap
        else
            h = h + row + gap
        end
    end
    h = h + ((self._tab_head_h and self._tab_head_h[tab_id]) or 0)
    local custom = self._tab_custom_h and self._tab_custom_h[tab_id]
    if type(custom) == "number" then
        h = h + custom + 24
    elseif self.tab_draw[tab_id] then
        h = h + ((row + gap) * 8) + 24
    end
    return h
end

function Menu:draw_scroll_thumb(win, tx, ty, tw, th, scroll, max_scroll, tab_id)
    if th < 8 then
        return scroll
    end
    local t = self.theme
    local track_min = vec2.new(tx, ty)
    local track_max = vec2.new(tx + tw, ty + th)
    draw_rect(win, track_min, track_max, t.bg_input, t.border_panel, 3.0, 1.0)

    local can_scroll = max_scroll >= 1
    if not can_scroll then
        max_scroll = 1
        scroll = 0
    end

    local thumb_h = math.floor(th * (th / (th + max_scroll)))
    if not can_scroll then
        thumb_h = th
    end
    if thumb_h < 22 then
        thumb_h = 22
    end
    if thumb_h > th then
        thumb_h = th
    end
    local travel = th - thumb_h
    local thumb_y = ty
    if travel > 0 then
        thumb_y = ty + math.floor(travel * (scroll / max_scroll))
    end
    local thumb_min = vec2.new(tx, thumb_y)
    local thumb_max = vec2.new(tx + tw, thumb_y + thumb_h)
    local is_hover = hovered(win, thumb_min, thumb_max) or hovered(win, track_min, track_max)
    draw_rect(win, thumb_min, thumb_max, is_hover and t.accent_hover or t.accent, t.border_header, 3.0, 1.0)

    local pressed = safe(function()
        return win:is_mouse_button_pressed(0)
    end) == true
    if not pressed then
        if self._scroll_drag == tab_id then
            self._scroll_drag = nil
        end
        block_drag(win, track_min, track_max)
        return scroll
    end

    local over = hovered(win, track_min, track_max) or self._scroll_drag == tab_id
    if over then
        self._scroll_drag = tab_id
        local mouse = safe(function()
            return win:get_mouse_pos_local()
        end)
        if mouse and type(mouse.y) == "number" and travel > 0 then
            local rel = (mouse.y - ty - (thumb_h * 0.5)) / travel
            if rel < 0 then
                rel = 0
            end
            if rel > 1 then
                rel = 1
            end
            scroll = rel * max_scroll
        end
    end
    block_drag(win, track_min, track_max)
    return scroll
end

function Menu:draw_tab_scroll_area(win, tab_id, x, y, w, h)
    local content_h = self:tab_content_height(tab_id)
    local bar_w = 8
    local view_w = w - bar_w - 4
    local max_scroll = math.max(0, content_h - h)
    local scroll = self._tab_scroll[tab_id] or 0

    local pmin = vec2.new(x, y)
    local pmax = vec2.new(x + w, y + h)
    block_drag(win, pmin, pmax)

    if hovered(win, pmin, pmax) and self._scroll_drag ~= tab_id then
        local wheel = safe(function()
            return core.get_mouse_wheel_delta()
        end)
        if type(wheel) == "number" and wheel ~= 0 then
            local step = wheel
            if math.abs(step) >= 10 then
                step = step / 120
            end
            scroll = scroll - (step * 36)
        end
    end

    if scroll < 0 then
        scroll = 0
    end
    if scroll > max_scroll then
        scroll = max_scroll
    end

    scroll = self:draw_scroll_thumb(win, x + w - bar_w, y, bar_w, h, scroll, max_scroll, tab_id) or scroll
    if scroll < 0 then
        scroll = 0
    end
    if scroll > max_scroll then
        scroll = max_scroll
    end
    self._tab_scroll[tab_id] = scroll

    local clipped = false
    if tab_id ~= "path" and tab_id ~= "quest" then
        clipped = pcall(function()
            win:push_clip_rect(vec2.new(x, y), vec2.new(x + view_w, y + h), true)
        end)
    end
    local start_x = x + 6
    local start_y = y + 6 - scroll
    local inner_w = view_w - 12
    hit_clip = { x, y, x + view_w, y + h }
    local drawn, draw_err = pcall(self.draw_tab_content, self, win, tab_id, start_x, start_y, inner_w, h)
    hit_clip = nil
    if clipped then
        pcall(function()
            win:pop_clip_rect()
        end)
    end
    if not drawn then error(draw_err, 0) end
end

--- What the scroll area holds: the tab head, its controls and its own drawing.
function Menu:draw_tab_content(win, tab_id, start_x, start_y, inner_w, h)
    local extra_top = 0
    if self.tab_head[tab_id] then
        local ok_h, used_h = pcall(self.tab_head[tab_id], win, start_x, start_y, inner_w, h, self)
        if ok_h and type(used_h) == "number" and used_h >= 0 then
            self._tab_head_h[tab_id] = used_h
            start_y = start_y + used_h
        end
    end
    if tab_id == "path" and self.tab_draw[tab_id] then
        extra_top = 380
        pcall(self.tab_draw[tab_id], win, start_x, start_y, inner_w, extra_top, self)
    end
    if tab_id == "quest" and self.tab_draw[tab_id] then
        extra_top = 300
        pcall(self.tab_draw[tab_id], win, start_x, start_y, inner_w, extra_top, self)
    end
    local cy = self:render_tab_controls(win, tab_id, start_x, start_y + extra_top, inner_w)
    if tab_id ~= "path" and tab_id ~= "quest" and self.tab_draw[tab_id] then
        -- A tab draw may return the height it used (the Spells tab's list,
        -- 2.64.0), so the scroll area fits it instead of a fixed guess.
        local ok_d, used = pcall(self.tab_draw[tab_id], win, start_x, cy, inner_w, h, self)
        if ok_d and type(used) == "number" and used >= 0 then
            self._tab_custom_h[tab_id] = used
        end
    end
end

function Menu:render_tab_controls(win, tab_id, x, y, width)
    local t = self.theme
    local cy = y
    local rows = self:tab_rows(tab_id)
    for i = 1, #rows do
        local record = rows[i]
        if record.kind == "heading" then
            draw_text(win, t.font_small, vec2.new(x + 2, cy + 3), t.text_header, record.label, t.small_font_size)
            win:render_line(vec2.new(x + 2, cy + HEADING_H), vec2.new(x + width - 2, cy + HEADING_H), t.border_panel, 1.0)
            cy = cy + HEADING_H + t.control_gap
        elseif record.kind == "checkbox" then
            cy = self:draw_checkbox_row(win, record, x, cy, width)
        elseif record.kind == "keybind" then
            cy = self:draw_keybind_row(win, record, x, cy, width)
        elseif record.kind == "slider_int" or record.kind == "slider_float" then
            cy = self:draw_slider_row(win, record, x, cy, width)
        elseif record.kind == "combobox" then
            cy = self:draw_choice_row(win, record, x, cy, width)
        else
            cy = self:render_native_at(win, record, x, cy, width)
        end
    end
    return cy
end

-- ---------------------------------------------------------------------------
-- Draw
-- ---------------------------------------------------------------------------

function Menu:draw_popup_window(popup)
    if type(popup) ~= "table" or popup.open ~= true or not popup.window then
        return
    end
    local win = popup.window
    local t = self.theme
    pcall(function()
        win:set_next_window_padding(vec2.new(0, 0))
    end)
    pcall(function()
        win:set_next_window_items_spacing(vec2.new(4, 2))
    end)
    pcall(function()
        win:set_corner_rounding(t.rounding or 4.0)
    end)

    local open = win:begin(
        WE.window_resizing_flags.RESIZE_HEIGHT,
        not self.config.native_chrome,
        t.bg_window,
        t.border_window,
        self.config.native_chrome and WE.window_cross_visuals.NO_CROSS or WE.window_cross_visuals.BLUE_THEME,
        function()
            local ok, err = pcall(function()
                if self.config.native_chrome and self:draw_title_button(win, false) then
                    popup.open=false
                    win:set_visibility(false)
                    return
                end
                local bounds = not self.config.native_chrome and safe(function()
                    return win:get_close_cross_bounds()
                end)
                if type(bounds) == "table" and bounds.min and bounds.max then
                    block_drag(win, bounds.min, bounds.max)
                    if clicked(win, bounds.min, bounds.max) then
                        popup.open = false
                        pcall(function()
                            win:set_visibility(false)
                        end)
                        return
                    end
                end

                local size = safe(function()
                    return win:get_size()
                end)
                local w = (size and size.x) or popup.width
                local h = (size and size.y) or popup.height
                local header_h = 44

                -- Stop short of the close cross. The core draws the cross in
                -- the top-right BEFORE this callback runs, so a header bar
                -- spanning the full width painted straight over it and the
                -- popup looked as though it had no way to close.
                local cross_w = self.config.native_chrome and 52 or 34
                local bounds = safe(function()
                    return win:get_close_cross_bounds()
                end)
                if type(bounds) == "table" and bounds.min and bounds.max then
                    local want = w - bounds.min.x + 6
                    if type(want) == "number" and want > cross_w then
                        cross_w = want
                    end
                end
                draw_rect(win, vec2.new(0, 0), vec2.new(w - cross_w, header_h),
                    t.bg_header, t.border_header, 0.0, t.border_thickness)

                local title = popup.title or ""
                local sz = size_of_font(win, t.font_section, t.section_font_size, title)
                -- Centred in the space the header actually occupies, so a long
                -- title cannot drift under the close cross.
                local title_x = math.floor(((w - cross_w) - sz.x) * 0.5)
                if title_x < t.left_margin then
                    title_x = t.left_margin
                end
                draw_text(
                    win,
                    t.font_section,
                    vec2.new(title_x, 12),
                    t.text_header,
                    title,
                    t.section_font_size
                )
                pcall(function()
                    win:add_separator(8.0, 8.0, 8.0, 0.0, t.border_window)
                end)

                local content_y = header_h + 8
                local content_h = h - content_y - 12
                if content_h < 40 then
                    content_h = 40
                end
                local inner_y = self:draw_panel(win, 10, content_y, w - 20, content_h, nil)
                self:draw_tab_scroll_area(win, popup.tab, 16, inner_y, w - 32, (content_y + content_h) - inner_y - 8)
            end)
            if not ok then
                ui_log_error("[Auto BG] popup " .. tostring(popup.id) .. ": " .. tostring(err))
            end
        end
    )
    if open == true then
        popup.ever_open = true
        return
    end
    if open == false then
        popup.open = false
        pcall(function()
            win:set_visibility(false)
        end)
    end
end

function Menu:draw_popups()
    for i = 1, #self.popups do
        local popup = self.popups[i]
        if popup.open == true then
            pcall(function()
                popup.window:set_visibility(true)
            end)
            self:draw_popup_window(popup)
        end
    end
end

function Menu:set_visible(on)
    self.visible = on == true
    local main_visible = self.visible and not self.minimized
    if main_visible then
        self._closed = false
        for i = 1, #self.popups do
            local popup = self.popups[i]
            if popup.open == true then
                pcall(function()
                    popup.window:set_visibility(true)
                end)
            end
        end
    else
        for i = 1, #self.popups do
            pcall(function()
                self.popups[i].window:set_visibility(false)
            end)
        end
    end
    pcall(function()
        self.window:set_visibility(main_visible)
        if self.restore_window then
            self.restore_window:set_visibility(self.visible and self.minimized)
        end
    end)
end

function Menu:is_closed()
    return self._closed == true
end

function Menu:mark_closed()
    self.visible = false
    self._closed = true
    self:close_popups()
    pcall(function()
        self.window:set_visibility(false)
    end)
    if type(self.on_close) == "function" then
        self:defer(self.on_close)
    end
end

-- Both title-bar controls use the same dimensions, palette and hit boxes.
function Menu:draw_title_button(win, minimize)
    local right = win:get_size().x - 10 - (minimize and 42 or 0)
    local a, b = vec2.new(right - 36, 8), vec2.new(right, 44)
    local over = hovered(win, a, b)
    local t = self.theme
    draw_rect(win, a, b, over and t.danger or t.button_stop, t.text_header, 7, 1.5)
    if minimize then
        win:render_line(vec2.new(a.x + 10, a.y + 22), vec2.new(b.x - 10, a.y + 22), t.text_primary, 2.5)
    else
        win:render_line(vec2.new(a.x + 11, a.y + 11), vec2.new(b.x - 11, b.y - 11), t.text_primary, 2.5)
        win:render_line(vec2.new(a.x + 11, b.y - 11), vec2.new(b.x - 11, a.y + 11), t.text_primary, 2.5)
    end
    local tip = minimize and ((self.config.minimize_word or "Minimize ") .. self.config.restore_label) or self.config.close_tooltip
    if over and win == self.window and tip then win:render_tooltip_text_only(tip, t.text_primary) end
    block_drag(win, a, b)
    return clicked(win, a, b)
end

function Menu:set_minimized(on)
    if on then
        self.restore_anchor = self.window:get_position()
    elseif self.restore_window then
        self.restore_window:stop_forcing_position()
    end
    self.minimized = on
    self:set_visible(self.visible)
end

function Menu:draw_minimized()
    local size = vec2.new(156, 38)
    if not self.restore_window then
        self.restore_window = core.menu.window(self.id .. "_restore")
        self.restore_window:set_initial_size(size)
        self.restore_window:set_corner_rounding(self.theme.rounding)
        self.restore_window:set_visibility(true)
    end
    local win = self.restore_window
    local screen = core.graphics.get_screen_size()
    local pos = self.restore_anchor
    if pos and screen then
        win:force_next_begin_window_pos(vec2.new(
            math.max(0, math.min(pos.x, screen.x - size.x)),
            math.max(0, math.min(pos.y, screen.y - size.y))))
    end
    win:force_window_size(size)
    win:set_next_window_padding(vec2.new(0, 0))
    local restore = false
    win:begin(WE.window_resizing_flags.NO_RESIZE, false, self.theme.bg_window, self.theme.border_window,
        WE.window_cross_visuals.NO_CROSS, function()
            local bounds = win:get_size()
            restore = self:draw_launcher(win, 0, 0, bounds.x, bounds.y, self.config.restore_label)
        end)
    if restore then self:set_minimized(false) end
end

function Menu:handle_close_cross(win)
    local bounds = safe(function()
        return win:get_close_cross_bounds()
    end)
    if type(bounds) ~= "table" or not bounds.min or not bounds.max then
        return false
    end
    block_drag(win, bounds.min, bounds.max)
    if clicked(win, bounds.min, bounds.max) then
        self:mark_closed()
        return true
    end
    return false
end

-- ---------------------------------------------------------------------------
-- PRODUCT SKIN: the Master Farmer mockup artwork (mf_skin.lua, copied from
-- _MASTER-FARMER_/tools/product_skin by tools/sync_product_skin.py)
-- ---------------------------------------------------------------------------
local skin_mod = nil
local function product_skin()
    if skin_mod == nil then
        local ok, m = pcall(require, "mf_skin")
        skin_mod = (ok and type(m) == "table") and m or false
    end
    return skin_mod or nil
end
local SKIN_H = { draw_text = draw_text, text_size = size_of_font, hovered = hovered, clicked = clicked,
    block_drag = block_drag, value = call_value }

--- Tabs shown together: { { label = "Grinding", tabs = { "grinding", "gathering" } }, ... }
function Menu:set_tab_groups(groups)
    self.tab_groups = groups
end

-- Recover an unreachable title bar on load or a display change. During normal
-- dragging, Sylvanas owns the position, including positions beyond the edges.
function Menu:fit_to_screen(win)
    local screen = safe(function() return core.graphics.get_screen_size() end)
    if not screen or type(screen.x) ~= "number" or screen.x < 200 or screen.y < 200 then return end
    self.width = math.min(self.width, screen.x - 16)
    self.height = math.min(self.height, screen.y - 16)
    if self._pos_forced then
        win:stop_forcing_position()
        self._pos_forced = false
    end
    if not self._ever_open or (self._screen_w == screen.x and self._screen_h == screen.y) then return end
    local pos = safe(function() return win:get_position() end)
    if not pos or type(pos.x) ~= "number" then return end
    self._screen_w, self._screen_h = screen.x, screen.y
    if pos.x + self.width < 32 or pos.x > screen.x - 32
        or pos.y + self.theme.header_height < 24 or pos.y > screen.y - 24 then
        local x = math.max(0, math.min(pos.x, screen.x - self.width))
        local y = math.max(0, math.min(pos.y, screen.y - self.height))
        win:force_next_begin_window_pos(vec2.new(x, y))
        self._pos_forced = true
    end
end

function Menu:draw()
    local win = self.window
    if self.visible == false then
        pcall(function()
            win:set_visibility(false)
        end)
        return
    end
    if self.minimized then
        self:draw_minimized()
        return
    end

    pcall(function()
        self:retry_font()
    end)

    -- PRODUCT SKIN: the window size of the screen's artwork set; the textured
    -- window once its art is loaded (the drawn chrome until then)
    local SK = not self.config.native_chrome and product_skin() or nil
    if SK then pcall(SK.fit, self) end
    -- PIXEL SCALE: the theme's control metrics at WoW's UI scale (mf_skin)
    if SK and type(SK.theme_scale) == "function" then pcall(SK.theme_scale, self) end
    local skinned = SK ~= nil and SK.ready(self) == true

    if self.config.fit_to_screen then self:fit_to_screen(win) end
    pcall(function()
        win:force_window_size(vec2.new(self.width, self.height))
    end)
    pcall(function()
        win:set_next_window_padding(vec2.new(0, 0))
    end)
    pcall(function()
        win:set_next_window_items_spacing(vec2.new(4, 2))
    end)

    local t = self.theme
    local open = win:begin(
        WE.window_resizing_flags.NO_RESIZE,
        not skinned and not self.config.native_chrome,
        t.bg_window,
        t.border_window,
        self.config.native_chrome and WE.window_cross_visuals.NO_CROSS or WE.window_cross_visuals.BLUE_THEME,
        function()
            local ok, err = pcall(function()
                if skinned then
                    SK.draw(self, win, SKIN_H)
                    self:draw_popups()
                    if self.tools_popup_active == true then
                        self:draw_panel_picker_popup(win, vec2.new(24, 90))
                    end
                    return
                end
                if not self.config.native_chrome and self:handle_close_cross(win) then
                    return
                end
                local m = self:layout_metrics(win)
                self:draw_header(win, m)
                if self.config.native_chrome then
                    if self:draw_title_button(win, false) then
                        self:mark_closed()
                        return
                    end
                    if self.config.restore_label and self:draw_title_button(win, true) then
                        self:set_minimized(true)
                        return
                    end
                end
                self:draw_nav(win, m)

                local active_id = self:active_tab()
                local tab_title = nil
                for i = 1, #self.tabs do
                    if self.tabs[i].id == active_id then
                        tab_title = self.tabs[i].label
                        break
                    end
                end

                local gap = t.panel_gap
                local left_w = math.floor((m.content_w - gap) * 0.5)
                local right_w = m.content_w - gap - left_w
                local left_x = m.content_x
                local left_y = m.content_y
                local panel_h = m.content_h - ((t.button_height or 32) + 16)

                local inner_y = self:draw_panel(win, left_x, left_y, left_w, panel_h, tab_title)
                self:draw_tab_scroll_area(win, active_id, left_x + 8, inner_y + 4, left_w - 16, (left_y + panel_h) - inner_y - 10)

                local has_status = type(self.status_items) == "table" and #self.status_items > 0
                if has_status then
                    self:draw_status(win, left_x + left_w + gap, left_y, right_w, panel_h, self.status_title or "Status")
                else
                    self:draw_panel(win, left_x + left_w + gap, left_y, right_w, panel_h, nil)
                end

                self:draw_actions(win, left_x, left_y + panel_h + 8, m.content_w)

                self:draw_footer(win, m)
                self:draw_popups()
                if self.tools_popup_active == true then
                    self:draw_panel_picker_popup(win, vec2.new(24, 90))
                end
            end)
            if not ok then
                ui_log_error("[Auto BG] UI chrome: " .. tostring(err))
            end
        end
    )
    if open == true then
        self._ever_open = true
        return
    end
    if open == false and self._ever_open == true and not self.minimized then
        self:mark_closed()
    end
end

ui.Menu = Menu

return ui
