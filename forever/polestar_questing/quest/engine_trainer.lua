-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- quest/engine_trainer.lua - quest, profession and class trainer steps
-- ============================================================================
-- 0.1.62 (R10, API audit 2026-12-09): moved out of quest/engine.lua unchanged, to keep that file well under
-- Lua's 200-locals limit. P.install(E) runs once, where the code stood, with the file's own locals in E; it
-- returns the locals the file still uses. Engine state written on both sides is a field of a shared table.
-- Authors: BLIZZ - Anthonyk
-- Product version: see version.lua
-- ============================================================================

local P = {}

function P.install(E)
    local BUY_GAP, ES, IS, TALK_ARRIVE, TALK_REACH, gossip = E.BUY_GAP, E.ES, E.IS, E.TALK_ARRIVE, E.TALK_REACH, E.gossip
    local gui, guide, izi, movement, near, safe = E.gui, E.guide, E.izi, E.movement, E.near, E.safe
    local state, strip_codes, targeting, trail, walk_to = E.state, E.strip_codes, E.targeting, E.trail, E.walk_to
-- QUEST TRAINER STEPS (2.149.0). The state of the train goal in progress.
local TRAIN_WAIT = 20          -- seconds at the waypoint with no trainer before moving on
local STEP_RETRY = 30          -- 2.150.0: seconds on "step complete" (our marks only) before retrying
ES.g_complete_since = 0
local g_train = { key = nil, at_wp = 0 }

local function is_train_action(goal)
    local a = type(goal.action) == "string" and string.lower(goal.action) or ""
    return a == "train" or a == "trainer"
end

-- PROFESSION TRAINER STEPS (2.191.0). "Train [Mining]" is a ".trainer" step
-- too, but the class trainer does not teach it: the bot looked 20 s for a
-- class trainer, marked the goal, guide never moved on and it retried
-- every 30 s for good ("Train [Blacksmithing]" was even "done" at the rogue
-- trainer). Now a profession step goes to a profession trainer (the
-- waypoint's title, else the nearest unit flagged 0x40 profession trainer),
-- opens its window and buys that profession's service. trainer.lua is held
-- off meanwhile so it does not spend at a profession window.
local PROFESSIONS = {
    mining = true, blacksmithing = true, herbalism = true, skinning = true, engineering = true,
    alchemy = true, tailoring = true, leatherworking = true, enchanting = true, jewelcrafting = true,
    ["first aid"] = true, cooking = true, fishing = true,
}
local NPC_PROF_TRAINER = 0x40
local PROF_TIMEOUT = 60         -- seconds for the whole profession step
local PROF_TALK_GAP = 2.5
local PROF_VERIFY = 1.5
local PROF_VERIFY_MAX = 5.0     -- 2.285.0: seconds the new skill line may take to show
local g_prof = { key = nil }
local g_prof_failed = {}        -- profession -> true: gave up this session, no re-walk on retry

--- The profession a train goal names ("Train [Mining]" -> "mining"), or nil.
local function goal_profession(goal, label)
    local t = type(goal.text) == "string" and goal.text or label
    if type(t) ~= "string" then return nil end
    t = string.lower(strip_codes(t))
    local name = t:match("^train%s+(.+)$") or t
    name = name:gsub("^apprentice%s+", ""):gsub("%s+$", "")
    if PROFESSIONS[name] then return name end
    return nil
end

local function prof_hold(on)
    local ok_x, tx = pcall(require, "trainer")
    if ok_x and type(tx) == "table" and type(tx.hold) == "function" then tx.hold(on) end
end

local function prof_done(goal, prof, why, failed)
    trail("quest", "profession step (%s): %s", prof, why)
    if failed then g_prof_failed[prof] = true end
    pcall(function() core.quests.close_trainer() end)
    pcall(function() core.quests.close_gossip() end)
    prof_hold(false)
    g_prof = { key = nil }
    guide.mark_goal_done(guide.step_num(), goal.index)
    return true
end

local function prof_has_flag(v)
    return type(v) == "number" and v > 0 and math.floor(v / NPC_PROF_TRAINER) % 2 == 1
end

local function prof_trainer_unit(player, wps, bad)
    for i = 1, #wps do
        local title = wps[i].title
        if type(title) == "string" and title ~= "" then
            local u = targeting.find_named(player, title, nil, 80)
            if u and not bad[safe(function() return u:get_guid() end) or ""] then return u end
        end
    end
    local list = targeting.visible_objects and targeting.visible_objects() or nil
    if type(list) ~= "table" then return nil end
    local best, best_d = nil, nil
    for i = 1, #list do
        local u = list[i]
        if u and safe(function() return u:is_valid() end) == true
            and safe(function() return u:is_player() end) ~= true
            and prof_has_flag(safe(function() return u:get_npc_flags() end))
            and safe(function() return player:can_attack(u) end) ~= true then
            local g = safe(function() return u:get_guid() end)
            local d = safe(function() return player:distance_to(u) end)
            if not bad[g or ""] and type(d) == "number" and d <= 60 and (best_d == nil or d < best_d) then
                best, best_d = u, d
            end
        end
    end
    return best
end

--- The open trainer window's row for this profession: (index, available, cost) or nil.
local function prof_service(prof)
    local n = safe(function() return core.quests.get_num_trainer_services() end) or 0
    if type(n) ~= "number" then return nil end
    for i = 1, math.min(n, 400) do
        local info = safe(function() return core.quests.get_trainer_service_info(i) end)
        local sname = type(info) == "table" and type(info.spell_name) == "string" and string.lower(info.spell_name) or ""
        if sname == prof then
            local cat = type(info.category) == "string" and string.lower(info.category) or ""
            local c = safe(function() return core.quests.get_trainer_service_cost(i) end)
            local cost = type(c) == "table" and type(c.service_cost) == "number" and c.service_cost or 0
            return i, (cat == "" or cat == "available"), cost
        end
    end
    return nil
end

-- NO WAYPOINT AND NO TRAINER IN SIGHT: walk to the nearest one of the guide
-- database (npcdb). One reached with nobody there is skipped. The walk does not
-- count against PROF_TIMEOUT, for up to IS.PROF_DB_WALK seconds.
IS.PROF_DB_WALK = 600
function IS.prof_db_walk(player, prof, p, now, label)
    local ok_db, db = pcall(require, "npcdb")
    if not ok_db or type(db) ~= "table" or type(db.nearest) ~= "function" then return false end
    p.db_skip = p.db_skip or {}
    local rec, d = db.nearest(player, "prof_" .. prof:gsub(" ", "_"), p.db_skip)
    if not rec then return false end
    if d <= 15 then
        p.db_skip[rec.npc_id] = true
        return true
    end
    if not p.db_since then
        p.db_since = now
        trail("quest", "profession step: walking to %s (%.0f yd, NPC database)", tostring(rec.name), d)
    end
    if (now - p.db_since) < IS.PROF_DB_WALK then p.since = now end
    walk_to({ x = rec.x, y = rec.y, z = rec.z }, label, TALK_ARRIVE)
    state.set_note("Quest", "Guide: going to the " .. prof .. " trainer " .. tostring(rec.name))
    return true
end

--- Drive a profession ".trainer" goal. True while it holds the tick.
local function prof_goal(player, goal, wps, label)
    if not is_train_action(goal) then
        if g_prof.key then prof_hold(false) g_prof = { key = nil } end
        return false
    end
    local prof = goal_profession(goal, label)
    if not prof then
        if g_prof.key then prof_hold(false) g_prof = { key = nil } end
        return false
    end
    local now = izi.now()
    if g_prof.key ~= ES.g_key then
        g_prof = { key = ES.g_key, since = now, talk_t = -1e9, bad = {}, pending = nil, opened = nil }
        if g_prof_failed[prof] then
            return prof_done(goal, prof, "no profession trainer earlier this session - skipped")
        end
        -- 2.285.0 (Profession API): no trip for a profession already known,
        -- nor for a third primary profession (the trainer refuses it)
        local known, rank, max_rank = IS.prof.known(prof)
        if known then
            return prof_done(goal, prof, string.format("already known (skill %d/%d)", rank or 0, max_rank or 0))
        end
        local can, why_not_learn = IS.prof.can_learn(prof)
        if not can then
            require("actlog").console_warn("[Master Farmer - Polestar Questing] Cannot learn " .. prof .. ": " .. tostring(why_not_learn) .. ".")
            return prof_done(goal, prof, tostring(why_not_learn), true)
        end
        prof_hold(true)
        trail("quest", "profession step: looking for a %s trainer for %s", prof, tostring(label))
    end
    local p = g_prof
    if (now - p.since) > PROF_TIMEOUT then
        return prof_done(goal, prof, "gave up after " .. PROF_TIMEOUT .. " s", true)
    end

    local n_serv = safe(function() return core.quests.get_num_trainer_services() end) or 0
    if type(n_serv) == "number" and n_serv > 0 then
        movement.nav_stop()
        p.opened = p.opened or now
        pcall(function() core.skill.expand_trainer_skill_line(0) end)
        local idx, avail, cost = prof_service(prof)
        if p.pending then
            -- 2.285.0: learned = the profession's skill line is there now
            local known, rank, max_rank = IS.prof.known(prof)
            if known then
                return prof_done(goal, prof, string.format("learned (skill %d/%d)", rank or 0, max_rank or 0))
            end
            if (now - p.pending) < PROF_VERIFY then return true end
            -- no skill line yet: a moment more while the row still offers it
            if idx and avail and (now - p.pending) < PROF_VERIFY_MAX then return true end
            p.pending = nil
            if not idx or not avail then
                return prof_done(goal, prof, "learned")
            end
            return prof_done(goal, prof, "the trainer would not teach it (gold "
                .. tostring(safe(function() return core.inventory.get_gold() end)) .. ")", true)
        end
        if not idx then
            -- The window lists other things (another profession's trainer,
            -- or rows still loading): give it a moment, then try another NPC.
            if (now - p.opened) < 2 then return true end
            local u = state.target and state.target.unit
            local g = u and safe(function() return u:is_valid() and u:get_guid() or nil end)
            if g then p.bad[g] = true end
            trail("quest", "profession step: this trainer does not teach %s - trying another", prof)
            pcall(function() core.quests.close_trainer() end)
            p.opened = nil
            return true
        end
        if not avail then
            return prof_done(goal, prof, "already known (or not offered yet)")
        end
        local gold = safe(function() return core.inventory.get_gold() end) or 0
        if cost > 0 and gold < cost then
            return prof_done(goal, prof, string.format("not enough gold (%dc, have %dc)", cost, gold), true)
        end
        trail("quest", "profession step: buying %s (service %d, %dc)", prof, idx, cost)
        pcall(function() core.quests.buy_trainer_service(idx) end)
        p.pending = now
        state.set_note("Quest", "Guide: learning " .. prof)
        return true
    end
    p.opened = nil

    local unit = prof_trainer_unit(player, wps, p.bad)
    if not unit then
        if #wps > 0 then
            if ES.g_move > #wps then ES.g_move = 1 end
            if walk_to(wps[ES.g_move].pos, label, TALK_ARRIVE) then return true end
        elseif IS.prof_db_walk(player, prof, p, now, label) then
            return true
        end
        state.set_note("Quest", "Guide: looking for the " .. prof .. " trainer")
        return true
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > 5 then
        local up = safe(function() return unit:get_position() end)
        if up and walk_to(up, label, 4, true) then return true end
    end
    movement.nav_stop()
    if (now - p.talk_t) >= PROF_TALK_GAP then
        p.talk_t = now
        targeting.set_current(unit, "trainer")
        if gossip.is_open() then
            if not gossip.select({ icon = "TRAINER", icon_num = 3, type = "trainer",
                    words = { "train", "teach", "learn" } }) then
                local g = safe(function() return unit:get_guid() end)
                if g then p.bad[g] = true end
                trail("quest", "profession step: %s offers no training - trying another",
                    tostring(safe(function() return unit:get_name() end)))
                pcall(function() core.quests.close_gossip() end)
            end
        else
            pcall(function() require("movement").interact(unit) end)
        end
    end
    state.set_note("Quest", "Guide: opening the " .. prof .. " trainer")
    return true
end

-- GUIDE TRAINER (1.3.0, 2026-10-17 log: "doesn't move to the NPC and train
-- mining"). A guide `trainer` goal names its NPC (npc_id / npc) but never the
-- profession, and trainer.lua buys CLASS spells only (a service with a
-- profession cost is skipped) - at Gelman Stonehand it would learn nothing.
-- This visit walks to the guide's trainer by id (its exact position, inside the
-- building), opens its window and learns every service it offers that is
-- available and affordable: no talent-cost rows; a row with a profession cost
-- only when IS.prof.can_learn says a profession slot is free. Done when
-- nothing more can be learned (or ZT_TIMEOUT); guide ticks its own goals.
IS.ZT = { key = nil, TIMEOUT = 90, BUY_GAP = 1.5 }
--- A trainer visit: a guide `trainer` goal with its NPC, or a `talk` goal
--- whose step also wants a skill learned (skill / skillmax unfinished).
function IS.is_guide_trainer(goal)
    if not goal.npc_id then return false end
    if goal.action == "trainer" then return true end
    if goal.action ~= "talk" then return false end
    local goals = guide.goals()
    for i = 1, #goals do
        local a = goals[i].action
        if (a == "skill" or a == "skillmax") and goals[i].is_complete ~= true then return true end
    end
    return false
end

--- The nearest visible NPC (within range yd) that has the same role line as npc_id in LibForeverData, but another id.
--- Only trainer roles count. Returns unit, its id, the role; nil when the addon data is absent or nobody fits.
function IS.role_unit(player, npc_id, range)
    local ok_l, lfd = pcall(require, "lfd")
    if not ok_l or type(lfd) ~= "table" then return nil end
    local role = lfd.role(npc_id)
    if type(role) ~= "string" or not role:find("Trainer", 1, true) then return nil end
    local objs = type(targeting.visible_objects) == "function" and targeting.visible_objects() or nil
    if type(objs) ~= "table" then return nil end
    local best, best_d, best_id = nil, range or 45, nil
    for i = 1, #objs do
        local o = objs[i]
        if safe(function() return o:is_valid() and o:is_unit() and not o:is_player() end) == true then
            local id = safe(function() return o:get_npc_id() end)
            if type(id) == "number" and id ~= npc_id and safe(function() return o:is_dead() end) ~= true
                and lfd.role(id) == role then
                local d = safe(function() return player:distance_to(o) end)
                if type(d) == "number" and d <= best_d then best, best_d, best_id = o, d, id end
            end
        end
    end
    if best then return best, best_id, role end
    return nil
end

function IS.guide_trainer(player, goal, wps, label)
    if not IS.is_guide_trainer(goal) then return false end
    local zt = IS.ZT
    local now = izi.now()
    if zt.key ~= ES.g_key then
        zt.key, zt.since, zt.talk_t, zt.buy_t, zt.tried, zt.learned = ES.g_key, now, -1e9, -1e9, {}, {}
        zt.by_name, zt.said_near, zt.by_role = nil, nil, nil
        prof_hold(true)
        trail("quest", "trainer step (guide): npc %d %s", goal.npc_id, tostring(goal.npc))
    end
    local function finish(why)
        trail("quest", "trainer step (guide) done: %s%s", why,
            #zt.learned > 0 and (" - learned " .. table.concat(zt.learned, ", ")) or "")
        pcall(function() core.quests.close_trainer() end)
        pcall(function() core.quests.close_gossip() end)
        prof_hold(false)
        zt.key = nil
        guide.mark_goal_done(guide.step_num(), goal.index)
        -- 0.1.6 (log 2026-12-04, Ironforge, trainer Bink): a goal the bot holds is still walked / talked again until the guide
        -- completes it, so a trainer that was never found or taught nothing came back every 90 s - four rounds, 6 minutes, and a
        -- walk-restart storm each time - until the 300 s no-progress watchdog skipped the step. After one give-up with nothing
        -- learned the step is skipped at once.
        if why:find("gave up", 1, true) == 1 and #zt.learned == 0 and type(guide.skip_current) == "function" then
            guide.skip_current("trainer " .. tostring(goal.npc or goal.npc_id) .. " not reachable (nothing learned in " .. zt.TIMEOUT .. " s)")
        end
        return true
    end
    if (now - zt.since) > zt.TIMEOUT then return finish("gave up after " .. zt.TIMEOUT .. " s") end
    local n = safe(function() return core.quests.get_num_trainer_services() end) or 0
    if type(n) == "number" and n > 0 then
        movement.nav_stop()
        pcall(function() core.skill.expand_trainer_skill_line(0) end)
        if (now - zt.buy_t) < zt.BUY_GAP then return true end
        local gold = safe(function() return core.inventory.get_gold() end) or 0
        for i = 1, n do
            local info = safe(function() return core.quests.get_trainer_service_info(i) end)
            local cost = safe(function() return core.quests.get_trainer_service_cost(i) end)
            local name = type(info) == "table" and info.spell_name or nil
            local cat = type(info) == "table" and type(info.category) == "string" and string.lower(info.category) or ""
            if type(name) == "string" and name ~= "" and cat == "available" and type(cost) == "table"
                and (cost.talent_cost or 0) == 0 and not zt.tried[name] then
                local price = tonumber(cost.service_cost) or 0
                local ok_prof = true
                if (cost.profession_cost or 0) ~= 0 then
                    local can = IS.prof.can_learn(string.lower(name))
                    ok_prof = can == true
                end
                if ok_prof and price <= gold then
                    zt.tried[name], zt.buy_t = true, now
                    zt.learned[#zt.learned + 1] = name
                    trail("act", "trainer (guide): learning %s (%dc)", name, price)
                    pcall(function() core.quests.buy_trainer_service(i) end)
                    state.set_note("Quest", "Guide: learning " .. name)
                    return true
                end
                zt.tried[name] = true
            end
        end
        return finish("nothing more to learn here")
    end
    local unit = targeting.find_npc(player, goal.npc_id, 100)
    -- 0.1.6: the trainer by NAME when the id finds nobody (an id the client lists differently), and what stands near when
    -- neither does, once, so the next log says why the NPC was missed
    if not unit and type(goal.npc) == "string" and goal.npc ~= "" and type(targeting.find_named) == "function" then
        unit = targeting.find_named(player, goal.npc, nil, 60)
        if unit and not zt.by_name then
            zt.by_name = true
            trail("quest", "trainer %s (npc %d): not found by id - found by name", goal.npc, goal.npc_id)
        end
    end
    -- 0.1.7: still nobody - a trainer of the SAME role next to where the goal's NPC should be (Bink 5144 / Dink 7312, both
    -- "Mage Trainer" at one spot) teaches the same things; the role line comes from LibForeverData (lfd.lua)
    if not unit then
        local ru, rid, role = IS.role_unit(player, goal.npc_id, 45)
        if ru then
            unit = ru
            if not zt.by_role then
                zt.by_role = true
                trail("quest", "trainer %s (npc %d): not in sight - using %s (npc %s), same role \"%s\"", tostring(goal.npc),
                    goal.npc_id, tostring(safe(function() return ru:get_name() end)), tostring(rid), tostring(role))
            end
        end
    end
    if not unit then
        if not zt.said_near and (now - zt.since) >= 20 then
            zt.said_near = true
            local near = {}
            local objs = type(targeting.visible_objects) == "function" and targeting.visible_objects() or nil
            for i = 1, type(objs) == "table" and #objs or 0 do
                local o = objs[i]
                if safe(function() return o:is_valid() and o:is_unit() and not o:is_player() end) == true then
                    local d = safe(function() return player:distance_to(o) end)
                    if type(d) == "number" and d <= 40 then
                        near[#near + 1] = { d = d, n = tostring(safe(function() return o:get_name() end)) .. "#"
                            .. tostring(safe(function() return o:get_npc_id() end)) }
                    end
                end
            end
            table.sort(near, function(a, b) return a.d < b.d end)
            local out = {}
            for i = 1, math.min(8, #near) do out[i] = string.format("%s %.0fyd", near[i].n, near[i].d) end
            trail("quest", "trainer %s (npc %d) not in sight after %d s; %d unit(s) within 40 yd: %s", tostring(goal.npc),
                goal.npc_id, math.floor(now - zt.since), #near, table.concat(out, ", "))
        end
        return false                                   -- walk the goal's route toward it
    end
    if gossip.is_open() then
        if (now - zt.talk_t) >= PROF_TALK_GAP then
            zt.talk_t = now
            if not gossip.select({ icon = "TRAINER", icon_num = 3, type = "trainer",
                    words = { "train", "teach", "learn" } }) then
                pcall(function() core.quests.close_gossip() end)
            end
        end
        state.set_note("Quest", "Guide: opening the trainer - " .. tostring(label))
        return true
    end
    local d = safe(function() return player:distance_to(unit) end) or 99
    if d > TALK_REACH then
        local up = safe(function() return unit:get_position() end)
        if up and walk_to(up, label, TALK_REACH - 0.5, true) then return true end
    end
    movement.nav_stop()
    if (now - zt.talk_t) >= PROF_TALK_GAP then
        zt.talk_t = now
        targeting.set_current(unit, "trainer")
        pcall(function() require("movement").interact(unit) end)
    end
    state.set_note("Quest", "Guide: talking to the trainer " .. tostring(goal.npc or ""))
    return true
end

-- GUIDE GOTO HAND-OFF (1.3.0). A goto is positioning for the step's other
-- goals (Stormwind 60,36 = the door of the mining trainer's building). The
-- bot stood within ARRIVE of the converted point and guide never ticked the
-- goto (its own radius), so the step's trainer goal was never reached. Once
-- at the point GOTO_SETTLE s, with another unfinished goal of the step to work
-- on, the goto is counted done locally and that goal is next - an NPC goal
-- then walks to the NPC itself.
IS.GOTO_SETTLE = 2.0
IS.NOT_WORK_KINDS = { text = true, avoid = true, ["goto"] = true }
-- 0.1.34 (audit NAV-07): a goto goal arrives within Polestar's own waypoint radius, bounded
-- to [the default, GOTO_RADIUS_MAX] yd. Only goto legs: talk, cast and loot ranges are
-- checked by their own code.
IS.GOTO_RADIUS_MAX = 15
function IS.arrive_for(kind, wp, default)
    local r = kind == "goto" and type(wp) == "table" and tonumber(wp.radius) or nil
    if not r or r ~= r or r <= default then return default end
    return math.min(r, IS.GOTO_RADIUS_MAX)
end
IS.goto_at = { key = nil, t = 0 }
function IS.goto_hand_off(goal, label)
    local now = izi.now()
    if IS.goto_at.key ~= ES.g_key then IS.goto_at.key, IS.goto_at.t = ES.g_key, now end
    if (now - IS.goto_at.t) < IS.GOTO_SETTLE then return false end
    local goals = guide.goals()
    for i = 1, #goals do
        local g = goals[i]
        if g.index ~= goal.index and g.is_complete ~= true and not IS.NOT_WORK_KINDS[guide.classify(g)] then
            trail("quest", "at %s - Polestar has not ticked the goto; moving on to goal %d (%s %s)",
                tostring(label), g.index, tostring(g.action), tostring(g.text or g.quest_id or ""))
            guide.mark_goal_done(guide.step_num(), goal.index)
            return true
        end
    end
    return false
end

--- Drive a ".train" / ".trainer" goal. True while it holds the tick.
local function train_goal(player, goal, wps, label)
    if goal_profession(goal, label) then return false end
    if not is_train_action(goal) then
        if g_train.key then
            g_train.key = nil
            local ok_x, tx = pcall(require, "trainer")
            if ok_x and type(tx) == "table" and type(tx.quest_visit) == "function" then
                tx.quest_visit(false)
            end
        end
        return false
    end
    local ok_tr, tr = pcall(require, "trainer")
    if not ok_tr or type(tr) ~= "table" or type(tr.quest_visit) ~= "function" then
        return false
    end
    if gui.is_on("train") ~= true then
        trail("quest", "trainer goal skipped - Train Spells is off")
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    if g_train.key ~= ES.g_key then
        g_train.key, g_train.at_wp = ES.g_key, 0
        local title = nil
        for i = 1, #wps do
            if type(wps[i].title) == "string" and wps[i].title ~= "" then title = wps[i].title break end
        end
        -- 2.206.0: the guide file's ".trainer <npc>" id, when it names one.
        -- GUIDE: a trainer goal names its NPC (npc_id / npc)
        local tid = goal.npc_id
        if goal.npc and goal.npc ~= "" then title = goal.npc end
        tr.quest_visit(false)
        tr.quest_visit(true, title, tid)
        trail("quest", "trainer step: visiting the class trainer for %s%s%s", tostring(label),
            title and (" (" .. title .. ")") or "", tid and (" npc " .. tostring(tid)) or "")
    end
    if tr.quest_visit_done() then
        trail("quest", "trainer step done - %s", tostring(label))
        tr.quest_visit(false)
        g_train.key = nil
        g_train.done_step, g_train.done_t = guide.step_num(), izi.now()
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    -- 2.292.0: TRAINED ALL WE COULD, GUIDE STILL ON THE STEP. A ".train"
    -- step completes only when the spell is learned; with "1 more need more
    -- gold" (Train [Battle Shout] at Sten Stoutarm, 23:52 session) the bot
    -- re-opened the trainer every 30 s for minutes, the trainer NPC's quests
    -- waiting meanwhile. After the visit hold this goal with the trainer's answer;
    -- the trainer is visited again by
    -- the every-3-levels check once there is gold.
    if g_train.done_step == guide.step_num() and g_train.done_t
        and (izi.now() - g_train.done_t) >= 3 then
        g_train.done_step, g_train.done_t = nil, nil
        local why = (type(tr.last_msg) == "string" and tr.last_msg ~= "") and tr.last_msg or "nothing more to train"
        guide.hold_goal(guide.step_num(), goal.index, "blocked: " .. why)
        return true
    end
    -- trainer.tick runs earlier in the cascade and walks to / talks to a
    -- trainer in sight; while it does, the quest engine waits.
    if (type(tr.busy) == "function" and tr.busy()) or tr.in_sight(player) then
        state.set_note("Quest", "Guide: training - " .. tostring(label))
        return true
    end
    -- No trainer in sight yet: walk the step's waypoints.
    if #wps > 0 then
        if ES.g_move > #wps then ES.g_move = 1 end
        if walk_to(wps[ES.g_move].pos, label, TALK_ARRIVE) then
            g_train.at_wp = 0
            return true
        end
    end
    local now = izi.now()
    if g_train.at_wp == 0 then g_train.at_wp = now end
    if (now - g_train.at_wp) >= TRAIN_WAIT then
        trail("quest", "trainer step: no class trainer found in %ds - next goal", TRAIN_WAIT)
        tr.quest_visit(false)
        g_train.key = nil
        guide.mark_goal_done(guide.step_num(), goal.index)
        return true
    end
    state.set_note("Quest", "Guide: looking for the trainer - " .. tostring(label))
    return true
end

    return {
        STEP_RETRY = STEP_RETRY,
        prof_goal = prof_goal,
        train_goal = train_goal,
    }
end

return P
