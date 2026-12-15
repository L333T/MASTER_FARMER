-- ============================================================================
-- Master Farmer - Polestar Party
-- party/lootshare.lua - which party member loots a corpse
-- ============================================================================
-- 0.2.88 (user 2026-12-14: "Edit the looting logic, the closest party member to the enemy corpse should loot the target while
-- the other party member continues"). loot.lua (shared with Polestar Questing, which never loads this file) asks
-- M.claim(player, entry, corpse) for each queued corpse once, out of combat:
--   nil    -> I loot it (no party, I am the closest, or the corpse has a quest item of mine)
--   name   -> that member is closer: loot.lua drops the corpse from my queue (remembered as done) and I go on with what I do
--   false  -> not decided yet (I am in combat): asked again on a later tick
-- THE RULE, the same on every client so the members agree without a message:
--   * only members that can loot now count: online, alive, out of combat, read from their own object (party.loot_peers src
--     "unit"), within M.MAX_YD of the corpse;
--   * the nearest of them (flat yards to the corpse) loots; two within M.TIE_YD of each other -> the LEADER loots (both clients
--     know the leader; their position reads differ by a yard or two);
--   * QUEST ITEMS: a corpse of an NPC that drops an objective item of a quest in my log that is not complete is always looted
--     by me as well - quest items drop for each member (Polestar_QuestDB through itemsrc: qi[quest] and droppers(item)).
-- No game call here except core.quests (the own quest log) and the corpse's get_position / get_npc_id.
-- ============================================================================
local M = {}

M.TIE_YD = 3
M.MAX_YD = 40
M.QUEST_CACHE_S = 5

local reported = {}
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.error) == "function" then pcall(el.error, "lootshare." .. where, err) end
end

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function flat(ax, ay, bx, by)
    return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2)
end

-- ---- quest items of mine -------------------------------------------------------------------------------------------------
local qcache = { t = -1e9, npcs = nil }

local function clock()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local okn, t = pcall(izi.now)
        if okn and type(t) == "number" then return t end
    end
    return 0
end

--- { [npc id] = true } of the NPCs that drop an objective item of an incomplete quest in my log (cached M.QUEST_CACHE_S s).
function M.quest_droppers(now)
    now = now or clock()
    if qcache.npcs and now - qcache.t < M.QUEST_CACHE_S and now >= qcache.t then return qcache.npcs end
    local out = {}
    local api = type(core) == "table" and type(core.quests) == "table" and core.quests or nil
    local okm, src = pcall(require, "itemsrc")
    if api and type(api.get_quest_log_quest_ids) == "function" and okm and type(src) == "table"
        and type(src.quest_items) == "function" and type(src.droppers) == "function" then
        local ok, ids = pcall(api.get_quest_log_quest_ids)
        if not ok then report("get_quest_log_quest_ids", ids) end
        for _, q in ipairs(ok and type(ids) == "table" and ids or {}) do
            local done = type(api.is_quest_complete) == "function" and safe(function() return api.is_quest_complete(q) end) == true
            if not done then
                local okq, items = pcall(src.quest_items, q)
                for _, item in ipairs(okq and type(items) == "table" and items or {}) do
                    local okd, npcs = pcall(src.droppers, item)
                    for _, n in ipairs(okd and type(npcs) == "table" and npcs or {}) do
                        if type(n) == "number" then out[n] = true end
                    end
                end
            end
        end
    end
    qcache.t, qcache.npcs = now, out
    return out
end

-- ---- the decision --------------------------------------------------------------------------------------------------------
--- Who loots the corpse at (cx, cy)? peers = party.loot_peers(). Pure on its inputs: returns the winning peer (a table) or nil.
function M.winner(peers, cx, cy)
    if type(peers) ~= "table" or type(cx) ~= "number" or type(cy) ~= "number" then return nil end
    local best, best_d
    for _, p in ipairs(peers) do
        if type(p) == "table" and not p.dead and (p.me or (p.src == "unit" and not p.combat))
            and type(p.x) == "number" and type(p.y) == "number" then
            local d = flat(p.x, p.y, cx, cy)
            if p.me or d <= M.MAX_YD then
                if best == nil or d < best_d - M.TIE_YD
                    or (math.abs(d - best_d) <= M.TIE_YD and p.leader and not best.leader) then
                    best, best_d = p, d
                end
            end
        end
    end
    return best, best_d
end

--- loot.lua's question for one queued corpse (see the header). `entry` = { x, y, z, guid }, `corpse` = the object or nil.
function M.claim(player, entry, corpse)
    local party = package.loaded["party"]
    if type(party) ~= "table" or type(party.loot_peers) ~= "function" then return nil end
    local okp, peers = pcall(party.loot_peers)
    if not okp then report("party.loot_peers", peers) return nil end
    if type(peers) ~= "table" or #peers < 2 then return nil end
    if safe(function() return player:is_in_combat() end) == true then return false end
    local cx, cy = type(entry) == "table" and entry.x or nil, type(entry) == "table" and entry.y or nil
    if corpse then
        local p = safe(function() return corpse:get_position() end)
        if p and type(p.x) == "number" then cx, cy = p.x, p.y end
    end
    if type(cx) ~= "number" then return nil end
    local win = M.winner(peers, cx, cy)
    if win == nil or win.me then return nil end
    if corpse then
        local npc = safe(function() return corpse:get_npc_id() end)
        if type(npc) == "number" and M.quest_droppers()[npc] then return nil end
    end
    return tostring(win.name or win.key)
end

function M.reset() qcache.t, qcache.npcs = -1e9, nil end

return M
