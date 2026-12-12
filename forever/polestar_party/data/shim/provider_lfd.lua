-- Data shim provider 1: LibForeverData (Data/Quests.lua, Npcs.lua, Objects.lua, Items.lua, Spawns.lua).
-- Record layouts are documented in the addon's Core.lua header; one record is one line "<id>\t<fields ; separated>".
--   quest : name;level;minLevel;races;classes;side;xp;money;type;zone;repeatable;start;finish;objectives;prereqs;rewards
--           start / finish "n12696,o1767,i16305"; objectives "k:504:15,i:729:3,o:1768:1,e:2926:1,t:id:n"; prereqs "6383:y:" (y = any)
--   npc   : name;subName;minLevel;maxLevel;factionTemplate;rank        object: name;type
--   item  : name;questItem;"n1109:35.2,o759:100"   (kind letter + id : chance)
--   spawn : per id 11 base-64 characters a point, map(2) x(3) y(3) z(3); world yards = (n - 131072) / 2, z = (n - 131072) / 10
-- This file decodes quest records itself (the product's lfd.lua keeps only start / finish) and shares nothing with it, so the shim
-- has one reader, one cache and one log line per addon.
local files = require("data/shim/files")

local P = { name = "LibForeverData", source = "lfd" }

local ADDON = "LibForeverData"
local find, sub, byte = string.find, string.sub, string.byte
local num, unesc, fields = files.num, files.unesc, files.fields

local C = { quest = {}, npc = {}, object = {}, item = {}, spawns = {} }

local function text(file, marker) return files.text(ADDON, "Data/" .. file, marker) end

local ENTITY = { n = "npc", o = "object", i = "item" }
local OBJECTIVE = { k = "kill", i = "item", o = "object", e = "event", t = "talk" }

local function entities(str)
    local out = {}
    for _, e in ipairs(files.list(str, ",")) do
        local kind, id = ENTITY[sub(e, 1, 1)], num(sub(e, 2))
        if kind and id then out[#out + 1] = { kind = kind, id = id } end
    end
    return out
end

local function decode_quest(id, payload)
    local f, n = fields(payload)
    -- name;level;...;finish are the thirteen fields every record has. Levels may be empty (quests such as 7790 have none): only the
    -- name and the field count say whether this is a quest record.
    if n < 13 or not unesc(f[1]) then return nil end
    local objectives = {}
    for _, o in ipairs(files.list(f[14], ",")) do
        local p = files.colon(o)
        local target = num(p[2])
        if p[1] ~= "" and target then
            objectives[#objectives + 1] = { kind = OBJECTIVE[p[1]] or p[1], target = target, count = num(p[3]) }
        end
    end
    local prereqs = {}
    for _, o in ipairs(files.list(f[15], ",")) do
        local p = files.colon(o)
        local quest = num(p[1])
        if quest then prereqs[#prereqs + 1] = { quest = quest, mode = p[2] == "y" and "any" or "all", breadcrumb = p[3] == "1" } end
    end
    return {
        id = id, name = unesc(f[1]), level = num(f[2]), min_level = num(f[3]), side = num(f[6]) or 0,
        start = entities(f[12]), finish = entities(f[13]), objectives = objectives, prereqs = prereqs,
        flags = { races = num(f[4]) or 0, classes = num(f[5]) or 0, type = num(f[9]), zone = num(f[10]), repeatable = f[11] == "1",
            xp = num(f[7]), money = num(f[8]) },
        source = P.source,
    }
end

local B64 = {}
do
    local d = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz+/"
    for i = 1, 64 do B64[byte(d, i)] = i - 1 end
end
local function digits(str, at, width)
    local n = 0
    for i = at, at + width - 1 do
        local v = B64[byte(str, i)]
        if not v then return nil end
        n = n * 64 + v
    end
    return n
end

local function decode_spawns(payload)
    local out = {}
    for at = 1, #payload - 10, 11 do
        local map, x, y, z = digits(payload, at, 2), digits(payload, at + 2, 3), digits(payload, at + 5, 3), digits(payload, at + 8, 3)
        if map and x and y then
            out[#out + 1] = { map = map, x = (x - 131072) / 2, y = (y - 131072) / 2, z = (z and z ~= 262143) and (z - 131072) / 10 or nil }
        end
    end
    return out
end

--- The spawn points of an npc or object: { { map, x, y, z }, ... } in world yards, {} when none are known.
local function spawns(kind, id)
    local key = kind .. id
    local hit = C.spawns[key]
    if hit then return hit end
    local out = {}
    local s = text("Spawns.lua", 'R("npcSpawn",')
    if s then
        -- the file keeps the two kinds in separate runs of chunks, and the same id exists in both: bound the search to this kind's run
        local np, ob = find(s, 'R("npcSpawn",', 1, true), find(s, 'R("objectSpawn",', 1, true)
        local lo, hi
        if kind == "npc" then lo, hi = np, (ob and np and ob > np) and ob or nil
        else lo, hi = ob, (np and ob and np > ob) and np or nil end
        if lo then
            local payload = files.record(s, id, lo, hi)
            if payload then out = decode_spawns(payload) end
        end
    end
    C.spawns[key] = out
    return out
end

function P.available()
    return text("Quests.lua", 'R("quest",') ~= nil
end

function P.quest(id)
    id = files.int(id)
    if not id then return nil end
    local hit = C.quest[id]
    if hit ~= nil then return hit or nil end
    local s = text("Quests.lua", 'R("quest",')
    local payload = s and files.record(s, id)
    local rec = payload and decode_quest(id, payload) or nil
    if payload and not rec then files.say(ADDON, ADDON .. ": unexpected quest record layout (quest " .. id .. ")") end
    C.quest[id] = rec or false
    return rec
end

function P.npc(id)
    id = files.int(id)
    if not id then return nil end
    local hit = C.npc[id]
    if hit ~= nil then return hit or nil end
    local s = text("Npcs.lua", 'R("npc",')
    local payload = s and files.record(s, id)
    local rec
    if payload then
        local f, n = fields(payload)
        if n >= 6 and unesc(f[1]) then   -- levels may be empty (event or hidden npcs): they stay nil
            rec = { id = id, name = unesc(f[1]), role = unesc(f[2]), level_min = num(f[3]), level_max = num(f[4]),
                faction_template = num(f[5]), rank = num(f[6]), spawns = spawns("npc", id), source = P.source }
        else
            files.say(ADDON, ADDON .. ": unexpected npc record layout (npc " .. id .. ")")
        end
    end
    C.npc[id] = rec or false
    return rec
end

function P.object(id)
    id = files.int(id)
    if not id then return nil end
    local hit = C.object[id]
    if hit ~= nil then return hit or nil end
    local s = text("Objects.lua", 'R("object",')
    local payload = s and files.record(s, id)
    local rec
    if payload then
        local f, n = fields(payload)
        if n >= 2 and unesc(f[1]) then
            rec = { id = id, name = unesc(f[1]), type = num(f[2]), spawns = spawns("object", id), source = P.source }
        else
            files.say(ADDON, ADDON .. ": unexpected object record layout (object " .. id .. ")")
        end
    end
    C.object[id] = rec or false
    return rec
end

function P.item(id)
    id = files.int(id)
    if not id then return nil end
    local hit = C.item[id]
    if hit ~= nil then return hit or nil end
    local s = text("Items.lua", 'R("item",')
    local payload = s and files.record(s, id)
    local rec
    if payload then
        local f, n = fields(payload)
        if n >= 3 and unesc(f[1]) then
            local sources = {}
            for _, e in ipairs(files.list(f[3], ",")) do
                local p = files.colon(e)
                local kind, sid = ENTITY[sub(p[1], 1, 1)], num(sub(p[1], 2))
                if kind and sid then sources[#sources + 1] = { kind = kind, id = sid, chance = num(p[2]) } end
            end
            rec = { id = id, name = unesc(f[1]), quest_item = f[2] == "1", sources = sources, source = P.source }
        else
            files.say(ADDON, ADDON .. ": unexpected item record layout (item " .. id .. ")")
        end
    end
    C.item[id] = rec or false
    return rec
end

function P.reset()
    C = { quest = {}, npc = {}, object = {}, item = {}, spawns = {} }
end

return P
