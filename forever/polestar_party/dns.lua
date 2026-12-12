-- ============================================================================
-- Master Farmer - Polestar
-- dns: the Vendor tab's "Do Not Sell" list - the add box, "Add from bags", the
-- list rows (required as "dns")
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- Runs only inside the product window's existing callback: gui.lua's Vendor tab
-- draw calls dns.draw. This file registers no callback of its own.
--
-- Where things live:
--   the list            settings.lua (dns_list, per character file)
--   the sell / delete   vendor.is_protected (vendor.lua), one test for every path
--   reagent ids         data/class_reagents.lua (LibForeverData ids)
--
--   dns.parse(text)                -> { id = n } | { name = s } | nil, message     PURE
--       an id ("17020"), a link ("|Hitem:17020:...|h[Arcane Powder]|h", "item:17020"), or a name ("[Arcane Powder]", "arcane powder")
--   dns.resolve(text, lookup)      -> id | nil, message                           PURE
--       lookup(lower_case_name) -> array of ids. A name that is not known is refused; it is never guessed.
--   dns.bag_choices(entries, exclude) -> array { id, name, count, label }          PURE
--   dns.rows(list_ids, names, auto_entries, protect_on) -> array { id, text, removable, auto }   PURE
--   dns.cut_utf8(text, max_chars), dns.fit(measure, text, max_w)                  PURE, whole UTF-8 characters
--   dns.refresh(player, now)       the bag scan and the name cache, at most every REFRESH seconds
--   dns.draw(win, x, y, w, hooks)  -> height
--       hooks = { button = fn(win, x, y, w, h, label) -> clicked,     (gui.lua: Menu:draw_launcher)
--                 dropdown = fn(win, id, x, y, width, label, items, index) -> index, next_y,   (Menu:draw_dropdown)
--                 defer = fn(fn),                                      (Menu:defer - runs on the update tick)
--                 input = fn() -> the mfz_dns_input text_input,
--                 protected = fn() -> bool,                            (gui.reagents_protected)
--                 player = fn() -> the local player, now = fn() -> seconds }
--
-- CHEAP PER FRAME. core.quests.get_item_info and the bag list are read by
-- refresh() only, at most once every REFRESH seconds, and an item's info is
-- asked once (a name the game has not loaded yet is asked again after
-- NAME_RETRY). Rows are rebuilt only when the list, the scan or the Protect box
-- changes. Text is measured with window:get_text_size_custom and drawn with
-- window:render_text_custom_size in the same font and size (AGENTS.md 10).
-- ============================================================================

local M = {}

M.INPUT_ID = "mfz_dns_input"
M.DROPDOWN_ID = "mfz_dns_bags"
M.REFRESH = 2.0
M.NAME_RETRY = 10.0
M.FONT_SIZE = 16
M.LINE = 20
M.ROW = 26
M.BUTTON_W = 110
M.BUTTON_H = 22
M.MARGIN = 24
M.ELLIPSIS = "..."
local ID_MAX = 2147483647

local S = {
    t = nil, scans = 0, class_id = nil,
    info = {},            -- item id -> { name, class_id } (false while unknown)
    asked = {},           -- item id -> when get_item_info was last asked
    bag = {},             -- { id, name, count } from the last scan
    bag_reagents = {},    -- item id -> name: bag items of item class 5
    autos = {},           -- the "auto" rows: { id, name }
    choices = {}, labels = {}, pick = 1, choices_key = nil,
    rows = {}, rows_key = nil,
    status = "", status_color = "muted",
    fit_cache = {}, fit_n = 0,
}
local reported = {}

-- ---- plumbing -----------------------------------------------------------------------------------------------------------------
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        if pcall(errorlog.error, "dns." .. where, tostring(err)) then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then
        pcall(core.log_error, "[Master Farmer] Do Not Sell " .. where .. ": " .. tostring(err))
    end
end

local function mod(name)
    local m = package.loaded[name]
    if m == nil then
        local ok, r = pcall(require, name)
        if ok then m = r end
    end
    return type(m) == "table" and m or nil
end

local colors = {}
local COLOR_RGB = { ok = { 90, 210, 110 }, warn = { 220, 176, 56 }, muted = { 180, 170, 150 }, head = { 232, 222, 196 },
    auto = { 96, 150, 235 } }
local function color_of(name)
    local c = colors[name]
    if c == nil then
        local rgb = COLOR_RGB[name] or COLOR_RGB.muted
        c = require("common/color").new(rgb[1], rgb[2], rgb[3], 255)
        colors[name] = c
    end
    return c
end

local function vec(x, y)
    return require("common/geometry/vector_2").new(x, y)
end

local function trim(s)
    return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function valid_id(v)
    local n = tonumber(v)
    if type(n) ~= "number" or n < 1 or n > ID_MAX or math.floor(n) ~= n then return nil end
    return n
end

-- ---- UTF-8 --------------------------------------------------------------------------------------------------------------------
--- The whole characters of `text`; a byte that does not start or continue a valid sequence is dropped.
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
    local list = chars_of(tostring(text == nil and "" or text))
    if #list <= max_chars then return table.concat(list) end
    if max_chars <= #M.ELLIPSIS then return table.concat(list, "", 1, math.max(0, math.floor(max_chars))) end
    return table.concat(list, "", 1, max_chars - #M.ELLIPSIS) .. M.ELLIPSIS
end

--- The longest prefix of whole characters that, with "...", measures within `max_w`; "" when not even "..." fits.
function M.fit(measure, text, max_w)
    local list = chars_of(tostring(text == nil and "" or text))
    local whole = table.concat(list)
    if whole == "" then return "" end
    if measure(whole) <= max_w then return whole end
    for keep = #list - 1, 0, -1 do
        local cand = table.concat(list, "", 1, keep) .. M.ELLIPSIS
        if measure(cand) <= max_w then return cand end
    end
    return ""
end

-- ---- parsing (pure) -----------------------------------------------------------------------------------------------------------
function M.parse(text)
    if type(text) ~= "string" then return nil, "Type an item id, name or link first." end
    local t = trim(text)
    if t == "" then return nil, "Type an item id, name or link first." end
    local link = t:match("|Hitem:(%d+)") or t:match("^item:(%d+)")
    if link then
        local id = valid_id(link)
        if not id then return nil, "That link holds no valid item id." end
        return { id = id }
    end
    if t:match("^%d+$") then
        local id = valid_id(t)
        if not id then return nil, "Not a valid item id (1 to " .. ID_MAX .. ")." end
        return { id = id }
    end
    local name = t:match("^%[(.+)%]$") or t
    name = trim(name)
    if name == "" then return nil, "Type an item id, name or link first." end
    return { name = name }
end

function M.resolve(text, lookup)
    local p, err = M.parse(text)
    if not p then return nil, err end
    if p.id then return p.id end
    local ids = type(lookup) == "function" and lookup(p.name:lower()) or nil
    if type(ids) ~= "table" or #ids == 0 then
        return nil, 'Not found: "' .. M.cut_utf8(p.name, 40) .. '" - put the item in your bags or type its id.'
    end
    if #ids > 1 then
        return nil, 'Several items are called "' .. M.cut_utf8(p.name, 40) .. '" - type the item id.'
    end
    return ids[1]
end

-- ---- choices and rows (pure) --------------------------------------------------------------------------------------------------
function M.bag_choices(entries, exclude)
    exclude = type(exclude) == "table" and exclude or {}
    local by, out = {}, {}
    for _, e in ipairs(type(entries) == "table" and entries or {}) do
        local id = type(e) == "table" and valid_id(e.id) or nil
        if id and not exclude[id] then
            local c = by[id]
            if not c then
                c = { id = id, name = (type(e.name) == "string" and e.name ~= "") and e.name or ("item " .. id), count = 0 }
                by[id] = c
                out[#out + 1] = c
            end
            local n = tonumber(e.count)
            c.count = c.count + ((n and n > 0) and n or 1)
        end
    end
    table.sort(out, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        return a.id < b.id
    end)
    for _, c in ipairs(out) do
        c.label = string.format("%s x%d  (%d)", M.cut_utf8(c.name, 40), c.count, c.id)
    end
    return out
end

local function label_of(id, name)
    if type(name) == "string" and name ~= "" then
        return string.format("%s  (%d)", name, id)
    end
    return string.format("item %d", id)
end

function M.rows(list_ids, names, auto_entries, protect_on)
    names = type(names) == "table" and names or {}
    local out, seen = {}, {}
    for _, id in ipairs(type(list_ids) == "table" and list_ids or {}) do
        if not seen[id] then
            seen[id] = true
            out[#out + 1] = { id = id, text = label_of(id, names[id]), removable = true, auto = false }
        end
    end
    if protect_on == true then
        for _, e in ipairs(type(auto_entries) == "table" and auto_entries or {}) do
            if type(e) == "table" and type(e.id) == "number" and not seen[e.id] then
                seen[e.id] = true
                out[#out + 1] = { id = e.id, text = label_of(e.id, e.name or names[e.id]) .. "  - auto: class reagent",
                    removable = false, auto = true }
            end
        end
    end
    return out
end

-- ---- the cache (impure, time-gated) -------------------------------------------------------------------------------------------
--- Ask the game for an item once (again after NAME_RETRY while it has no name).
local function item_info(id, now)
    local have = S.info[id]
    if have then return have end
    local last = S.asked[id]
    if last and (now - last) < M.NAME_RETRY then return nil end
    S.asked[id] = now
    local ok, info = pcall(function() return core.quests.get_item_info(id) end)
    if ok and type(info) == "table" and type(info.name) == "string" and info.name ~= "" then
        S.info[id] = { name = info.name, class_id = info.class_id }
        return S.info[id]
    end
    if not ok then report("get_item_info", info) end
    return nil
end

local function name_of(id)
    local i = S.info[id]
    if i then return i.name end
    local cr = mod("data/class_reagents")
    return cr and cr.name_of(id) or nil
end

local function protect_on(hooks)
    if type(hooks) == "table" and type(hooks.protected) == "function" then
        local ok, v = pcall(hooks.protected)
        return ok and v == true
    end
    local g = package.loaded["gui"]
    if type(g) == "table" and type(g.reagents_protected) == "function" then
        local ok, v = pcall(g.reagents_protected)
        return ok and v == true
    end
    return true
end

--- The reagents shown as "auto": the class table of the character's class and the bag items of item class 5.
local function auto_entries()
    local out = {}
    local cr = mod("data/class_reagents")
    if cr and type(S.class_id) == "number" then
        for _, e in ipairs(cr.for_class(S.class_id)) do out[#out + 1] = { id = e.id, name = name_of(e.id) or e.name } end
    end
    local extra = {}
    for id, name in pairs(S.bag_reagents) do extra[#extra + 1] = { id = id, name = name } end
    table.sort(extra, function(a, b) return a.name < b.name end)
    for _, e in ipairs(extra) do out[#out + 1] = e end
    return out
end

--- 0.1.33 (audit API-08): the update tick's refresh (throttled by M.REFRESH like the draw's was).
function M.tick(player, now)
    if type(now) ~= "number" then return false end
    M.ticked_at = now
    local s = mod("settings")
    if not (s and type(s.dns_ready) == "function" and s.dns_ready() == true) then return false end
    local ok, v = pcall(M.refresh, player, now)
    if not ok then report("refresh", v) return false end
    return v
end

function M.refresh(player, now)
    if type(now) ~= "number" then return false end
    if S.t ~= nil and (now - S.t) < M.REFRESH and now >= S.t then return false end
    S.t = now
    S.scans = S.scans + 1
    if player then
        local ok, c = pcall(function() return player:get_class() end)
        if ok and type(c) == "number" then S.class_id = c end
    end
    local bag, reagents = {}, {}
    local bags = mod("bags")
    local list = {}
    if bags and type(bags.list) == "function" then
        local ok, l = pcall(bags.list, player)
        if ok and type(l) == "table" then list = l elseif not ok then report("bags", l) end
    end
    for i = 1, #list do
        local e = list[i]
        local id = type(e) == "table" and valid_id(e.item_id) or nil
        if id then
            local info = item_info(id, now)
            local name = info and info.name or name_of(id)
            bag[#bag + 1] = { id = id, name = name, count = e.count }
            if info and info.class_id == 5 then reagents[id] = name end
        end
    end
    S.bag, S.bag_reagents = bag, reagents
    S.autos = auto_entries()
    local s = mod("settings")
    if s and type(s.dns_list) == "function" then
        for _, id in ipairs(s.dns_list()) do item_info(id, now) end
    end
    return true
end

--- Every id a lower-case name may mean: the names seen in the bags or on the list, and the class reagent data.
local function lookup(lower)
    local out, seen = {}, {}
    for id, i in pairs(S.info) do
        if i.name:lower() == lower and not seen[id] then seen[id] = true out[#out + 1] = id end
    end
    local cr = mod("data/class_reagents")
    local by = cr and cr.ids_by_name() or {}
    for _, id in ipairs(by[lower] or {}) do
        if not seen[id] then seen[id] = true out[#out + 1] = id end
    end
    table.sort(out)
    return out
end
M.lookup = lookup

function M.reset()
    S.t, S.scans, S.class_id = nil, 0, nil
    S.info, S.asked, S.bag, S.bag_reagents = {}, {}, {}, {}
    S.autos, S.choices, S.labels, S.pick, S.choices_key = {}, {}, {}, 1, nil
    S.rows, S.rows_key = {}, nil
    S.status, S.status_color = "", "muted"
    S.fit_cache, S.fit_n = {}, 0
    reported, colors = {}, {}
end

-- ---- drawing ------------------------------------------------------------------------------------------------------------------
local function font_id()
    return require("common/enums").window_enums.font_id.FONT_SMALL
end

local function measurer(win, font, size)
    return function(text)
        local key = size .. "\0" .. text
        local hit = S.fit_cache[key]
        if hit ~= nil then return hit end
        local v = win:get_text_size_custom(font, size, text)
        local tv = type(v)
        local ok, vx = false, nil
        if tv == "table" or tv == "userdata" then ok, vx = pcall(function() return v.x end) end
        local px = (ok and type(vx) == "number") and vx or (#text * 8)
        if S.fit_n > 512 then S.fit_cache, S.fit_n = {}, 0 end
        S.fit_cache[key] = px
        S.fit_n = S.fit_n + 1
        return px
    end
end

--- One line of text at x, y, fitted to w, inside its own clip rectangle (push and pop paired whatever happens).
local function text_at(win, x, y, w, text, color)
    if w < 8 then return end
    local pushed = pcall(function() win:push_clip_rect(vec(x, y), vec(x + w, y + M.LINE), true) end)
    local ok, err = pcall(function()
        local font, size = font_id(), M.FONT_SIZE
        local shown = M.fit(measurer(win, font, size), text, w - 4)
        if shown ~= "" then
            win:render_text_custom_size(font, vec(x + 2, y), color_of(color), size, shown)
        end
    end)
    if pushed then pcall(win.pop_clip_rect, win) end
    if not ok then report("text", err) end
end

local function button(hooks, win, x, y, w, label)
    if type(hooks.button) ~= "function" then return false end
    local ok, res = pcall(hooks.button, win, x, y, w, M.BUTTON_H, label)
    if not ok then report("button", res) return false end
    return res == true
end

local function set_status(text, color)
    S.status, S.status_color = text, color or "muted"
end

local function defer(hooks, fn)
    if type(hooks.defer) == "function" then hooks.defer(fn) else fn() end
end

--- Queue an add for the update tick; the status line says what happened.
local function queue_add(hooks, id)
    defer(hooks, function()
        local s = mod("settings")
        if not s then return end
        local ok, why = s.dns_add(id)
        local label = label_of(id, name_of(id))
        if ok then set_status("Added " .. label .. ". It is never sold or deleted.", "ok")
        else set_status("Not added: " .. label .. " - " .. tostring(why), "warn") end
    end)
end

function M.draw(win, x, y, w, hooks)
    hooks = type(hooks) == "table" and hooks or {}
    x, y, w = x or 0, y or 0, w or 400
    local s = mod("settings")
    local loaded = s ~= nil and type(s.dns_ready) == "function" and s.dns_ready() == true
    local now = nil
    if type(hooks.now) == "function" then
        local ok, v = pcall(hooks.now)
        now = ok and v or nil
    end
    local player = nil
    if type(hooks.player) == "function" then
        local ok, v = pcall(hooks.player)
        player = ok and v or nil
    end
    -- 0.1.33 (audit API-08): the bag / class / item reads belong to the update tick (M.tick, gui.refresh_view). The
    -- draw refreshes only for a product whose tick does not call M.tick (nothing ticked within 3 refresh periods).
    local ticked = type(now) == "number" and M.ticked_at ~= nil and now >= M.ticked_at and (now - M.ticked_at) <= 3 * M.REFRESH
    if loaded and not ticked then
        local ok, err = pcall(M.refresh, player, now)
        if not ok then report("refresh", err) end
    end
    local protect = protect_on(hooks)
    local list = (loaded and s) and s.dns_list() or {}
    local listed = {}
    for _, id in ipairs(list) do listed[id] = true end
    local autos = S.autos

    local yy = y + 4
    local inner = math.max(60, w - 14)
    text_at(win, x + 12, yy, inner, "Do Not Sell list - these items are never sold at a vendor or deleted as junk.", "head")
    yy = yy + M.LINE + 2
    if not loaded then
        text_at(win, x + 12, yy, inner, "Waiting for the character: the list is read with its settings.", "muted")
        return (yy - y) + M.LINE + 8
    end

    -- (a) the box above (an id, a name or a link) and Add
    if button(hooks, win, x + 12, yy, M.BUTTON_W, "Add") then
        local text = ""
        if type(hooks.input) == "function" then
            local okb, box = pcall(hooks.input)
            if okb and box ~= nil then
                local okt, t = pcall(box.get_text, box)
                if okt and type(t) == "string" then text = t elseif not okt then report("input.get_text", t) end
                local id, err = M.resolve(text, lookup)
                if id and listed[id] then
                    set_status(label_of(id, name_of(id)) .. " is on the list already.", "muted")
                elseif id and #list >= (s.DNS_MAX or 300) then
                    set_status("The list is full (" .. tostring(s.DNS_MAX or 300) .. " items).", "warn")
                elseif id then
                    local okc, cerr = pcall(box.set_buffer, box, "")
                    if not okc then report("input.set_buffer", cerr) end
                    queue_add(hooks, id)
                else
                    set_status(tostring(err), "warn")
                end
            elseif not okb then
                report("input", box)
            end
        end
    end
    text_at(win, x + 12 + M.BUTTON_W + 10, yy + 2, math.max(20, inner - M.BUTTON_W - 10),
        "Type an item id, name or link in the box above, then Add.", "muted")
    yy = yy + M.BUTTON_H + 10

    -- (b) Add from bags
    local exclude = {}
    for id in pairs(listed) do exclude[id] = true end
    if protect then for _, e in ipairs(autos) do exclude[e.id] = true end end
    local key_c = tostring(S.scans) .. ":" .. tostring(s.dns_rev and s.dns_rev() or 0) .. ":" .. tostring(protect)
    if S.choices_key ~= key_c then
        S.choices_key = key_c
        S.choices = M.bag_choices(S.bag, exclude)
        S.labels = {}
        for i, c in ipairs(S.choices) do S.labels[i] = c.label end
        if #S.labels == 0 then S.labels[1] = "(nothing in the bags to add)" end
        if S.pick > #S.choices then S.pick = 1 end
    end
    local dd_w = math.max(120, inner - M.BUTTON_W - 20)
    local next_y = yy + 54
    if type(hooks.dropdown) == "function" then
        local ok, idx, ny = pcall(hooks.dropdown, win, M.DROPDOWN_ID, x + 12, yy, dd_w, "Add from bags", S.labels, S.pick)
        if ok then
            if type(idx) == "number" and idx >= 1 then S.pick = math.floor(idx) end
            if type(ny) == "number" then next_y = ny end
        else
            report("dropdown", idx)
        end
    end
    if button(hooks, win, x + 12 + dd_w + 10, yy + 20, M.BUTTON_W, "Add selected") then
        local c = S.choices[S.pick]
        if c then queue_add(hooks, c.id) else set_status("Nothing in the bags to add.", "muted") end
    end
    yy = math.max(next_y, yy + 20 + M.BUTTON_H + 8)

    -- (d) the status line
    if S.status ~= "" then
        text_at(win, x + 12, yy, inner, S.status, S.status_color)
        yy = yy + M.LINE + 4
    end

    -- (c) the list
    local key_r = tostring(s.dns_rev and s.dns_rev() or 0) .. ":" .. tostring(S.scans) .. ":" .. tostring(protect)
    if S.rows_key ~= key_r then
        S.rows_key = key_r
        local names = {}
        for _, id in ipairs(list) do names[id] = name_of(id) end
        S.rows = M.rows(list, names, autos, protect)
    end
    text_at(win, x + 12, yy, inner, string.format("On the list: %d of %d.  Class reagents: %s", #list, s.DNS_MAX or 300,
        protect and "protected automatically" or "not protected (Protect class reagents is off)"), protect and "muted" or "warn")
    yy = yy + M.LINE + 4
    for _, row in ipairs(S.rows) do
        local text_w = inner - (row.removable and (M.BUTTON_W + 10) or 0)
        text_at(win, x + 12, yy + 3, text_w, row.text, row.auto and "auto" or "head")
        if row.removable and button(hooks, win, x + 12 + inner - M.BUTTON_W, yy, M.BUTTON_W, "Remove") then
            local id = row.id
            defer(hooks, function()
                local st = mod("settings")
                if st and st.dns_remove(id) then set_status("Removed " .. label_of(id, name_of(id)) .. ".", "muted") end
            end)
        end
        yy = yy + M.ROW
    end
    if #S.rows == 0 then
        text_at(win, x + 12, yy, inner, "Nothing on the list yet.", "muted")
        yy = yy + M.LINE
    end
    return (yy - y) + 8
end

return M
