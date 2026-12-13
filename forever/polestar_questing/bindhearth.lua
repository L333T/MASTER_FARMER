-- ============================================================================
-- Master Farmer - Polestar Questing
-- bindhearth.lua - learn where the Hearthstone is bound; use it when it is the shortcut
-- ============================================================================
-- Log 2026-11-19: the goal was 1270 yd away (Westfall coast -> AXIOM Hill) and the guide's arrow never
-- carries a hearth leg (always type "way"; fields dist / goal_num / is_manual only).
-- No API reads the bind, but the landing of a hearth shows it. This module:
--   * learns the bind: the position after a jump of 400+ yd while item 6948 is on a fresh cooldown
--     (> 3000 s left), the position at the innkeeper's bind, and - on the first tick after a reload within
--     5 minutes of a hearth - where the player stands; it is saved per character (mfzb/bind_hearth.txt);
--   * M.consider (called by the quest engine before a far walk): hearth when the Hearthstone is ready, the bind
--     is on the goal's continent, the walk is long (>= MIN_WALK) and the bind is at least SAVE yd nearer
--     to the goal than the player. Cast out of combat, standing still; a goal gets 3 tries, then 10 minutes' walk.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

local M = {}

M.HEARTH_ID = 6948
M.MIN_WALK = 900        -- yd: shorter trips are walked
M.SAVE = 700            -- yd the bind must be nearer to the goal than the player
M.JUMP_YD = 400         -- a teleport this long is a candidate landing
M.CD_FRESH = 3000       -- s of cooldown left that only a hearth just used can show
-- 0.1.87 / 0.2.69 (log 2026-12-11 22:05: "learned (landed 2032 yd away, Hearthstone on cooldown) - (-5212, -948)" - the tick had
-- not run for 8 minutes while the party catch-up owned the update; the WALK since the last sample was taken for a landing and the
-- bind was overwritten with a road in Dun Morogh): a jump counts only against a sample at most SAMPLE_MAX s old.
M.SAMPLE_MAX = 30.0        -- a loading screen pauses the tick; a mounted run covers < 400 yd (JUMP_YD) in 30 s
M.GAP = 15              -- s between uses
M.TRIES = 3
M.BLOCK_S = 600
M.FOLDER = require("datafile").FOLDER
M.FILE = M.FOLDER .. "/bind_hearth.txt"

local st = { bind = nil, last = nil, loaded = false, first = true, key = nil, tries = 0,
    used_t = -1e9, block_until = 0 }
M.st = st

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end
local function trail(fmt, ...)
    local ok, log = pcall(require, "errorlog")
    if ok and type(log) == "table" and type(log.trail) == "function" then
        pcall(log.trail, "travel", "bind hearth: " .. fmt, ...)
    end
end
local function flat(a, b)
    local dx, dy = (a.x or 0) - (b.x or 0), (a.y or 0) - (b.y or 0)
    return math.sqrt(dx * dx + dy * dy)
end
local function continent(pos)
    local ok, gv = pcall(require, "gamever")
    if not ok or type(gv) ~= "table" or type(gv.continent_of) ~= "function" then return nil end
    local ok2, c = pcall(gv.continent_of, pos)
    return ok2 and tonumber(c) or nil
end
local function guid_of(player)
    local g = tostring(safe(function() return player:get_guid() end) or "?")
    return (g:gsub("%s", "_"))
end
local function cooldown(player)
    local cd = safe(function() return player:get_item_cooldown(M.HEARTH_ID) end)
    return type(cd) == "number" and cd or 0
end

-- Astral Recall uses the same bind destination as the Hearthstone.
function M.recall_spell(player, item_cooldown)
    if type(item_cooldown) ~= "number" or item_cooldown <= 0 then return nil end
    if safe(function() return player:get_class() end) ~= 7 then return nil end
    local spell = safe(function() return izi.spell(556) end)
    if spell and safe(function() return spell:is_learned() end) == true
        and safe(function() return spell:cooldown_up() end) == true then return spell end
end

function M.cast_recall(player, spell)
    if safe(function() return player:is_in_combat() end) ~= false
        or safe(function() return player:is_moving() end) ~= false then return false end
    -- spellcheck: the product's one cast path (core API, no line-of-sight ray, no izi queue)
    return safe(function() return require("spellcheck").cast_safe(spell, player, "Astral Recall") end) == true
end

local function load_file(player)
    st.loaded = true
    local body = safe(function() return require("datafile").read(M.FILE) end)
    if type(body) ~= "string" or body == "" then return end
    local g = guid_of(player)
    for line in body:gmatch("[^\n]+") do
        local id, x, y, z, c = line:match("^(%S+) (%-?[%d%.]+) (%-?[%d%.]+) (%-?[%d%.]+) (%-?%d+)")
        if id == g and tonumber(x) and tonumber(y) then
            local cn = tonumber(c)
            st.bind = { x = tonumber(x), y = tonumber(y), z = tonumber(z) or 0, cont = (cn and cn >= 0) and cn or nil }
            trail("loaded - bound near (%.0f, %.0f), continent %s", st.bind.x, st.bind.y, tostring(st.bind.cont))
        end
    end
end

local function save_file(player)
    if not st.bind then return end
    -- one line per character; write_data_file APPENDS, so the file is emptied first (deathzones.lua)
    local lines, g = {}, guid_of(player)
    local body = safe(function() return require("datafile").read(M.FILE) end)
    if type(body) == "string" then
        for line in body:gmatch("[^\n]+") do
            if line:match("^(%S+)") ~= g then lines[#lines + 1] = line end
        end
    end
    lines[#lines + 1] = string.format("%s %.1f %.1f %.1f %d", g, st.bind.x, st.bind.y, st.bind.z or 0, st.bind.cont or -1)
    pcall(function() core.create_data_folder(M.FOLDER) end)
    -- 0.1.33 (audit API-02): datafile.replace checks the create, skips the append after a refused create, checks the size
    require("datafile").replace(M.FILE, table.concat(lines, "\n") .. "\n")
end

--- Record the bind at `pos` (why = text for the log).
function M.learn(player, pos, why)
    if type(pos) ~= "table" or type(pos.x) ~= "number" then return end
    if st.bind and flat(st.bind, pos) < 30 then return end
    st.bind = { x = pos.x, y = pos.y, z = pos.z or 0, cont = continent(pos), confirmed = true }   -- 0.1.87: seen this session
    st.hint = nil
    trail("learned (%s) - (%.0f, %.0f), continent %s", tostring(why), pos.x, pos.y, tostring(st.bind.cont))
    save_file(player)
end

--- Every update: load the saved bind, watch for a hearth landing.
function M.tick(player)
    if not st.loaded then load_file(player) end
    local here = safe(function() return player:get_position() end)
    if type(here) ~= "table" or type(here.x) ~= "number" then return end
    if st.first then
        st.first = false
        -- reloaded within 5 minutes of a hearth: the player is still at (or near) the bind
        if cooldown(player) > 3300 and not st.bind then M.learn(player, here, "first tick, hearth cooldown fresh") end
    end
    local last = st.last
    local now = izi.now()
    st.last = { x = here.x, y = here.y, z = here.z, t = now }
    local fresh = last and type(last.t) == "number" and now >= last.t and now - last.t <= M.SAMPLE_MAX
    if fresh and flat(last, here) >= M.JUMP_YD and cooldown(player) > M.CD_FRESH then
        M.learn(player, here, string.format("landed %.0f yd away, Hearthstone on cooldown", flat(last, here)))
    end
end

-- 0.1.44 (user 2026-12-08, finding 6): Polestar's route names where a hearth lands (the last point of its hearth leg,
-- quest/ps_travel.lua). Checked against the bind learned here: more than MISMATCH yd apart is logged once per place (the
-- landing then re-learns the real bind). With no bind learned yet it becomes a HINT for M.consider - never saved (only a
-- landing is), replaced by the first learned bind.
M.MISMATCH = 300
function M.route_land(player, pos, dest)
    if type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.y) ~= "number" then return end
    if not st.loaded and player then load_file(player) end
    if st.bind then
        local d = flat(st.bind, pos)
        local key = string.format("%.0f|%.0f", pos.x, pos.y)
        if d > M.MISMATCH and st.mismatch_said ~= key then
            st.mismatch_said = key
            trail("Polestar's hearth to %s lands at (%.0f, %.0f), %.0f yd from the learned bind (%.0f, %.0f) - the landing decides",
                tostring(dest), pos.x, pos.y, d, st.bind.x, st.bind.y)
        end
        return
    end
    if st.hint and flat(st.hint, pos) < 30 then return end
    st.hint = { x = pos.x, y = pos.y, z = 0, cont = continent(pos), hint = true }
    trail("no bind learned yet - Polestar's hearth to %s lands at (%.0f, %.0f): used as the bind until a landing shows it",
        tostring(dest), pos.x, pos.y)
end

--- 1.2.54: the quest engine asks before a far walk. True while the Hearthstone use owns the tick.
function M.consider(player, goal, kind, wps, label)
    if kind == "hearth" or kind == "fly" or kind == "fpath" or kind == "confirm" then return false end
    local bind = st.bind or st.hint                    -- 0.1.44: Polestar's hearth landing until a landing is learned
    if not bind or type(wps) ~= "table" or not wps[1] or type(wps[1].pos) ~= "table" then return false end
    local here = safe(function() return player:get_position() end)
    if type(here) ~= "table" or type(here.x) ~= "number" then return false end
    local gp = wps[1].pos
    local now = izi.now()
    local key = tostring(label)
    if st.key ~= key then st.key, st.tries = key, 0 end
    if now < st.block_until then return false end
    local casting = safe(function() return player:is_casting_spell() end) == true
    if casting and now - st.used_t < 30 then
        require("state").set_note("Travel", "Casting the Hearthstone (bound near the goal)")
        return true
    end
    local d_here, d_bind = flat(here, gp), flat(bind, gp)
    if d_here < M.MIN_WALK or (d_here - d_bind) < M.SAVE then
        return false
    end
    -- Phase 2 (I20, Polestar Nav/Travel.lua): a trip of at least 180 s that the hearth shortens by at least 120 s
    -- (travelcost.hearth_worth: 7 yd/s, x1.6 mounted, the hearth 15 s) - on top of the yard rules above
    do
        local okc, tc = pcall(require, "travelcost")
        if okc and type(tc) == "table" then
            local worth, why = tc.hearth_worth(d_here, d_bind, player)
            if not worth then
                if st.worth_said ~= key then st.worth_said = key trail("Hearthstone not used for %s: %s", key, tostring(why)) end
                return false
            end
        end
    end
    -- Phase 2 (I10): never while a timed quest runs (quest/timed)
    do
        local okt, tq = pcall(require, "quest/timed")
        local blocked, q = false, nil
        if okt and type(tq) == "table" and type(tq.blocks_travel) == "function" then blocked, q = tq.blocks_travel() end
        if blocked then
            if st.timed_said ~= q then st.timed_said = q trail("Hearthstone not used: timed quest %s runs", tostring(q)) end
            return false
        end
    end
    local cg = continent(gp)
    if cg == nil or bind.cont == nil or cg ~= bind.cont then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end
    do  -- 0.1.89: never while a ship / transport carries the player (quest/ps_travel PT.carried)
        local pt = package.loaded["quest/ps_travel"]
        if type(pt) == "table" and type(pt.carried) == "function" and pt.carried(player) then return false end
    end
    local okb, bags = pcall(require, "bags")
    if not okb or type(bags) ~= "table" or bags.count(M.HEARTH_ID) <= 0 then return false end
    local cd = cooldown(player)
    local recall = M.recall_spell(player, cd)
    if cd > 0 and not recall then return false end
    if st.tries >= M.TRIES then
        st.tries, st.block_until = 0, now + M.BLOCK_S
        trail("the Hearthstone did not take %d times - walking for %d s", M.TRIES, M.BLOCK_S)
        return false
    end
    local mv = require("movement")
    mv.nav_stop()
    if mv.is_moving() then
        require("state").set_note("Travel", "Stopping to use the Hearthstone")
        return true
    end
    do  -- 0.1.87 / 0.2.69: a party leader gathers its party first (travelgate.lua)
        local tg = package.loaded["travelgate"] or select(2, pcall(require, "travelgate"))
        local held = type(tg) == "table" and type(tg.blocked) == "function" and tg.blocked("hearth", "Hearthstone") or nil
        if held then
            require("state").set_note("Travel", "Waiting to use the Hearthstone - " .. held)
            return true
        end
    end
    if now - st.used_t >= M.GAP then
        st.used_t, st.tries = now, st.tries + 1
        local used
        if recall then used = M.cast_recall(player, recall) else used = bags.use_id(M.HEARTH_ID) end
        if used then
            trail("goal %.0f yd away, the bind %.0f yd - Hearthstone used (%s)", d_here, d_bind, tostring(label))
        end
    end
    require("state").set_note("Travel", string.format("%s: goal %.0f yd away, bind %.0f yd", recall and "Astral Recall" or "Hearthstone", d_here, d_bind))
    return true
end

return M
