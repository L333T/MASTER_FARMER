-- ============================================================================
-- Master Farmer - Polestar Questing
-- npcdb.lua - vendor, flight master and trainer locations from the Polestar addon
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.79 / Party 0.2.59 (user 2026-12-11: "use Polestar Addon's and LibForeverData addon for all data sources"): the
-- rows come from the installed Polestar Codex (psdata.lua - roles, faction, spawns with heights, the vendors of an item);
-- the generated guide / quest database table (data/an older data import) is gone. Categories:
--   vendor, repair, food (sells food, innkeeper), ammo (sells arrows / bullets), flight, innkeeper, pet_trainer,
--   class_<class>, prof_<profession> (spaces as "_", lower case), reagent / poison (the Codex vendors of the class
--   reagents / poison ingredients, a "Reagent" / "Poison" title, and Polestar's reagentVendors - 0.1.93 world.lua),
--   water<level> (the Codex vendors of the six vendor waters, from the lowest level that can drink one) and "water" (all),
--   seller (anyone who sells).
--
-- The Codex has map positions (UI map 0-1) and heights. A UI map is a flat rectangle of the world, so each map is asked
-- three corners once (core.game_ui.get_world_pos_from_map_pos) and its NPCs are placed from those: never one native
-- call per NPC.
-- ============================================================================

local M = {}

local MAX_DIST = 3000          -- yd: farther than this is not "the nearest" any more

-- The vendor waters (item -> lowest level that drinks it) and the reagent / poison items whose vendors are filed.
M.WATER = { [159] = 1, [1179] = 5, [1205] = 15, [1708] = 25, [1645] = 35, [8766] = 45 }
M.REAGENT_ITEMS = { 17020, 17021, 17026, 17028, 17029, 17030, 17031, 17032, 17033, 17056, 17057, 17058 }
M.POISON_ITEMS = { 2928, 2930, 5173, 8923, 8924, 8925 }
-- Codex trainer:<skill line> -> profession category
M.PROF = { [129] = "first_aid", [164] = "blacksmithing", [165] = "leatherworking", [171] = "alchemy", [182] = "herbalism",
    [185] = "cooking", [186] = "mining", [197] = "tailoring", [202] = "engineering", [333] = "enchanting",
    [356] = "fishing", [393] = "skinning" }
M.SELLS = { vendor = true, repair = true, food = true, reagent = true, poison = true, ammo = true, innkeeper = true }

local rows = nil               -- every data row
local by_category = {}         -- category -> rows
local frames = {}              -- ui map -> { ox, oy, xx, xy, yx, yy, cont }
local worlds = {}              -- "category|side" -> world entries, once complete

local function safe(fn)
    local ok, r = pcall(fn)
    if ok then return r end
    return nil
end

local function file(row, cat)
    if row.cats[cat] then return end
    row.cats[cat] = true
    by_category[cat] = by_category[cat] or {}
    local list = by_category[cat]
    list[#list + 1] = row
    if (M.SELLS[cat] or cat == "water") and not row.cats.seller then file(row, "seller") end
end

--- The categories of one Codex NPC (psdata.npcs record), with the item-vendor sets.
function M.categories(id, r, sets)
    local out = {}
    local roles = r.roles or {}
    if roles.vendor then out[#out + 1] = "vendor" end
    if roles.repair then out[#out + 1] = "repair" end
    if roles["sells:food"] or roles.innkeeper then out[#out + 1] = "food" end
    if roles["sells:arrows"] or roles["sells:bullets"] then out[#out + 1] = "ammo" end
    if roles.flightmaster then out[#out + 1] = "flight" end
    if roles.innkeeper then out[#out + 1] = "innkeeper" end
    for role in pairs(roles) do
        local class = role:match("^class:(%u+)$")
        if class then out[#out + 1] = "class_" .. class:lower() end
        local skill = tonumber(role:match("^trainer:(%d+)$"))
        if skill and M.PROF[skill] then out[#out + 1] = "prof_" .. M.PROF[skill] end
    end
    local title = type(r.title) == "string" and r.title or ""
    if title == "Pet Trainer" then out[#out + 1] = "pet_trainer" end
    if title:find("Reagent", 1, true) or (sets.reagent and sets.reagent[id]) or (sets.ps_reagent and sets.ps_reagent[id]) then out[#out + 1] = "reagent" end
    if title:find("Poison", 1, true) or (sets.poison and sets.poison[id]) then out[#out + 1] = "poison" end
    if sets.water and sets.water[id] then out[#out + 1] = "water" .. sets.water[id] end
    return out
end

local function item_sets(ps)
    local sets = { water = {}, reagent = {}, poison = {} }
    local ids = {}
    for item in pairs(M.WATER) do ids[#ids + 1] = item end
    for _, item in ipairs(M.REAGENT_ITEMS) do ids[#ids + 1] = item end
    for _, item in ipairs(M.POISON_ITEMS) do ids[#ids + 1] = item end
    local vendors = ps.item_vendors(ids) or {}
    for item, level in pairs(M.WATER) do
        for _, npc in ipairs(vendors[item] or {}) do
            if not sets.water[npc] or level < sets.water[npc] then sets.water[npc] = level end
        end
    end
    for _, item in ipairs(M.REAGENT_ITEMS) do for _, npc in ipairs(vendors[item] or {}) do sets.reagent[npc] = true end end
    for _, item in ipairs(M.POISON_ITEMS) do for _, npc in ipairs(vendors[item] or {}) do sets.poison[npc] = true end end
    local okw, W = pcall(require, "world")
    sets.ps_reagent = okw and type(W) == "table" and type(W.reagent_vendors) == "function" and W.reagent_vendors() or {}
    return sets
end

local function load_rows()
    if rows then return rows end
    rows = {}
    local placed = {}                -- "npc|map" -> row (one row per NPC and map)
    local function add(npc, side, map, x, y, z, name, cats, merge, after)
        local key = npc .. "|" .. map
        local row = merge and placed[key] or nil
        if not row then
            if placed[key] then return end
            row = { npc = npc, side = side, map = map, x = x, y = y, z = z, name = name, cats = {}, after = after }
            rows[#rows + 1] = row
            placed[key] = row
        end
        for _, cat in ipairs(cats) do
            file(row, cat)
            local level = tonumber(cat:match("^water(%d+)$"))
            if level then
                if not row.water or level < row.water then row.water = level end
                file(row, "water")
            end
        end
    end
    local okp, ps = pcall(require, "psdata")
    local npcs = okp and type(ps) == "table" and ps.npcs() or nil
    if type(npcs) ~= "table" or next(npcs) == nil then
        pcall(core.log_error, "[Polestar Questing] npcdb: no Polestar Codex NPCs (is the Polestar addon installed?)")
    else
        local sets = item_sets(ps)
        for id, r in pairs(npcs) do
            local cats = M.categories(id, r, sets)
            if #cats > 0 then
                local side = r.faction == "A" and "A" or r.faction == "H" and "H" or "B"
                for _, p in ipairs(r.spawns or {}) do
                    add(id, side, p.map, p.x, p.y, p.z, r.name, cats, false, r.vendor_after)
                end
            end
        end
    end
    -- 0.1.93 / Party 0.2.75 (Phase 4, I29): the Codex mailboxes, category "mailbox" (row npc = minus the object id)
    if okp and type(ps) == "table" and type(ps.mailboxes) == "function" then
        for id, r in pairs(ps.mailboxes() or {}) do
            local side = r.faction or "B"
            for _, p in ipairs(r.spawns or {}) do add(-id, side, p.map, p.x, p.y, p.z, "Mailbox", { "mailbox" }, false) end
        end
    end
    -- 0.1.93 / Party 0.2.75 (Phase 4, I27): data/reagent_vendors.lua (the user's 0.1.75 rows) is gone - every one of its
    -- seven NPCs is a Codex vendor of the Rune of Teleportation (17031), filed "reagent" above, and Polestar's own reagent
    -- vendor list (QoL/Data.lua reagentVendors, world.lua) is filed too (sets.ps_reagent in item_sets)
    return rows
end

--- The player's faction as "A" / "H", or nil when it cannot be told.
function M.side(player)
    local ok, f = pcall(require, "data/factions")
    if ok and type(f) == "table" and type(f.of_player) == "function" then
        local k = safe(function() return f.of_player(player) end)
        if type(k) == "string" then
            k = k:lower()
            if k:find("alliance", 1, true) then return "A" end
            if k:find("horde", 1, true) then return "H" end
        end
    end
    return nil
end

-- 0.1.93 / Party 0.2.75 (Phase 4, I27): a Codex "v<quest>" vendor (npc.vendorAfter, Zorbin Fandazzle after Zapped Giants)
-- sells only once that quest is handed in (core.quests.is_quest_flagged_completed)
function M.after_done(q)
    if not q then return true end
    local ok, v = pcall(function() return core.quests.is_quest_flagged_completed(q) end)
    return ok and v == true
end

local function usable(row, side)
    if row.after and not M.after_done(row.after) then return false end
    return row.side == "B" or side == nil or row.side == side
end

--- Map rows of a category for a faction ("A" / "H"; nil: every faction):
--- { npc, side, map, x, y (map fractions), z (nil when unknown), name (may be nil), cats }.
function M.map_rows(category, side)
    load_rows()
    local out = {}
    for _, row in ipairs(by_category[type(category) == "string" and category:lower() or ""] or {}) do
        if usable(row, side) then out[#out + 1] = row end
    end
    return out
end

local function frame(map)
    if frames[map] then return frames[map] end
    local ok_v, vec2 = pcall(require, "common/geometry/vector_2")
    if not ok_v or type(vec2) ~= "table" or not vec2.new then return nil end
    local function corner(x, y)
        local ok, w, cont = pcall(core.game_ui.get_world_pos_from_map_pos, map, vec2.new(x, y))
        if ok and w and tonumber(w.x) and tonumber(w.y) then return tonumber(w.x), tonumber(w.y), tonumber(cont) end
        return nil
    end
    local ox, oy, cont = corner(0, 0)
    local ax, ay = corner(1, 0)
    local bx, by = corner(0, 1)
    if not (ox and ax and bx) or (ax == ox and ay == oy) then return nil end   -- not kept: asked again later
    if cont == nil then
        local ok_g, gv = pcall(require, "gamever")
        if ok_g and type(gv) == "table" and type(gv.continent_of_uimap) == "function" then
            cont = gv.continent_of_uimap(map)
        end
    end
    if cont == nil then return nil end
    frames[map] = { ox = ox, oy = oy, xx = ax - ox, xy = ay - oy, yx = bx - ox, yy = by - oy, cont = cont }
    return frames[map]
end

--- Phase 2 (itemsrc.lua): a point of UI map `map` at map fractions fx, fy (0-1) in world yards: x, y, continent; nil when
--- the map is not measured (core.game_ui.get_world_pos_from_map_pos, three corners once per map).
function M.world_point(map, fx, fy)
    map, fx, fy = tonumber(map), tonumber(fx), tonumber(fy)
    if not (map and fx and fy) then return nil end
    local f = frame(map)
    if not f then return nil end
    return f.ox + fx * f.xx + fy * f.yx, f.oy + fx * f.xy + fy * f.yy, f.cont
end

--- World entries of a category for a faction: { npc, name, x, y, z (nil when unknown), cont, side, cats }.
function M.world(category, side)
    local key = tostring(category):lower() .. "|" .. tostring(side)
    if worlds[key] then return worlds[key] end
    local out, list = {}, M.map_rows(category, side)
    for _, row in ipairs(list) do
        local f = frame(row.map)
        if f then
            out[#out + 1] = { npc = row.npc, side = row.side, cats = row.cats, water = row.water, cont = f.cont,
                name = row.name or (tostring(category):gsub("_", " ") .. " " .. row.npc), z = row.z,
                x = f.ox + row.x * f.xx + row.y * f.yx,
                y = f.oy + row.x * f.xy + row.y * f.yy }
        end
    end
    if #out == #list then worlds[key] = out end   -- a map not measured yet: build again
    return out
end

local function continent(pos)
    local ok, gv = pcall(require, "gamever")
    if ok and type(gv) == "table" and type(gv.continent_of) == "function" then
        local c, raw = gv.continent_of(pos)
        if c ~= nil then return c end
        if raw ~= nil then return raw end
    end
    return safe(function() return core.get_map_id() end)
end

local function closest(player, category, accept)
    local me = safe(function() return player:get_position() end)
    if not me then return nil end
    local cont = continent(me)
    local best, best_d = nil, nil
    for _, e in ipairs(M.world(category, M.side(player))) do
        if e.cont == cont and (not accept or accept(e)) then
            local d = math.sqrt((e.x - me.x) ^ 2 + (e.y - me.y) ^ 2)
            if d <= MAX_DIST and (best_d == nil or d < best_d) then best, best_d = e, d end
        end
    end
    if not best then return nil end
    return { npc_id = best.npc, name = best.name, x = best.x, y = best.y, z = best.z or me.z }, best_d
end

--- The nearest NPC of a category for this player on their continent, as
--- { npc_id, name, x, y, z (the NPC's height, else the player's) }, and its flat distance. `skip`
--- (npc id -> true): already tried.
function M.nearest(player, category, skip)
    return closest(player, category, skip and function(e) return not skip[e.npc] end or nil)
end

--- The nearest NPC selling what is missing: water this level can drink,
--- food, or both at one counter. nil when neither is asked for.
function M.nearest_seller(player, need_food, need_water)
    if need_water then
        local level = safe(function() return player:get_level() end) or 1
        return closest(player, "water", function(e)
            return e.water <= level and (not need_food or e.cats.food == true)
        end)
    end
    if need_food then return closest(player, "food") end
    return nil
end

local food_names = nil
--- Is `name` one of the Codex food / drink sellers?
function M.is_food_seller(name)
    if not food_names then
        food_names = {}
        for _, row in ipairs(M.map_rows("food")) do
            if row.name then food_names[row.name] = true end
        end
    end
    return food_names[name] == true
end

local water_names = nil
--- Is `name` one of the water sellers?
function M.is_water_seller(name)
    if not water_names then
        water_names = {}
        for _, row in ipairs(M.map_rows("water")) do
            if row.name then water_names[row.name] = true end
        end
    end
    return water_names[name] == true
end

function M._reset()
    rows, by_category, frames, worlds, food_names, water_names = nil, {}, {}, {}, nil, nil
end

return M
