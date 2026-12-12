-- Data shim provider 2: Polestar_QuestDB (Quests.lua, Npcs.lua, Objects.lua, Items.lua, MapFrames.lua).
-- Record layouts: the addon's own header lines and Polestar/Quests/QuestDB.lua. One record is one line "<id>\t<fields ; separated>";
-- a field is empty (nil), "'" + %XX-escaped text, "{" + comma-separated numbers (a list), or a number.
--   quest : title, level, minLevel, races, classes, faction(1 Alliance, 2 Horde), start, finish, startItem, pre (any one), excl,
--           objectives { kind, id, count, ... } (1 kill, 2 item, 3 object, 4 event, 5 talk), zone, events, skill, holiday,
--           preAll (every one), raceHigh (2^32 multiples), items, limit, doneBy
--           start / finish: an npc id (> 0) or object id (< 0), one number or a list
--   npc / object : name, then per map: uiMapID, frame, cluster count, (x%, y%, radius yd) per cluster
--   item  : name, npc source count, (npc, chance)..., object source count, (object, chance)..., vendor npc ids...
-- Spawns are map percent: they are turned into world yards with the addon's own MapFrames.lua (the formula LibForeverData uses),
-- and a cluster on a map the frames do not cover is left out.
local files = require("data/shim/files")

local P = { name = "Polestar_QuestDB", source = "polestar_questdb" }

local ADDON = "Polestar_QuestDB"
local sub, find, gmatch = string.sub, string.find, string.gmatch
local num = files.num

local C = { quest = {}, npc = {}, object = {}, item = {}, frames = nil }

local function text(file, marker) return files.text(ADDON, file, marker) end

--- One payload -> positional values: "'" text, "{" list, number. v.n is the field count.
local function decode(payload)
    local v, n = {}, 0
    for f in gmatch(payload .. ";", "([^;]*);") do
        n = n + 1
        local c = sub(f, 1, 1)
        if c == "'" then
            v[n] = files.unesc(sub(f, 2)) or ""
        elseif c == "{" then
            local list = {}
            for e in gmatch(sub(f, 2) .. ",", "([^,]*),") do list[#list + 1] = tonumber(e) end
            v[n] = list
        else
            v[n] = tonumber(f)
        end
    end
    v.n = n
    return v
end

local function as_list(x)
    if type(x) == "table" then return x end
    if x == nil then return {} end
    return { x }
end

local function frames()
    if C.frames then return C.frames end
    local out = {}
    local s = text("MapFrames.lua", "RegisterMapFrames")
    if s then
        for id, body in gmatch(s, "%[(%d+)%]%s*=%s*{([^}]*)}") do
            local fr = {}
            for k, val in gmatch(body, "(%a+)=([%-%d%.]+)") do fr[k] = tonumber(val) end
            if fr.c and fr.left and fr.right and fr.top and fr.bottom then out[tonumber(id)] = fr end
        end
    end
    C.frames = out
    return out
end

--- Map percent -> world yards (inverse of LibForeverData's ToUiMap): y runs left -> right, x runs top -> bottom.
local function to_world(ui_map, px, py)
    local fr = frames()[ui_map]
    if not fr or not px or not py then return nil end
    return fr.c, fr.top + py / 100 * (fr.bottom - fr.top), fr.left + px / 100 * (fr.right - fr.left)
end

--- The spawn clusters of an npc / object record (values from index 2): { { map, x, y, z, ui_map, radius }, ... }.
local function spawns(v)
    local out = {}
    local i, n = 2, v.n
    while i + 2 <= n do
        local ui_map, frame, count = v[i], v[i + 1], v[i + 2]
        if type(ui_map) ~= "number" or type(count) ~= "number" or count < 0 then break end
        local j = i + 3
        if j + 3 * count - 1 > n then break end
        for _ = 1, count do
            local map, x, y = to_world(ui_map, v[j], v[j + 1])
            if map then
                out[#out + 1] = { map = map, x = x, y = y, ui_map = ui_map, radius = v[j + 2], live_frame = frame == 1 or nil }
            end
            j = j + 3
        end
        i = j
    end
    return out
end

local KIND = { "kill", "item", "object", "event", "talk" }

local function refs(x, into)
    for _, r in ipairs(as_list(x)) do
        if r > 0 then into[#into + 1] = { kind = "npc", id = r } elseif r < 0 then into[#into + 1] = { kind = "object", id = -r } end
    end
    return into
end

local function decode_quest(id, v)
    if v.n < 12 or type(v[1]) ~= "string" or type(v[2]) ~= "number" then return nil end
    local start = refs(v[7], {})
    for _, item in ipairs(as_list(v[9])) do start[#start + 1] = { kind = "item", id = item } end
    local objectives = {}
    local o = as_list(v[12])
    for i = 1, #o - 2, 3 do
        local kind = KIND[o[i]]
        if kind == "event" then
            objectives[#objectives + 1] = { kind = "event", count = o[i + 2], event_index = o[i + 1] }
        else
            objectives[#objectives + 1] = { kind = kind or ("kind" .. tostring(o[i])), target = o[i + 1], count = o[i + 2] }
        end
    end
    local prereqs = {}
    for _, q in ipairs(as_list(v[10])) do prereqs[#prereqs + 1] = { quest = q, mode = "any" } end
    for _, q in ipairs(as_list(v[17])) do prereqs[#prereqs + 1] = { quest = q, mode = "all" } end
    return {
        id = id, name = v[1], level = v[2], min_level = v[3], side = (v[6] == 1 or v[6] == 2) and v[6] or 0,
        start = start, finish = refs(v[8], {}), objectives = objectives, prereqs = prereqs,
        flags = { races = (v[4] or 0) + (v[18] or 0) * 4294967296, classes = v[5] or 0, zone = v[13], excl = as_list(v[11]),
            skill = v[15], holiday = v[16], limit = v[20] },
        source = P.source,
    }
end

function P.available()
    return text("Quests.lua", 'R("quests",') ~= nil
end

function P.quest(id)
    id = files.int(id)
    if not id then return nil end
    local hit = C.quest[id]
    if hit ~= nil then return hit or nil end
    local s = text("Quests.lua", 'R("quests",')
    local payload = s and files.record(s, id)
    local rec = payload and decode_quest(id, decode(payload)) or nil
    if payload and not rec then files.say(ADDON, ADDON .. ": unexpected quest record layout (quest " .. id .. ")") end
    C.quest[id] = rec or false
    return rec
end

local function entity(kind, file, marker, id)
    id = files.int(id)
    if not id then return nil end
    local cache = C[kind]
    local hit = cache[id]
    if hit ~= nil then return hit or nil end
    local s = text(file, marker)
    local payload = s and files.record(s, id)
    local rec
    if payload then
        local v = decode(payload)
        if type(v[1]) == "string" and v[1] ~= "" then
            rec = { id = id, name = v[1], spawns = spawns(v), source = P.source }
        else
            files.say(ADDON, ADDON .. ": unexpected " .. kind .. " record layout (" .. kind .. " " .. id .. ")")
        end
    end
    cache[id] = rec or false
    return rec
end

function P.npc(id) return entity("npc", "Npcs.lua", 'R("npcs",', id) end
function P.object(id) return entity("object", "Objects.lua", 'R("objects",', id) end

function P.item(id)
    id = files.int(id)
    if not id then return nil end
    local hit = C.item[id]
    if hit ~= nil then return hit or nil end
    local s = text("Items.lua", 'R("items",')
    local payload = s and files.record(s, id)
    local rec
    if payload then
        local v = decode(payload)
        local sources, ok = {}, type(v[1]) == "string" and type(v[2]) == "number"
        if ok then
            local i = 3
            for _ = 1, v[2] do
                if type(v[i]) ~= "number" then ok = false break end
                sources[#sources + 1] = { kind = "npc", id = v[i], chance = v[i + 1] }
                i = i + 2
            end
            local objects = ok and v[i] or nil
            if ok and type(objects) ~= "number" then ok = false end
            if ok then
                for k = 1, objects do
                    if type(v[i + 2 * k - 1]) ~= "number" then ok = false break end
                    sources[#sources + 1] = { kind = "object", id = v[i + 2 * k - 1], chance = v[i + 2 * k] }
                end
            end
            if ok then
                for j = i + 2 * objects + 1, v.n do
                    if type(v[j]) == "number" then sources[#sources + 1] = { kind = "vendor", id = v[j] } end
                end
            end
        end
        if ok then
            rec = { id = id, name = v[1], quest_item = nil, sources = sources, source = P.source }
        else
            files.say(ADDON, ADDON .. ": unexpected item record layout (item " .. id .. ")")
        end
    end
    C.item[id] = rec or false
    return rec
end

function P.reset()
    C = { quest = {}, npc = {}, object = {}, item = {}, frames = nil }
end

return P
