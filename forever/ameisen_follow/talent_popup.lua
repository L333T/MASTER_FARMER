-- ============================================================================
-- Auto BG - talent_popup.lua
-- One-shot recommended-talent window. Class/spec rows point at a PNG in the
-- Master Farmer artwork repo. More classes are added by filling K.BUILDS.
-- ============================================================================
-- Window object is created at file scope; render only begins / draws. Image
-- bytes are requested on the update tick (observe), never from the window
-- callback. The PNG is drawn on the window list with is_for_window = true
-- (same path as ui.lua's logo).
-- ============================================================================

---@type color
local color = require("common/color")
---@type vec2
local vec2 = require("common/geometry/vector_2")
local enums = require("common/enums")
local spec = require("spec")

local M = {}

local K = {}
K.PAD = 8
K.TITLE_H = 36
K.FONT = enums.window_enums.font_id.FONT_SMALL
K.TEXT = color.new(232, 222, 196, 255)
K.MUTE = color.new(168, 158, 128, 230)
K.GOLD = color.new(240, 210, 70, 255)
K.ON   = color.new(90, 210, 110, 255)
K.XBG  = color.new(107, 47, 56, 165)
K.WHITE = color.new(255, 255, 255, 255)
K.ART_URL = "https://raw.githubusercontent.com/L333T/master-farmer-assets/main/gui/"
K.CACHE_DIR = "master_farmer/auto_bg_talents"
-- class_id -> spec_id -> { title, file, w, h }. Spec 1/2/3 follow the client's
-- talent-tab order. Restoration (Shaman 3) has no recommended PvP popup.
K.BUILDS = {
    [7] = {
        -- 3.27.0: title_key in the display language; the Korean title also carries the image's English
        -- tree names and point totals (정기 / 고양 / 복원) - the PNGs are not edited
        [1] = { title = "Recommended Elemental Shaman Talents", title_key = "talent.ele", file = "sham-ele.png", w = 774, h = 560 },
        [2] = { title = "Recommended Enhancement Shaman Talents", title_key = "talent.enh", file = "sham-enhance.png", w = 774, h = 565 },
    },
}

local win = core.menu.window("auto_bg_talent_popup")
pcall(function() win:set_initial_size(vec2.new(790, 604)) end)
pcall(function() win:set_initial_position(vec2.new(160, 80)) end)

local st = { class = nil, spec = nil, visible = false, shown = false, note = "" }
M._st = st

-- file -> { id, w, h } | "pending" | false
local tex = {}
local fail_t = {}
local RETRY_S = 30

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function usable(data)
    return type(data) == "string" and #data > 64 and data:sub(2, 4) == "PNG"
end

local function row_of(cid, sp)
    local by_class = K.BUILDS[cid]
    return by_class and by_class[sp] or nil
end

local function hide()
    if st.shown then
        pcall(function() win:set_visibility(false) end)
        st.shown = false
    end
    st.visible = false
end

local function upload(name, bytes)
    local id, w, h
    local ok = pcall(function()
        id, w, h = core.graphics.load_texture(bytes)
    end)
    if not ok or id == nil then return false end
    tex[name] = {
        id = id,
        w = (type(w) == "number" and w > 0) and w or nil,
        h = (type(h) == "number" and h > 0) and h or nil,
    }
    return true
end

---Start (or retry) the PNG download on the update tick.
local function ensure_tex(name)
    local e = tex[name]
    if type(e) == "table" then return e end
    if e == "pending" then return nil end
    if e == false and now() - (fail_t[name] or 0) < RETRY_S then return nil end
    local path = K.CACHE_DIR .. "/" .. name
    local cached
    pcall(function() cached = core.read_data_file(path) end)
    if usable(cached) and upload(name, cached) then return tex[name] end
    if type(core.http_get) ~= "function" then
        tex[name], fail_t[name] = false, now()
        return nil
    end
    tex[name] = "pending"
    local ok = pcall(core.http_get, K.ART_URL .. name, function(code, _, data)
        if tonumber(code) ~= 200 or not usable(data) then
            tex[name], fail_t[name] = false, now()
            return
        end
        pcall(core.create_data_folder, "master_farmer")
        pcall(core.create_data_folder, K.CACHE_DIR)
        pcall(core.create_data_file, path)
        pcall(core.write_data_file, path, data)
        if not upload(name, data) then tex[name], fail_t[name] = false, now() end
    end)
    if not ok then tex[name], fail_t[name] = false, now() end
    return type(tex[name]) == "table" and tex[name] or nil
end

--- Called on the update tick (spec read). `running` hides the talent window
--- so the session stats popup keeps the screen.
function M.observe(me, running)
    if running then
        hide()
        return
    end
    if not me then return end
    local cid, sp = spec.get(me)
    local row = row_of(cid, sp)
    if not row then return end
    if st.class ~= cid or st.spec ~= sp then
        st.class, st.spec, st.visible, st.note = cid, sp, true, ""
    end
    ensure_tex(row.file)
end

function M.visible() return st.visible == true end

function M.file()
    local row = row_of(st.class, st.spec)
    return row and row.file or nil
end

function M.render()
    local row = row_of(st.class, st.spec)
    if not st.visible or not row then
        hide()
        return false
    end
    local img = tex[row.file]
    local WE = enums.window_enums
    if not st.shown then
        pcall(function() win:set_visibility(true) end)
        st.shown = true
    end
    local ok_screen, screen = pcall(core.graphics.get_screen_size)
    local height = ok_screen and screen and tonumber(screen.y) or 768
    if not height or height <= 0 or height ~= height then height = 768 end
    local scale = math.max(1, 768 / math.min(height, 1200))
    local function pos(x, y) return vec2.new(math.floor(x * scale + 0.5), math.floor(y * scale + 0.5)) end
    local img_w = row.w
    local img_h = row.h
    local win_w = img_w + K.PAD * 2
    local win_h = K.TITLE_H + img_h + K.PAD
    pcall(function() win:force_window_size(pos(win_w, win_h)) end)
    pcall(function() win:set_next_window_padding(vec2.new(0, 0)) end)
    local close = false
    local function label(x, y, size, col, value)
        win:render_text_custom_size(K.FONT, pos(x, y), col, size * scale, tostring(value))
    end
    win:begin(WE.window_resizing_flags.NO_RESIZE, false,
        color.new(20, 24, 32, 210), color.new(76, 87, 106, 170), WE.window_cross_visuals.NO_CROSS,
        function()
            label(K.PAD, 10, 16, K.GOLD, row.title_key and require("locale").t(row.title_key) or row.title)
            local xmin, xmax = pos(win_w - 32, 8), pos(win_w - 10, 32)
            local xhover = win:is_mouse_hovering_rect(xmin, xmax)
            if xhover then win:render_rect_filled(xmin, xmax, K.XBG, 5 * scale) end
            label(win_w - 26, 9, 18, xhover and K.TEXT or K.MUTE, "X")
            close = win:is_rect_clicked(xmin, xmax)
            local ready = type(img) == "table" and img.id ~= nil
            if ready then
                local origin = win:get_position()
                local ox = (origin and tonumber(origin.x) or 0) + K.PAD * scale
                local oy = (origin and tonumber(origin.y) or 0) + K.TITLE_H * scale
                pcall(core.graphics.draw_texture, img.id, vec2.new(ox, oy),
                    img_w * scale, img_h * scale, K.WHITE, true)
            elseif img == false then
                label(K.PAD, K.TITLE_H + 12, 14, K.MUTE, require("locale").t("talent.failed"))
            else
                label(K.PAD, K.TITLE_H + 12, 14, K.MUTE, require("locale").t("talent.loading"))
            end
        end)
    if close then
        hide()
        return false
    end
    return true
end

function M.reset()
    hide()
    st.class, st.spec, st.note = nil, nil, ""
end

return M
