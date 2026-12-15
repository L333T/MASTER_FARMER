-- ============================================================================
-- Master Farmer - Polestar Party
-- party/useplan: location-aware quest item use (required as "party/useplan")
-- ============================================================================
-- PP 0.2.93 (user 2026-12-15: docs/FOREVER_QUEST_ITEM_USE_CLAUDE_PROMPT.txt). The right bag item on the right open objective,
-- at its real use site or on its real target, and on only when the game counts it.
--
-- EVIDENCE: the installed faction guides (Polestar_Guides_Alliance / _Horde Guides.lua, read once as text through psdata,
-- never run; escaped legs are unescaped first). A use goal { t = "use", quest, oi, item, map, x, y, f } is joined with the
-- goals of ITS OWN STEP that name the same quest AND the same objective index:
--   a kill goal with npc = N and its own action label ("Catch", "Tame", "Cure", "Mark", a spell; M.acts_on)
--                                              -> mode "npc": the item is used on a live unit whose npc id is N (a summon-
--                                                 then-kill goal has no such label and stays a fight)
--   a collect goal with spotsPacked / spots    -> mode "site": the item is used within r yd of one of those spots, and that
--                                                 goal's item (a different one) is the use's RESULT
--   none of these                              -> no plan: the product's own use path (the guide point) is kept
-- Spots are Polestar's pack format 8 ("x,y,z,r,n,alt,lvl" joined by ";", Polestar/Core/Guides.lua), UI-map percent on the
-- goal's map in the goal's frame `f` ("e" = Era, Polestar/Lookup/Guide.lua); a spot is joined only on the use goal's map and
-- frame. The use goal's own point is a SEARCH location: reaching it never fires a site use.
--
--   M.run(c)          from quest/engine_use item_goal (package.loaded, so Polestar Questing never runs it). c = { player,
--                     goal (engine goal), entry, id, label, wps, walk_to, use(entry, unit), cooling(goal, id, label),
--                     prepare(player), in_range(id, unit), note(text), hold(reason) }. Answers nil (no plan: the old path),
--                     true (handled this tick) or false (held: the step's next goal).
--   M.use_goal_for(goals, kill_goal)  the step's use goal of the kill goal's quest and objective when the guide ties that
--                     objective to an item on an npc ("Catch Deeprun Rat" is a flute use, not a kill); nil otherwise.
--   M.plan(q, oi, item) / M.plans(q)   the joined evidence; M.reset() forgets pending work (unload, reload, death).
-- ============================================================================

local M = {}

M.CONFIRM_S = 6          -- s for the objective counter / the result item after a use (longer while a cast runs)
M.CAST_MAX = 15          -- s a running cast may stretch the confirmation
M.RETRY_S = 8            -- s after a refused or uncounted use before a fresh check may use again
M.SAME_UNIT_S = 12       -- s before the same creature is tried again
M.NPC_REACH = 5          -- yd for an item without a range answer
M.SEARCH_NEAR = 40       -- yd from the search area inside which the bot waits for a target instead of walking
M.SITE_MIN_R = 5         -- yd: the smallest site radius
M.FLOOR_DZ = 10          -- yd of height that make another floor when the site has a height
M.GUIDES = { "Polestar_Guides_Alliance/Guides.lua", "Polestar_Guides_Horde/Guides.lua" }

-- ----------------------------------------------------------------------------
-- HOST (replaced by tests)
-- ----------------------------------------------------------------------------
local function pc(fn, ...) local ok, r = pcall(fn, ...) if ok then return r end return nil end
local H = {}
M.host = H
function H.now()
    local ok, izi = pcall(require, "common/izi_sdk")
    return ok and type(izi) == "table" and tonumber(pc(izi.now)) or 0
end
function H.read(rel)
    local ok, ps = pcall(require, "psdata")
    return ok and type(ps) == "table" and type(ps.read) == "function" and pc(ps.read, rel) or nil
end
function H.table_at(text, p)
    local ok, gs = pcall(require, "gearscore")
    return ok and type(gs) == "table" and type(gs.table_at) == "function" and pc(gs.table_at, text, p) or nil
end
--- the quest's objectives { { num_fulfilled, num_required, finished }, ... } (empty when it is not in the log)
function H.objectives(q)
    local g = package.loaded["quest/guide"]
    local list = g and type(g.objectives) == "function" and pc(g.objectives, q) or nil
    return type(list) == "table" and list or {}
end
function H.count(id)
    local ok, bags = pcall(require, "bags")
    if not ok or type(bags) ~= "table" then return 0 end
    if type(bags.invalidate) == "function" then pc(bags.invalidate) end
    return tonumber(pc(bags.count, id)) or 0
end
function H.units()
    local ok, t = pcall(require, "targeting")
    local list = ok and type(t) == "table" and type(t.visible_objects) == "function" and pc(t.visible_objects) or nil
    return type(list) == "table" and list or {}
end
function H.unit(u)        -- { guid, npc, pos, dead, valid } of a game object
    local valid = pc(function() return u:is_valid() and u:is_unit() end) == true
    if not valid then return nil end
    return { guid = pc(function() return u:get_guid() end), npc = tonumber(pc(function() return u:get_npc_id() end)),
        pos = pc(function() return u:get_position() end), dead = pc(function() return u:is_dead_or_ghost() end) == true }
end
--- a guide map point (percent) -> world { x, y, z? } through the product's waypoint converter (nil: another continent / unknown)
function H.to_world(map_id, x, y)
    local g = package.loaded["quest/guide"]
    if not (g and type(g.to_world) == "function") then return nil end
    return pc(g.to_world, { map_id = map_id, x = x / 100, y = y / 100, type = "way", title = "use site" })
end
function H.pos(player) return pc(function() return player:get_position() end) end
function H.casting(player) return pc(function() return player:is_channeling_or_casting() end) == true end
function H.dead(player) return pc(function() return player:is_dead_or_ghost() end) == true end
function H.trail(fmt, ...)
    local args = { ... }
    pc(function() require("errorlog").trail("quest", fmt, unpack(args)) end)
end

local function dist(a, b, flat)
    if not a or not b then return nil end
    local ax, ay, bx, by = tonumber(a.x), tonumber(a.y), tonumber(b.x), tonumber(b.y)
    if not (ax and ay and bx and by) then return nil end
    local dz = (not flat and tonumber(a.z) and tonumber(b.z)) and (a.z - b.z) or 0
    return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + dz ^ 2)
end

-- ----------------------------------------------------------------------------
-- EVIDENCE: the installed guides
-- ----------------------------------------------------------------------------
local S = { index = nil, said = {}, pending = nil, back = {}, used = {} }
M.state = S

local function say_once(key, fmt, ...)
    if S.said[key] then return end
    S.said[key] = true
    H.trail(fmt, ...)
end

--- Polestar pack format 8 spots -> { { x, y, z?, r }, ... }
function M.unpack_spots(packed)
    local out = {}
    if type(packed) ~= "string" then return out end
    for spot in packed:gmatch("[^;]+") do
        local f = {}
        for v in (spot .. ","):gmatch("([^,]*),") do f[#f + 1] = v end
        local x, y = tonumber(f[1]), tonumber(f[2])
        if x and y then out[#out + 1] = { x = x, y = y, z = tonumber(f[3]), r = tonumber(f[4]) or 0 } end
    end
    return out
end

local function spots_of(g)
    if type(g.spotsPacked) == "string" then return M.unpack_spots(g.spotsPacked) end
    local out = {}
    for _, s in ipairs(type(g.spots) == "table" and g.spots or {}) do
        if type(s) == "table" and tonumber(s.x or s[1]) then
            out[#out + 1] = { x = tonumber(s.x or s[1]), y = tonumber(s.y or s[2]), z = tonumber(s.z or s[3]), r = tonumber(s.r) or 0 }
        end
    end
    return out
end

local USE_PAT = { 't = "use", quest = ', 't = \\"use\\", quest = ' }

--- the step block (its goals table) around position p: { goals, note } or nil
local function step_goals(text, p, escaped)
    local lo = math.max(1, p - 20000)
    local win = text:sub(lo, math.min(#text, p + 20000))
    local rel = p - lo + 1
    if escaped then
        -- an escaped leg: undo \" \n \t \\ in the window (positions before p shift by the removed backslashes)
        local before = win:sub(1, rel - 1)
        local unb = before:gsub('\\(["nt\\])', { ['"'] = '"', n = "\n", t = "\t", ["\\"] = "\\" })
        local after = win:sub(rel):gsub('\\(["nt\\])', { ['"'] = '"', n = "\n", t = "\t", ["\\"] = "\\" })
        win, rel = unb .. after, #unb + 1
    end
    local at, from = nil, 1
    while true do
        local a, b = win:find("goals%s*=%s*{", from)
        if not a or a > rel then break end
        at, from = b, b + 1
    end
    if not at then return nil end
    local goals = H.table_at(win, at)
    return type(goals) == "table" and goals or nil
end

--- one pass over the installed guides: quest -> { { use = goal, step = goals }, ... }
local function build_index()
    local idx, files = {}, 0
    for _, rel in ipairs(M.GUIDES) do
        local text = H.read(rel)
        if type(text) == "string" then
            files = files + 1
            for k, pat in ipairs(USE_PAT) do
                local from = 1
                while true do
                    local a, b = text:find(pat, from, true)
                    if not a then break end
                    from = b + 1
                    local goals = step_goals(text, a, k == 2)
                    if goals then
                        local q = tonumber(text:match("^(%d+)", b + 1))
                        for _, g in ipairs(goals) do
                            if type(g) == "table" and g.t == "use" and tonumber(g.quest) == q and tonumber(g.item) then
                                idx[q] = idx[q] or {}
                                local dup = false
                                for _, e in ipairs(idx[q]) do
                                    if e.use.item == g.item and e.use.oi == g.oi and e.use.x == g.x and e.use.y == g.y then dup = true end
                                end
                                if not dup then idx[q][#idx[q] + 1] = { use = g, step = goals } end
                            end
                        end
                    end
                end
            end
        end
    end
    if files == 0 then
        say_once("noguides", "quest item use: the installed Polestar guides could not be read - the product's own use path is kept")
        return nil
    end
    return idx
end

local function index()
    if S.index == nil then S.index = build_index() or false end
    return S.index or nil
end

--- every use instruction of quest q: { { use, step }, ... } (empty when none / no data)
function M.plans(q)
    local idx = index()
    return idx and idx[tonumber(q)] or {}
end

--- A kill goal that is really an item acting on the npc carries its own action label (`text` "Catch {npc:13016}", "Tame ...",
--- "Cure ...", "{spell:19686}"); a summon-then-kill goal (Summoned Incubus, Shy-Rotam) has none, or a plain "Kill" / "Slay"
--- label, and stays a fight.
function M.acts_on(g)
    local t = type(g.text) == "string" and g.text:gsub("^%s+", "") or ""
    if t == "" then return false end
    local w = t:match("^(%a+)")
    return not (w and (w:lower() == "kill" or w:lower() == "slay" or w:lower() == "defeat"))
end

--- the joined plan for quest q, objective oi (0 = unknown) and bag item `item`:
---   plan table, or nil (no explicit instruction: the old path), or false + reason (the item belongs to another objective)
function M.plan(q, oi, item)
    q, oi, item = tonumber(q), tonumber(oi) or 0, tonumber(item)
    local list = M.plans(q)
    if #list == 0 then return nil end
    local mine, other = nil, nil
    for _, e in ipairs(list) do
        local uoi = tonumber(e.use.oi) or 0
        if (oi == 0 or uoi == 0 or uoi == oi) then
            if tonumber(e.use.item) == item then mine = mine or e else other = other or e end
        end
    end
    if not mine then
        if other then return false, string.format("the guide uses item %s for quest %d objective %s", tostring(other.use.item), q, tostring(other.use.oi)) end
        for _, e in ipairs(list) do
            if tonumber(e.use.item) == item then
                return false, string.format("item %d belongs to objective %s of quest %d", item, tostring(e.use.oi), q)
            end
        end
        return nil
    end
    local u = mine.use
    local plan = { quest = q, oi = tonumber(u.oi) or oi, item = item, map = tonumber(u.map), x = tonumber(u.x),
        y = tonumber(u.y), f = u.f, mode = nil, npcs = {}, sites = {}, result = nil, count = nil }
    for _, g in ipairs(mine.step) do
        if type(g) == "table" and g ~= u and tonumber(g.quest) == q and (tonumber(g.oi) or 0) == plan.oi then
            if g.t == "kill" and tonumber(g.npc) and M.acts_on(g) then
                plan.npcs[#plan.npcs + 1] = tonumber(g.npc)
                plan.count = tonumber(g.count) or plan.count
                plan.mode = "npc"
            elseif g.t == "collect" then
                if tonumber(g.item) and tonumber(g.item) ~= item then plan.result, plan.count = tonumber(g.item), tonumber(g.count) or 1 end
                if tonumber(g.map) == plan.map and g.f == u.f then
                    for _, s in ipairs(spots_of(g)) do plan.sites[#plan.sites + 1] = s end
                end
            end
        end
    end
    if plan.mode == nil and #plan.sites > 0 then plan.mode = "site" end
    if plan.mode == nil then return nil end
    return plan
end

--- the use goal the kill goal's objective really is (an item used on that npc), or nil
function M.use_goal_for(goals, kill_goal)
    if type(kill_goal) ~= "table" or type(goals) ~= "table" then return nil end
    local q, oi = tonumber(kill_goal.quest_id), tonumber(kill_goal.objective) or 0
    if not q then return nil end
    for _, g in ipairs(goals) do
        if g ~= kill_goal and (g.action == "use" or g.action == "useany") and tonumber(g.quest_id) == q
            and ((tonumber(g.objective) or 0) == oi or oi == 0) then
            local p = M.plan(q, oi, tonumber(g.target_id or g.item_id))
            if p and p.mode == "npc" then
                local npc = tonumber(kill_goal.target_id or kill_goal.npc_id)
                for _, n in ipairs(p.npcs) do if npc == nil or n == npc then return g, p end end
            end
        end
    end
    return nil
end

function M.reset()
    S.pending, S.back, S.used = nil, {}, {}
end

-- ----------------------------------------------------------------------------
-- RUN
-- ----------------------------------------------------------------------------
local function objective(q, oi)
    local list = H.objectives(q)
    if #list == 0 then return nil end
    return list[oi > 0 and oi or 1]
end

local function credited(p, o)
    if not o then return false end
    if o.finished == true then return true end
    if (tonumber(o.num_fulfilled) or 0) > p.before then return true end
    if p.result and H.count(p.result) > p.result0 then return true end
    return false
end

--- the nearest valid site position, its distance and radius; nil when none can be placed on this map
local function nearest_site(plan, here)
    local best, bd, br
    for _, s in ipairs(plan.sites) do
        local w = H.to_world(plan.map, s.x, s.y)
        if w then
            local d = dist(here, w, true)
            local r = math.max(M.SITE_MIN_R, tonumber(s.r) or 0)
            if d and (not bd or d - r < bd - br) then
                best, bd, br = { x = w.x, y = w.y, z = s.z or w.z }, d, r
            end
        end
    end
    return best, bd, br
end

function M.run(c)
    local player, goal, id = c.player, c.goal, tonumber(c.id)
    if not (player and goal and id) then return nil end
    local q, oi = tonumber(goal.quest_id), tonumber(goal.objective) or 0
    if not q then return nil end
    local plan, why = M.plan(q, oi, id)
    if plan == false then
        say_once("other:" .. q .. ":" .. id, "quest %d: item %d is not used here - %s", q, id, tostring(why))
        c.hold("the item belongs to another objective")
        return false
    end
    if not plan then return nil end
    local key = q .. ":" .. plan.oi .. ":" .. id
    local now = H.now()
    -- pending work of another objective / goal is stale
    if S.pending and S.pending.key ~= key then S.pending = nil end
    if H.dead(player) then S.pending = nil return nil end
    local o = objective(q, plan.oi)
    if not o then
        S.pending = nil
        c.note("quest " .. q .. " is not in the log")
        c.hold("the quest is not in the log")
        return false
    end
    -- confirm a use in flight from the game's own count
    local p = S.pending
    if p then
        if credited(p, o) then
            S.pending = nil
            H.trail("%s: counted (%s %d/%d)", c.label, p.result and "result / objective" or "objective",
                tonumber(o.num_fulfilled) or 0, tonumber(o.num_required) or 0)
        else
            local limit = M.CONFIRM_S + (H.casting(player) and M.CAST_MAX or 0)
            if now - p.t < limit then c.note("waiting for the quest to count " .. c.label) return true end
            S.pending = nil
            S.back[key] = now + M.RETRY_S
            H.trail("%s: use not counted in %.0f s - a fresh check in %d s", c.label, now - p.t, M.RETRY_S)
        end
    end
    if o.finished == true or (plan.result and H.count(plan.result) >= (plan.count or 1)) then
        c.note(c.label .. " - done, waiting for Polestar")
        return true
    end
    if H.count(id) <= 0 then
        c.note(c.label .. " - the item is not in the bags")
        c.hold("the item is not in the bags")
        return false
    end
    if (S.back[key] or 0) > now then c.note("retrying " .. c.label .. " shortly") return true end
    if H.casting(player) then c.note("use " .. c.label) return true end
    local here = H.pos(player)
    if not here then return true end
    local target, site = nil, nil
    if plan.mode == "npc" then
        local want = {}
        for _, n in ipairs(plan.npcs) do want[n] = true end
        local bd
        for _, u in ipairs(H.units()) do
            local r = H.unit(u)
            if r and want[r.npc or 0] and not r.dead and r.guid and (S.used[r.guid] or 0) <= now then
                local d = dist(here, r.pos)
                if d and (not bd or d < bd) then target, bd = { obj = u, guid = r.guid, pos = r.pos }, d end
            end
        end
        if not target then
            -- the recorded search area: the guide's point for this use
            local wp = c.wps and c.wps[1]
            local d = wp and wp.pos and dist(here, wp.pos, true)
            if d and d > M.SEARCH_NEAR then c.walk_to(wp.pos, c.label, 3, true) return true end
            c.note("waiting for a creature to use " .. c.label .. " on")
            return true
        end
        if c.in_range(id, target.obj) ~= true and (bd or 99) > M.NPC_REACH then
            if c.walk_to(target.pos, c.label, 2, true) then return true end
        end
    else
        local at, d, r = nearest_site(plan, here)
        if not at then
            say_once("nosite:" .. key, "%s: the use site (map %s) cannot be placed from here - held", c.label, tostring(plan.map))
            c.hold("the use site cannot be established here")
            return false
        end
        if d > r then c.walk_to(at, c.label, math.min(3, r), true) return true end
        if at.z and tonumber(here.z) and math.abs(here.z - at.z) > M.FLOOR_DZ then
            c.note(c.label .. " - the use site is on another floor")
            c.hold("another floor")
            return false
        end
        site = at
    end
    local cool = c.cooling(goal, id, c.label)
    if cool ~= nil then return cool end
    if not c.prepare(player) then return true end
    -- pending BEFORE dispatch: quest, objective, item, target / site and the counts it must change
    S.pending = { key = key, t = now, before = tonumber(o.num_fulfilled) or 0, result = plan.result,
        result0 = plan.result and H.count(plan.result) or 0, guid = target and target.guid, site = site }
    local sent = c.use(c.entry, target and target.obj or nil)
    if not sent then
        S.pending = nil
        S.back[key] = now + M.RETRY_S
        c.note("could not use " .. c.label)
        return true
    end
    if target then S.used[target.guid] = now + M.SAME_UNIT_S end
    H.trail("use item %d for quest %d objective %d (%s)%s", id, q, plan.oi, plan.mode,
        target and (" on " .. tostring(target.guid)) or "")
    c.note("use " .. c.label)
    return true
end

return M
