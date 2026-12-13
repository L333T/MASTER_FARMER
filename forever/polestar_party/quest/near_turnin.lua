-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- quest/near_turnin.lua - hand in a completed quest whose turn-in is close
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.74 / Party 0.2.53 (user 2026-12-11): "Create logic for when a player is within 100 yards of a completed quest turn-in
-- location, the player should pause following the quest goals, navigate to the completed quest turn-in location and complete
-- the quest. Then resume the Polestar goals."
--
-- WHERE    the Polestar guide's own turn-in goals of the steps AFTER the live one (the live step is the quest engine's):
--          an open "turnin" goal with a quest id, an NPC id and a place (core.addons.polestar get_step).
-- WHEN     its quest is complete (quest/npc is_complete: core.quests.is_quest_complete), its place is within NEAR_YD yd
--          (flat) on this continent, the player is out of combat and alive, and no vendor trip runs.
-- HOW      quest/npc at_npc (walks to the NPC through the movement adapter) and turn_in (the same dialog the guide's
--          turn-ins use, reward choice included). The guide is then read afresh and carries on where it was.
-- ENDS     handed in, refused / not offered / given up, MAX_S s, or combat (comes back after the fight). A quest is tried
--          once per session.
-- tick() returns true while it walks or talks (main.lua ends the update there: the guide's goals wait).
-- ============================================================================

local T = {}

T.NEAR_YD = 100
T.AHEAD = 40                  -- guide steps looked at after the live one
T.SCAN_GAP = 3.0              -- s between two looks at the guide
T.MAX_S = 120                 -- s for one hand-in

local st = { job = nil, scan_t = -1e9, tried = {} }
local SHUT = { done = true, skipped = true, na = true }

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function mod(name)
    local loaded = package.loaded[name]
    if loaded ~= nil then return loaded end
    local ok, m = pcall(require, name)
    if ok then return m end
    return nil
end

local function trail(fmt, ...)
    local el = mod("errorlog")
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "quest", fmt, ...) end
end

local function note(text)
    local s = mod("state")
    if type(s) == "table" and type(s.set_note) == "function" then pcall(s.set_note, "Quest", text) end
end

local function now()
    local izi = mod("common/izi_sdk")
    if type(izi) == "table" and type(izi.now) == "function" then
        local v = safe(izi.now)
        if type(v) == "number" then return v end
    end
    return 0
end

local function xyz(p)
    if p == nil then return nil end
    local x, y, z = safe(function() return p.x end), safe(function() return p.y end), safe(function() return p.z end)
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    return { x = x, y = y, z = tonumber(z) or 0 }
end

--- The default world (the real game); tests replace it.
T.deps = {
    ns = function()
        local ps = mod("quest/polestar")
        local ns = ps and type(ps.api) == "function" and ps.api() or nil
        if ns and type(ns.get_step) == "function" and safe(ns.is_loaded) == true then return ns end
        return nil
    end,
    complete = function(qid, name)
        local npc = mod("quest/npc")
        return npc and type(npc.is_complete) == "function" and npc.is_complete(qid, name) == true
    end,
    continent = function(p)
        local gv = mod("gamever")
        if type(gv) == "table" and type(gv.continent_of) == "function" then
            local c, raw = gv.continent_of(p)
            if c ~= nil then return c end
            return raw
        end
        return nil
    end,
    busy = function()
        local v = mod("vendor")
        return type(v) == "table" and type(v.is_busy) == "function" and v.is_busy() == true
    end,
    at_npc = function(player, npc_id, dest, name)
        local npc = mod("quest/npc")
        return npc ~= nil and npc.at_npc(player, npc_id, dest, name) == true
    end,
    turn_in = function(player, qid, name, npc_id, reward)
        local npc = mod("quest/npc")
        return npc and npc.turn_in(player, qid, name, npc_id, nil, reward) or "gave_up"
    end,
    close = function(landed)
        local npc = mod("quest/npc")
        if npc then
            if landed then pcall(npc.close_frames) else pcall(npc.close) end
        end
        local g = mod("quest/guide")
        if type(g) == "table" and type(g.invalidate) == "function" then pcall(g.invalidate) end
    end,
    -- 0.1.79 / Party 0.2.59: the quest's title from LibForeverData (lfd.quest) - quest database is gone
    quest_name = function(qid)
        local db = mod("lfd")
        local q = type(db) == "table" and type(db.quest) == "function" and safe(db.quest, qid) or nil
        return type(q) == "table" and q.name or nil
    end,
}

--- The nearest completed turn-in of a later guide step within NEAR_YD: { qid, npc_id, name, npc, pos, step, d } or nil.
function T.find(player, me)
    local ns = T.deps.ns()
    if not ns then return nil end
    local g = safe(ns.get_guide)
    local live = type(g) == "table" and tonumber(g.live_step) or 0
    local count = type(g) == "table" and tonumber(g.step_count) or 0
    if live < 1 or count < 1 then return nil end
    local cont = T.deps.continent(me)
    local best = nil
    for i = live + 1, math.min(count, live + T.AHEAD) do
        local s = safe(ns.get_step, i)
        if type(s) == "table" and not SHUT[s.status or ""] and type(s.goals) == "table" then
            for j = 1, #s.goals do
                local goal = s.goals[j]
                local verb = type(goal) == "table" and type(goal.type) == "string" and goal.type:lower() or ""
                local qid, npc_id = type(goal) == "table" and tonumber(goal.quest_id), type(goal) == "table" and tonumber(goal.npc_id)
                if verb == "turnin" and qid and npc_id and not st.tried[qid] and goal.is_complete ~= true
                    and not SHUT[goal.status or ""] and goal.has_position == true then
                    local p = xyz(goal.position)
                    local same = cont == nil or goal.continent_id == nil or goal.continent_id == cont
                    if p and same then
                        local dx, dy = p.x - me.x, p.y - me.y
                        local d = math.sqrt(dx * dx + dy * dy)
                        if d <= T.NEAR_YD and (best == nil or d < best.d) then
                            local name = T.deps.quest_name(qid)
                            if T.deps.complete(qid, name) then
                                best = { qid = qid, npc_id = npc_id, name = name or tostring(qid),
                                    npc = type(goal.npc_name) == "string" and goal.npc_name or nil,
                                    reward = tonumber(goal.reward), pos = p, step = tonumber(s.num) or i, d = d }
                            end
                        end
                    end
                end
            end
        end
    end
    return best
end

local function finish(why, landed)
    local j = st.job
    if j then
        st.tried[j.qid] = true
        trail("near turn-in: %s (quest %d) - %s; back to the guide", tostring(j.name), j.qid, why)
        T.deps.close(landed)
    end
    st.job = nil
end

--- One update. True while it walks to the turn-in NPC or talks to it.
function T.tick(player)
    if not player then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end
    if safe(function() return player:is_in_combat() end) == true then
        if st.job then
            trail("near turn-in: %s - a fight first, back to it after", tostring(st.job.name))
            st.job = nil
        end
        return false
    end
    local t = now()
    local me = xyz(safe(function() return player:get_position() end))
    if not me then return false end
    if st.job == nil then
        if t - st.scan_t < T.SCAN_GAP or T.deps.busy() then return false end
        st.scan_t = t
        local hit = T.find(player, me)
        if not hit then return false end
        hit.t0 = t
        st.job = hit
        trail("near turn-in: quest %d %s is complete and its turn-in (%s, guide step %d) is %.0f yd away - handing it in now",
            hit.qid, tostring(hit.name), tostring(hit.npc or hit.npc_id), hit.step, hit.d)
    end
    local j = st.job
    if t - j.t0 > T.MAX_S then
        finish(string.format("not handed in within %d s", T.MAX_S), false)
        return false
    end
    if not T.deps.at_npc(player, j.npc_id, j.pos, j.npc) then
        note(string.format("Quest: turning in %s nearby (%s)", tostring(j.name), tostring(j.npc or j.npc_id)))
        return true
    end
    local result = T.deps.turn_in(player, j.qid, j.name, j.npc_id, j.reward)
    if result == nil then
        note("Quest: turning in " .. tostring(j.name))
        return true
    end
    finish("result " .. tostring(result), result == "done" or result == "skipped")
    return result == "done" or result == "skipped"
end

function T.active() return st.job ~= nil end

function T.reset()
    st.job, st.scan_t, st.tried = nil, -1e9, {}
end

T._st = st
return T
