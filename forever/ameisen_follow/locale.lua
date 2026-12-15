-- ============================================================================
-- Auto BG - locale.lua (3.27.0, docs/FOREVER_AUTO_BG_KOREAN_PLAN.md)
-- Display language for the window, menu, pop-ups and the raid message, and the
-- English identity of client-named spells and auras.
-- ============================================================================
-- TWO SEPARATE JOBS
--   1. DISPLAY. L.t(key, ...) reads the selected catalog (locales/<id>.lua) and
--      falls back to its English entry. L.note(text) turns an English status line
--      into the selected language at the point it is drawn: the product keeps its
--      own state, logs and decisions in English. The language is the Settings-tab
--      box "Language" (menu.lua auto_bg_language): no declared API reports the
--      game's text language (docs/API_REQUESTS.md), so it is chosen by the player.
--   2. GAMEPLAY. Rotations, spell families and aura checks compare ENGLISH names.
--      A Korean-text client names spells and auras in Korean, whatever the display
--      language is, so L.name_of(id, name) returns the English name by spell id
--      (data/spell_en.lua, tools/gen_auto_bg_spell_en.py) whenever the client's name
--      is not plain ASCII. An English client never loads that table and every name
--      passes through unchanged. Client error and gossip words are matched in BOTH
--      languages (L.words) for the same reason.
-- Locale ids stay inside Auto BG.
-- ============================================================================

local L = {}

L.IDS = { "enUS", "koKR" }
L.LABELS = { "English", "한국어 (Korean)" }

local cats = {}
local function catalog(id)
    local c = cats[id]
    if c == nil then
        local ok, t = pcall(require, "locales/" .. id)
        c = (ok and type(t) == "table") and t or false
        cats[id] = c
    end
    return c or nil
end
L._catalog = catalog

L.id = "enUS"
L.gen = 0                      -- bumps on every change: cached labels refresh in place
local note_cache, note_n = {}, 0

--- Select the display catalog; an unknown id selects English. True when it changed.
function L.set(id)
    if id ~= "koKR" then id = "enUS" end
    if id == L.id then return false end
    L.id = id
    L.gen = L.gen + 1
    note_cache, note_n = {}, 0
    return true
end

--- Select by the Language box's 1-based index.
function L.set_index(i) return L.set(L.IDS[tonumber(i) or 1] or "enUS") end

function L.korean() return L.id == "koKR" end

--- The text of `key` in the selected language (English when missing there), formatted
--- with the arguments if any. A key missing from both catalogs is returned as it is.
function L.t(key, ...)
    local cur = catalog(L.id)
    local s = cur and cur[key]
    if type(s) ~= "string" then
        local en = catalog("enUS")
        s = en and en[key]
    end
    if type(s) ~= "string" then s = tostring(key) end
    if select("#", ...) > 0 then
        local ok, out = pcall(string.format, s, ...)
        if ok then return out end
    end
    return s
end

--- The text of `key`, or `fallback` when neither catalog has the key (data-driven keys).
function L.t_or(key, fallback)
    local cur, en = catalog(L.id), catalog("enUS")
    local s = (cur and cur[key]) or (en and en[key])
    if type(s) == "string" then return s end
    return fallback
end

--- A list of keys as display strings (combobox items).
function L.list(keys)
    local out = {}
    for i = 1, #keys do out[i] = L.t(keys[i]) end
    return out
end

-- ------------------------------------------------------------- notes ---
--- An English status line in the selected language. English: unchanged. Otherwise
--- the catalog's NOTES (exact lines, then { pattern, replacement } in order), and a
--- "Label: rest" line has its label and its rest translated separately. A line no
--- rule knows is shown as it is (player and NPC names stay as the client gives them).
local function translate(text)
    local cur = catalog(L.id)
    if not cur then return text end
    local exact = cur.NOTE_EXACT
    if exact and exact[text] then return exact[text] end
    local pats = cur.NOTES
    if pats then
        for i = 1, #pats do
            local p = pats[i]
            if string.find(text, p[1]) then
                local ok, out = pcall(string.gsub, text, p[1], p[2], 1)
                if ok then return out end
            end
        end
    end
    local label, rest = string.match(text, "^([%a][%w %-%*/]-):%s+(.+)$")
    local labels = cur.NOTE_LABELS
    if label and labels and labels[label] then
        return labels[label] .. ": " .. translate(rest)
    end
    return text
end

function L.note(text)
    if type(text) ~= "string" or text == "" or L.id == "enUS" then return text end
    local hit = note_cache[text]
    if hit then return hit end
    local out = translate(text)
    if note_n >= 400 then note_cache, note_n = {}, 0 end
    note_cache[text], note_n = out, note_n + 1
    return out
end

-- ------------------------------------------------------- game names ---
local spell_en = nil          -- data/spell_en.lua, loaded on the first non-ASCII name
local function en_table()
    if spell_en == nil then
        local ok, t = pcall(require, "data/spell_en")
        spell_en = (ok and type(t) == "table") and t or false
    end
    return spell_en or nil
end
L._en_table = en_table

--- English name of spell `id` when the client named it `name`. Plain ASCII names (an
--- English client) are returned as they are; any other name is looked up by id, then
--- in the aura aliases of every catalog (exact client names), else kept.
function L.name_of(id, name)
    if type(name) ~= "string" or name == "" then return name end
    if not string.find(name, "[\128-\255]") then return name end
    local t = en_table()
    local en = t and tonumber(id) and t[tonumber(id)]
    if type(en) == "string" then return en end
    for i = 1, #L.IDS do
        local c = catalog(L.IDS[i])
        local alias = c and c.AURA_ALIAS
        if alias and alias[name] then return alias[name] end
    end
    return name
end

--- core.spell_book.get_spell_name(id) as an English name (L.name_of), or nil.
function L.spell_name(id)
    if id == nil then return nil end
    local ok, n = pcall(core.spell_book.get_spell_name, id)
    if not ok or type(n) ~= "string" then return nil end
    return L.name_of(id, n)
end

--- The English name of a buff / debuff row ({ buff_id, buff_name }).
function L.aura_name(a)
    if type(a) ~= "table" then return nil end
    return L.name_of(a.buff_id, a.buff_name)
end

--- Client words of one kind (err_mount, err_moving, err_item, err_los, gossip) from EVERY
--- catalog, lower-cased - the client's language is not the display language.
local words_cache = {}
function L.words(kind)
    local w = words_cache[kind]
    if w then return w end
    w = {}
    for i = 1, #L.IDS do
        local c = catalog(L.IDS[i])
        local list = c and c.WORDS and c.WORDS[kind]
        if type(list) == "table" then
            for j = 1, #list do w[#w + 1] = string.lower(list[j]) end
        end
    end
    words_cache[kind] = w
    return w
end

--- Does the (already lower-cased) text contain one of the words of `kind`?
function L.has_word(text, kind)
    if type(text) ~= "string" then return false end
    local w = L.words(kind)
    for i = 1, #w do
        if string.find(text, w[i], 1, true) then return true end
    end
    return false
end

return L
