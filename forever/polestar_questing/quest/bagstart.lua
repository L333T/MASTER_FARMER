-- ============================================================================
-- Master Farmer - quests started from bag items (bagstart)
-- ============================================================================
-- User 2026-10-27: "requires using item from bag to begin a quest. Add logic to
-- ensure all guide, the old guide, the older quest product completes the steps that require
-- using items from inventory for completing quest tasks OR starting quests."
-- Log 14:17 (guide step 93 "kill "Count" Ungula / get "Count" Ungula's Mandible
-- / use it / accept 9911"): the use goal names no item and the Mandible (25459)
-- has NO use spell - an item that begins a quest never has one - so the bag's
-- quest-item list (spell items only) held only Two of Beasts (19230), used 8x a
-- minute for 14 minutes while the quest was never offered.
--
-- An item that starts a quest: a bag item of item class 12 / item type "Quest"
-- with no use spell (core.quests.get_item_info / get_item_spell). The step's own
-- items (its loot / use goals) are tried first. Using one opens the quest panel
-- (core.quests.get_open_quest_info): the wanted quest is accepted
-- (accept_quest + confirm_accept_quest), another quest's panel is declined and
-- that item ruled out for this quest.
--
-- Forever also scans for the client's explicit quest-starter tooltip and
-- handles the resulting quest offer during normal guide execution.
--   BS.starters()                       bag item ids that may start a quest
--   BS.usable_quest_items()             bag quest items WITH a use spell
--   BS.panel()                          { quest_id, title } of the open quest panel, or nil
--   BS.accept_open(qids, title)         accept the open panel when it is one of `qids`
--   BS.start(qid, prefer, title)        "accepted" | "using" | nil (nothing left to try)
-- ============================================================================

local BS = {}

BS.TTL = 2.0              -- s between two bag reads
BS.TRY_GAP = 3.0          -- s between two uses (the panel opens in well under that)
BS.TRIES = 2              -- uses of one item before it is ruled out for a quest
local CLASS_QUEST = 12
local HEARTHSTONE = 6948

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function now()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local t = safe(izi.now)
        if type(t) == "number" then return t end
    end
    return 0
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "act", fmt, ...) end
end

-- ----------------------------------------------------------------------------
-- the bags
-- ----------------------------------------------------------------------------
local memo = {}           -- item id -> { quest, spell, name }
local bag = { t = -1e9, count = {}, ids = {} }

local function facts(id)
    local f = memo[id]
    if f then return f end
    local info = safe(core.quests.get_item_info, id)
    local sp = safe(core.quests.get_item_spell, id)
    local spell_id = type(sp) == "table" and tonumber(sp.spell_id) or nil
    f = {
        quest = type(info) == "table" and (tonumber(info.class_id) == CLASS_QUEST or info.item_type == "Quest") or false,
        spell = (spell_id and spell_id > 0) and spell_id or nil,
        name = type(info) == "table" and type(info.name) == "string" and info.name or nil,
    }
    -- an item the client has not loaded yet answers nil: asked again next time
    if type(info) == "table" then memo[id] = f end
    return f
end
BS.facts = facts

local function read_bags()
    local t = now()
    if t - bag.t < BS.TTL then return bag end
    bag.t, bag.count, bag.ids = t, {}, {}
    for b = 0, 4 do
        local items = safe(function() return core.inventory.get_items_in_bag(b) end)
        if type(items) == "table" then
            for i = 1, #items do
                local e = items[i]
                local id = type(e) == "table" and e.object and safe(function() return e.object:get_item_id() end)
                if type(id) == "number" and id > 0 then
                    if not bag.count[id] then bag.ids[#bag.ids + 1] = id end
                    bag.count[id] = (bag.count[id] or 0) + 1          -- slots holding it
                end
            end
        end
    end
    table.sort(bag.ids)
    return bag
end

-- 0.1.17 (user 2026-12-05: "quest object interaction using the correct API, in world and in inventory"): AN ITEM THAT
-- BEGINS A QUEST HAS NO USE SPELL, and core.input.use_item is declared "Use a self cast item" - it casts the item's
-- spell. Such an item is right-clicked in its bag slot instead: core.input.use_container_item(bag, slot) with the pair
-- common/utility/inventory_helper hands out (bags.list - the raw get_items_in_bag slot is documented as one off). Never
-- while a merchant window is open (use_container_item SELLS there). An item with a use spell, or one in no slot the
-- helper lists, keeps use_item(id). Returns sent, how.
local function merchant_open()
    local n = safe(function() return core.game_ui.get_vendor_item_count() end)
    if (tonumber(n) or 0) > 0 then return true end
    return safe(function() return core.inventory.can_merchant_repair() end) == true
end

function BS.use(id)
    id = tonumber(id)
    if not id then return false, "no item" end
    if not facts(id).spell then
        local okb, bags = pcall(require, "bags")
        if okb and type(bags) == "table" and type(bags.list) == "function" then
            local me = safe(function() return core.object_manager.get_local_player() end)
            local list = safe(bags.list, me) or {}
            for i = 1, #list do
                local e = list[i]
                if e.item_id == id and type(e.bag) == "number" and type(e.slot) == "number" then
                    if merchant_open() then return false, "merchant window open" end
                    do local fr = package.loaded["actlog"] if fr then fr.note("use_container_item", id) end end
                    local ok = pcall(function() core.input.use_container_item(e.bag, e.slot) end)
                    if type(bags.invalidate) == "function" then pcall(bags.invalidate) end
                    return ok, string.format("bag %d slot %d", e.bag, e.slot)
                end
            end
        end
    end
    do local fr = package.loaded["actlog"] if fr then fr.note("use_item", id) end end
    local ok, r = pcall(function() return core.input.use_item(id) end)
    return ok and r ~= false, "use_item"
end

--- Is item `id` in the bags?
function BS.has(id)
    id = tonumber(id)
    return id ~= nil and (read_bags().count[id] or 0) > 0
end

--- Bag items that may start a quest: quest class / type, no use spell.
function BS.starters()
    local out, b = {}, read_bags()
    for i = 1, #b.ids do
        local id = b.ids[i]
        local f = facts(id)
        if f.quest and not f.spell and id ~= HEARTHSTONE then out[#out + 1] = id end
    end
    return out
end

--- Bag quest items with a use spell (the items used ON quest objectives).
function BS.usable_quest_items()
    local out, b = {}, read_bags()
    for i = 1, #b.ids do
        local id = b.ids[i]
        local f = facts(id)
        if f.quest and f.spell and id ~= HEARTHSTONE then out[#out + 1] = id end
    end
    return out
end

-- ----------------------------------------------------------------------------
-- the quest panel
-- ----------------------------------------------------------------------------
function BS.panel()
    if type(core.quests.get_open_quest_info) ~= "function" then return nil end
    local info = safe(function() return core.quests.get_open_quest_info() end)
    if type(info) ~= "table" then return nil end
    return { title = type(info.title) == "string" and info.title or "", quest_id = tonumber(info.quest_id) or 0 }
end

local function panel_matches(p, qids, title)
    if not p then return false end
    if type(qids) == "table" and qids[p.quest_id] then return true end
    -- quest_id 0: the client could not attach an id - the title decides
    if p.quest_id == 0 and type(title) == "string" and title ~= "" and p.title ~= "" then
        return string.lower(p.title) == string.lower(title)
    end
    return false
end

local item_quests, refused, accepted_at = {}, {}, {}
local last_use, ledger_path, ledger_player
local probed, bag_seen, newly_acquired = {}, nil, {}

local function save_ledger()
    if not ledger_path then return end
    local rows = {}
    for id, q in pairs(item_quests) do rows[#rows + 1] = id .. " " .. q end
    for id in pairs(refused) do rows[#rows + 1] = id .. " 0" end
    table.sort(rows)
    safe(core.create_data_file, ledger_path)
    safe(core.write_data_file, ledger_path, table.concat(rows, "\n"))
end

local function load_ledger(player)
    local value = safe(player.get_guid, player)
    local guid = value and safe(tostring, value)
    if type(guid) ~= "string" or not guid:match("^Player%-%d+%-%x+$") or guid == ledger_player then return end
    ledger_player = guid
    ledger_path = "mfz_quest_starters_" .. guid .. ".txt"
    item_quests, refused, accepted_at, probed, last_use = {}, {}, {}, {}, nil
    bag_seen, newly_acquired = nil, {}
    bag.t = -math.huge
    local raw = safe(core.read_data_file, ledger_path)
    if type(raw) ~= "string" then return end
    for item, quest in raw:gmatch("(%d+) (%d+)") do
        local id, q = tonumber(item), tonumber(quest)
        if q == 0 then refused[id] = true else item_quests[id] = q end
    end
end

function BS.quest_known(q, title)
    if type(q) ~= "number" or q <= 0 then return false end
    local npc = package.loaded["quest/npc"]
    if npc and type(npc.in_log) == "function" and safe(npc.in_log, q, title) == true then return true end
    if safe(core.quests.is_on_quest, q) == true or safe(core.quests.is_quest_flagged_completed, q) == true then
        return true
    end
    local ids = safe(core.quests.get_quest_log_quest_ids)
    for _, id in ipairs(type(ids) == "table" and ids or {}) do
        if tonumber(id) == q then return true end
    end
    return false
end

function BS.already_on_quest()
    local attempt = last_use
    if attempt and now() - attempt.t <= BS.TRY_GAP and not refused[attempt.id] then
        refused[attempt.id] = true
        trail("quest starter %d ignored: already on that quest", attempt.id)
        save_ledger()
    end
end

local function starter_blocked(id, q)
    local quest_id = item_quests[id] or q
    -- The accept request can reach the server before the quest log updates.
    return refused[id] or (quest_id and now() - (accepted_at[quest_id] or -math.huge) < 8)
        or BS.quest_known(quest_id)
end

local function record_use(id, q)
    last_use = {id = id, t = now()}
    if q and q > 0 then item_quests[id] = q end
end

--- Accept the open quest panel when it shows one of `qids` (a set). true when accepted.
function BS.accept_open(qids, title)
    local p = BS.panel()
    if not panel_matches(p, qids, title) then return false end
    local q = p.quest_id
    if q == 0 then
        q = next(qids or {})
        if not q or next(qids, q) ~= nil then return false end
    end
    if BS.quest_known(q, p.title) or now() - (accepted_at[q] or -math.huge) < 8 then return false end
    accepted_at[q] = now()
    if last_use and now() - last_use.t <= BS.TRY_GAP and item_quests[last_use.id] == q then save_ledger() end
    pcall(function() core.quests.accept_quest() end)
    trail("quest panel %d '%s' accepted", p.quest_id, tostring(p.title))
    return true
end

-- ----------------------------------------------------------------------------
-- starting a quest from an item
-- ----------------------------------------------------------------------------
local st = { qid = nil }

--- One action toward quest `qid` from the bags. `prefer`: item ids to try first
--- (the step's own items; any class). Returns "accepted", "using" (an item was
--- used or its panel is awaited) or nil (no item left to try for this quest).
function BS.start(qid, prefer, title)
    qid = tonumber(qid)
    if not qid then return nil end
    if BS.quest_known(qid, title) then return nil end
    local t = now()
    if st.qid ~= qid then st = { qid = qid, out = {}, cur = nil, n = 0, t = -1e9 } end
    local p = BS.panel()
    if panel_matches(p, { [qid] = true }, title) then
        if BS.accept_open({[qid] = true}, title) then return "accepted" end
        return "using"
    end
    if p and st.cur and t - st.t < BS.TRY_GAP + 2 then
        -- the item opened another quest: not the one wanted
        pcall(function() core.quests.decline_quest() end)
        trail("item %d offers quest %d '%s', not %d - declined, item ruled out", st.cur, p.quest_id,
            tostring(p.title), qid)
        st.out[st.cur], st.cur = true, nil
        return "using"
    end
    if st.cur and starter_blocked(st.cur, qid) then return nil end
    if st.cur and t - st.t < BS.TRY_GAP then return "using" end
    if st.cur and st.n >= BS.TRIES then
        trail("item %d used %d times, no panel for quest %d - item ruled out", st.cur, st.n, qid)
        st.out[st.cur], st.cur = true, nil
    end
    if not st.cur then
        local cands, seen = {}, {}
        for _, id in ipairs(prefer or {}) do
            id = tonumber(id)
            if id and not seen[id] and BS.has(id) and id ~= HEARTHSTONE and not starter_blocked(id, qid) then seen[id] = true cands[#cands + 1] = id end
        end
        -- Only one explicit step candidate; never cycle through unrelated bags.
        if #cands ~= 1 then return nil end
        for i = 1, #cands do
            if not st.out[cands[i]] then st.cur, st.n = cands[i], 0 break end
        end
        if not st.cur then return nil end
    end
    st.n, st.t = st.n + 1, t
    record_use(st.cur, qid)
    local used, how = BS.use(st.cur)
    trail("quest %d: using item %d '%s' to start it (try %d, %s)%s", qid, st.cur, tostring(facts(st.cur).name),
        st.n, tostring(how), used == false and " - refused" or "")
    return "using"
end

local checked, starter_throttle, pending, next_scan = {}, {}, nil, 0

local function starter_tooltip(id, t)
    local prior = checked[id]
    if prior and t < prior.until_t then return prior.starts end
    local lines = safe(core.game_ui and core.game_ui.get_hyperlink_tooltip, "item:" .. id)
    local starts = false
    for _, row in ipairs(type(lines) == "table" and lines or {}) do
        local text = tostring(row.left_text or ""):lower():match("^%s*(.-)%s*$")
        if text == "this item begins a quest" or text == "this item starts a quest" then
            starts = true
            break
        end
    end
    checked[id] = {starts = starts, until_t = t + (type(lines) == "table" and #lines > 0 and 900 or 15)}
    return starts
end

-- A normal objective item can still be used while its quest is active.
function BS.prepare_guide_item(id, q)
    if not id then return true end
    if refused[id] then return false end
    if not starter_tooltip(id, now()) then record_use(id) return true end
    if q and q > 0 and not item_quests[id] then item_quests[id] = q end
    if starter_blocked(id, q) then return false end
    record_use(id)
    return true
end

--- Record the inventory already present when questing starts. Automatic
--- discovery only tries items added after that baseline; guide uses are separate.
function BS.observe_bags(player)
    if not player then return nil end
    load_ledger(player)
    local bags = read_bags()
    if bag_seen == bags.count then return bags end
    if bag_seen then
        for _, id in ipairs(bags.ids) do
            if not bag_seen[id] then newly_acquired[id] = true end
        end
        for id in pairs(newly_acquired) do
            if not bags.count[id] then newly_acquired[id] = nil end
        end
    end
    bag_seen = bags.count
    return bags
end

--- Hold only while waiting for an offer opened by a verified starter.
function BS.tick_starters(player, blocked, prepare)
    local bags = BS.observe_bags(player)
    local t = now()
    if safe(player.is_in_combat, player) ~= false then
        pending = nil
        return false
    end
    if blocked then
        pending = nil
        return false
    end
    if pending then
        local panel = BS.panel()
        if panel and panel.quest_id > 0 then
            local q, id = panel.quest_id, pending.id
            pending = nil
            if item_quests[id] ~= q then item_quests[id] = q save_ledger() end
            if BS.quest_known(q, panel.title) then
                safe(core.quests.close_quest)
                return false
            end
            if BS.accept_open({[q] = true}) then return true, "accepted" end
            return false
        end
        if t < pending.deadline then return true end
        pending = nil
    end
    if t < next_scan or safe(player.is_channeling_or_casting, player) ~= false
        or BS.panel() then return false end
    if st.cur and t - st.t < BS.TRY_GAP then return false end
    next_scan = t + BS.TTL
    local budget = 6
    local bags = read_bags()
    local changed = false
    for id in pairs(refused) do
        if not bags.count[id] then refused[id], changed = nil, true end
    end
    for id in pairs(probed) do
        if not bags.count[id] then probed[id] = nil end
    end
    if changed then save_ledger() end
    for _, id in ipairs(bags.ids) do
        local entry = checked[id]
        local cached = entry and t < entry.until_t
        if newly_acquired[id] and id ~= HEARTHSTONE and t >= (starter_throttle[id] or 0) and not probed[id] and not starter_blocked(id) and (cached or budget > 0) then
            if not cached then budget = budget - 1 end
            if starter_tooltip(id, t) then
                if not prepare() then
                    next_scan = t + 0.25
                    return true
                end
                starter_throttle[id] = t + 90
                record_use(id)
                trail("automatic bag starter: use newly acquired item %d", id)
                local sent, how = BS.use(id)
                trail("automatic bag starter: item %d sent with %s%s", id, tostring(how), sent and "" or " - refused")
                if sent then
                    probed[id] = true
                    pending = {id = id, deadline = t + BS.TRY_GAP}
                    return true
                end
                return false
            end
        end
    end
    return false
end

function BS.reset()
    memo, st = {}, { qid = nil }
    bag.t, bag.count, bag.ids = -1e9, {}, {}
end

return BS
