-- ============================================================================
-- Master Farmer - Polestar Party
-- gui_party: the Party tab - the party mode switch and the status rows (required as "party/gui_party")
-- ============================================================================
-- Runs only inside the product window's existing callback: gui.lua draws the Party tab through ui.lua's on_tab_head / on_tab. This
-- file registers no callback of its own.
--
--   gui_party.rows(members, decision, holdings, now, opts) -> Row[]      PURE: tables in, tables out, no core call
--       Row = { text, color = "ok" | "warn" | "muted" }
--       members   party/roster Members, the local player first (party.status().members)
--       decision  party/plan Decision or nil (party.status().decision)
--       holdings  quests.holdings list or nil (party.status().holdings); a no_log entry is not counted
--       now       the product clock, for the wait countdown
--       opts      { leader = Member|nil (party.status().leader; without it a "leader" decision names the local player),
--                   dist = { [member.key] = yards } (party.status().dists), state = "ACTIVE"|"SOLO"|...,
--                   a member farther than ranges().far reads "far" (0.2.49: fixed distances, no leash) }
--       No leader known: the warn row "Leader unknown - set Role or Leader name (Party tab)" (follow-up F: the leader is the game group's
--       leader, found through core.party.is_leader and the MFParty lead flag; there is no election to wait for).
--       Fewer than two members -> {} (a solo player has no party to show).
--       Order: [Party: <state>], Leader row, one row per other member, Quests counts, then the wait reason or the current action.
--   gui_party.cut_utf8(text, max_chars)  whole UTF-8 characters, "..." at the cut
--   gui_party.fit(measure, text, max_w)  the longest whole-character prefix + "..." whose measured width fits; measure(text) -> pixels
--   gui_party.draw_head(win, x, y, w, hooks) -> height   the mode button and its hint (the tab head)
--   gui_party.draw(win, x, y, w, hooks)      -> height   the status rows (the tab body; 0.2.49: the leash slider is gone)
--       hooks = { button = fn(win, x, y, w, h, label) -> clicked,   (gui.lua: Menu:draw_launcher)
--                 defer  = fn(fn),                                  (gui.lua: Menu:defer - the click runs on the update tick)
--                 status = fn() -> party.status() }                 (tests; the default reads require("party").status())
--   gui_party.reset()
--
-- Text is measured with window:get_text_size_custom and drawn with window:render_text_custom_size in the same font and size
-- (AGENTS.md section 10). Every push has its pop. Native drawing runs inside pcall; an error is reported once.
-- ============================================================================

local C = require("party/constants")

local M = {}

M.NAME_MAX = 24            -- most characters of a character name shown (a sanity bound; the pixel fit is done by fit())
M.FONT_SIZE = 16           -- the product theme's small font size (ui.lua small_font_size)
M.LINE = 20                -- row pitch in pixels
M.MARGIN = 24              -- right margin kept free (scroll bar)
M.BUTTON_H = 28
M.ELLIPSIS = "..."

local S = { fit_cache = {}, fit_count = 0 }
local reported = {}

-- ---- plumbing -----------------------------------------------------------------------------------------------------------------
--- Report an error once per place (AGENTS.md section 4: not every frame).
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] gui " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        if pcall(errorlog.error, "party.gui." .. where, tostring(err)) then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, msg) end
end

local colors = {}
local COLOR_RGB = { ok = { 90, 210, 110 }, warn = { 220, 176, 56 }, muted = { 180, 170, 150 }, head = { 232, 222, 196 } }
local function color_of(name)
    local c = colors[name]
    if c == nil then
        local rgb = COLOR_RGB[name] or COLOR_RGB.muted
        local mod = require("common/color")
        c = mod.new(rgb[1], rgb[2], rgb[3], 255)
        colors[name] = c
    end
    return c
end

local function vec(x, y)
    return require("common/geometry/vector_2").new(x, y)
end

local function settings_mod()
    local m = package.loaded["settings"]
    if m == nil then
        local ok, r = pcall(require, "settings")
        if ok then m = r end
    end
    return type(m) == "table" and m or nil
end

-- ---- UTF-8 --------------------------------------------------------------------------------------------------------------------
--- The whole characters of `text`, in order. A byte that does not start or continue a valid sequence is dropped, so the result is
--- always valid UTF-8 (a name read from a native call can hold anything).
local function chars_of(text)
    local out, i, n = {}, 1, #text
    while i <= n do
        local b = text:byte(i)
        local len
        if b < 0x80 then len = 1
        elseif b >= 0xC2 and b <= 0xDF then len = 2
        elseif b >= 0xE0 and b <= 0xEF then len = 3
        elseif b >= 0xF0 and b <= 0xF4 then len = 4
        end
        local ok = len ~= nil and i + len - 1 <= n
        if ok then
            for k = 1, len - 1 do
                local c = text:byte(i + k)
                if c < 0x80 or c > 0xBF then ok = false break end
            end
        end
        if ok then
            out[#out + 1] = text:sub(i, i + len - 1)
            i = i + len
        else
            i = i + 1
        end
    end
    return out
end

--- `text` cut to `max_chars` characters (the "..." counts), on a character boundary.
function M.cut_utf8(text, max_chars)
    text = tostring(text == nil and "" or text)
    local list = chars_of(text)
    if #list <= max_chars then return table.concat(list) end
    if max_chars <= #M.ELLIPSIS then return table.concat(list, "", 1, math.max(0, math.floor(max_chars))) end
    local keep = max_chars - #M.ELLIPSIS
    local out = {}
    for i = 1, keep do out[i] = list[i] end
    return table.concat(out) .. M.ELLIPSIS
end

--- The longest prefix of whole characters that, with "...", measures within `max_w`; "" when not even "..." fits.
function M.fit(measure, text, max_w)
    text = table.concat(chars_of(tostring(text == nil and "" or text)))
    if text == "" then return "" end
    if measure(text) <= max_w then return text end
    local list = chars_of(text)
    for keep = #list - 1, 0, -1 do
        local cand = table.concat(list, "", 1, keep) .. M.ELLIPSIS
        if measure(cand) <= max_w then return cand end
    end
    return ""
end

-- ---- rows (pure) --------------------------------------------------------------------------------------------------------------
local function level_text(m)
    local lv = m.level
    if type(lv) == "number" and lv > 0 then return "Lv " .. tostring(math.floor(lv)) end
    return "Lv ?"
end

local function name_text(m)
    local name = m.name
    if type(name) ~= "string" or name == "" then name = tostring(m.key or "?") end
    return M.cut_utf8(name, M.NAME_MAX)
end

--- "<name> (Lv N) - <state>" and its colour, for one member.
local function member_text(m, me, opts)
    local base = name_text(m) .. " (" .. level_text(m) .. ")"
    if m.online == false then return base .. " - offline", "warn" end
    if m.is_self == true then return base .. " - you", "ok" end
    local d = type(opts.dist) == "table" and opts.dist[m.key] or nil
    if type(d) == "number" then
        if d > C.ranges().far then return base .. " - far", "warn" end
        return base .. " - " .. string.format("%d yd", math.floor(d + 0.5)), "ok"
    end
    if type(me) == "table" and m.map_id ~= nil and me.map_id ~= nil and m.map_id ~= me.map_id then
        return base .. " - far", "warn"
    end
    return base, "muted"
end

local function count_holdings(list)
    local do_n, assist_n = 0, 0
    for _, h in ipairs(type(list) == "table" and list or {}) do
        if type(h) == "table" and h.no_log ~= true then
            if h.mode == "DO" then do_n = do_n + 1 elseif h.mode == "ASSIST" then assist_n = assist_n + 1 end
        end
    end
    return do_n, assist_n
end

function M.rows(members, decision, holdings, now, opts)
    opts = type(opts) == "table" and opts or {}
    local out = {}
    if type(members) ~= "table" or #members < 2 then return out end
    local me = members[1]
    for _, m in ipairs(members) do
        if type(m) == "table" and m.is_self == true then me = m break end
    end
    local lead = opts.leader
    if type(lead) ~= "table" and type(decision) == "table" and decision.role == "leader" then lead = me end

    if type(opts.state) == "string" and opts.state ~= "" then
        out[#out + 1] = { text = "Party: " .. opts.state:lower(), color = "muted" }
    end
    if type(lead) == "table" then
        local text, col = member_text(lead, me, opts)
        if col == "muted" then col = "ok" end               -- a leader of unknown distance is not a warning
        local how = ({ forced = " (Role: Leader)", name = " (Leader name)" })[tostring(opts.leader_why)] or ""
        out[#out + 1] = { text = "Leader: " .. text .. how, color = col }
    else
        out[#out + 1] = { text = "Leader unknown - set Role or Leader name (Party tab)", color = "warn" }
    end
    for _, m in ipairs(members) do
        if type(m) == "table" and not (type(lead) == "table" and m.key == lead.key) then
            local text, col = member_text(m, me, opts)
            out[#out + 1] = { text = text, color = col }
        end
    end

    -- Phase 3: what party chat and Polestar's messages carried (party/pchat, party/pswire)
    if type(opts.chat) == "table" then
        local c = opts.chat
        local line = string.format("Party chat: %d sent, %d read, Polestar %d", tonumber(c.sent) or 0, tonumber(c.read) or 0,
            (tonumber(c.ps_read) or 0) + (tonumber(opts.ps_decoded) or 0))
        if type(c.cmd) == "table" and c.cmd.kind then line = line .. " - leader said " .. tostring(c.cmd.kind) end
        out[#out + 1] = { text = line, color = "muted" }
    end

    local do_n, assist_n = count_holdings(holdings)
    if do_n + assist_n > 0 then
        local parts = {}
        if do_n > 0 then parts[#parts + 1] = "DO " .. do_n end
        if assist_n > 0 then parts[#parts + 1] = "ASSIST " .. assist_n end
        out[#out + 1] = { text = "Quests: " .. table.concat(parts, ", "), color = "muted" }
    end

    if type(decision) == "table" then
        local reason = type(decision.reason) == "string" and decision.reason or ""
        if decision.action == "wait" then
            local text = "Waiting: " .. (reason ~= "" and reason or "a member")
            if type(decision.wait_until) == "number" and type(now) == "number" then
                text = text .. " (" .. math.max(0, math.ceil(decision.wait_until - now)) .. " s left)"
            end
            out[#out + 1] = { text = text, color = "warn" }
        elseif type(decision.action) == "string" and decision.action ~= "" then
            local text = "Now: " .. decision.action
            if reason ~= "" then text = text .. " (" .. reason .. ")" end
            out[#out + 1] = { text = text, color = "muted" }
        end
    end
    return out
end

-- ---- drawing ------------------------------------------------------------------------------------------------------------------
local function font_id()
    return require("common/enums").window_enums.font_id.FONT_SMALL
end

--- A measure function for one window: pixels of a text at the drawing font and size, cached (rows change little between frames).
local function measurer(win, font, size)
    return function(text)
        local key = size .. "\0" .. text
        local hit = S.fit_cache[key]
        if hit ~= nil then return hit end
        local v = win:get_text_size_custom(font, size, text)
        local tv = type(v)
        local ok, vx = false, nil
        if tv == "table" or tv == "userdata" then ok, vx = pcall(function() return v.x end) end   -- a vec2 may be userdata
        local px = (ok and type(vx) == "number") and vx or (#text * 8)
        if S.fit_count > 256 then S.fit_cache, S.fit_count = {}, 0 end
        S.fit_cache[key] = px
        S.fit_count = S.fit_count + 1
        return px
    end
end

--- Draw `lines` ({text, color}) at x, y inside a clip rectangle; returns the height used. Push and pop are paired whatever happens.
local function paint(win, x, y, w, lines, where)
    local size = M.FONT_SIZE
    local height = #lines * M.LINE
    if height < 1 then return 0 end
    local pushed = pcall(function() win:push_clip_rect(vec(x, y), vec(x + w, y + height), true) end)
    local ok, err = pcall(function()
        local font = font_id()
        local measure = measurer(win, font, size)
        local max_w = w - M.MARGIN
        for i, line in ipairs(lines) do
            local text = M.fit(measure, line.text, max_w)
            if text ~= "" then
                win:render_text_custom_size(font, vec(x + 2, y + (i - 1) * M.LINE), color_of(line.color), size, text)
            end
        end
    end)
    if pushed then pcall(win.pop_clip_rect, win) end
    if not ok then report(where, err) end
    return height
end

local function read_status(hooks)
    local fn = hooks.status
    if type(fn) ~= "function" then
        local ok, p = pcall(require, "party")
        if not ok or type(p) ~= "table" or type(p.status) ~= "function" then
            if not ok then report("status.require", p) end
            return nil
        end
        fn = p.status
    end
    local ok, st = pcall(fn)
    if not ok then
        report("status", st)
        return nil
    end
    return type(st) == "table" and st or nil
end

function M.reset()
    S.fit_cache, S.fit_count = {}, 0
    reported = {}
    colors = {}
end

function M.draw_head(win, x, y, w, hooks)
    hooks = type(hooks) == "table" and hooks or {}
    x, y, w = x or 0, y or 0, w or 400
    local s = settings_mod()
    local loaded = s ~= nil and type(s.is_loaded) == "function" and s.is_loaded() == true
    local on = s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1
    local label
    if not loaded then
        label = "Party mode: waiting for the character"
    elseif on then
        label = "Party mode: ON (click to switch off)"
    else
        label = "Party mode: OFF (click to switch on)"
    end
    local clicked = false
    if type(hooks.button) == "function" then
        local ok, res = pcall(hooks.button, win, x + 12, y + 4, math.max(60, w - 38), M.BUTTON_H, label)
        if ok then clicked = res == true else report("button", res) end
    end
    if clicked and loaded and type(hooks.defer) == "function" then
        local target = on and 0 or 1
        hooks.defer(function()
            local st = settings_mod()
            if st and loaded then st.set_party_mode(target) end
        end)
    end
    local lines = {}
    if not loaded then
        lines[1] = { text = "Settings are read when the character is in the world.", color = "muted" }
    elseif not on then
        lines[1] = { text = "Off: questing alone, exactly as Polestar Questing.", color = "muted" }
    else
        lines[1] = { text = "On: the party quests together.", color = "ok" }
        lines[2] = { text = "Form the group and set its leader in the game before Start.", color = "muted" }
    end
    local used = paint(win, x + 12, y + 4 + M.BUTTON_H + 6, math.max(60, w - 14), lines, "head")
    return 4 + M.BUTTON_H + 6 + used + 8
end

function M.draw(win, x, y, w, hooks)
    hooks = type(hooks) == "table" and hooks or {}
    x, y, w = x or 0, y or 0, w or 400
    local lines = {}
    local st = read_status(hooks)
    local list = {}
    if st then
        local now = hooks.now
        if type(now) == "function" then
            local okn, v = pcall(now)
            now = okn and v or nil
        end
        if type(now) ~= "number" then
            local izi = package.loaded["common/izi_sdk"]
            local okn, v = pcall(function() return izi.now() end)
            now = okn and v or nil
        end
        local ok, rs = pcall(M.rows, st.members, st.decision, st.holdings, now,
            { leader = st.leader, dist = st.dists, state = st.state, leader_why = st.leader_why, chat = st.chat,
              ps_decoded = st.ps_decoded })
        if ok then list = rs else report("rows", rs) end
    end
    if #list == 0 then
        lines[1] = { text = "No party yet. Questing alone.", color = "muted" }
    else
        lines = list
    end
    local used = paint(win, x + 12, y + 4, math.max(60, w - 14), lines, "draw")
    return 4 + used + 8
end

return M
