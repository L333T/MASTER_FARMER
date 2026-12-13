-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- quest/engine_buy.lua - buy, destroy and equip steps
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of quest/engine.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local ES, IS, TALK_ARRIVE, gamever, gossip, guide = E.ES, E.IS, E.TALK_ARRIVE, E.gamever, E.gossip, E.guide
    local izi, movement, safe, state, targeting, trail = E.izi, E.movement, E.safe, E.state, E.targeting, E.trail
    local walk_to = E.walk_to
-- BUY STEPS (2.167.0)
-- ----------------------------------------------------------------------------
-- guide ".buy" ("Buy 2 stacks of Light Shot") was mapped to "collect",
-- which went looking for a mob to kill. Now: the item name and amount are
-- read from the goal text, the bot walks to the step's waypoint, opens the
-- vendor there (the waypoint's named NPC, else the nearest NPC flagged
-- vendor), finds the item on the vendor by name and buys until the bags hold
-- the amount. buy_item's quantity is measured, not assumed: the first
-- purchase is one unit, and what arrives decides the size of the next.
-- Vendor item info does not exist on WoW Forever - the step is skipped there.
local BUY_TIMEOUT = 120
local BUY_GAP = 0.9
local BUY_TALK_GAP = 1.5
local BUY_FAILS = 3
local g_buy = { key = nil }
-- Known ids (2.169.0): the bags are counted before walking to a vendor, so a
-- step already done is not walked to. Lower-case name -> item id.
local BUY_IDS = {
    ["light shot"] = 2516, ["rough arrow"] = 2512, ["sharp arrow"] = 2515, ["heavy shot"] = 2519,
    ["small ammo pouch"] = 2102, ["light quiver"] = 2101,
}

local function strip_codes(t)
    t = t:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|c%u+_[%u_]-_", ""):gsub("|r", ""):gsub("|T.-|t", "")
    t = t:gsub("[%[%]]", "")
    return (t:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- item name, stacks (or nil), count (or nil) from "Buy 2 stacks of X" /
--- "Buy 20 X" / "Buy X".
local function parse_buy(text)
    if type(text) ~= "string" then return nil end
    local t = strip_codes(text)
    -- 2.191.0: "Buy and equip a [Small Throwing Knife]" (a guide vendor
    -- step) is a buy of ONE item; equip.lua wears it once the window closes.
    t = t:gsub("^([Bb]uy)%s+and%s+equip%s+", "%1 ")
    local one = t:match("^[Bb]uy%s+an?%s+(.+)$")
    if one then return one, nil, 1 end
    local n, name = t:match("^[Bb]uy%s+(%d+)%s+stacks?%s+of%s+(.+)$")
    if n then return name, tonumber(n), nil end
    n, name = t:match("^[Bb]uy%s+(%d+)x?%s+(.+)$")
    if n then return name, nil, tonumber(n) end
    name = t:match("^[Bb]uy%s+(.+)$")
    if name then return name, 1, nil end
    return nil
end

local function vendor_find(name)
    local want = string.lower(name)
    local n = safe(function() return core.game_ui.get_vendor_item_count() end) or 0
    local best = nil
    for i = 1, n do
        local info = safe(function() return core.game_ui.get_vendor_item_info(i) end)
        local iname = type(info) == "table" and type(info.item_name) == "string" and string.lower(info.item_name) or nil
        if iname and iname ~= "" then
            if iname == want then return i, info end
            if not best and (iname:find(want, 1, true) or want:find(iname, 1, true)) then best = { i, info } end
        end
    end
    if best then return best[1], best[2] end
    return nil
end

local function bag_count(item_id)
    local ok_b, bags = pcall(require, "bags")
    if not ok_b or type(bags) ~= "table" or type(bags.count) ~= "function" then return 0 end
    return bags.count(item_id) or 0
end

local function merchant_up()
    local ok_v, vendor = pcall(require, "vendor")
    return ok_v and type(vendor) == "table" and type(vendor.merchant_open) == "function" and vendor.merchant_open() == true
end

-- duplicate (audit D6): NPC by id -> targeting.find_npc is the copy to keep
local function buy_vendor_unit(player, wps)
    for i = 1, #wps do
        local title = wps[i].title
        if title then
            local u = targeting.find_named(player, title, nil, 60)
            if u and not g_buy.bad[safe(function() return u:get_guid() end) or ""] then return u end
        end
    end
    local list = targeting.visible_objects and targeting.visible_objects() or nil
    if type(list) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true
            and safe(function() return u:is_player() end) ~= true
            and safe(function() return player:can_attack(u) end) ~= true then
            local f = safe(function() return u:get_npc_flags() end)
            local g = safe(function() return u:get_guid() end)
            if type(f) == "number" and math.floor(f / 0x80) % 2 == 1 and not g_buy.bad[g or ""] then
                local d = safe(function() return player:distance_to(u) end)
                if type(d) == "number" and d <= 60 and (best_d == nil or d < best_d) then best, best_d = u, d end
            end
        end
    end
    return best
end

-- 2026-12-06 (log 21:09-21:14, Polestar Questing 0.1.22, "Buy Soothing Spices" on WoW Forever): the hold had no reason, so
-- once the step's other goals were done the held buy goal came back as the current goal and was run again every tick -
-- "skipped" logged ~1000 times a minute, standing still for 5 minutes until the step watchdog. The bot is done with a buy
-- here whatever the outcome, so the hold says "blocked:": the engine pauses with that note and skips the step after 2 min.
local function buy_done(goal, why)
    trail("act", "buy step: %s", why)
    pcall(function() core.input.close_merchant() end)
    local bought = tostring(g_buy.name or goal.target or "the item")
    g_buy = { key = nil }
    local ok_e, equip = pcall(require, "equip")
    if ok_e and type(equip) == "table" and type(equip.invalidate) == "function" then
        pcall(equip.invalidate)
    end
    guide.mark_goal_done(guide.step_num(), goal.index, "blocked: buy " .. bought .. " - " .. tostring(why))
    return true
end

-- ITEM STEPS (2.209.0) - guide ".destroy <item>" and ".equip <slot>,<item>".
-- Both gate their step (the old guide functions.lua): .destroy until the item is
-- gone from the bags, .equip (with text) until that item is in that slot. The
-- bot walked to the waypoint and waited. The item comes from the goal text's
-- [name] through data/guide targets M.items; the API's container calls do the
-- work (destroy_container_item, equip_container_item). The Hearthstone is
-- never destroyed - vendor trips hearth home.
-- One file-level table (2.210.0): quest/engine.lua sits at Lua's limit of
-- 200 locals in a chunk - 2.209.0 crossed it and the file stopped compiling.
IS.prof = require("professions")   -- 2.285.0: which professions the character has (Profession API)

function IS.equipped_id(player, slot)
    local info = safe(function() return player:get_item_at_inventory_slot(slot) end)
    local obj = type(info) == "table" and info.object or nil
    return obj and safe(function() return obj:get_item_id() end) or nil
end

-- GUIDE equip / equipped (1.2.0): target_id = the item id; complete once it
-- is worn. In the bags: core.input.use_container_item(bag, slot) (documented:
-- using armour or a weapon equips it). Not in the bags: impossible - the goal
-- is marked done here and the step retry / hold rule takes over.
IS.BUY_GUIDE_MAX = 20
function IS.guide_equip(player, goal, label)
    if safe(function() return player:is_in_combat() end) == true then return false end
    local now = izi.now()
    if IS.step.key ~= ES.g_key then IS.step = { key = ES.g_key, t = 0, tries = 0 } end
    local s = IS.step
    local ok_b, bags = pcall(require, "bags")
    local list = ok_b and type(bags) == "table" and bags.list(player) or {}
    local entry = nil
    for i = 1, #list do
        if list[i].item_id == goal.item_id then entry = list[i] break end
    end
    if not entry or s.tries >= IS.TRIES then
        trail("act", "equip step (guide): item %d %s - next goal", goal.item_id,
            not entry and "not in the bags (cannot be worn)" or "would not equip")
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    if (now - s.t) < IS.GAP then return true end
    -- audit 2026-10-17 (H5): use_container_item SELLS while a merchant is open -
    -- close the window and wear the item on a later pass
    if merchant_up() then
        pcall(function() core.input.close_merchant() end)
        s.t = now
        return true
    end
    s.t, s.tries = now, s.tries + 1
    movement.nav_stop()
    pcall(function() require("bags").invalidate() end)   -- audit P6
    local done = safe(function() return core.input.use_container_item(entry.bag, entry.slot) end)
    state.quest_equip_id = goal.item_id      -- 1.8.0: auto-equip never swaps it out (equip.lua quest_worn)
    trail("act", "equip step (guide): item %d from bag %d slot %d (%s)", goal.item_id, entry.bag, entry.slot, tostring(done))
    local ok_e, eq = pcall(require, "equip")
    if ok_e and type(eq) == "table" and type(eq.invalidate) == "function" then pcall(eq.invalidate) end
    state.set_note("Quest", "Guide: equipping " .. tostring(label))
    return true
end

function IS.goal(player, goal, label)
    local a = type(goal.action) == "string" and string.lower(goal.action) or ""
    if (a == "equip" or a == "equipped") and goal.item_id then return IS.guide_equip(player, goal, label) end
    -- 0.1.79 / Party 0.2.59: the guide-file item table (the old guide data/guide targets) is gone - a destroy / equip goal
    -- without an item id is left to Polestar
    return false
end

--- Drive a ".buy" goal. True while it holds the tick.
-- duplicate (audit D3): buy loop -> supplies.lua is the copy to keep
local function buy_goal(player, goal, wps, label)
    local a = type(goal.action) == "string" and string.lower(goal.action) or ""
    if a ~= "buy" then
        -- 2.191.0: a ".vendor" step reading "Buy and equip a [X]" was only
        -- talked to - nothing bought, guide never moved on.
        if a ~= "vendor" or not parse_buy(goal.text or label) then return false end
    end
    local now = izi.now()
    if g_buy.key ~= ES.g_key and goal.item_id and goal.target then
        -- GUIDE buy (1.2.0): item id + name from the goal, the vendor is the
        -- step's talk NPC, the quantity never arrives - one lot at a time
        -- while the guide's goal stays incomplete (its completion is the bag count)
        g_buy = { key = ES.g_key, name = goal.target, item_id = goal.item_id, guided = true, bought = 0,
            target = nil, since = now, pending = nil, fails = 0, talk_t = -1e9, bad = {} }
        trail("act", "buy step (guide): %s (item %d), one lot at a time", goal.target, goal.item_id)
    end
    if g_buy.key ~= ES.g_key then
        local name, stacks, count = parse_buy(goal.text or label)
        if not name then return false end
        g_buy = { key = ES.g_key, name = name, stacks = stacks, count = count, since = now,
            item_id = BUY_IDS[string.lower(name)], target = nil, unit_per_call = nil, pending = nil, fails = 0,
            talk_t = -1e9, bad = {} }
        if g_buy.item_id then
            local lname = string.lower(name)
            local per = (lname:find("shot", 1, true) or lname:find("arrow", 1, true)) and 200 or 1
            g_buy.target = count or ((stacks or 1) * per)
        end
        trail("act", "buy step: %s x%s", name, stacks and (tostring(stacks) .. " stack(s)") or tostring(count or 1))
    end
    local b = g_buy
    if gamever.is_forever() then
        return buy_done(goal, "vendor items cannot be read on WoW Forever - skipped")
    end
    if (now - b.since) > BUY_TIMEOUT then
        return buy_done(goal, "gave up after " .. BUY_TIMEOUT .. " s")
    end
    if b.item_id and b.target and bag_count(b.item_id) >= b.target then
        return buy_done(goal, string.format("have %d %s", bag_count(b.item_id), b.name))
    end

    if merchant_up() then
        movement.nav_stop()
        local idx, info = vendor_find(b.name)
        if not idx then
            local u = state.target and state.target.unit
            local g = u and safe(function() return u:is_valid() and u:get_guid() or nil end)
            if g then b.bad[g] = true end
            trail("act", "buy step: this vendor does not sell %s - trying another", b.name)
            pcall(function() core.input.close_merchant() end)
            return true
        end
        if b.guided and not b.target then
            b.target = math.huge                     -- guide decides when it is enough
            b.lot = (type(info.quantity) == "number" and info.quantity > 0) and info.quantity or 1
        end
        if b.guided and b.bought >= IS.BUY_GUIDE_MAX then
            return buy_done(goal, string.format("bought %d lots of %s and Polestar still wants more - stopping", b.bought, b.name))
        end
        if not b.target then
            b.item_id = info.item_id
            local lot = (type(info.quantity) == "number" and info.quantity > 0) and info.quantity or 1
            -- A stack of ammo is 200; anything else sold by the lot counts the lot.
            local per_stack = (lot > 1) and math.max(lot, 20) or 20
            if lot >= 100 or b.name:lower():find("shot", 1, true) or b.name:lower():find("arrow", 1, true) then
                per_stack = 200
            end
            b.lot = lot
            b.target = b.count or ((b.stacks or 1) * per_stack)
            trail("act", "buy step: %s is vendor item %d (id %s, %d per purchase, %dc) - want %d",
                b.name, idx, tostring(b.item_id), lot, info.cost or 0, b.target)
        end
        local have = bag_count(b.item_id)
        if b.pending then
            if (now - b.pending.t) < BUY_GAP then return true end
            local got = have - b.pending.before
            if got > 0 then
                if not b.unit_per_call then b.unit_per_call = got / b.pending.q end
                b.fails = 0
            else
                b.fails = b.fails + 1
            end
            b.pending = nil
            if b.fails >= BUY_FAILS then
                return buy_done(goal, string.format("the vendor would not sell %s (gold %s)", b.name,
                    tostring(safe(function() return core.inventory.get_gold() end))))
            end
        end
        if have >= b.target then
            return buy_done(goal, string.format("have %d %s", have, b.name))
        end
        local cost = type(info.cost) == "number" and info.cost or 0
        local gold = safe(function() return core.inventory.get_gold() end) or 0
        if cost > 0 and gold < cost then
            return buy_done(goal, string.format("not enough gold for %s (%dc, have %dc)", b.name, cost, gold))
        end
        local q = 1
        if b.unit_per_call and b.unit_per_call > 0 then
            q = math.ceil((b.target - have) / b.unit_per_call)
            local per_call_cap = (b.unit_per_call <= 1) and 200 or 1
            q = math.max(1, math.min(q, per_call_cap))
            if cost > 0 then q = math.max(1, math.min(q, math.floor(gold / cost))) end
        end
        if b.guided then q = 1 b.bought = b.bought + 1 end
        b.pending = { before = have, q = q, t = now }
        trail("act", "buy step: buy_item(%d, %d) - %d/%d %s", idx, q, have, b.target, b.name)
        pcall(function() require("bags").invalidate() end)   -- audit P6
        pcall(function() core.input.buy_item(idx, q) end)
        state.set_note("Quest", string.format("Guide: buying %s  %d/%d", b.name, have, b.target))
        return true
    end

    -- Not at the vendor yet: find it at the waypoint and open it (guide: the
    -- step's talk NPC by id first).
    local unit = goal.npc_id and targeting.find_npc(player, goal.npc_id, 60) or nil
    if unit and g_buy.bad[safe(function() return unit:get_guid() end) or ""] then unit = nil end
    unit = unit or buy_vendor_unit(player, wps)
    if not unit then
        if #wps > 0 then
            if ES.g_move > #wps then ES.g_move = 1 end
            if walk_to(wps[ES.g_move].pos, label, TALK_ARRIVE) then return true end
        end
        state.set_note("Quest", "Guide: looking for the vendor - " .. tostring(label))
        return true
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > 5 then
        local up = safe(function() return unit:get_position() end)
        if up and walk_to(up, label, 4, true) then return true end
    end
    movement.nav_stop()
    if (now - b.talk_t) >= BUY_TALK_GAP then
        b.talk_t = now
        targeting.set_current(unit, "vendor")
        -- audit Q6: one action per tick - the gossip's vendor option when it is
        -- open, else the interact (never both)
        if gossip.is_open() then
            -- duplicate (audit D4): vendor gossip -> vendor.select_vendor_gossip is the copy to keep
            gossip.select({ icon = "VENDOR", icon_num = 1, type = "vendor",
                words = { "browse your goods", "let me browse", "your wares", "buy from you" } })
        else
            pcall(function() require("movement").interact(unit) end)
        end
    end
    state.set_note("Quest", "Guide: opening the vendor for " .. tostring(b.name))
    return true
end

    return {
        BUY_GAP = BUY_GAP,
        buy_goal = buy_goal,
        strip_codes = strip_codes,
    }
end

return P
