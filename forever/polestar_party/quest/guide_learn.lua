-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- quest/guide_learn.lua - learning NPC ids, their persistence, and finding things in the bags
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of quest/guide.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local MAX_RANGE, call, geometry, guide, indexable, name_wanted = E.MAX_RANGE, E.call, E.geometry, E.guide, E.indexable, E.name_wanted
    local safe, visible_objects = E.safe, E.visible_objects
-- ============================================================================
-- LEARNING NPC IDS
-- ============================================================================
-- the old guide never names the NPC behind an accept or turnin, so one can only be
-- read off a unit. Two pairings are kept:
--
--   quest title -> npc id   learned whenever a gossip frame is open with the
--                           NPC targeted: that NPC gives what the frame lists.
--   accept/turnin + quest id -> npc id
--                           learned when a dialog the bot opened with a unit
--                           actually accepted or handed in that quest.
--
-- Either lets the next visit go straight to a verified unit instead of
-- guessing by proximity. Persisted per character through settings.lua.
--
-- Staleness is handled rather than feared: an id that no longer matches
-- anything simply finds no unit, and the proximity path takes over.
local learned = {}           -- quest title -> npc id
local by_quest = {}          -- "a<quest id>" / "t<quest id>" -> npc id

local function mark_dirty()
    local ok, settings = pcall(require, "settings")
    if ok and settings and type(settings.mark_dirty) == "function" then
        settings.mark_dirty()
    end
end

-- RIGHT NPC ONLY (2.185.0). This saved every title in an open gossip frame
-- against the player's TARGET - and the target is not always the NPC whose
-- frame is open: a vendor trip targets the merchant, so "Investigate Echo
-- Ridge" was learned for Dermot Johns (a vendor), and every later turn-in
-- went to him ("via learned id 190"), stalled three times and skipped the
-- goal. A title is learned now only for a target standing at talking range
-- that the game flags as a quest giver (npc flag 0x2; not checked where the
-- client reports no flags).
local LEARN_RANGE = 6.0
local QUESTGIVER_FLAG = 0x2

--- Does this unit give quests? true / false, or nil when flags are unreadable.
function guide.gives_quests(u)
    local f = safe(function() return u:get_npc_flags() end)
    if type(f) ~= "number" then return nil end
    return math.floor(f / QUESTGIVER_FLAG) % 2 == 1
end

--- Record the targeted npc as the giver of whatever the gossip frame lists.
function guide.learn_npc_id(player)
    if safe(function() return core.quests.is_gossip_frame_shown() end) ~= true then
        return nil
    end
    local id, target = guide.target_npc_id(player)
    if not id or not target then
        return nil
    end
    local d = safe(function() return player:distance_to(target) end)
    if type(d) ~= "number" or d > LEARN_RANGE then
        return nil
    end
    if guide.gives_quests(target) == false then
        return nil
    end

    local changed = false
    local function record(list)
        if type(list) ~= "table" then
            return
        end
        for i = 1, #list do
            local q = list[i]
            if type(q) == "table" and type(q.title) == "string" and q.title ~= "" then
                if learned[q.title] ~= id then
                    learned[q.title] = id
                    changed = true
                end
            end
        end
    end
    record(safe(function() return core.quests.get_gossip_active_quests() end))
    record(safe(function() return core.quests.get_gossip_available_quests() end))

    -- Only ask for a write when something actually changed: this runs on
    -- every tick that has a gossip frame open.
    if changed then
        mark_dirty()
    end
    return id
end

local function quest_key(kind, quest_id)
    quest_id = tonumber(quest_id)
    if not quest_id then
        return nil
    end
    if kind == "accept" then
        return "a" .. quest_id
    end
    if kind == "turnin" then
        return "t" .. quest_id
    end
    return nil
end

--- Remember which NPC took an accept or a turnin for a quest.
function guide.learn_quest_npc(kind, quest_id, npc_id)
    local key = quest_key(kind, quest_id)
    npc_id = tonumber(npc_id)
    if not key or not npc_id or npc_id <= 0 then
        return
    end
    if by_quest[key] ~= npc_id then
        by_quest[key] = npc_id
        mark_dirty()
    end
end

--- Forget a learned NPC for a quest (2.185.0): it refused the quest, stalled
--- the goal, or is not a quest giver. Clears the quest-keyed pairing and any
--- title pairing that points at that NPC for this quest.
function guide.forget_quest_npc(kind, quest_id, npc_id, text)
    local changed = false
    local key = quest_key(kind, quest_id)
    if key and by_quest[key] and (npc_id == nil or by_quest[key] == npc_id) then
        by_quest[key] = nil
        changed = true
    end
    local title = guide.log_title(quest_id)
    for t, id in pairs(learned) do
        if (npc_id == nil or id == npc_id)
            and (t == title or (type(text) == "string" and string.find(text, t, 1, true))) then
            learned[t] = nil
            changed = true
        end
    end
    if changed then mark_dirty() end
    return changed
end

--- The NPC learned for an accept or turnin of a quest, or nil.
---
--- The quest-keyed pairing is tried first. A title learned from a gossip
--- frame is the fallback, matched against the quest's log title and the
--- goal's text.
function guide.known_quest_npc(kind, quest_id, text)
    local key = quest_key(kind, quest_id)
    if key and by_quest[key] then
        return by_quest[key]
    end
    local title = guide.log_title(quest_id)
    if title and learned[title] then
        return learned[title]
    end
    if type(text) == "string" and text ~= "" then
        for t, id in pairs(learned) do
            if string.find(text, t, 1, true) then
                return id
            end
        end
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- PERSISTENCE
-- ----------------------------------------------------------------------------
-- settings.lua stores one line per provider as key=value and escapes the
-- value, so anything may be put in it. The inner format is one entry per line:
--
--     <npc id>=<quest title>       from a gossip frame
--     a<quest id>=<npc id>         the NPC that took an accept
--     t<quest id>=<npc id>         the NPC that took a turnin
--
-- A title line leads with its numeric id, so the first "=" is always the
-- separator and a title containing one cannot break the parse. The quest
-- lines lead with a letter, which an older build's parser skips.
local ENTRY_SEP = "\n"

--- Everything learned, for settings.lua to write out.
function guide.serialise()
    local lines = {}
    for title, id in pairs(learned) do
        if type(title) == "string" and title ~= "" and type(id) == "number" then
            lines[#lines + 1] = string.format("%d=%s", id, title)
        end
    end
    for key, id in pairs(by_quest) do
        if type(key) == "string" and type(id) == "number" then
            lines[#lines + 1] = string.format("%s=%d", key, id)
        end
    end
    -- Sorted so the file does not churn between sessions that learned the
    -- same things in a different order.
    table.sort(lines)
    return table.concat(lines, ENTRY_SEP)
end

--- Load what a previous session learned.
function guide.deserialise(text)
    learned = {}
    by_quest = {}
    if type(text) ~= "string" or text == "" then
        return
    end
    for line in text:gmatch("[^\n]+") do
        local qkey, qnpc = line:match("^([at]%d+)=(%d+)$")
        if qkey then
            local n = tonumber(qnpc)
            if n and n > 0 then
                by_quest[qkey] = n
            end
        else
            local id, title = line:match("^(%d+)=(.+)$")
            id = tonumber(id)
            if id and id > 0 and type(title) == "string" and title ~= "" then
                learned[title] = id
            end
        end
    end
end

--- Forget everything. Used by the tests and on a settings reset.
function guide.forget_npc_ids()
    learned = {}
    by_quest = {}
end

--- The npc id learned for a quest title, or nil.
function guide.known_npc_id(title)
    if type(title) ~= "string" or title == "" then
        return nil
    end
    return learned[title]
end

local CENTER_DZ = 30

--- The nearest NPC that can be spoken to.
---
--- Once the bot is standing where the guide sent it, the nearest unit it
--- cannot attack is a quest giver, a vendor or a guard rather than a mob.
--- Deliberately short ranged: it is a guess, and a guess is only reasonable
--- once standing where the guide pointed.
-- QUEST GIVERS ONLY (2.165.0). An accept / turn-in that the first NPC
-- refused went on to "the nearest friendly unit at the waypoint" - in the
-- 12:40 log Marryk Nurribit, Wren Darkspring and a player's Imp Minion. With
-- `quest_only` a unit must carry the quest-giver npc flag (0x2); a client
-- that reports no flags at all (nil) is not filtered.
local NPC_QUESTGIVER = 0x2

local function gives_quests(u)
    local f = call(u.get_npc_flags, u)
    if type(f) ~= "number" then return true end
    return math.floor(f / NPC_QUESTGIVER) % 2 == 1
end

function guide.nearest_talkable(player, range, center, exclude, quest_only)
    if not player then
        return nil, nil
    end
    range = math.min(tonumber(range) or 8, MAX_RANGE)

    local list = visible_objects()
    if type(list) ~= "table" then
        return nil, nil
    end

    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if indexable(u) and call(u.is_valid, u) == true
            and call(u.is_unit, u) == true
            and call(u.is_dead_or_ghost, u) ~= true
            and call(u.is_player, u) ~= true then
            if call(player.can_attack, player, u) == false
                and not (exclude and exclude[call(u.get_guid, u) or ""])
                and (not quest_only or gives_quests(u)) then
                local d
                if center then
                    -- Flat (2.134.0): a waypoint's height is the terrain
                    -- under it, which indoors is the ground outside, not the
                    -- floor the NPC stands on. CENTER_DZ keeps a unit on a
                    -- floor far above or below out.
                    local pos = call(u.get_position, u)
                    d = pos and geometry.distance_flat(center, pos) or nil
                    if d and type(center.z) == "number" and type(pos.z) == "number"
                        and math.abs(center.z - pos.z) > CENTER_DZ then
                        d = nil
                    end
                else
                    d = call(player.distance_to, player, u)
                end
                if type(d) == "number" and d <= range and (best_d == nil or d < best_d) then
                    best, best_d = u, d
                end
            end
        end
    end
    return best, best_d
end

-- ============================================================================
-- FINDING THINGS IN THE BAGS
-- ============================================================================

--- The bag entry for an item this goal wants, or nil.
---
--- Returns the entry as core.inventory.get_items_in_bag gives it - the object
--- and its slot - because core.input.use_item wants the object, not an id.
-- 1.29.2 (user: "interact with items in bags at guide set locations"): the guide's
-- API sends a use goal with no item id and no target (log 20:45, step 43 "use
-- Ironvine Seeds##24355 / Disable the Umbrafen Lake Pump Controls |q 9720/1").
-- data/an older data import (tools/an older data import) holds every use
-- line of the TBC guides with its step's quest ids: the step's quests name it.
-- 1.29.3: the rows live in questitems.lua (QI.rows)
local function use_table()
    local ok, qi = pcall(require, "questitems")
    if ok and type(qi) == "table" and type(qi.rows) == "function" then return qi.rows() end
    return {}
end

--- 1.29.3: the quest ids of the current step's goals (plus `goal`'s own) - a set.
function guide.step_quests(goal)
    local quests = {}
    local gl = guide.goals()
    for i = 1, #gl do
        local q = tonumber(gl[i].quest_id)
        if q and q > 0 then quests[q] = true end
    end
    local gq = type(goal) == "table" and tonumber(goal.quest_id) or nil
    if gq and gq > 0 then quests[gq] = true end
    return quests
end

--- 1.35.0: the item ids the current step names - its get / collect goals' targets
--- and its item goals' ids - the goals before `goal` first, nearest first.
function guide.step_item_ids(goal)
    local gl = guide.goals()
    local at = type(goal) == "table" and tonumber(goal.index) or 0
    local before, after, seen = {}, {}, {}
    for i = 1, #gl do
        local g = gl[i]
        local id = tonumber(g.item_id)
        if not id and (g.action == "get" or g.action == "collect" or g.action == "goldcollect") then
            id = tonumber(g.target_id)
        end
        if id and id > 0 and not seen[id] and (tonumber(g.index) or i) ~= at then
            seen[id] = true
            if (tonumber(g.index) or i) < at then table.insert(before, 1, id) else after[#after + 1] = id end
        end
    end
    for i = 1, #after do before[#before + 1] = after[i] end
    return before
end

--- 1.35.0: the quests the current step accepts that are not in the log yet - a set.
function guide.step_open_accepts()
    local out = {}
    local gl = guide.goals()
    for i = 1, #gl do
        local g = gl[i]
        local q = tonumber(g.quest_id)
        if g.action == "accept" and q and q > 0 and g.is_complete ~= true
            and safe(function() return core.quests.is_on_quest(q) end) ~= true then
            out[q] = true
        end
    end
    return out
end

--- The item ids the guide's guide uses on this goal's step (the step's quest ids),
--- the one in this use goal's place first. {} when none.
function guide.use_item_ids(goal)
    local out = {}
    if type(goal) ~= "table" then return out end
    local quests, n_use, any = {}, 0, false
    local gl = guide.goals()
    for i = 1, #gl do
        local g = gl[i]
        local q = tonumber(g.quest_id)
        if q and q > 0 then quests[q], any = true, true end
        if (g.action == "use" or g.action == "useany") and (tonumber(g.index) or 0) <= (tonumber(goal.index) or 0) then
            n_use = n_use + 1
        end
    end
    local gq = tonumber(goal.quest_id)
    if gq and gq > 0 then quests[gq], any = true, true end
    if not any then return out end
    local rest, seen = {}, {}
    local rows = use_table()
    for i = 1, #rows do
        local r = rows[i]
        if not seen[r.item] then
            for q in pairs(r.quests) do
                if quests[q] then
                    seen[r.item] = true
                    if r.n == n_use then out[#out + 1] = r.item else rest[#rest + 1] = r.item end
                    break
                end
            end
        end
    end
    for i = 1, #rest do out[#out + 1] = rest[i] end
    return out
end

local function bag_entry_of(item_id)
    for bag = 0, 4 do
        local items = safe(function() return core.inventory.get_items_in_bag(bag) end)
        if type(items) == "table" then
            for i = 1, #items do
                local entry = items[i]
                if type(entry) == "table" and entry.object
                    and safe(function() return entry.object:get_item_id() end) == item_id then
                    entry.item_id = item_id
                    return entry
                end
            end
        end
    end
    return nil
end

-- 1.2.159 PROFESSION BOOKS. "use Mining for Dummies##247840 / Learn Mining |skillmax"
-- reaches the product as a use goal with no item id or name (log 2026-11-29 18:24:
-- paused 30 s and skipped, the book in the bags). These are every item the installed
-- guide Forever uses in a step that also raises a skill. One is taken only
-- when such a step is open and exactly one of them is carried; with several,
-- the guide's objective ids (get_objectives) must name one.
guide.SKILL_BOOKS = {
    247840, 247841, 247846,     -- Mining for Dummies, Wild Harvest, Pelt Collecting for Beginners
    16072, 16083, 16084,        -- Expert Cookbook, Expert Fishing, Expert First Aid
}
function guide.skill_book()
    local goals, learning = guide.goals(), false
    for i = 1, #goals do
        if goals[i].action == "skillmax" and goals[i].is_complete ~= true then learning = true end
    end
    if not learning then return nil end
    local carried = {}
    for _, id in ipairs(guide.SKILL_BOOKS) do
        local entry = bag_entry_of(id)
        if entry then carried[#carried + 1] = entry end
    end
    if #carried > 1 then
        local ids = guide.step_objectives()
        local named = {}
        for _, entry in ipairs(carried) do
            if ids and ids[entry.item_id] then named[#named + 1] = entry end
        end
        carried = named
    end
    return #carried == 1 and carried[1] or nil
end

function guide.find_bag_item(goal)
    -- GUIDE: a use goal's target_id is the ITEM id (shape_goal: item_id).
    -- Bags are matched by that id first (get_item_id on a bag item), the
    -- target name second (core.quests.get_item_info(id).name).
    local want_id = type(goal) == "table" and tonumber(goal.item_id) or nil
    local _, names = guide.targets(goal, true)
    if not want_id and (names == nil or next(names) == nil) then
        if type(goal) == "table" and (goal.action == "use" or goal.action == "useany") and not goal.sticky then
            local book = guide.skill_book()
            if book then return book end
        end
        -- A single quest starter in this step, with one open accept, is supported.
        -- General usable items without an association are never inferred from bags.
        if type(goal) == "table" and (goal.action == "use" or goal.action == "useany") and not goal.sticky then
            local accepts, naccept = guide.step_open_accepts(), 0
            for _ in pairs(accepts) do naccept = naccept + 1 end
            if naccept == 1 then
                local ok, bs = pcall(require, "quest/bagstart")
                local candidate, ambiguous = nil, false
                for _, id in ipairs(guide.step_item_ids(goal)) do
                    local f = ok and bs.facts(id) or {}
                    if f.quest and not f.spell and bs.has(id) then
                        if candidate and candidate ~= id then ambiguous = true end
                        candidate = id
                    end
                end
                if candidate and not ambiguous then return bag_entry_of(candidate) end
            end
        end
        -- Only an explicit, unique quest association may supply a missing item.
        local qu = guide.quest_use_item(goal)
        if qu then return qu end
        -- 1.2.27 (log 03:35-08:40, step 12 "use" with no item id, 5 h paused with
        -- "Well Water Sample Kit" in the bags): a use goal with no item id and
        -- exactly ONE usable quest item in the bags uses that item. Two or more
        -- stay ambiguous and are never guessed.
        if type(goal) == "table" and (goal.action == "use" or goal.action == "useany") and not goal.sticky then
            local okq, qi = pcall(require, "questitems")
            local list = okq and type(qi) == "table" and type(qi.list) == "function" and qi.list() or {}
            local only, n = nil, 0
            for _, e in ipairs(list) do
                if not e.buff_only then n = n + 1 only = e end
            end
            -- never when the bundled data already names an item for this step's
            -- quests (that item is missing: using another one would be wrong)
            local known = false
            local sq = guide.step_quests(goal)
            if okq and type(sq) == "table" and type(qi.rows) == "function" then
                for _, row in ipairs(qi.rows() or {}) do
                    for q in pairs(row.quests or {}) do
                        if sq[q] then known = true end
                    end
                end
            end
            if n == 1 and only and not known then return bag_entry_of(only.item_id) end
        end
        return nil
    end
    for bag = 0, 4 do
        local items = safe(function() return core.inventory.get_items_in_bag(bag) end)
        if type(items) == "table" then
            for i = 1, #items do
                local entry = items[i]
                if type(entry) == "table" and entry.object then
                    local iid = safe(function() return entry.object:get_item_id() end)
                    if type(iid) == "number" and want_id and iid == want_id then
                        entry.item_id = iid
                        return entry
                    end
                    if not want_id and type(iid) == "number" and names and next(names) ~= nil then
                        local info = safe(function() return core.quests.get_item_info(iid) end)
                        local iname = (type(info) == "table" and type(info.name) == "string")
                            and info.name or nil
                        if name_wanted(iname, names) then
                            entry.item_id = iid
                            return entry
                        end
                    end
                end
            end
        end
    end
    return nil
end

--- Missing item IDs require a unique verified quest association. No bag cycling.
function guide.quest_use_item(goal, only)
    if type(goal) ~= "table" or only then return nil end
    local ok, qi = pcall(require, "questitems")
    if not ok or type(qi.for_quests) ~= "function" then return nil end
    local list = qi.for_quests(guide.step_quests(goal), false) or {}
    local chosen = nil
    for _, e in ipairs(list) do
        if e.item_id and e.item_id ~= guide.use_ingredient(goal) then
            if chosen and chosen.item_id ~= e.item_id then return nil end
            chosen = e
        end
    end
    return chosen
end

--- Use a bag item by id - the documented calls only:
---   core.input.use_item(item_id)                  no target
---   core.input.use_item_target(item_id, target)   on a unit / object
--- Returns true when a use was issued.
function guide.use_bag_item(entry, target)
    if type(entry) ~= "table" then
        return false
    end
    local iid = tonumber(entry.item_id)
    if not iid and entry.object then
        iid = safe(function() return entry.object:get_item_id() end)
    end
    if type(iid) ~= "number" then
        return false
    end
    if type(guide.item_blocked) == "function" and guide.item_blocked(iid) then return false end  -- 0.1.89: missing reagent
    do local fr = package.loaded["actlog"] if fr then fr.note("use_item", iid) end end
    if target then
        local ok, res = pcall(function() return core.input.use_item_target(iid, target) end)
        return ok and res ~= false
    end
    local ok, res = pcall(function() return core.input.use_item(iid) end)
    return ok and res ~= false
end

    return {
    }
end

return P
