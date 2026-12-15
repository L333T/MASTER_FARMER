-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- psdata.lua - Polestar addon data, read from the installed addon files
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.79 / Party 0.2.59 (user 2026-12-11: "Remove the old guide API and related data, use Polestar Addon's and LibForeverData
-- addon for all data sources"). Nothing is bundled: the files are read read-only with core.read_file (a path inside the
-- World of Warcraft folder, core.lua:663) under the same roots lfd.lua probes, parsed as TEXT (no addon code is run) and
-- cached. A missing addon or file answers empty tables and is reported once.
--
--   Polestar/QoL/ClassSpells.lua   per class: "<level>=<spell>:<cost>:<rank>[:<previous rank>[:<race mask>]],...;..."
--   Polestar/Talents/Builds.lua    T.Register({ class =, nodes = { [node] = { entry, max, spell, spec, row, col, name } },
--                                  builds = { { key =, spec =, picks = { { node, rank }, ... } } } })
--   Polestar/Nav/TravelData.lua    taxi = { { id, continent, wx, wy, uiMapID, x, y, faction mask, name, ... }, ... }
--   Polestar_Codex/Npcs1-3.lua     C.Register("npc", names, records, lo, hi); a record:
--                                  level;levelMax;faction;flags;instance;roles;loot;spawn groups...[;z..][;t..][;v..][;c..][;w..]
--                                  (Polestar/Lookup/Codex.lua decodeNpc); a spawn group "uiMap,f,x,y,x,y..." in tenths of %
--   Polestar_Codex/Items1-6.lua    an item record's sources "v<npc>,<cost>,<limited>,<flags>" are its vendors
-- ============================================================================

local M = {}

M.CLASS = { [1] = "WARRIOR", [2] = "PALADIN", [3] = "HUNTER", [4] = "ROGUE", [5] = "PRIEST", [7] = "SHAMAN", [8] = "MAGE",
    [9] = "WARLOCK", [11] = "DRUID" }
M.FILES = {
    class_spells = "Polestar/QoL/ClassSpells.lua",
    builds = "Polestar/Talents/Builds.lua",
    travel = "Polestar/Nav/TravelData.lua",
    npcs = { "Polestar_Codex/Npcs1.lua", "Polestar_Codex/Npcs2.lua", "Polestar_Codex/Npcs3.lua" },
    quests = { "Polestar_Codex/Quests1.lua", "Polestar_Codex/Quests2.lua" },   -- 0.1.86: quest prerequisites
    objects = { "Polestar_Codex/Objects1.lua" },                                -- 0.1.93: mailboxes
    items = { "Polestar_Codex/Items1.lua", "Polestar_Codex/Items2.lua", "Polestar_Codex/Items3.lua",
        "Polestar_Codex/Items4.lua", "Polestar_Codex/Items5.lua", "Polestar_Codex/Items6.lua" },
}
M.PROBE = "Polestar/Polestar.toc"

local find, sub, gsub, gmatch, match = string.find, string.sub, string.gsub, string.gmatch, string.match

local S = { root = nil, said = {}, spells = nil, builds = nil, taxi = nil, npcs = nil, item_vendors = {}, item_ranges = nil,
    quest_pre = {} }

local function say(key, msg)
    if S.said[key] then return end
    S.said[key] = true
    if core and core.log then pcall(core.log, "[mfpq] Polestar data: " .. msg) end
end

local function lfd()
    local ok, m = pcall(require, "lfd")
    return ok and type(m) == "table" and m or nil
end

--- The addon root (as lfd.ROOTS) the Polestar folders are read from, found once; nil when none answers.
function M.root()
    if S.root ~= nil then return S.root or nil end
    local L = lfd()
    local roots = L and L.ROOTS or { "_forever_/Interface/AddOns/", "Interface/AddOns/" }
    for i = 1, #roots do
        if L and L.readable(roots[i] .. M.PROBE) then
            S.root = roots[i]
            say("root", "reading the Polestar addon files from '" .. roots[i] .. "'")
            return roots[i]
        end
    end
    S.root = false
    say("root", "Polestar addon files not found (" .. M.PROBE .. ")")
    return nil
end

--- The text of one addon file (relative to the AddOns folder), or nil. Not kept: callers parse and keep what they need.
function M.read(rel)
    local root = M.root()
    if not root or type(core) ~= "table" or type(core.read_file) ~= "function" then return nil end
    local ok, s = pcall(core.read_file, root .. rel)
    if not ok or type(s) ~= "string" or #s == 0 then
        say("read:" .. rel, "could not read " .. rel)
        return nil
    end
    return s
end

local ESC = { n = "\n", t = "\t", ["\\"] = "\\", ['"'] = '"', ["'"] = "'", r = "\r" }

-- Phase 1 (docs/POLESTAR_NEXT_IMPROVEMENTS_2026-12-12.md I1): Polestar's build splits each Codex group into <Group><n>.lua and
-- chooses n itself (rust/crates/forge-data/src/codex/pack.rs), so a fixed list loses a Quests3.lua a later release adds. The
-- pack's own .toc lists the files it loads; M.FILES stays the fallback when the .toc cannot be read.
M.TOC = "Polestar_Codex/Polestar_Codex.toc"
local TOC_KIND = { npcs = "Npcs", items = "Items", quests = "Quests", objects = "Objects" }

--- The Codex files of one kind ("npcs" / "items" / "quests") the installed pack's .toc loads, in .toc order; M.FILES[kind]
--- when the .toc cannot be read or names none (said once).
function M.files(kind)
    S.toc = S.toc or {}
    if S.toc[kind] then return S.toc[kind] end
    local prefix, list = TOC_KIND[kind], {}
    local text = prefix and M.read(M.TOC) or nil
    if text then
        for line in gmatch(text, "[^\r\n]+") do
            local f = match(line, "^%s*(" .. prefix .. "%d*%.lua)%s*$")
            if f then list[#list + 1] = "Polestar_Codex/" .. f end
        end
    end
    if #list == 0 then
        list = M.FILES[kind] or {}
        say("toc:" .. tostring(kind), "no " .. tostring(kind) .. " files listed in " .. M.TOC .. " - using the built-in list")
    end
    S.toc[kind] = list
    return list
end

--- A Lua quoted string literal starting at `p` (its opening quote): its value and the position after it, or nil.
function M.lua_string(s, p)
    local q = sub(s, p, p)
    if q ~= '"' and q ~= "'" then return nil end
    local i = p + 1
    while true do
        local j = find(s, q, i, true)
        if not j then return nil end
        local k, bs = j - 1, 0
        while k > p and sub(s, k, k) == "\\" do bs, k = bs + 1, k - 1 end
        if bs % 2 == 0 then return (gsub(sub(s, p + 1, j - 1), "\\(.)", ESC)), j + 1 end
        i = j + 1
    end
end

--- Every C.Register(group, names, records, lo, hi) call of a Codex pack file: { { group, names, recs, lo, hi }, ... }.
function M.codex_calls(s)
    local out = {}
    if type(s) ~= "string" then return out end
    local at = 1
    while true do
        local a, b = find(s, "C.Register(", at, true)
        if not a then break end
        local p = find(s, "[\"']", b + 1)
        local group, p2 = nil, nil
        if p then group, p2 = M.lua_string(s, p) end
        local names, recs, p3, p4 = nil, nil, nil, nil
        if p2 then p3 = find(s, "[\"']", p2) end
        if p3 then names, p3 = M.lua_string(s, p3) end
        if p3 then p4 = find(s, "[\"'%d]", p3) end
        if p4 and (sub(s, p4, p4) == '"' or sub(s, p4, p4) == "'") then recs, p4 = M.lua_string(s, p4) end
        local lo, hi = nil, nil
        if p4 then lo, hi = match(s, "^%s*,%s*(%d+)%s*,%s*(%d+)", p4) end
        if group then out[#out + 1] = { group = group, names = names or "", recs = recs or "", lo = tonumber(lo), hi = tonumber(hi) } end
        at = (p4 or p3 or p2 or b) + 1
    end
    return out
end

local function split(s, sep)
    local t, n = {}, 0
    for f in gmatch(s .. sep, "([^" .. sep .. "]*)" .. sep) do n = n + 1 t[n] = f end
    return t, n
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Class spells
-- ---------------------------------------------------------------------------------------------------------------------

--- Every spell a class trains (Polestar's list), for a class token ("MAGE") or class id (8):
--- { { level, id, cost, rank, prev, races (client race mask, nil = every race) }, ... } in level order.
function M.class_spells(class)
    if type(class) == "number" then class = M.CLASS[class] end
    if type(class) ~= "string" then return {} end
    if S.spells == nil then
        S.spells = {}
        local s = M.read(M.FILES.class_spells)
        if s then
            for token, body in gmatch(s, "\n%s*(%u+)%s*=%s*\"([^\"]*)\"") do
                local list = {}
                for level, entries in gmatch(body .. ";", "(%d+)=([^;]*);") do
                    for e in gmatch(entries .. ",", "([^,]*),") do
                        local f = split(e, ":")
                        local id = tonumber(f[1])
                        if id then
                            list[#list + 1] = { level = tonumber(level), id = id, cost = tonumber(f[2]), rank = tonumber(f[3]),
                                prev = tonumber(f[4]), races = tonumber(f[5]) }
                        end
                    end
                end
                S.spells[token] = list
            end
        end
    end
    return S.spells[class] or {}
end

--- The spell ids a class / race trains, with each one's previous rank: class token or id, race id (nil: every race's).
function M.class_spell_ids(class, race_id)
    local bit = race_id and race_id >= 1 and race_id <= 30 and 2 ^ (race_id - 1) or nil
    local out = {}
    for _, e in ipairs(M.class_spells(class)) do
        local ok = e.races == nil or e.races == 0 or bit == nil or math.floor(e.races / bit) % 2 == 1
        if ok then
            out[#out + 1] = e.id
            -- the previous rank is not trained (rank 1 comes with the class at level 1 or from a quest): asked about too
            if e.prev then out[#out + 1] = e.prev end
        end
    end
    return out
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Talent builds
-- ---------------------------------------------------------------------------------------------------------------------

--- One class of Polestar 0.5's packed Talents/Builds.lua (its Talents.lua unpackClass): node lines
--- "N<node>|<entry>|<max>|<spell>|<tab>|<row>|<col>|<name>" and build lines "B<key>|<spec>|<split>|<url>|<node>:<rank>,...",
--- one pick per point. The first build is Polestar's default (Talents.lua: `return data.builds[1], "default"`).
function M.unpack_builds(body)
    local names, index, node_of, node_name, builds = {}, {}, {}, {}, {}
    for line in gmatch(body or "", "[^\r\n]+") do
        local tag = sub(line, 1, 1)
        if tag == "N" then
            local node, entry, name = match(line, "^N(%d+)|(%d+)|%d+|%d+|%d+|%d+|%d+|(.*)$")
            if node and name ~= "" then
                node = tonumber(node)
                node_name[node] = name
                if not index[name] then
                    names[#names + 1] = name
                    index[name] = #names
                    node_of[name] = { node = node, entry = tonumber(entry) }
                end
            end
        end
    end
    for line in gmatch(body or "", "[^\r\n]+") do
        if sub(line, 1, 1) == "B" then
            local key, rest = match(line, "^B([^|]*)|%d+|[^|]*|[^|]*|(.*)$")
            if key then
                local order = {}
                for node in gmatch(rest, "(%d+):%d+") do
                    local n = node_name[tonumber(node)]
                    if n and index[n] then order[#order + 1] = index[n] end
                end
                if #order > 0 then builds[#builds + 1] = { name = key, suggested = #builds == 0, order = order } end
            end
        end
    end
    return { names = names, builds = builds, node_of = node_of }
end

--- Polestar's talent builds for a class id, in talents.lua's shape: { names = { name, ... }, builds = { { name, suggested,
--- order = { index into names per point } } }, node_of = { [name] = { node, entry } } }, or nil.
function M.talent_builds(class_id)
    if S.builds == nil then
        S.builds = {}
        local s = M.read(M.FILES.builds)
        if s then
            local starts = {}
            local at = 1
            while true do
                local a = find(s, "T.Register(", at, true)
                if not a then break end
                starts[#starts + 1] = a
                at = a + 1
            end
            for i = 1, #starts do
                local block = sub(s, starts[i], (starts[i + 1] or (#s + 1)) - 1)
                local token = match(block, "class%s*=%s*\"(%u+)\"")
                if token then
                    local names, index, node_of, node_name = {}, {}, {}, {}
                    for node, entry, name in gmatch(block,
                        "%[(%d+)%]%s*=%s*{%s*(%d+)%s*,%s*%d+%s*,%s*%d+%s*,%s*%d+%s*,%s*%d+%s*,%s*%d+%s*,%s*\"([^\"]*)\"%s*}") do
                        node_name[tonumber(node)] = name
                        if not index[name] then
                            names[#names + 1] = name
                            index[name] = #names
                            node_of[name] = { node = tonumber(node), entry = tonumber(entry) }
                        end
                    end
                    local builds = {}
                    local bat = 1
                    while true do
                        local ka, kb, key = find(block, "key%s*=%s*\"([^\"]+)\"", bat)
                        if not ka then break end
                        local pa = find(block, "picks%s*=%s*{", kb)
                        local nk = find(block, "key%s*=%s*\"", kb + 1)
                        if not pa or (nk and pa > nk) then bat = kb + 1 else
                            local pe = find(block, "\n%s*},", pa) or #block
                            local order = {}
                            for node in gmatch(sub(block, pa, pe), "{%s*(%d+)%s*,%s*%d+%s*}") do
                                local n = node_name[tonumber(node)]
                                if n and index[n] then order[#order + 1] = index[n] end
                            end
                            if #order > 0 then builds[#builds + 1] = { name = key, suggested = #builds == 0, order = order } end
                            bat = pe
                        end
                    end
                    S.builds[token] = { names = names, builds = builds, node_of = node_of }
                else
                    local ptoken, body = match(block, "^T%.Register%(%s*\"(%u+)\"%s*,%s*%[=%[(.-)%]=%]")
                    if ptoken then S.builds[ptoken] = M.unpack_builds(body) end
                end
            end
            if next(S.builds) == nil then
                say("builds", "Talents/Builds.lua has no build this version can read - talents are not spent")
            end
        end
    end
    local token = type(class_id) == "number" and M.CLASS[class_id] or class_id
    return token and S.builds[token] or nil
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Flight points
-- ---------------------------------------------------------------------------------------------------------------------

--- Polestar's flight points: { { id, map (continent), x, y (world yards), ui_map, alliance, horde, name }, ... }.
function M.taxi()
    if S.taxi then return S.taxi end
    S.taxi = {}
    local s = M.read(M.FILES.travel)
    if not s then return S.taxi end
    local a = find(s, "taxi%s*=%s*{")
    if not a then say("taxi", "TravelData.lua: no taxi table, ignored") return S.taxi end
    local e = find(s, "\n%s*},", a) or #s
    for id, cont, wx, wy, ui, mask, name in gmatch(sub(s, a, e),
        "{(%d+),(%d+),(%-?[%d%.]+),(%-?[%d%.]+),(%d+),%-?[%d%.]+,%-?[%d%.]+,(%d+),\"([^\"]*)\"") do
        mask = tonumber(mask) or 0
        S.taxi[#S.taxi + 1] = { id = tonumber(id), map = tonumber(cont), x = tonumber(wx), y = tonumber(wy),
            ui_map = tonumber(ui), alliance = mask % 2 == 1, horde = math.floor(mask / 2) % 2 == 1, name = name }
    end
    return S.taxi
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Codex NPCs
-- ---------------------------------------------------------------------------------------------------------------------

local function decode_npc(rec)
    local t, n = split(rec, ";")
    local title, vendor_after
    while n >= 8 do
        local c = sub(t[n], 1, 1)
        if c == "v" then vendor_after = tonumber(sub(t[n], 2)) n = n - 1        -- 0.1.93: npc.vendorAfter
        elseif c == "w" or c == "c" then n = n - 1
        elseif c == "t" then title = sub(t[n], 2) n = n - 1
        else break end
    end
    local heights
    if n >= 1 and sub(t[n], 1, 1) == "z" then heights, n = split(sub(t[n], 2), ","), n - 1 end
    local roles = {}
    if t[6] and t[6] ~= "" then for r in gmatch(t[6] .. ",", "([^,]*),") do if r ~= "" then roles[r] = true end end end
    local spawns, p = {}, 0
    for i = 8, n do
        local g, m = split(t[i], ",")
        local map = tonumber(g[1])
        for k = 3, m - 1, 2 do
            p = p + 1
            local x, y = tonumber(g[k]), tonumber(g[k + 1])
            if map and x and y then
                spawns[#spawns + 1] = { map = map, x = x / 1000, y = y / 1000, z = heights and tonumber(heights[p]) or nil }
            end
        end
    end
    return { faction = t[3] ~= "" and t[3] or nil, roles = roles, title = title, spawns = spawns, vendor_after = vendor_after }
end

--- Codex NPCs that have a role or a title (vendors, trainers, flight masters ...): { [id] = { name, faction ("A" / "H" /
--- nil = both), roles = { [role] = true }, title, spawns = { { map (uiMap), x, y (0-1), z } } } }. Read once.
function M.npcs()
    if S.npcs then return S.npcs end
    S.npcs = {}
    local count = 0
    for _, rel in ipairs(M.files("npcs")) do
        for _, call in ipairs(M.codex_calls(M.read(rel))) do
            if call.group == "npc" then
                local names = {}
                for id, name in gmatch(call.names, "\n(%d+)\t[^\t\n]*\t([^\n]*)") do names[id] = name end
                for id, rec in gmatch(call.recs, "\n(%d+)\t([^\n]*)") do
                    if find(rec, "^[^;]*;[^;]*;[^;]*;[^;]*;[^;]*;[^;]") or find(rec, ";t", 1, true) then
                        local r = decode_npc(rec)
                        if next(r.roles) or r.title then
                            r.name = names[id]
                            S.npcs[tonumber(id)] = r
                            count = count + 1
                        end
                    end
                end
            end
        end
    end
    say("npcs", count .. " Codex NPCs with a role read")
    return S.npcs
end

--- 0.1.93 / Party 0.2.75 (Phase 4, I29): the Codex mailboxes - object records ending in an "m" flag (Lookup/Codex.lua
--- decodeObject: treasure;loot;spawn groups...[;z<heights>][;m<faction>][;i<instance>][;w<wing>]):
--- { [object id] = { faction ("A" / "H" / nil), spawns = { { map, x, y (0-1), z } } } }. Read once.
function M.mailboxes()
    if S.mailboxes then return S.mailboxes end
    S.mailboxes = {}
    local count = 0
    for _, rel in ipairs(M.files("objects")) do
        for _, call in ipairs(M.codex_calls(M.read(rel))) do
            if call.group == "object" then
                for id, rec in gmatch(call.recs, "\n(%d+)\t([^\n]*)") do
                    if find(rec, ";m[AH]*;?") then
                        local t, n = split(rec, ";")
                        while n >= 3 and (sub(t[n], 1, 1) == "w" or sub(t[n], 1, 1) == "i") do n = n - 1 end
                        local mf = t[n]
                        if n >= 3 and (mf == "m" or mf == "mA" or mf == "mH" or mf == "mAH") then
                            n = n - 1
                            local heights
                            if n >= 3 and sub(t[n], 1, 1) == "z" then heights, n = split(sub(t[n], 2), ","), n - 1 end
                            local spawns, p = {}, 0
                            for i = 3, n do
                                local g, m = split(t[i], ",")
                                local map = tonumber(g[1])
                                for k = 3, m - 1, 2 do
                                    p = p + 1
                                    local x, y = tonumber(g[k]), tonumber(g[k + 1])
                                    if map and x and y then
                                        spawns[#spawns + 1] = { map = map, x = x / 1000, y = y / 1000, z = heights and tonumber(heights[p]) or nil }
                                    end
                                end
                            end
                            local side = sub(mf, 2)
                            S.mailboxes[tonumber(id)] = { faction = (side == "A" or side == "H") and side or nil, spawns = spawns }
                            count = count + 1
                        end
                    end
                end
            end
        end
    end
    say("mailboxes", count .. " Codex mailboxes read")
    return S.mailboxes
end

--- The vendors (npc ids) of each item id in `ids`, from the Codex item records: { [item] = { npc, ... } }. The pack files
--- are read in order, each at most once per call, and the reading stops once every id is found; answers are cached.
function M.item_vendors(ids)
    local out, need = {}, {}
    for _, id in ipairs(ids or {}) do
        id = tonumber(id)
        if id then
            if S.item_vendors[id] then out[id] = S.item_vendors[id] else need[#need + 1] = id end
        end
    end
    if #need == 0 then return out end
    for _, rel in ipairs(M.files("items")) do
        local left = false
        for _, id in ipairs(need) do if not out[id] then left = true end end
        if not left then break end
        local text = M.read(rel)
        for _, call in ipairs(M.codex_calls(text)) do
            if call.group == "item" then
                for _, id in ipairs(need) do
                    if not out[id] and (call.lo == nil or (id >= call.lo and id <= call.hi)) then
                        local _, e = find(call.recs, "\n" .. id .. "\t", 1, true)
                        if e then
                            local stop = find(call.recs, "\n", e + 1, true) or (#call.recs + 1)
                            local list = {}
                            for npc in gmatch(";" .. sub(call.recs, e + 1, stop - 1), ";v(%d+)") do list[#list + 1] = tonumber(npc) end
                            out[id] = list
                        end
                    end
                end
            end
        end
    end
    for _, id in ipairs(need) do
        out[id] = out[id] or {}
        S.item_vendors[id] = out[id]
    end
    return out
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Codex quest prerequisites (0.1.86)
-- ---------------------------------------------------------------------------------------------------------------------
-- A Codex quest record (Polestar/Lookup/Codex.lua decodeQuest): level;minLevel;faction;races;classes;zone;start npc;
-- start object;start item;end npc;end object;PRE;rewards;choices;PREANY;objectives... - `pre` lists quests that must ALL be
-- done, `preAny` quests of which ONE must be done (Plague Spreader 58: preAny 57, The Night Watch).

local function id_list(field)
    local out = {}
    for tok in gmatch(field or "", "[^,]+") do
        local n = tonumber(tok)
        if n then out[#out + 1] = n end
    end
    return out
end

--- The prerequisites of quest `id` from the Codex quest records: { pre = { id, ... }, any = { id, ... } } (empty lists when
--- the quest has none or is not found), or nil when the Polestar files cannot be read. Each pack file is read at most once
--- per call and the reading stops at the record; answers are cached.
function M.quest_pre(id)
    id = tonumber(id)
    if not id then return nil end
    if S.quest_pre[id] ~= nil then return S.quest_pre[id] or nil end
    local read_any = false
    for _, rel in ipairs(M.files("quests")) do
        local text = M.read(rel)
        if text then read_any = true end
        for _, call in ipairs(M.codex_calls(text)) do
            if call.group == "quest" and (call.lo == nil or (id >= call.lo and id <= call.hi)) then
                local _, e = find(call.recs, "\n" .. id .. "\t", 1, true)
                if e then
                    local stop = find(call.recs, "\n", e + 1, true) or (#call.recs + 1)
                    local t = split(sub(call.recs, e + 1, stop - 1), ";")
                    local r = { pre = id_list(t[12]), any = id_list(t[15]) }
                    S.quest_pre[id] = r
                    return r
                end
            end
        end
    end
    if not read_any then return nil end            -- unreadable: asked again later
    S.quest_pre[id] = { pre = {}, any = {} }
    return S.quest_pre[id]
end

function M.reset()
    S.root, S.said, S.spells, S.builds, S.taxi, S.npcs, S.item_vendors = nil, {}, nil, nil, nil, nil, {}
    S.quest_pre, S.toc = {}, nil
    S.mailboxes = nil
end

return M
