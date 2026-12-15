-- ============================================================================
-- Auto BG - bmtravel.lua
-- 3.11.0 NAVIGATION TAB (user 2026-12-10: "travel the quickest way possible
-- from the player's current position to one of the battleground NPCs,
-- depending on the player's faction and battleground type").
-- ============================================================================
-- The battlemasters: data/battlemasters.lua (tools/import_battlemasters.py,
-- world positions from LibForeverData) - Stormwind, Ironforge, Darnassus for
-- the Alliance, Orgrimmar, Undercity, Thunder Bluff for the Horde; one per
-- battleground (Warsong Gulch, Arathi Basin, Alterac Valley, Darkspear Islands).
--
-- Choosing the quickest:
--   * the side: the Faction box, or the race (unit:get_race_id) on Auto;
--   * the battleground: the Battleground box, or the queue's battleground;
--   * on this continent (core.get_instance_id, else core.get_map_id) each
--     candidate's walk is measured with AXIOM find_distance (one query each,
--     PROBE_S at most): distance, plus `left` when the walk does not reach it
--     (a lift, a sea or a search cut); a candidate with no answer counts its
--     straight line times UNKNOWN_FACTOR. The shortest estimate wins.
--   * none on this continent: the side's home capital (Stormwind / Orgrimmar).
-- The trip is ONE AXIOM travel_to (1.35+, WoW Forever): it plans by time and
-- takes ships, zeppelins, the Deeprun Tram and the lifts on the way. Without
-- travel_to, a battlemaster on this continent is walked with move_to; another
-- continent is refused with the reason.
-- Ownership (AGENTS.md 5): only while Auto BG is stopped; the trip is recorded
-- before dispatch; Stop / Start / unload end only this trip (S.owns_walk); the
-- answer is read on the next update tick; a trip AXIOM ends without an answer
-- (dropped through a loading screen) is closed after START_GRACE_S idle - at the
-- battlemaster (ARRIVE_YD) it counts as arrived. On arrival the battlemaster is
-- saved as Auto BG's (the "Set as Battlemaster on arrival" box), so Start
-- queues there at once.
-- ============================================================================

local S = require("axiom")
local follow = require("follow")
local ilog = require("ialog")

local M = {}

M.BATTLEGROUNDS = { "Same as queue", "Warsong Gulch", "Arathi Basin", "Alterac Valley", "Darkspear Islands" }
M.BG_KEYS = { false, "wsg", "ab", "av", "di" }
M.FACTIONS = { "Auto (from race)", "Alliance", "Horde" }
-- 3.27.0: the boxes' display keys (locale.lua), same order as BATTLEGROUNDS / FACTIONS
M.BG_LABEL_KEYS = { "bg.same", "bg.wsg", "bg.ab", "bg.av", "bg.di" }
M.FACTION_KEYS = { "faction.auto", "faction.alliance", "faction.horde" }
M.BG_NAMES = { wsg = "Warsong Gulch", ab = "Arathi Basin", av = "Alterac Valley", di = "Darkspear Islands" }
local NAME_KEY = {}
for k, v in pairs(M.BG_NAMES) do NAME_KEY[v] = k end
-- 3.27.0: "Same as queue" by the queue's battleground id (menu.BATTLEGROUND_IDS), not its label -
-- the label is translated. Eye of the Storm (7) has no battlemaster row here: no key.
M.QUEUE_KEY = { [2] = "wsg", [3] = "ab", [1] = "av" }

-- Horde playable race ids (unit:get_race_id); every other race is Alliance.
M.HORDE_RACES = {
    [2] = true, [5] = true, [6] = true, [8] = true, [9] = true, [10] = true,
    [26] = true, [27] = true, [28] = true, [31] = true, [35] = true, [36] = true,
}
M.HOME = { A = "Stormwind", H = "Orgrimmar" }
M.PROBE_S, M.ARRIVE_YD, M.START_GRACE_S, M.UNKNOWN_FACTOR = 10, 8, 5, 1.5

M.status = "Choose a battleground, then press Travel to Battlemaster."
M.target, M.progress = nil, nil

local rows = nil
local trip = nil

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end
local function d2(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) end
local function d3(a, b) return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + ((a.z or 0) - (b.z or 0)) ^ 2) end

function M.rows()
    if rows == nil then
        local ok, data = pcall(require, "data/battlemasters")
        rows = (ok and type(data) == "table") and data or {}
    end
    return rows
end
function M._set_rows(r) rows = r end            -- the tests

--- 3.14.0: the data row of battlemaster npc `id`, or nil.
function M.row_by_npc(id)
    id = tonumber(id)
    for _, r in ipairs(M.rows()) do if r.npc == id then return r end end
    return nil
end

--- 3.14.0: the side's cities, each { city, rows = { wsg, ab, av, di order } } (the Battleground tab).
M.CITY_ORDER = { A = { "Stormwind", "Ironforge", "Darnassus" }, H = { "Orgrimmar", "Undercity", "Thunder Bluff" } }
function M.cities(side)
    local out = {}
    for _, city in ipairs(M.CITY_ORDER[side] or {}) do
        local list = {}
        for _, key in ipairs({ "wsg", "ab", "av", "di" }) do
            for _, r in ipairs(M.rows()) do
                if r.side == side and r.city == city and r.bg == key then list[#list + 1] = r break end
            end
        end
        out[#out + 1] = { city = city, rows = list }
    end
    return out
end

--- "A" / "H" from the Faction box index (1 Auto, 2 Alliance, 3 Horde) and the player.
function M.side(me, choice)
    if choice == 2 then return "A" end
    if choice == 3 then return "H" end
    local race = me and follow.m(me, "get_race_id")
    if type(race) ~= "number" then return nil end
    return M.HORDE_RACES[race] and "H" or "A"
end

--- The battleground key from the Battleground box index, or from the queue's name on "Same as queue".
function M.bg_key(choice, queue_name, queue_id)
    local key = M.BG_KEYS[choice or 1]
    if key then return key end
    if queue_id ~= nil then return M.QUEUE_KEY[tonumber(queue_id)] end
    return NAME_KEY[tostring(queue_name or "")]
end

function M.candidates(side, key)
    local out = {}
    for _, r in ipairs(M.rows()) do
        if r.side == side and r.bg == key then out[#out + 1] = r end
    end
    return out
end

function M.continent()
    local ok, inst = pcall(core.get_instance_id)
    if ok and type(inst) == "number" then return inst end
    local okm, map = pcall(core.get_map_id)
    if okm and type(map) == "number" then return map end
    return nil
end

--- The quickest candidate: the smallest estimate (yards). est[row] from find_distance;
--- a row without one counts its straight line times UNKNOWN_FACTOR. Pure.
function M.pick(cands, origin, est)
    local best, best_v
    for _, r in ipairs(cands) do
        local v = est and est[r]
        if type(v) ~= "number" then v = d3(origin, r) * M.UNKNOWN_FACTOR end
        if not best_v or v < best_v then best, best_v = r, v end
    end
    return best, best_v
end

local function finish(text)
    trip = nil
    M.status = text
    M.progress = nil
    ilog.info("navigation tab: %s", text)
end

function M.active() return trip ~= nil end
function M.stage() return trip and trip.stage or nil end

--- opts: { faction = index, bg = index, queue_name = string, queue_id = number, running = bool }
function M.start(opts)
    opts = opts or {}
    if opts.running then
        M.status = "Stop Auto BG first - while it runs it walks to its battlemaster itself."
        return false
    end
    M.cancel()
    trip = { stage = "plan", started = now(), faction = opts.faction or 1, bg = opts.bg or 1,
        queue_name = opts.queue_name, queue_id = opts.queue_id,
        -- 3.14.0: the Battleground tab's city list - this battlemaster (a data row), set on arrival
        pick = type(opts.row) == "table" and opts.row or nil }
    M.target, M.progress = nil, nil
    M.status = "Planning..."
    return true
end

--- Stop: our trip only (AXIOM stop only while the walk sent last is ours and unfinished).
function M.cancel(why)
    local current = trip
    if not current then return end
    trip = nil
    M.progress = nil
    if current.stage == "travel" then
        local c = S.client()
        if c and S.owns_walk(c) then pcall(S.stop, c) end
    end
    if why then
        M.status = tostring(why)
        ilog.info("navigation tab: %s", M.status)
    end
end

local function depart(current, c, row, continent, t)
    local place = { x = row.x, y = row.y, z = row.z, map_id = row.map }
    current.stage, current.row, current.sent = "travel", row, t
    M.target = string.format("%s - %s (%s)", row.name, M.BG_NAMES[row.bg] or row.bg, row.city)
    M.status = "Traveling to " .. M.target
    local function done(ok, reason)
        if trip ~= current then return end
        current.result = { ok = ok == true, reason = reason }
    end
    local sent
    if S.can_travel(c) then
        sent = S.travel_to(c, place, done, { roads = true, side = current.side == "H" and "horde" or "alliance" })
    elseif row.map == continent then
        sent = S.move_to(c, place, done)
    else
        finish("Travel to another continent needs AXIOM 1.35 or newer (travel_to); installed " .. S.version() .. ".")
        return
    end
    if trip ~= current then return end
    if not sent then finish("AXIOM did not take the trip - try again in a moment.") return end
    ilog.info("navigation tab: %s to %s at %.1f %.1f %.1f map %d", S.can_travel(c) and "travel_to" or "move_to",
        M.target, row.x, row.y, row.z, row.map)
end

local function plan(current, c, me, t)
    if current.pick then
        current.side = current.pick.side
        return depart(current, c, current.pick, M.continent(), t)
    end
    local side = M.side(me, current.faction)
    if not side then finish("Cannot read the character's race - choose the Faction.") return end
    local key = M.bg_key(current.bg, current.queue_name, current.queue_id)
    if not key then
        finish("No battlemaster known for " .. tostring(current.queue_name or "this battleground")
            .. " - choose the Battleground.")
        return
    end
    local cands = M.candidates(side, key)
    if #cands == 0 then finish("No battlemaster data for this side and battleground.") return end
    current.side, current.key = side, key
    local pos = follow.m(me, "get_position")
    if not pos then finish("Cannot read the player's position.") return end
    local continent = M.continent()
    local here = {}
    for _, r in ipairs(cands) do
        if r.map == continent then here[#here + 1] = r end
    end
    if #here == 0 then
        local home
        for _, r in ipairs(cands) do if r.city == M.HOME[side] then home = r end end
        return depart(current, c, home or cands[1], continent, t)
    end
    if #here == 1 then return depart(current, c, here[1], continent, t) end
    current.stage, current.here, current.origin, current.est = "probe", here, pos, {}
    current.pending = #here
    M.status = string.format("Measuring the walk to %d battlemasters...", #here)
    for _, r in ipairs(here) do
        local answered = false
        local function reply(ok, d)
            if trip ~= current or answered then return end
            answered = true
            current.pending = current.pending - 1
            if ok == true and type(d) == "table" and type(d.distance) == "number" then
                local left = (d.reached ~= true and type(d.left) == "number") and d.left or 0
                if d.reached == true or type(d.left) == "number" then current.est[r] = d.distance + left end
            end
        end
        if not S.walk_distance(c, pos, r, reply) then reply(false) end
    end
end

local function arrived(current, ctx)
    local row = current.row
    finish(string.format("Arrived: %s (%s).", row.name, row.city))
    -- 3.14.0: a battlemaster picked from the Battleground tab is always set on arrival
    if ctx and (ctx.set_bm or current.pick) and type(ctx.on_arrive) == "function" then pcall(ctx.on_arrive, row) end
end

local function travel_tick(current, c, me, t, ctx)
    local pos = follow.m(me, "get_position")
    if current.result then
        local r = current.result
        if r.ok then return arrived(current, ctx) end
        if r.reason == "arrived" or (pos and M.continent() == current.row.map and d3(pos, current.row) <= M.ARRIVE_YD) then
            return arrived(current, ctx)
        end
        return finish("Travel failed: " .. tostring(r.reason or "unknown") .. ".")
    end
    local tr = S.travel(c)
    local moving = S.moving(c) or tr ~= nil or S.path_pending(c)
    if moving then
        current.idle_since = nil
    else
        current.idle_since = current.idle_since or t
        if t - current.sent > M.START_GRACE_S and t - current.idle_since > M.START_GRACE_S then
            if pos and M.continent() == current.row.map and d3(pos, current.row) <= M.ARRIVE_YD then
                return arrived(current, ctx)
            end
            return finish("Navigation stopped (AXIOM is idle).")
        end
    end
    local parts = {}
    if tr and tr.phase then
        parts[#parts + 1] = string.format("%s, leg %s/%s", tr.phase, tostring(tr.leg or "?"), tostring(tr.legs or "?"))
        if tr.eta_s then parts[#parts + 1] = string.format("about %d s", math.floor(tr.eta_s + 0.5)) end
    end
    if pos and M.continent() == current.row.map then
        parts[#parts + 1] = string.format("%.0f yd straight", d2(pos, current.row))
    end
    M.progress = #parts > 0 and table.concat(parts, "  |  ") or nil
end

--- Every update (main.lua). ctx: { running, set_bm, on_arrive(row) }. True while a trip of ours runs.
function M.tick(t, ctx)
    local current = trip
    if not current then return false end
    t = t or now()
    if ctx and ctx.running then
        M.cancel("Auto BG started - its own walk takes over.")
        return false
    end
    local me = follow.me()
    if not me or follow.player_dead(me) then
        if current.stage == "travel" then M.cancel("Travel stopped: the character died.")
        else finish("Travel needs a living character.") end
        return false
    end
    local c, why = S.usable()
    if not c then
        if current.stage == "travel" then M.cancel("AXIOM: " .. tostring(why)) else finish("AXIOM: " .. tostring(why)) end
        return false
    end
    if current.stage == "plan" then
        if follow.m(me, "is_in_combat") == true then M.status = "Waiting: in combat." return true end
        if not S.server_up(c) then finish("AXIOM: the navigation server is not answering.") return false end
        plan(current, c, me, t)
    elseif current.stage == "probe" then
        if current.pending <= 0 or t - current.started > M.PROBE_S then
            local best, yd = M.pick(current.here, current.origin, current.est)
            ilog.info("navigation tab: quickest %s (%s), about %.0f yd", best.name, best.city, yd or -1)
            depart(current, c, best, M.continent(), t)
        end
    elseif current.stage == "travel" then
        travel_tick(current, c, me, t, ctx)
    end
    return trip ~= nil
end

function M._reset()
    trip, rows = nil, nil
    M.status, M.target, M.progress = "Choose a battleground, then press Travel to Battlemaster.", nil, nil
end

return M
