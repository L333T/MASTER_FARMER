-- LibForeverData reader (Polestar Questing 0.1.7).
-- The addon keeps its database as plain text in the WoW folder; core.read_file / get_file_size read it read-only. Nothing
-- is bundled. A kind's file is read once, lazily, on the first lookup; one record is found with a plain string.find on
-- "\n<id>\t" (as the addon's LuaChunks:Raw does) and decoded on its own. If the addon is missing or its layout differs,
-- every call answers nil and one line is reported.
-- Npc record: "<id>\t<name>;<subName>;<minLevel>;<maxLevel>;<factionTemplate>;<rank>" (fields % escaped).
local M = {}

-- 2026-12-05 (in-game: "addon data not found (_forever_/Interface/AddOns/LibForeverData/Data/Quests.lua)" although the file
-- is on disk): the folder core.read_file treats as "the World of Warcraft folder" was never proven in game. The addon folder
-- is looked for under each of these roots in turn; the first one where the addon answers (its .toc or the asked file has a
-- size, or its first bytes can be read) is kept for the session and logged once - or, when none answers, every root tried.
M.ROOTS = { "_forever_/Interface/AddOns/", "Interface/AddOns/", "_forever_\\Interface\\AddOns\\", "Interface\\AddOns\\",
    "../_forever_/Interface/AddOns/", "C:/Program Files (x86)/World of Warcraft/_forever_/Interface/AddOns/" }
M.ADDON = "LibForeverData"
M.SUB = "Data/"
M.FILE = "Npcs.lua"

local find, sub, gsub, char, tonumber = string.find, string.sub, string.gsub, string.char, tonumber

local S = { files = {}, tried = {}, said = false, cache = {}, role_ids = {}, spawn_cache = {}, root = nil, root_said = false }

local function say(msg)
    if S.said then return end
    S.said = true
    if core and core.log then pcall(core.log, "[mfpq] LibForeverData: " .. msg) end
end

--- A path the game's file sandbox answers for: a size above 0, or (the size call may answer 0 for a readable file) some
--- bytes from core.read_file_partial.
function M.readable(path)
    if type(core) ~= "table" then return false end
    if type(core.get_file_size) == "function" then
        local ok, size = pcall(core.get_file_size, path)
        if ok and type(size) == "number" and size > 0 then return true end
    end
    if type(core.read_file_partial) == "function" then
        local ok, s = pcall(core.read_file_partial, path, 0, 16)
        if ok and type(s) == "string" and #s > 0 then return true end
    end
    return false
end

--- The root (one of M.ROOTS) the addon folder is read from, found once; nil when no root answers. `file` (under the
--- addon folder) is probed besides the addon's .toc.
function M.root(file)
    if S.root ~= nil then return S.root or nil end
    local tried = {}
    for i = 1, #M.ROOTS do
        local base = M.ROOTS[i] .. M.ADDON .. "/"
        if M.readable(base .. M.ADDON .. ".toc") or (file and M.readable(base .. file)) then
            S.root = M.ROOTS[i]
            if not S.root_said then
                S.root_said = true
                if core and core.log then pcall(core.log, "[mfpq] LibForeverData: reading the addon files from '" .. S.root .. "'") end
            end
            return S.root
        end
        tried[#tried + 1] = "'" .. M.ROOTS[i] .. "'"
    end
    S.root = false
    say("addon data not found (" .. M.ADDON .. "/" .. tostring(file) .. "; roots tried: " .. table.concat(tried, ", ") .. ")")
    return nil
end

--- The text of one data file (Npcs.lua, Spawns.lua), read once. nil when the addon is absent or the file does not look
--- like the expected layout (`marker` must occur in it).
local function text(file, marker)
    file = file or M.FILE
    marker = marker or 'R("npc",'
    if S.files[file] then return S.files[file] end
    if S.tried[file] then return nil end
    S.tried[file] = true
    if type(core) ~= "table" or type(core.read_file) ~= "function" then return nil end
    local root = M.root(M.SUB .. file)
    if not root then return nil end
    local path = root .. M.ADDON .. "/" .. M.SUB .. file
    if not M.readable(path) then say("addon data not found (" .. path .. ")") return nil end
    local okr, s = pcall(core.read_file, path)
    if not okr or type(s) ~= "string" or #s == 0 then say("could not read " .. path) return nil end
    if not find(s, marker, 1, true) then say("unexpected file layout, ignored") return nil end
    S.files[file] = s
    return s
end

local function unesc(s)
    if s == nil or s == "" then return nil end
    if find(s, "%", 1, true) then s = gsub(s, "%%(%x%x)", function(h) return char(tonumber(h, 16)) end) end
    return s
end

local function fields(payload)
    local out, n = {}, 0
    for f in string.gmatch(payload .. ";", "([^;]*);") do n = n + 1 out[n] = f end
    return out
end

local function decode(payload, id)
    local f = fields(payload)
    return { id = id, name = unesc(f[1]), sub_name = unesc(f[2]), min_level = tonumber(f[3]), max_level = tonumber(f[4]),
        faction_template = tonumber(f[5]), rank = tonumber(f[6]) }
end

--- The decoded NPC record for an id (name, sub_name = the role line such as "Mage Trainer"), or nil.
function M.npc(id)
    id = tonumber(id)
    if not id then return nil end
    local hit = S.cache[id]
    if hit ~= nil then return hit or nil end
    local s = text()
    if not s then return nil end
    local _, e = find(s, "\n" .. id .. "\t", 1, true)
    if not e then S.cache[id] = false return nil end
    local stop = find(s, "\n", e + 1, true) or (#s + 1)
    local rec = decode(sub(s, e + 1, stop - 1), id)
    S.cache[id] = rec
    return rec
end

--- The role line of an NPC ("Mage Trainer", "Innkeeper", ...), or nil.
function M.role(id)
    local r = M.npc(id)
    return r and r.sub_name or nil
end

--- Whether two NPC ids share one role line (both known, equal text).
function M.same_role(a, b)
    local ra = M.role(a)
    return ra ~= nil and ra == M.role(b)
end

--- Every NPC id with this exact role line, in file order (one scan of the text per role, cached).
function M.ids_with_role(role)
    if type(role) ~= "string" or role == "" then return {} end
    local hit = S.role_ids[role]
    if hit then return hit end
    local out = {}
    local s = text()
    if s then
        local needle = ";" .. role .. ";"
        local at = 1
        while true do
            local a = find(s, needle, at, true)
            if not a then break end
            local ls = a
            while ls > 1 and sub(s, ls - 1, ls - 1) ~= "\n" do ls = ls - 1 end
            local id = tonumber(string.match(sub(s, ls, a), "^(%-?%d+)\t"))
            -- the role must be the SECOND field: nothing but one ";" between the tab and the match
            local head = sub(s, ls, a - 1)
            if id and not find(head, ";", 1, true) then out[#out + 1] = id end
            at = a + 1
        end
    end
    S.role_ids[role] = out
    return out
end

-- Spawns.lua: "<id> TAB" then 11 base-64 characters per point: map(2) x(3) y(3) z(3); x, y = (n - 131072) / 2 world yards,
-- z = (n - 131072) / 10 (262143 = no height).
local B64 = {}
do
    local d = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz+/"
    for i = 1, 64 do B64[string.byte(d, i)] = i - 1 end
end
local function fixed(str, at, width)
    local n = 0
    for i = at, at + width - 1 do
        local v = B64[string.byte(str, i)]
        if not v then return nil end
        n = n * 64 + v
    end
    return n
end

--- Every spawn point of an NPC (kind "npc") or object (kind "object"): { { map =, x =, y =, z = (nil when unknown) }, ... }.
--- Empty table when unknown or the addon data is absent.
function M.spawns(kind, id)
    id = tonumber(id)
    if not id or (kind ~= "npc" and kind ~= "object") then return {} end
    local key = kind .. id
    local hit = S.spawn_cache[key]
    if hit then return hit end
    local out = {}
    local s = text("Spawns.lua", 'R("npcSpawn",')
    if s then
        -- the file keeps the kinds in separate runs of chunks: bound the search to this kind's run
        local np, ob = find(s, 'R("npcSpawn",', 1, true), find(s, 'R("objectSpawn",', 1, true)
        local lo, hi
        if kind == "npc" then lo, hi = np, (ob and np and ob > np) and ob or #s
        else lo, hi = ob, (np and ob and np > ob) and np or #s end
        if lo then
            local needle = "\n" .. id .. "\t"
            local _, e = find(s, needle, lo, true)
            if e and e < hi then
                local stop = find(s, "\n", e + 1, true) or (#s + 1)
                local payload = sub(s, e + 1, stop - 1)
                for at = 1, #payload - 10, 11 do
                    local map, x, y, z = fixed(payload, at, 2), fixed(payload, at + 2, 3), fixed(payload, at + 5, 3), fixed(payload, at + 8, 3)
                    if map and x and y then
                        out[#out + 1] = { map = map, x = (x - 131072) / 2, y = (y - 131072) / 2,
                            z = (z and z ~= 262143) and (z - 131072) / 10 or nil }
                    end
                end
            end
        end
    end
    S.spawn_cache[key] = out
    return out
end

--- One raw record line of a data file, or nil. `file` Quests.lua / Objects.lua; `marker` the first chunk header text.
local function raw(file, marker, id)
    id = tonumber(id)
    if not id then return nil end
    local s = text(file, marker)
    if not s then return nil end
    local _, e = find(s, "\n" .. id .. "\t", 1, true)
    if not e then return nil end
    return sub(s, e + 1, (find(s, "\n", e + 1, true) or (#s + 1)) - 1)
end

local KIND = { n = "npc", o = "object", i = "item" }
local function ents(str)
    local out = {}
    for e in string.gmatch((str or "") .. ",", "([^,]*),") do
        if e ~= "" then
            local k, id = KIND[sub(e, 1, 1)], tonumber(sub(e, 2))
            if k and id then out[#out + 1] = { kind = k, id = id } end
        end
    end
    return out
end

--- The quest record's start / finish entities: { name =, level =, start = { { kind, id } }, finish = { { kind, id } } }, or nil.
--- Quest line: name;level;minLevel;races;classes;side;xp;money;type;zone;repeatable;start;finish;...
function M.quest(id)
    local key = "q" .. tostring(id)
    local hit = S.cache[key]
    if hit ~= nil then return hit or nil end
    local line = raw("Quests.lua", 'R("quest",', id)
    if not line then S.cache[key] = false return nil end
    local f = fields(line)
    local rec = { id = tonumber(id), name = unesc(f[1]), level = tonumber(f[2]), start = ents(f[12]), finish = ents(f[13]) }
    S.cache[key] = rec
    return rec
end

--- The name of a world object (Objects.lua line: name;type), or nil.
function M.object_name(id)
    local line = raw("Objects.lua", 'R("object",', id)
    return line and unesc(fields(line)[1]) or nil
end

--- Who gives (kind "accept") or takes (kind "turnin") a quest: { kind = "npc" | "object", id =, name = }, or nil.
function M.quest_entity(qid, which)
    local q = M.quest(qid)
    local list = q and (which == "accept" and q.start or q.finish)
    local e = list and list[1]
    if not e or (e.kind ~= "npc" and e.kind ~= "object") then return nil end
    -- 0.1.33 (audit IN-03): NPC and object ids are separate id spaces - an NPC without a name in the data is nameless,
    -- never the object that happens to share its number (the old `a and b or c` fell through to object_name)
    local name
    if e.kind == "npc" then
        local rec = M.npc(e.id)
        name = rec and rec.name or nil
    else
        name = M.object_name(e.id)
    end
    return { kind = e.kind, id = e.id, name = name }
end

--- Every NPC / object that gives (kind "accept") or takes (kind "turnin") a quest, in the addon's order:
--- { { kind = "npc" | "object", id =, name = }, ... }; empty when unknown. Quest 465 Nek'rosh's Gambit is taken by
--- objects 1609 and 630696 (both "Dragonmaw Catapult"): the one in sight may be either.
function M.quest_entities(qid, which)
    local q = M.quest(qid)
    local list = q and (which == "accept" and q.start or q.finish) or {}
    local out = {}
    for i = 1, #list do
        local e = list[i]
        if e.kind == "npc" or e.kind == "object" then
            local name                                       -- 0.1.33 (audit IN-03): no object name for an NPC
            if e.kind == "npc" then
                local rec = M.npc(e.id)
                name = rec and rec.name or nil
            else
                name = M.object_name(e.id)
            end
            out[#out + 1] = { kind = e.kind, id = e.id, name = name }
        end
    end
    return out
end

--- The height of the spawn of this NPC nearest to (x, y) within `radius` yd flat, or nil.
function M.depth_at(npc_id, x, y, radius)
    local best, bd = nil, (radius or 15) ^ 2
    for _, p in ipairs(M.spawns("npc", npc_id)) do
        if p.z then
            local d2 = (p.x - x) ^ 2 + (p.y - y) ^ 2
            if d2 <= bd then best, bd = p.z, d2 end
        end
    end
    return best
end

function M.reset()
    S.files, S.tried, S.said, S.cache, S.role_ids, S.spawn_cache = {}, {}, false, {}, {}, {}
    S.root, S.root_said = nil, false
end

return M
