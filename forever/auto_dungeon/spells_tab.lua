-- ============================================================================
-- Auto Dungeon - spells_tab.lua: the Spells tab (0.63.0)
-- ============================================================================
-- User: "Use the exact GUI layout and Spells tab with enable/disable checkboxes
-- with intelligent casting logic to choose the spell order for single,
-- multi-target and Racials handled automatically" - as Zygor Questing and
-- Polestar Questing.
--
-- The rows are the shared engine's own (smart.rows: every known class spell
-- and the race's castable racials, grouped by data/class_spells sections). A
-- tick goes through smart.toggle into picks.lua, the same store smart.lua,
-- racials.lua and adapt.lua read, so the engine itself chooses the order for
-- one enemy, for a pack (area spells by enemies hit) and the racials. The
-- ticks are kept in this product's data folder (spell_picks.txt).
--
-- Everything the draw shows is read on the update tick (M.refresh); the draw
-- runs no game call and only defers a click (Menu:defer).
-- ============================================================================
local vec2 = require("common/geometry/vector_2")
local M = {}

M.FILE = "spell_picks.txt"
M.HEADER = "Auto Dungeon spell picks v1\n"
M.REFRESH_S = 1.0
-- 0.65.0 (user: "cast arcane blast when enemy targets >=2"): rows Auto Dungeon plays its own way (quest_rotation.lua)
M.NOTES = { ["Arcane Blast"] = "2+ enemies" }
M.TIPS = { ["Arcane Blast"] = "Cast first among damage spells while 2 or more enemies are in the fight. Untick to never cast it." }
M.ROW, M.HEAD = 22, 24

local host = {}
local view = { rows = nil, states = {}, at = -1e9, loaded = false }
local reported = {}

local function report(message)
    message = "[Auto Dungeon] Spells tab: " .. tostring(message)
    if reported[message] then return end
    reported[message] = true
    if type(host.log_error) == "function" then pcall(host.log_error, message) end
end

--- h: rotation (quest_rotation), dir, read_data_file, create_data_file, create_data_folder,
--- write_data_file, log_error.
function M.init(h)
    host = h or {}
    view = { rows = nil, states = {}, at = -1e9, loaded = false }
end

local function path() return (host.dir or "master_farmer/products/auto_dungeon") .. "/" .. M.FILE end

local function normalize(bytes)
    return type(bytes) == "string" and (bytes:gsub("\r\n", "\n")) or bytes
end

--- Reads the saved ticks into the engine's store once (the engine must be loaded: rows exist).
local function load(picks)
    view.loaded = true
    if type(host.read_data_file) ~= "function" then return end
    local ok, bytes = pcall(host.read_data_file, path())
    bytes = ok and normalize(bytes) or nil
    if type(bytes) ~= "string" or bytes:sub(1, #M.HEADER) ~= M.HEADER then return end
    local okd, err = pcall(picks.deserialise, bytes:sub(#M.HEADER + 1))
    if not okd then report(err) end
end

--- Writes the ticks; false (reported once) when the file could not be written and read back.
function M.save()
    local rot = host.rotation
    local picks = rot and type(rot.picks) == "function" and rot.picks() or nil
    if not picks then return false end
    local data = M.HEADER .. picks.serialise()
    local ok, err = pcall(function()
        local prefix = ""
        for part in path():match("^(.*)/"):gmatch("[^/]+") do
            prefix = prefix == "" and part or prefix .. "/" .. part
            host.create_data_folder(prefix)
        end
        assert(host.create_data_file(path()) == true, "could not create " .. path())
        host.write_data_file(path(), data)
        assert(normalize(host.read_data_file(path())) == normalize(data), "could not verify " .. path())
    end)
    if not ok then report(err) return false end
    return true
end

--- Update tick: the rows and their states (every REFRESH_S, or at once after a toggle).
function M.refresh(me, now)
    now = tonumber(now) or 0
    if now - view.at < M.REFRESH_S then return end
    view.at = now
    local rot = host.rotation
    if not rot or not me or type(rot.spell_rows) ~= "function" then return end
    local rows = rot.spell_rows(me)
    if not rows then return end
    if not view.loaded and type(rot.picks) == "function" then
        local picks = rot.picks()
        if picks then load(picks) end
    end
    local states = {}
    for i = 1, #rows do
        local ok, on, active = pcall(rot.row_state, rows[i])
        states[i] = { on = ok and on == true, active = ok and active == true }
    end
    view.rows, view.states = rows, states
end

--- Deferred (update tick): tick / untick a row, save, and show it at once.
function M.toggle(row)
    local rot = host.rotation
    if not rot or type(rot.toggle) ~= "function" or not rot.toggle(row) then return false end
    M.save()
    view.at = -1e9
    return true
end

--- Is the spell named `name` shown and unticked? (false while unknown: the lists keep it)
function M.off(name)
    local rows = view.rows
    if not rows or type(name) ~= "string" then return false end
    for i = 1, #rows do
        if rows[i].name == name then return not (view.states[i] and view.states[i].on) end
    end
    return false
end

--- The ids of the ticked rows (any rank resolves through mage_data.lookup); nil before the rows exist.
function M.ticked_ids()
    local rows = view.rows
    if not rows then return nil end
    local ids = {}
    for i = 1, #rows do
        if view.states[i] and view.states[i].on and type(rows[i].id) == "number" then ids[#ids + 1] = rows[i].id end
    end
    return ids
end

function M.rows() return view.rows, view.states end

-- ---------------------------------------------------------------------------
-- drawing (render pass): Zygor Forever's Spells list (gui.lua on_tab("class"))
-- ---------------------------------------------------------------------------
local COLORS = {}
local function C(r, g, b, a)
    a = a or 255
    local key = ((r * 256 + g) * 256 + b) * 256 + a
    local c = COLORS[key]
    if c == nil then
        local ok, color = pcall(require, "common/color")
        c = ok and color.new(r, g, b, a) or nil
        COLORS[key] = c
    end
    return c
end

--- ctx: menu, text(win, x, y, col, s), class_name. Returns the height used.
function M.draw(win, x, y, w, ctx)
    local menu, text = ctx.menu, ctx.text
    local gold, mute = C(232, 222, 196, 255), C(150, 142, 128, 255)
    local ok_col, warn, head = C(90, 210, 110, 255), C(220, 176, 56, 255), C(96, 150, 235, 255)
    local yy = y + 6
    local rows, states = view.rows, view.states
    local name = ctx.class_name or "Your class"
    if type(rows) ~= "table" or #rows == 0 then
        text(win, x + 10, yy, warn, "Scanning the spellbook...")
        text(win, x + 10, yy + 18, mute, "Your castable spells appear here once the scan is done.")
        return 48
    end
    local ticked = 0
    for i = 1, #rows do
        if states[i] and states[i].on then ticked = ticked + 1 end
    end
    text(win, x + 10, yy, ok_col, string.format("%s rotation - %d of %d known spells ticked", name, ticked, #rows))
    text(win, x + 10, yy + 18, mute,
        "Click a spell to tick or untick it. The order for one enemy, for packs and the racials is chosen automatically.")
    yy = yy + 44

    local okc, cats = pcall(require, "data/class_spells")
    local sections = (okc and type(cats) == "table" and cats.sections) or {}
    for si = 1, #sections do
        local sec = sections[si]
        local count = 0
        for i = 1, #rows do
            if rows[i].section == sec.key then count = count + 1 end
        end
        if count > 0 then
            text(win, x + 10, yy + 2, head, string.format("%s  (%d)", sec.label, count))
            yy = yy + M.HEAD
            for i = 1, #rows do
                local row = rows[i]
                if row.section == sec.key then
                    local st = states[i] or {}
                    local on, active = st.on == true, st.active == true
                    local bmin, bmax = vec2.new(x + 16, yy + 2), vec2.new(x + 28, yy + 14)
                    local rmin, rmax = vec2.new(x + 10, yy), vec2.new(x + w - 10, yy + M.ROW - 2)
                    local hover = false
                    pcall(function() hover = menu:rect_hovered(win, rmin, rmax) == true end)
                    if hover then
                        pcall(function() win:render_rect_filled(rmin, rmax, C(52, 58, 72, 120), 3.0) end)
                    end
                    pcall(function()
                        win:render_rect_filled(bmin, bmax, on and C(90, 210, 110, 220) or C(38, 40, 48, 220), 2.0)
                    end)
                    pcall(function() win:render_rect(bmin, bmax, C(120, 130, 150, 220), 2.0, 1.0) end)
                    text(win, x + 36, yy + 1, (on and active) and gold or mute, tostring(row.name))
                    local tag
                    if not on then tag = "off"
                    elseif row.group and not active then tag = "standby"
                    elseif row.group then tag = "in use"
                    else tag = "on" end
                    local info = (row.ranks or 1) > 1 and string.format("rank %d", row.ranks) or ""
                    if row.purpose then info = tostring(row.purpose) end
                    if M.NOTES[row.name] then info = M.NOTES[row.name] end
                    text(win, x + w - 210, yy + 1, mute, info)
                    text(win, x + w - 100, yy + 1, (on and active) and ok_col or mute, tag)
                    local tip = row.tip or M.TIPS[row.name]
                    if hover and tip then
                        pcall(function() win:render_tooltip_text_only(tip, gold) end)
                    end
                    local hit = false
                    pcall(function() hit = menu:rect_clicked(win, rmin, rmax) == true end)
                    if hit then
                        local r = row
                        menu:defer(function() M.toggle(r) end)
                    end
                    yy = yy + M.ROW
                end
            end
            yy = yy + 6
        end
    end
    return (yy - y) + 10
end

return M
