-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- quest/engine_use.lua - item use and quest object steps (item cooldown and range, object clicks, campfires)
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of quest/engine.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local ACT_GAP, CAMP_RADIUS, ES, IS, OBJECT_RANGE, TK = E.ACT_GAP, E.CAMP_RADIUS, E.ES, E.IS, E.OBJECT_RANGE, E.TK
    local events, geometry, guide, item_target, izi, movement = E.events, E.geometry, E.guide, E.item_target, E.izi, E.movement
    local quest_title, safe, state, targeting, trail, walk_to = E.quest_title, E.safe, E.state, E.targeting, E.trail, E.walk_to
-- ITEM COOLDOWN AND RANGE (izi_item, live stub common/izi_sdk.lua). A use sent while the
-- item cooled down was refused and still counted: 8 of them held the goal. An item with
-- a range was sent at a target up to 40 yd off. No IZI answer: used as before.
TK.CD_WAIT_MAX = 120        -- s: a longer cooldown holds the goal instead of standing
TK.APPROACH_MAX = 20        -- s: walking at a target never in range, then sent as before

function TK.item_handle(id)
    local h = safe(function() return izi.item(id) end)
    return type(h) == "table" and h or nil
end

--- nil: not cooling down. true: waiting here. false: held, the step's next goal.
function TK.item_cooling(goal, id, label)
    local h = TK.item_handle(id)
    local cd = h and tonumber(safe(function() return h:cooldown_remains() end)) or 0
    if cd <= 0.1 then return nil end
    if cd > TK.CD_WAIT_MAX then
        trail("quest", "%s: item %s on cooldown for %.0f s - the step's next goal", tostring(label), tostring(id), cd)
        guide.hold_goal(guide.step_num(), goal.index, "item on a long cooldown")
        return false
    end
    movement.nav_stop()
    state.set_note("Quest", string.format("Guide: waiting for %s (cooldown %.0f s)", tostring(label), cd))
    return true
end

--- True while walking to the target of a ranged item. `on` is looked up only for such items.
function TK.item_approach(id, key, label, on_of)
    local h = TK.item_handle(id)
    if not h or safe(function() return h:has_range() end) ~= true then return false end
    local on = on_of()
    local near_use = TK.near_use
    if not on then
        if near_use and near_use.key == key then TK.near_use = nil end
        return false
    end
    local inside = safe(function() return h:is_in_range(on) end)
    if inside ~= false then
        if near_use and near_use.key == key and near_use.t then
            near_use.t = nil
            movement.nav_stop()
        end
        return false
    end
    if not near_use or near_use.key ~= key then
        near_use = { key = key }
        TK.near_use = near_use
    end
    local now = izi.now()
    if not near_use.t or now - near_use.seen > 3 then near_use.t = now end
    near_use.seen = now
    if now - near_use.t > TK.APPROACH_MAX then return false end
    local pos = safe(function() return on:get_position() end)
    return pos ~= nil and walk_to(pos, label, 2, true) == true
end

--- 1.2.188 AN ITEM PLAYED ON A CREATURE (action log 2026-11-30 19:08: the flute
--- used 8 times at nothing, "Invalid target"). Walk up to the nearest living one,
--- use the item on it, and count uses afresh whenever the quest count moves.
TK.SAME_UNIT_S = 12             -- s before the same creature is tried again
function IS.item_on_npc(player, goal, label, entry, npcs, range, quests)
    local uk = (guide.goal_key and guide.goal_key(goal)) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index))
    local st = IS.on_npc
    if not st or st.key ~= uk then
        st = { key = uk, used = {}, n = 0 }
        IS.on_npc = st
    end
    local have, open, read = 0, 0, 0
    for q in pairs(quests) do
        for _, o in ipairs(guide.objectives(q) or {}) do
            read = read + 1
            have = have + (tonumber(o.num_fulfilled) or 0)
            if not o.finished then open = open + 1 end
        end
    end
    if st.have and have > st.have then st.n = 0 end
    st.have = have
    if read > 0 and open == 0 then
        movement.nav_stop()
        state.set_note("Quest", "Guide: " .. label .. " - done, waiting for Polestar")
        return true
    end
    if safe(function() return player:is_channeling_or_casting() end) == true then
        state.set_note("Quest", "Guide: use " .. label)
        return true
    end
    if st.n >= TK.USE_MAX then
        trail("quest", "%s: item %s used %d times with no count - the step's next goal", tostring(label),
            tostring(entry.item_id), st.n)
        guide.hold_goal(guide.step_num(), goal.index, "item used, the step still open")
        return false
    end
    local want = {}
    for _, id in ipairs(npcs) do want[id] = true end
    local now = izi.now()
    local best, best_d, best_guid
    for _, u in ipairs(targeting.visible_objects() or {}) do
        if safe(function() return u:is_valid() and u:is_unit() end) == true
            and want[safe(function() return u:get_npc_id() end) or 0]
            and safe(function() return u:is_dead_or_ghost() end) ~= true then
            local guid = safe(function() return u:get_guid() end)
            local d = safe(function() return player:distance_to(u) end)
            if guid and type(d) == "number" and (st.used[guid] or 0) <= now and (not best_d or d < best_d) then
                best, best_d, best_guid = u, d, guid
            end
        end
    end
    if not best then
        movement.nav_stop()
        state.set_note("Quest", "Guide: waiting for a creature to use " .. label .. " on")
        return true
    end
    if best_d > (range or 5) then
        local pos = safe(function() return best:get_position() end)
        if pos and walk_to(pos, label, 3, true) then return true end
    end
    if TK.item_cooling(goal, tonumber(entry.item_id), label) ~= nil then return true end
    if now < ES.g_act_until or not TK.prepare_item_use(player) then return true end
    ES.g_act_until = now + math.max(ACT_GAP, 2)
    if guide.use_bag_item(entry, best) then
        st.n, st.used[best_guid] = st.n + 1, now + TK.SAME_UNIT_S
        trail("act", "use item %s on %s at %.0f yd (use %d, %d counted)", tostring(entry.item_id),
            tostring(safe(function() return best:get_name() end)), best_d, st.n, have)
        state.set_note("Quest", "Guide: use " .. label)
    else
        state.set_note("Quest", "Guide: could not use " .. label)
    end
    return true
end

local function item_goal(player, goal, label, wps)
    if safe(function() return player:is_in_combat() end) ~= false then return false end
    -- 1.35.0: the item opened the step's quest panel (an item that starts a
    -- quest): accepted here - the use is done
    local okb, bs = pcall(require, "quest/bagstart")
    if okb and bs.accept_open(guide.step_open_accepts()) then
        guide.invalidate()
        state.set_note("Quest", "Guide: " .. label .. " - quest accepted")
        return true
    end
    local entry = guide.find_bag_item(goal)
    if not entry then
        movement.nav_stop()
        state.set_note("Quest", "PAUSED: no verified item for this Polestar goal; use it in Polestar or supply its item ID")
        IS.stuck_skip("no verified item for this goal")
        return true
    end
    local id = tonumber(entry.item_id)
    -- 0.1.89 / Party 0.2.71 (log 2026-12-12 09:37-09:42: the Divining Scroll used 157 times, "Missing reagent: Intact Elemental
    -- Bracer" each time, through the collect goal's patrol): one gate for every path that uses this item - while its reagent is
    -- missing the item is not used; the goal that gives the reagent is worked (TK.reagent_tick, guide.item_blocked).
    if type(guide.item_blocked) == "function" and guide.item_blocked(id) then
        guide.hold_goal(guide.step_num(), goal.index, "a reagent for its item is missing - collecting it first")
        state.set_note("Quest", "Guide: " .. tostring(label) .. " - the reagent " .. tostring(guide.short_reagent_name() or "") .. " is missing")
        return false
    end
    -- PP 0.2.93 (docs/FOREVER_QUEST_ITEM_USE_CLAUDE_PROMPT.txt): Polestar Party's party/useplan (package.loaded, never loaded by
    -- Polestar Questing) joins this use with the installed guide's evidence for its quest objective - the npc it is used on or
    -- the site it is used at and its result - and confirms each use from the quest's own count. nil: no plan, the path below.
    do
        local up = package.loaded["party/useplan"]
        if type(up) == "table" and type(up.run) == "function" then
            local okr, r = pcall(up.run, {
                player = player, goal = goal, entry = entry, id = id, label = label, wps = wps or guide.goal_waypoints(goal),
                walk_to = walk_to, use = guide.use_bag_item, cooling = TK.item_cooling,
                prepare = function(pl)
                    local t = izi.now()
                    if t < ES.g_act_until or not TK.prepare_item_use(pl) then return false end
                    ES.g_act_until = t + math.max(ACT_GAP, 1)
                    return true
                end,
                in_range = function(iid, unit)
                    local h = TK.item_handle(iid)
                    if not h or safe(function() return h:has_range() end) ~= true then return nil end
                    return safe(function() return h:is_in_range(unit) end)
                end,
                note = function(text) state.set_note("Quest", "Guide: " .. tostring(text)) end,
                hold = function(reason) guide.hold_goal(guide.step_num(), goal.index, reason) end,
            })
            if okr and r ~= nil then return r end
            if not okr and not TK.useplan_err then
                TK.useplan_err = true
                trail("quest", "useplan error: %s", tostring(r))
            end
        end
    end
    local qi = require("questitems")
    if type(qi.use_on) == "function" then
        local npcs, range, quests = qi.use_on(id)
        if npcs then return IS.item_on_npc(player, goal, label, entry, npcs, range, quests) end
    end
    local uk = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index)))
    -- walking to this goal's target: the waypoint does not pull back
    local site_key, origin
    if not (TK.near_use and TK.near_use.key == uk) then
        local at_site, handling
        at_site, handling, site_key, origin = TK.item_location(player, goal, wps or guide.goal_waypoints(goal), id, qi, label)
        if not at_site then return handling end
    end
    -- 1.29.2: never over the item's own cast; TK.USE_MAX uses of one goal with
    -- its step still open, then it is held and the step's next goal is worked
    if safe(function() return player:is_channeling_or_casting() end) == true then
        state.set_note("Quest", "Guide: use " .. label)
        return true
    end
    TK.use_n = TK.use_n or {}
    if (TK.use_n[uk] or 0) >= TK.USE_MAX then
        -- 0.1.68 (B1): said once per goal, not every tick the held goal comes back
        TK.use_said = TK.use_said or {}
        if not TK.use_said[uk] then
            TK.use_said[uk] = true
            trail("quest", "%s: item %s used %d times, the step still open - the step's next goal", tostring(label),
                tostring(entry.item_id), TK.USE_MAX)
        end
        guide.hold_goal(guide.step_num(), goal.index, "item used, the step still open")
        return false
    end
    -- 0.1.88 / Party 0.2.70 (log 2026-12-12 05:34: the Divining Scroll used 3 times, "Missing reagent: Intact Elemental Bracer"
    -- each time): a use the game refused for a missing reagent holds the goal (the step's other goals - collecting the reagent -
    -- are worked) until those are done or TK.REAGENT_WAIT s passed (TK.reagent_tick); it does not count as a use.
    TK.reagent = TK.reagent or {}
    local rw = TK.reagent[uk]
    if rw and rw.sent and events and type(events.since) == "function" and events.since("reagent_err_at", rw.sent) then
        TK.reagent[uk] = nil
        TK.use_n[uk] = math.max(0, (TK.use_n[uk] or 1) - 1)
        local rname = type(events.reagent_name) == "function" and events.reagent_name() or nil
        TK.reagent_short(id, rname, goal.index, label)
        guide.hold_goal(guide.step_num(), goal.index, "a reagent for its item is missing - collecting it first")
        return false
    end
    local cooling = TK.item_cooling(goal, id, label)
    if cooling ~= nil then return cooling end
    local facts = okb and bs.facts(id)
    local function target_of()
        if facts and facts.spell and not qi.buff_only(id) then return item_target(player, goal, id) end
    end
    if TK.item_approach(id, uk, label, target_of) then return true end
    local now = izi.now()
    if now >= ES.g_act_until then
        if not TK.prepare_item_use(player) then return true end
        ES.g_act_until = now + math.max(ACT_GAP, 1)
        local on = target_of()
        if #qi.targets(id) > 0 and not on then
            state.set_note("Quest", "Guide: waiting for item target for " .. label)
            return false
        end
        if okb and not bs.prepare_guide_item(id, tonumber(goal.quest_id)) then
            guide.hold_goal(guide.step_num(), goal.index, "quest from item already accepted")
            return false
        end
        TK.use_n[uk] = (TK.use_n[uk] or 0) + 1
        TK.reagent = TK.reagent or {}
        TK.reagent[uk] = { sent = now }
        if guide.use_bag_item(entry, on) then
            if site_key and origin then TK.use_location = {key = site_key, sent = now, pos = origin} end
            trail("act", "use item %s for %s (use %d)", tostring(entry.item_id), tostring(label), TK.use_n[uk])
            state.set_note("Quest", "Guide: use " .. label)
            return true
        end
        state.set_note("Quest", "Guide: could not use " .. label)
        return true
    end
    state.set_note("Quest", "Guide: use " .. label)
    return true
end

-- 1.29.2 (user: "interact with items in bags at guide set locations"): a
-- step's objective with nothing to kill or click ("Disable the Umbrafen Lake
-- Pump Controls |q 9720/1" next to "use Ironvine Seeds##24355") is done with the
-- step's use item: at the objective's waypoint (ITEM_AT) the item is used.
TK.USE_MAX = 8
-- 0.1.88: a goal held for a missing reagent comes back once every other goal of its step is done, or after REAGENT_WAIT s
TK.REAGENT_WAIT = 60
-- 0.1.89 / Party 0.2.71 (user 2026-12-12: "farm it, then skip"): a missing reagent blocks its item (guide.block_item) and
-- reopens the step's goal that gives it - even when Polestar calls that goal complete - so its source mobs are killed. The
-- reagent in the bags ends it; TK.REAGENT_FARM s without it skip the step. With no known item id for the reagent the item is
-- tried again every TK.REAGENT_WAIT s (one use, not one every tick).
TK.REAGENT_FARM = 600
TK.farm = nil          -- { item_id, name, t0, ctx, index, blocked_t }
function TK.reagent_short(item_id, rname, index, label)
    local now, ctx = izi.now(), guide.context_key()
    local f = TK.farm
    if not (f and f.ctx == ctx and f.item_id == item_id) then
        f = { item_id = item_id, t0 = now, ctx = ctx }
        TK.farm = f
    end
    f.name, f.index, f.blocked_t = rname or f.name, index, now
    f.reagent_id = f.reagent_id or (type(TK.reagent_id_of) == "function" and TK.reagent_id_of(f.name, index) or nil)   -- Phase 2
    guide.block_item(item_id, f.name, index, f.reagent_id)
    trail("quest", "%s: item %s refused - missing reagent %s; collecting it (%d s left, then the step is skipped)", tostring(label),
        tostring(item_id), tostring(f.name or "?"), math.max(0, math.floor(TK.REAGENT_FARM - (now - f.t0))))
end
--- Phase 2 (I2): the missing reagent's item id - by its name in Polestar's QuestDB items, else the Codex "j" (reagent first)
--- modifier of the use goal's quest objectives. nil when neither knows it.
function TK.reagent_id_of(rname, index)
    local oki, isrc = pcall(require, "itemsrc")
    local id = oki and type(isrc) == "table" and isrc.id_of(rname) or nil
    if id then return id end
    local goal = nil
    for _, g in ipairs(guide.goals() or {}) do if g.index == index then goal = g end end
    local okq, pq = pcall(require, "quest/psquests")
    local r = goal and okq and type(pq) == "table" and pq.rec(goal.quest_id) or nil
    for _, o in ipairs(type(r) == "table" and type(r.ob) == "table" and r.ob or {}) do
        if type(o.j) == "table" and tonumber(o.j[1]) then return tonumber(o.j[1]) end
    end
    return nil
end
function TK.open_others(index)
    local n, gl = 0, guide.goals()
    for i = 1, #(gl or {}) do
        local g = gl[i]
        if g.index ~= index and g.is_complete ~= true
            and not (type(guide.goal_completed) == "function" and guide.goal_completed(g)) then n = n + 1 end
    end
    return n
end
function TK.reagent_tick(now)
    now = now or izi.now()
    local ctx = guide.context_key()
    local f = TK.farm
    if f then
        local have = type(guide.short_reagent_count) == "function" and guide.short_reagent_count() or nil
        if f.ctx ~= ctx then
            TK.farm = nil
            guide.unblock_item()
        elseif have and have > 0 then
            TK.farm = nil
            guide.unblock_item()
            guide.release_goal(f.index)
            trail("quest", "reagent %s is in the bags - item %s is used again", tostring(f.name), tostring(f.item_id))
        elseif now - f.t0 >= TK.REAGENT_FARM then
            TK.farm = nil
            guide.unblock_item()
            trail("quest", "reagent %s not collected in %d s - the step is skipped", tostring(f.name), TK.REAGENT_FARM)
            guide.skip_current("missing reagent " .. tostring(f.name) .. " not collected in " .. TK.REAGENT_FARM .. " s")
        elseif have == nil and guide.item_blocked(f.item_id) and now - (f.blocked_t or now) >= TK.REAGENT_WAIT then
            guide.unblock_item()                 -- no id for the reagent: one more try of the item (re-blocked if refused)
            guide.release_goal(f.index)
        end
    end
    if type(TK.reagent) ~= "table" then return end
    for uk, rw in pairs(TK.reagent) do
        if rw.until_t then
            local release = rw.ctx ~= ctx or now >= rw.until_t
            if not release and (rw.others or 0) > 0 then release = TK.open_others(rw.index) == 0 end
            if release then
                TK.reagent[uk] = nil
                if rw.ctx == ctx then
                    guide.release_goal(rw.index)
                    trail("quest", "goal %s held for a missing reagent is worked again", tostring(rw.index))
                end
            end
        end
    end
end
function TK.step_use(player, goal, label)
    -- only when the last scan found no mob for this objective
    if TK.kill_none ~= (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index))) then return false end
    local gl = guide.goals()
    for i = 1, #gl do
        local g = gl[i]
        if g.index ~= goal.index and (g.action == "use" or g.action == "useany") and g.is_complete ~= true then
            local wps = guide.goal_waypoints(goal)
            if #wps == 0 then wps = guide.goal_waypoints(g) end
            if #wps > 0 and guide.find_bag_item(g) and item_goal(player, g, label, wps) then
                return true
            end
        end
    end
    -- 1.29.3: no use goal in the step: a bag quest item the guide's guides use for
    -- this objective's quest (questitems.lua), used at its waypoint
    local q = tonumber(goal.quest_id)
    local ok_qi, qi = pcall(require, "questitems")
    if q and q > 0 and ok_qi and type(qi) == "table" then
        local wps = guide.goal_waypoints(goal)
        local list = qi.for_quests({ [q] = true }, false)
        if #wps > 0 and #list == 1 and not list[1].buff_only then
            TK.qi_goal = TK.qi_goal or {}
            local key = (guide.goal_key and guide.goal_key(goal) or (tostring(guide.step_num()) .. "|" .. tostring(goal.index))) .. "|" .. list[1].item_id
            local g = TK.qi_goal[key]
            if not g then
                g = { action = "use", item_id = list[1].item_id, index = 1000 + goal.index, quest_id = q }
                TK.qi_goal = { [key] = g }
            end
            if item_goal(player, g, label .. " (" .. tostring(list[1].name) .. ")", wps) then return true end
        end
    end
    return false
end

-- Quest object clicks use the world-object API and wait for a full
-- stationary second in range. Allow one initial click and three retries.
local OBJECT_REACH = 5.0
local OBJECT_CLOSE = 3.0
local OBJECT_TRIES = 4
local OBJECT_SKIP = 60
local g_obj = { guid = nil, uses = 0 }
local g_obj_skip = {}          -- guid -> until

-- 2.296.0: CLOSING IN GIVES UP. The 01:21 warrior session asked for 2 yd of a
-- Basic Campfire from 3.3 yd and never got there (the fire's centre is not
-- walkable): "closer to" for 5 minutes, then the travel watchdog used the
-- Hearthstone and the bot walked 1019 yd back. No yard gained for
-- CLOSER_STALL s: stop trying to close the distance.
local OX = { FAR = 20, CLOSER_STALL = 6.0, SIT_NEAR = 4.0, SIT_WAIT = 5.0, SIT_TRIES = 4,
    sit = { guid = nil, tries = 0, next_t = 0, sit_at = nil } }   -- one local: engine.lua is at Lua's 200
-- 0.1.87 / 0.2.69 (logs 2026-12-11 21:29 Ancient Chest, 21:32 Storage Chest): after use_object the 5 s "Opening" cast ran, the
-- loot window came a moment AFTER it ended - in that moment the bot walked at the chest ("That is already being used",
-- interaction_out_of_reach), gave up 6 s later and skipped it. A finished open cast now waits OX.LOOT_WAIT s for the loot without
-- moving, and proves the chest was in reach (the reach is not narrowed). Farther than OX.FAR yd the "no closer" give-up waits
-- OX.FAR_STALL s (21:31: Storage Chest skipped from 36.8 yd after 0 uses while the trainer module held the character).
OX.LOOT_WAIT = 3.0
OX.FAR_STALL = 20.0
-- 0.1.88 / Party 0.2.70 (log 2026-12-12 02:08: Stolen Shipment "no closer than 4.6 yd in 6 s" right after a 10 s fight, and
-- "skipped after 0 uses (37.9 yd)" the moment a resurrect rest ended): the stall clock ran while the bot fought, rested or lay
-- dead. A close-in that was not asked for OX.GAP s (the goal paused) starts its clock - and its give-up - afresh.
OX.GAP = 3.0

-- 2.296.0: "SIT NEAR THE CAMPFIRE" (The Great Outdoors): an emote objective,
-- not a click - the bot used the campfire 4 times a minute for 35 minutes.
-- A goal whose text has the word "sit": walk within OX.SIT_NEAR yd of the
-- object, stop, and sit (core.input.descend_start: on the ground it is the
-- game's SitStandOrDescend). No tick after OX.SIT_WAIT s: jump (stands up), sit
-- again; OX.SIT_TRIES sits, then the object is skipped like a dead click.

-- 2.299.0: SPELL FOCUS OBJECTS ARE NEVER USED. use_object on a Forge
-- (02:30, a Rumbleshot's Ammo name match) and on a Basic Campfire (02:39,
-- "Gain the Boosted Rest buff" right after the sit) was followed within 3 s
-- by the player object gone and map 0, and the game crashed. A forge, anvil
-- or fire has no use of its own: a rest / buff / sit goal sits near it,
-- anything else skips it.
OX.FOCUS = { "forge", "anvil", "campfire", "camp fire", "cooking fire", "bonfire", "brazier" }
function OX.is_focus(obj)
    -- 1.2.180: whole words only - "anvil" inside "Stoneanvil's Rifle" skipped a quest item
    local n = " " .. string.lower(tostring(safe(function() return obj:get_name() end) or "")) .. " "
    for i = 1, #OX.FOCUS do
        if n:find("[^%a]" .. OX.FOCUS[i] .. "[^%a]") then return true end
    end
    return false
end
function OX.is_rest_goal(label)
    local l = " " .. tostring(label):lower() .. " "
    return l:find("[^%a]rest[^%a]") ~= nil or l:find("[^%a]buff[^%a]") ~= nil or l:find("[^%a]warm") ~= nil
end

function OX.is_sit_goal(label)
    return (" " .. tostring(label):lower() .. " "):find("[^%a]sit[^%a]") ~= nil
end

--- Walk to within `arrive` of `pos`, unless that has stalled (OX.CLOSER_STALL).
--- true while walking; false once there or given up.
function OX.close_in(obj, odist, label, arrive)
    local now = izi.now()
    if g_obj.closer_seen and now - g_obj.closer_seen > OX.GAP then
        g_obj.closer_t, g_obj.closer_best, g_obj.closer_at, g_obj.no_closer = nil, nil, nil, nil
    end
    g_obj.closer_seen = now
    if g_obj.no_closer or type(odist) ~= "number" then return false end
    -- 1.2.180: farther than OX.FAR yd the walk may go round (the straight distance not
    -- shrinking): there, a character that moves is progress too
    local at = nil
    if odist > OX.FAR then
        at = safe(function() local me = izi.me() return me and me:get_position() end)
    end
    local moved = at and (not g_obj.closer_at
        or (at.x - g_obj.closer_at.x) ^ 2 + (at.y - g_obj.closer_at.y) ^ 2 >= 9)
    if not g_obj.closer_t or odist < (g_obj.closer_best or 1e9) - 0.5 or moved then
        g_obj.closer_t, g_obj.closer_best = now, math.min(odist, g_obj.closer_best or odist)
        g_obj.closer_at = at or g_obj.closer_at
    elseif now - g_obj.closer_t > (odist > OX.FAR and OX.FAR_STALL or OX.CLOSER_STALL) then
        g_obj.no_closer = true
        trail("act", "quest object %s: no closer than %.1f yd in %.0f s",
            tostring(safe(function() return obj:get_name() end)), odist, odist > OX.FAR and OX.FAR_STALL or OX.CLOSER_STALL)
        return false
    end
    local cp = safe(function() return obj:get_position() end)
    if cp and not movement.is_blocked(cp) and walk_to(cp, label, arrive, true) then
        state.set_note("Quest", "Guide: closer to " .. label)
        return true
    end
    return false
end

function OX.sit_near(player, obj, guid, odist, label)
    if OX.sit.guid ~= guid then OX.sit.guid, OX.sit.tries, OX.sit.next_t, OX.sit.sit_at = guid, 0, 0, nil end
    if type(odist) == "number" and odist > OX.SIT_NEAR and OX.close_in(obj, odist, label, OX.SIT_NEAR - 1.0) then
        return true
    end
    movement.nav_stop()
    if movement.is_moving() then return true end
    local now = izi.now()
    if OX.sit.sit_at and now >= OX.sit.sit_at then
        OX.sit.sit_at = nil
        pcall(core.input.descend_start)
        pcall(core.input.descend_stop)
        trail("act", "sit near %s (%.1f yd, try %d)",
            tostring(safe(function() return obj:get_name() end)), tonumber(odist) or -1, OX.sit.tries)
    elseif not OX.sit.sit_at and now >= OX.sit.next_t then
        if OX.sit.tries >= OX.SIT_TRIES then
            if guid then g_obj_skip[guid] = now + OBJECT_SKIP end
            trail("act", "sat near %s %d times, objective not ticked - trying another",
                tostring(safe(function() return obj:get_name() end)), OX.sit.tries)
            OX.sit.guid = nil
            return true
        end
        if OX.sit.tries > 0 then
            if not (type(movement.no_jump) == "function" and movement.no_jump()) then   -- 1.23.0: never in water
                pcall(core.input.jump)             -- stand up first: the sit key toggles
                pcall(core.input.ascend_stop)      -- 2.306.0 (audit CORE-A-5): jump is JumpOrAscendStart
            end
            OX.sit.sit_at = now + 1.5
        else
            OX.sit.sit_at = now
        end
        OX.sit.tries = OX.sit.tries + 1
        OX.sit.next_t = now + OX.SIT_WAIT + 1.5
    end
    state.set_note("Quest", "Guide: sitting - " .. label)
    return true
end

--- 1.2.179: the slider search area of `goal` ("item" / "target"), nil on a guide without it.
function TK.area(kind, goal, player)
    if type(guide.search_area) ~= "function" then return nil end
    local a = guide.search_area(kind, goal, player)
    return type(a) == "table" and a or nil
end

local function loot_window_open()
    local n = safe(function() return core.game_ui.get_loot_item_count() end)
    return type(n) == "number" and n > 0, n
end

local function object_skip_set()
    local now = izi.now()
    local set = {}
    for g, t in pairs(g_obj_skip) do
        if t > now then set[g] = true else g_obj_skip[g] = nil end
    end
    return set
end

function OX.esp_approach(player, goal, label)
    local esp = package.loaded["esp"]
    if not esp or type(esp.goal_target) ~= "function" then return false end
    local memory = esp.goal_target(goal, object_skip_set(), "object", 45)
    if not memory then return false end
    local area = TK.area("item", goal, player)              -- 1.2.179
    if area and not area.inside(memory) then return false end
    local origin = safe(function() return player:get_position() end)
    local distance = origin and geometry.distance(origin, memory)
    if type(distance) ~= "number" or distance <= OBJECT_REACH or movement.is_blocked(memory) then return false end
    if not walk_to(memory, label, OBJECT_CLOSE, true) then return false end
    state.set_note("Quest", "Guide: approaching ESP sighting of " .. tostring(memory.name))
    return true
end

-- duplicate (audit D5): loot window -> loot.lua is the copy to keep
local function object_goal(player, goal, label, ground_giver)
    -- 1. The object's loot window: take everything, close it.
    local open, n = loot_window_open()
    if open then
        for _, i in ipairs(require("lootorder").order(n)) do   -- quest items first (lootorder.lua)
            pcall(function() require("run_stats").loot_item(i) end)
        end
        pcall(function() core.input.close_loot() end)
        g_obj.uses, g_obj.used_t, g_obj.ready_t, g_obj.retry_t, g_obj.need = 0, nil, nil, nil, nil
        g_obj.cast_seen, g_obj.cast_end, g_obj.cast_ok = nil, nil, nil
        trail("act", "looted %d slot(s) from a quest object", n)
        state.set_note("Quest", "Guide: looting " .. label)
        return true
    end
    -- 2. Mid "Collecting" / "Opening" cast: wait for it.
    if safe(function() return player:is_channeling_or_casting() end) == true then
        if g_obj.used_t then g_obj.cast_seen, g_obj.cast_end = true, nil end
        state.set_note("Quest", "Guide: using " .. label)
        return true
    end
    -- 0.1.87: the open cast ended - the loot window follows; stand still for it
    if g_obj.cast_seen then
        local nowc = izi.now()
        g_obj.cast_end = g_obj.cast_end or nowc
        if nowc - g_obj.cast_end < OX.LOOT_WAIT and nowc >= g_obj.cast_end then
            state.set_note("Quest", "Guide: waiting for the loot of " .. label)
            return true
        end
        g_obj.cast_seen, g_obj.cast_end, g_obj.cast_ok = nil, nil, true
    end

    local obj, odist
    if ground_giver then obj, odist = ground_giver.obj, ground_giver.distance
    else obj, odist = guide.find_object(player, TK.object_range or OBJECT_RANGE, goal, object_skip_set(), nil,
        TK.area("item", goal, player), g_obj.guid) end     -- 0.1.56: stay on the object being walked to
    if not obj then return OX.esp_approach(player, goal, label) end
    local guid = safe(function() return obj:get_guid() end)
    if guid ~= g_obj.guid then
        g_obj.guid, g_obj.uses, g_obj.used_t, g_obj.need = guid, 0, nil, nil
        g_obj.cast_seen, g_obj.cast_end, g_obj.cast_ok = nil, nil, nil
        g_obj.closer_t, g_obj.closer_best, g_obj.no_closer = nil, nil, nil
        g_obj.closer_at = nil
        g_obj.ready_t, g_obj.retry_t = nil, nil
    end
    if not ground_giver and OX.is_sit_goal(label) then
        return OX.sit_near(player, obj, guid, odist, label)
    end
    if not ground_giver and OX.is_focus(obj) then
        if OX.is_rest_goal(label) then
            return OX.sit_near(player, obj, guid, odist, label)
        end
        if guid then g_obj_skip[guid] = izi.now() + OBJECT_SKIP * 10 end
        trail("act", "quest object %s is a crafting / cooking spot (no use action) - not used, skipped for %s",
            tostring(safe(function() return obj:get_name() end)), tostring(label))
        g_obj.guid, g_obj.uses = nil, 0
        return true
    end
    local now = izi.now()
    if g_obj.used_t and events and type(events.too_far_since) == "function"
        and events.too_far_since(g_obj.used_t) then
        g_obj.used_t, g_obj.retry_t = nil, now + 1
        g_obj.need = 2.0
        g_obj.closer_t, g_obj.closer_best, g_obj.no_closer = nil, nil, nil
        g_obj.closer_at = nil
        trail("act", "quest object %s: too far to use - closing in",
            tostring(safe(function() return obj:get_name() end)))
    end

    if g_obj.retry_t and now < g_obj.retry_t then
        if movement.is_moving() or safe(function() return player:is_moving() end) ~= false then
            g_obj.ready_t = nil
        end
        return true
    end

    local reach = g_obj.need or ((g_obj.uses > 0 and not g_obj.cast_ok) and OBJECT_CLOSE or OBJECT_REACH)
    if g_obj.uses < OBJECT_TRIES then
        if type(odist) ~= "number" then return false end
        if odist > reach then
            g_obj.ready_t = nil
            if OX.close_in(obj, odist, label, reach - 1) then return true end
        else
            movement.nav_stop()
            if movement.is_moving() or safe(function() return player:is_moving() end) ~= false then
                g_obj.ready_t = nil
                return true
            end
            if not require("movement/mount").ready_for_npc(player, 3) then
                g_obj.ready_t = nil
                return true
            end
            g_obj.ready_t = g_obj.ready_t or now + 1
            if now >= g_obj.ready_t and now >= ES.g_act_until then
                ES.g_act_until = now + ACT_GAP
                g_obj.used_t, g_obj.retry_t = now, now + 1
                g_obj.uses = g_obj.uses + 1
                -- Native NPC interaction can crash on world objects. Use the world-object API for every attempt.
                -- 0.1.17: use_object answers whether the game accepted the use; a refusal is logged with it
                do local fr = package.loaded["actlog"] if fr then fr.note("use_object") end end
                local accepted = safe(function() return core.input.use_object(obj) end)
                if ground_giver then ground_giver.wait_until = now + 3 end
                trail("act", "use quest object %s (%.1f yd, use %d)%s",
                    tostring(safe(function() return obj:get_name() end)), odist, g_obj.uses,
                    accepted == true and "" or " - use_object answered false (an open cast follows if it took)")
            end
            state.set_note("Quest", "Guide: click " .. label)
            return true
        end
    end

    if guid then
        IS.obj_fails = IS.obj_fails or {}
        IS.obj_fails[guid] = (IS.obj_fails[guid] or 0) + 1
        g_obj_skip[guid] = now + OBJECT_SKIP * (5 ^ math.min(IS.obj_fails[guid] - 1, 3))
    end
    trail("act", "quest object %s skipped after %d uses (%.1f yd)",
        tostring(safe(function() return obj:get_name() end)), g_obj.uses, tonumber(odist) or -1)
    g_obj.guid, g_obj.uses = nil, 0
    return true
end

function TK.ground_accept(player, goal, label, qid)
    if safe(function() return player:is_in_combat() end) ~= false then return false end
    if safe(function() return core.quests.is_on_quest(qid) end) == true then
        TK.ground_offer = nil
        return false
    end
    local key = tostring(guide.step_num()) .. "|" .. tostring(goal.index) .. "|" .. tostring(qid)
    local pending = TK.ground_offer
    if not pending or pending.key ~= key then pending = { key = key } end
    if pending.wait_until then
        local bs = require("quest/bagstart")
        if bs.accept_open({ [qid] = true }, quest_title(goal, "accept", qid)) then
            guide.invalidate()
            state.set_note("Quest", "Guide: accepting quest from " .. label)
            return true
        end
        if izi.now() < pending.wait_until then
            state.set_note("Quest", "Guide: waiting for quest from " .. label)
            return true
        end
        pending.wait_until = nil
    end
    pending.obj, pending.distance = guide.find_object(player, OBJECT_RANGE, goal, object_skip_set(), true)
    local handled = pending.obj and object_goal(player, goal, label, pending)
        or not pending.obj and OX.esp_approach(player, goal, label)
    pending.obj, pending.distance = nil, nil
    if handled then
        TK.ground_offer = pending
        return true
    end
    TK.ground_offer = nil
    return false
end

local function camp_mob(player, wps)
    for i = 1, #wps do
        local unit = guide.find_camp_mob(player, wps[i].pos, CAMP_RADIUS)
        if unit then
            return unit
        end
    end
    return nil
end

    return {
        OX = OX,
        g_obj = g_obj,
        g_obj_skip = g_obj_skip,
        item_goal = item_goal,
        loot_window_open = loot_window_open,
        object_goal = object_goal,
        object_skip_set = object_skip_set,
    }
end

return P
