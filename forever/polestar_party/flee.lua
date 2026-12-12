-- ============================================================================
-- Master Farmer - Polestar Questing
-- flee.lua - run from a fight the character would lose
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- 1.2.200 (user: "flee when player has too many enemy targets attacking, and the
-- player health wouldnt be able to kill the enemys before death").
--
-- DECIDING. Nothing is guessed from levels. Over the last WINDOW seconds the
-- module measures the health the character lost and the health the attackers
-- lost. From that:
--   kill time   = attackers' remaining health / damage dealt per second
--   damage left = damage taken per second * kill time * (n+1)/(2n)
--                 (the n attackers die one by one, so the incoming damage falls)
-- With at least "minimum attackers" on the player and health at or below
-- START_HP %, it flees when the damage left reaches NEED of the health left and
-- death would come within MAX_TTD s. At EMERGENCY_HP % or less it flees unless
-- the measurement shows the fight is clearly won.
--
-- DIRECTION. 16 headings (35 yd, and 20 yd) are ranked by, in order:
--   1. how many OTHER hostile mobs' aggro circles the run enters,
--   2. how many attackers it passes right by,
--   3. whether it turns back toward the attackers,
--   4. how far from the nearest attacker it ends.
-- AXIOM walks it (movement.flee_walk), with those mobs as avoidance zones; the
-- planned path is checked too, and a better heading replaces a worse one.
--
-- 0.1.16 (user 2026-12-05): the run never heads into another mob's threat range - a patrol counts where it walks to
-- (geometry.future_position, PATROL_S s) as well as where it stands, and the planned AXIOM path is checked over the whole
-- run (RUN_YD + PULL_PAD), with the same padded circle as the headings. While it runs, flee_guard.lua casts the
-- class's defensive spells and, for a Mage, Frost Nova and Blink along the run.
--
-- 0.1.53 (user 2026-12-08: "Change the 'Flee' logic to not use the number of enemies, instead use the players health
-- percentage and incoming damage to intelligently decide if the player should flee or not"). The minimum-attackers
-- slider and the (n+1)/(2n) fall-off are gone; one attacker or ten, the same rules (F.decide):
--   * no damage coming in over MIN_SPAN s: stay;
--   * health <= EMERGENCY_HP %: flee unless the kill comes well before death (ttk <= ttd * WIN_MARGIN);
--   * health <= PANIC_HP % and death within PANIC_TTD s at the incoming damage: flee unless the kill comes first
--     by the same margin;
--   * health <= START_HP %: flee when the damage still to come before the attackers die (incoming dps x kill time)
--     reaches NEED of the health left and death is within MAX_TTD s.
-- Attacked inside an enemy town (0.1.51): flee at once.
-- 0.1.55 (debug log 2026-12-08: Tideress stood at 100% health through 100 s of Frostbolts while the mage went from
-- 100% to dead; 4 deaths to Barrens Guards at Mor'shan Rampart, an outpost the town data does not have):
--   * DEALING NO DAMAGE: every attacker in the fight for NO_DMG_S s without losing health while the character loses
--     health is a fight that cannot be won - flee at STALL_HP % or below instead of waiting for START_HP;
--   * PINNED: a run that has not moved PIN_YD in PIN_S s (blocked, a walk that does not start) drops that heading and
--     takes another at once instead of standing until MAX_S;
--   * attackers are shown to avoidance.note_attacker: a guard far above the character's level marks a guard post,
--     which then counts as an enemy town (flee at once, routes and the revive spot keep out of it).
--
-- 0.1.63 (debug logs 2026-12-09 18:31, Ashenvale / Duskwood mages: "not fighting back after kiting or fleeing"):
--   * DEALING NO DAMAGE is judged over the whole fight: a mob that was hurt and then left the attacker list (an Oracle
--     healing itself drops its target) no longer leaves an unhurt bystander attacker as "every attacker"; the player's
--     own target counts too. The flight at 76-79% health against a mob at 8% is gone.
--   * PINNED twice in a row (PIN_GIVE_UP: rooted, or no walk starts) ends the run: "could not get away - fighting"
--     at once instead of standing 20 s while the attackers hit.
--   * the end of a run restarts the chase clock (movement.combat_chase_reset): the attacker that followed is no longer
--     "no way closer for 21 s - marked unreachable" for the time spent running, and so it is fought.
--
-- Update tick only. While it flees, tick() answers true and the caller does
-- nothing else.
-- ============================================================================

local izi = require("common/izi_sdk")
local state = require("state")

local F = {}

F.WINDOW = 6.0           -- s of health history
F.MIN_SPAN = 3.0         -- s measured before the estimate is used
F.START_HP = 75          -- % : above this no flight starts
F.EMERGENCY_HP = 25      -- %
F.NEED = 0.9             -- damage left / health left that is "would die"
F.MAX_TTD = 25           -- s : a slower death leaves time for heals and potions
F.PANIC_HP = 50          -- % : with death this close ...
F.PANIC_TTD = 6          -- s : ... the player leaves
F.WIN_MARGIN = 0.6       -- the kill must come within this share of the time to death to stay below EMERGENCY / PANIC
F.THREAT_YD = 45
F.RUN_YD, F.SHORT_YD = 35, 20
F.PASS_YD = 5            -- this close to an attacker is running through it
F.PULL_PAD = 3           -- yd added to a mob's aggro circle
F.SAFE_YD = 45           -- nearest attacker this far: away
F.CLEAR_S = 2.0          -- s with no attacker: over
F.MAX_S = 20             -- s : not getting away - fight
F.TOWN_MAX_S = 60        -- s : 0.1.53, while still inside an enemy town the run goes on this long (its guards win)
F.GIVE_UP_COOLDOWN = 20
F.COOLDOWN = 5
F.RECHECK = 1.0
F.PATROL_S = 3.0         -- s a moving bystander is followed ahead
F.NO_DMG_S = 10          -- 0.1.55: s every attacker went unhurt ...
F.STALL_HP = 90          -- ... and health at or below this: flee
F.OUTMATCH = 5           -- 0.1.56: an attacker this many levels above the character: flee at once
F.PIN_YD, F.PIN_S = 3, 4 -- 0.1.55: a run that moved less than PIN_YD in PIN_S s takes another heading
F.PIN_GIVE_UP = 2        -- 0.1.63: this many pins in a row (rooted / no walk starts): stop running and fight
-- 0.1.66 (log 2026-12-09 21:43: 19 new flee walks in 20 s inside a Blackrock camp - "the path led at another mob" / "a better
-- way" every 0.8 s, never more than 20 yd from the attackers, then "could not get away" at 42 % health):
F.REPLAN_GAP = 2.5       -- s: a running heading is swapped for "a better way" / "led at another mob" at most this often
F.REPLAN_GIVE_UP = 5     -- swaps in one run while the nearest attacker stays within BOXED_YD: boxed in - fight
F.BOXED_YD = 15
local HEADINGS = 16

local st = { samples = {}, fleeing = nil, cooldown_until = 0, first = {} }

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local errorlog = safe(function() return require("errorlog") end)
local function trail(fmt, ...)
    if type(errorlog) == "table" and type(errorlog.trail) == "function" then errorlog.trail("move", fmt, ...) end
end

local function dist2d(ax, ay, bx, by)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

local function seg_dist(px, py, ax, ay, bx, by)
    local vx, vy = bx - ax, by - ay
    local len = vx * vx + vy * vy
    local t = 0
    if len > 0 then
        t = ((px - ax) * vx + (py - ay) * vy) / len
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
    end
    return dist2d(px, py, ax + t * vx, ay + t * vy)
end

-- ----------------------------------------------------------------------------
-- THE ESTIMATE (pure)
-- ----------------------------------------------------------------------------
--- `samples`: { { t, hp, foes = { key = hp }, died = { key = true } }, ... } oldest first.
--- Returns span (s), damage taken per s, damage dealt per s.
function F.rates(samples)
    local n = #samples
    if n < 2 then return 0, 0, 0 end
    local span = samples[n].t - samples[1].t
    if span <= 0 then return 0, 0, 0 end
    local taken, healed, dealt = 0, 0, 0
    for i = 2, n do
        local a, b = samples[i - 1], samples[i]
        local d = a.hp - b.hp
        if d > 0 then taken = taken + d else healed = healed - d end
        for key, was in pairs(a.foes) do
            local is = b.foes[key]
            if is then
                if was > is then dealt = dealt + (was - is) end
            elseif b.died and b.died[key] then
                dealt = dealt + was
            end
        end
    end
    -- heals offset damage, but never more than half of it: the next one is not promised
    return span, math.max(taken - healed, taken * 0.5) / span, dealt / span
end

--- Should the character run? `o` = { n, min, hp, hp_pct, foe_hp, span, dps_in, dps_out }.
--- Returns true / false and the reason.
function F.decide(o)
    -- 0.1.51 (log 2026-12-08: a level 35 mage fought Crossroads guards 4 times and died 4 times): attacked inside an
    -- enemy / hostile town, the character leaves at once - its guards keep coming, one attacker is enough
    if o.town and o.n >= 1 then return true, string.format("attacked inside %s %s", o.town.kind or "enemy town", tostring(o.town.label)) end
    if o.n < 1 then return false, "nobody attacking" end
    -- 0.1.56 (log 2026-12-09 03:12, a level 35 mage on a vendor walk into Burning Steppes): level 51-52 Flamekin and
    -- Black Broodlings were fought ("defending") until the mage died. Far above the character a fight is lost
    -- whatever the health: leave as soon as one attacks.
    if (o.top_gap or 0) >= F.OUTMATCH then
        return true, string.format("attacked by a mob %d levels above the character", o.top_gap)
    end
    -- a pet or a shield taking it all: nothing to run from
    if o.span >= F.MIN_SPAN and o.dps_in <= 0 then return false, "not being hurt" end
    -- 0.1.55: an attacker that does not lose health (immune, out of reach, evading) is a fight that cannot be won
    if (o.unhurt_s or 0) >= F.NO_DMG_S and o.dps_in > 0 and o.hp_pct <= F.STALL_HP then
        return true, string.format("%.0f%% health, dealing no damage for %.0f s (%.0f damage/s in)", o.hp_pct,
            o.unhurt_s, o.dps_in)
    end
    local measured = o.span >= F.MIN_SPAN and o.dps_in > 0 and o.foe_hp > 0
    local ttd, need, ttk = math.huge, 0, math.huge
    if measured then
        ttd = o.hp / o.dps_in
        if o.dps_out > 0 then
            ttk = o.foe_hp / o.dps_out
            need = o.dps_in * ttk
        else
            need = math.huge
        end
    end
    local why = measured and string.format("%.0f%% health, %.0f damage/s in, dead in %.0f s, kills need %s", o.hp_pct,
        o.dps_in, ttd, ttk < math.huge and string.format("%.0f s", ttk) or "unknown (no damage dealt)") or
        string.format("%.0f%% health", o.hp_pct)
    local doomed = measured and need >= o.hp * F.NEED
    local clear_win = measured and ttk <= ttd * F.WIN_MARGIN
    if o.hp_pct <= F.EMERGENCY_HP then
        if clear_win then return false, "winning" end
        return true, why
    end
    if measured and o.hp_pct <= F.PANIC_HP and ttd <= F.PANIC_TTD then
        if clear_win then return false, "winning" end
        return true, why
    end
    if o.hp_pct > F.START_HP then return false, "healthy" end
    if not measured then return false, "measuring" end
    if doomed and ttd <= F.MAX_TTD then return true, why end
    return false, "winning"
end

-- ----------------------------------------------------------------------------
-- THE DIRECTION (pure)
-- ----------------------------------------------------------------------------
--- Headings away from `attackers` ({x, y}), best first. `others` = { { x, y, radius } }
--- are hostile mobs not yet in the fight. Each: { x, y, angle, dist, pulls, passes, back, clear }.
function F.headings(origin, attackers, others, town)
    local ax, ay = 0, 0
    for i = 1, #attackers do
        local dx, dy = origin.x - attackers[i].x, origin.y - attackers[i].y
        local d = math.max(1, math.sqrt(dx * dx + dy * dy))
        -- the nearer attacker pushes harder
        ax, ay = ax + dx / (d * d), ay + dy / (d * d)
    end
    local away = (ax == 0 and ay == 0) and 0 or math.atan2(ay, ax)
    local out = {}
    for _, run in ipairs({ F.RUN_YD, F.SHORT_YD }) do
        for k = 0, HEADINGS - 1 do
            local step = math.floor((k + 1) / 2) * ((k % 2 == 1) and 1 or -1)
            local offset = step * (2 * math.pi / HEADINGS)
            local angle = away + offset
            local x, y = origin.x + math.cos(angle) * run, origin.y + math.sin(angle) * run
            local pulls = 0
            for i = 1, #others do
                local m = others[i]
                local reach = (m.radius or 20) + F.PULL_PAD
                local now_d = dist2d(origin.x, origin.y, m.x, m.y)
                if now_d <= reach then
                    -- already inside its circle: only getting closer counts
                    if seg_dist(m.x, m.y, origin.x, origin.y, x, y) < now_d - 1 then pulls = pulls + 1 end
                elseif seg_dist(m.x, m.y, origin.x, origin.y, x, y) <= reach then
                    pulls = pulls + 1
                end
            end
            local passes, clear = 0, math.huge
            for i = 1, #attackers do
                local m = attackers[i]
                local now_d = dist2d(origin.x, origin.y, m.x, m.y)
                local closest = seg_dist(m.x, m.y, origin.x, origin.y, x, y)
                if closest < math.min(F.PASS_YD, now_d - 0.5) then passes = passes + 1 end
                clear = math.min(clear, dist2d(x, y, m.x, m.y))
            end
            -- 0.1.51: fleeing inside an enemy town, a run that ends deeper in it ranks below one that leaves it
            local inward = 0
            if town and dist2d(x, y, town.x, town.y) < dist2d(origin.x, origin.y, town.x, town.y) then inward = 1 end
            out[#out + 1] = { x = x, y = y, angle = angle, dist = run, pulls = pulls, passes = passes,
                back = math.cos(offset) < 0 and 1 or 0, clear = clear, off = math.abs(offset), inward = inward }
        end
    end
    table.sort(out, function(a, b)
        if a.pulls ~= b.pulls then return a.pulls < b.pulls end
        if a.inward ~= b.inward then return a.inward < b.inward end
        if a.passes ~= b.passes then return a.passes < b.passes end
        if a.back ~= b.back then return a.back < b.back end
        if a.dist ~= b.dist then return a.dist > b.dist end
        if math.abs(a.clear - b.clear) > 2 then return a.clear > b.clear end
        return a.off < b.off
    end)
    return out
end

-- ----------------------------------------------------------------------------
-- THE GAME
-- ----------------------------------------------------------------------------
local function pos(u)
    local p = safe(function() return u:get_position() end)
    if p and type(p.x) == "number" then return { x = p.x, y = p.y, z = p.z or 0 } end
    return nil
end

local function key_of(u)
    local g = safe(function() return u:get_guid() end)
    return g ~= nil and tostring(g) or tostring(u)
end

local function attackers_of(player)
    local targeting = require("targeting")
    local list = safe(function() return targeting.threats(player, F.THREAT_YD) end) or {}
    local out = {}
    for i = 1, #list do
        local u = list[i]
        local p = safe(function() return u:is_valid() end) == true and pos(u)
        if p then
            out[#out + 1] = { unit = u, key = key_of(u), x = p.x, y = p.y, z = p.z,
                hp = tonumber(safe(function() return u:get_health() end)) or 0 }
        end
    end
    return out
end

--- Hostile mobs near the player that are not in this fight, with their aggro radius.
local function bystanders(player, here, foes)
    local targeting = require("targeting")
    local busy = {}
    for i = 1, #foes do busy[foes[i].key] = true end
    local level = tonumber(safe(function() return player:get_level() end)) or 1
    local attack, avoid = targeting.scan_enemies(player)
    local out = {}
    for _, list in ipairs({ attack or {}, avoid or {} }) do
        for i = 1, #list do
            local u = list[i]
            if safe(function() return u:is_valid() end) == true
                and safe(function() return u:is_dead_or_ghost() end) ~= true
                and safe(function() return u:is_enemy_with(player) end) == true
                and not busy[key_of(u)] then
                local p = pos(u)
                if p and math.abs(p.z - here.z) <= 10 and dist2d(here.x, here.y, p.x, p.y) <= 80 then
                    local lvl = tonumber(safe(function() return u:get_level() end)) or level
                    local r = targeting.aggro_radius(level, lvl)
                    out[#out + 1] = { x = p.x, y = p.y, z = p.z, radius = r }
                    -- 0.1.16: a patrol is also where it will be (geometry.future_position)
                    if safe(function() return u:is_moving() end) == true then
                        local geo = package.loaded["geometry"]
                        local fp = type(geo) == "table" and type(geo.future_position) == "function"
                            and safe(function() return geo.future_position(u, F.PATROL_S) end) or nil
                        if type(fp) == "table" and type(fp.x) == "number" and (fp.x - p.x) ^ 2 + (fp.y - p.y) ^ 2 > 1 then
                            out[#out + 1] = { x = fp.x, y = fp.y, z = fp.z or p.z, radius = r }
                        end
                    end
                end
            end
        end
    end
    return out
end

--- The nearest 8 bystanders as AXIOM avoid_zones.
local function zones_for(here, others)
    local sorted = {}
    for i = 1, #others do sorted[i] = others[i] end
    table.sort(sorted, function(a, b) return dist2d(here.x, here.y, a.x, a.y) < dist2d(here.x, here.y, b.x, b.y) end)
    local out = {}
    for i = 1, math.min(8, #sorted) do
        local m = sorted[i]
        out[i] = { x = m.x, y = m.y, z = m.z, radius = m.radius, cost = 200 }
    end
    return out
end

local function walk(here, heading, others)
    local movement = require("movement")
    return movement.flee_walk({ x = heading.x, y = heading.y, z = here.z }, zones_for(here, others)) == true
end

--- The planned path enters a bystander's circle it was not already in.
local function path_runs_into(here, others)
    local movement = require("movement")
    -- 0.1.16: the whole run (was 25 yd), the same padded circle the headings use (was the bare radius)
    local path = safe(function() return movement.path_ahead(F.RUN_YD + F.PULL_PAD) end)
    if type(path) ~= "table" or #path < 2 then return false end
    for i = 1, #others do
        local m = others[i]
        local reach = (m.radius or 20) + F.PULL_PAD
        if dist2d(here.x, here.y, m.x, m.y) > reach then
            for k = 2, #path do
                if seg_dist(m.x, m.y, path[k - 1].x, path[k - 1].y, path[k].x, path[k].y) <= reach then return true end
            end
        end
    end
    return false
end

--- A heading AXIOM could not walk, or whose path was bad, is not tried again this run.
local function barred(run, heading)
    for i = 1, #run.bad do
        local d = math.abs((heading.angle - run.bad[i] + math.pi) % (2 * math.pi) - math.pi)
        if d < math.rad(15) then return true end
    end
    return false
end

local function town_at(here)
    local okA, A = pcall(require, "avoidance")
    if not okA or type(A) ~= "table" or type(A.inside_town) ~= "function" then return nil end
    local ok, t = pcall(A.inside_town, here.x, here.y)
    return ok and t or nil
end

local function choose(run, here, foes, others)
    local list = F.headings(here, foes, others, run.town and town_at(here) or nil)
    for i = 1, #list do
        if not barred(run, list[i]) then return list[i] end
    end
    run.bad = {}
    return list[1]
end

local function go(run, here, foes, others, now, why)
    local heading = choose(run, here, foes, others)
    if not heading then return end
    if walk(here, heading, others) then
        run.heading, run.sent = heading, now
        trail("flee: %s - %.0f yd, %d other mob(s) on the way, %d attacker(s) passed", why, heading.dist,
            heading.pulls, heading.passes)
    else
        run.bad[#run.bad + 1] = heading.angle
        run.heading = nil
    end
end

local function centroid(foes)
    local x, y, z = 0, 0, 0
    for i = 1, #foes do x, y, z = x + foes[i].x, y + foes[i].y, z + foes[i].z end
    local n = math.max(1, #foes)
    return { x = x / n, y = y / n, z = z / n }
end

--- 0.1.16: the defensive spells and Blink of the flight (flee_guard.lua); errors are reported, never thrown.
local function guard(player, run, here, foes, others, now)
    -- 0.1.46: the rotation does not tick while fleeing, so the flee keeps escape.lua's ground survey fresh for Blink
    local okE, esc = pcall(require, "escape")
    if okE and type(esc) == "table" and type(esc.survey) == "function" then
        pcall(esc.survey, here, foes or {}, others or {}, now)
    end
    local ok, gd = pcall(require, "flee_guard")
    if not ok or type(gd) ~= "table" or type(gd.tick) ~= "function" then return end
    if type(errorlog) == "table" and type(errorlog.guard) == "function" then
        errorlog.guard("flee_guard", gd.tick, player, run, here, foes or {}, others or {}, now)
    else
        pcall(gd.tick, player, run, here, foes or {}, others or {}, now)
    end
end

local function finish(run, why, cooldown)
    st.fleeing = nil
    st.samples = {}
    st.cooldown_until = izi.now() + cooldown
    local movement = require("movement")
    safe(function() movement.nav_stop() end)
    -- travel afterwards plans around the place the fight was
    if run.spot then safe(function() movement.avoid_area(run.spot, 25, "fled fight") end) end
    safe(function() state.reset_target() end)
    -- 0.1.63: the seconds spent running are not the chase's fault - the attacker that followed is fought, not skipped
    safe(function() movement.combat_chase_reset() end)
    trail("flee: over - %s", why)
end

local function run_tick(player, run, here, now)
    local foes = attackers_of(player)
    if safe(function() return player:is_in_combat() end) ~= true and #foes == 0 then
        finish(run, "out of combat", F.COOLDOWN)
        return false
    end
    local nearest = math.huge
    for i = 1, #foes do nearest = math.min(nearest, dist2d(here.x, here.y, foes[i].x, foes[i].y)) end
    if #foes == 0 then
        run.clear_since = run.clear_since or now
        if now - run.clear_since >= F.CLEAR_S then
            finish(run, "no attacker left", F.COOLDOWN)
            return false
        end
    else
        run.clear_since = nil
        run.last_foes = foes
    end
    if #foes > 0 and nearest >= F.SAFE_YD then
        finish(run, "far enough", F.COOLDOWN)
        return false
    end
    if now - run.t0 >= F.MAX_S then
        -- 0.1.53 (debug log 2026-12-08: gave up at 20 s inside Crossroads and fought its guards): still inside an enemy
        -- town, the run goes on up to TOWN_MAX_S
        local in_town = run.town and now - run.t0 < F.TOWN_MAX_S and town_at(here) ~= nil
        if not in_town then
            finish(run, "could not get away - fighting", F.GIVE_UP_COOLDOWN)
            return false
        end
        if not run.town_said then
            run.town_said = true
            trail("flee: still inside the enemy town after %.0f s - running on", now - run.t0)
        end
    end
    local from = (#foes > 0) and foes or run.last_foes
    local movement = require("movement")
    local walking = safe(function() return movement.nav_active() end) == true
    if from and (not walking or now - run.sent >= F.RECHECK) then
        local others = bystanders(player, here, from)
        run.others = others
        if not walking then
            -- a walk AXIOM ended almost at once could not be done that way
            if run.heading and now - run.sent < 0.8 then run.bad[#run.bad + 1] = run.heading.angle end
            if now - run.sent >= 0.4 then go(run, here, from, others, now, "on") end
        elseif now - (run.replan_t or -1e9) < F.REPLAN_GAP then
            run.sent = now
        else
            run.sent = now
            -- 0.1.66 BOXED IN: every way out leads at another mob and the attackers stay close - running only pulls more
            if (run.replans or 0) >= F.REPLAN_GIVE_UP and nearest < F.BOXED_YD then
                finish(run, string.format("boxed in - %d ways out tried, an attacker still %.0f yd away - fighting",
                    run.replans, nearest), F.GIVE_UP_COOLDOWN)
                return false
            end
            local best = choose(run, here, from, others)
            if path_runs_into(here, others) and run.heading then
                run.replans, run.replan_t = (run.replans or 0) + 1, now
                run.bad[#run.bad + 1] = run.heading.angle
                go(run, here, from, others, now, "the path led at another mob")
            elseif best and run.heading then
                local still = F.headings(here, from, others, run.town and town_at(here) or nil)
                -- how the heading being run looks from here now
                local current
                for i = 1, #still do
                    local d = math.abs((still[i].angle - run.heading.angle + math.pi) % (2 * math.pi) - math.pi)
                    if d < math.rad(15) and (not current or still[i].dist > current.dist) then current = still[i] end
                end
                if not current or best.pulls < current.pulls or best.passes < current.passes then
                    run.replans, run.replan_t = (run.replans or 0) + 1, now
                    go(run, here, from, others, now, "a better way")
                end
            end
        end
    end
    -- 0.1.55 PINNED: not getting anywhere on this heading - another one now
    if not run.pin or dist2d(run.pin.x, run.pin.y, here.x, here.y) > F.PIN_YD then
        run.pin = { x = here.x, y = here.y, t = now }
        run.pins = 0
    elseif from and now - run.pin.t >= F.PIN_S then
        run.pins = (run.pins or 0) + 1
        -- 0.1.63 (log 18:31: 5 pins in 20 s, rooted, 50% -> 19% health, no spell cast): standing still is no flight
        if run.pins >= F.PIN_GIVE_UP then
            finish(run, string.format("not moving for %.0f s (rooted or blocked) - could not get away - fighting",
                now - run.pin.t + F.PIN_S * (run.pins - 1)), F.GIVE_UP_COOLDOWN)
            return false
        end
        if run.heading then run.bad[#run.bad + 1] = run.heading.angle end
        trail("flee: not moving for %.0f s (blocked or the walk does not start) - another way", now - run.pin.t)
        run.pin.t = now
        go(run, here, from, run.others or {}, now, "pinned")
    end
    guard(player, run, here, foes, run.others, now)
    state.set_note("Flee", string.format("Running from %d enemies", #foes))
    return true
end

--- 0.1.55: seconds every attacker has been in the fight without losing health (0 when one was hurt or is new).
--- 0.1.63: 0 once ANY mob of this fight was hurt - also one no longer in `foes` (a healer that dropped its target) -
--- and `also` ({ key, hp } rows: the player's own target) is checked for damage without counting as an attacker.
function F.unhurt_for(foes, now, also)
    local function note(row)
        local f = st.first[row.key]
        if not f then
            f = { t = now, hp = row.hp }
            st.first[row.key] = f
        end
        if row.hp < f.hp then f.hurt = true end
        return f
    end
    for i = 1, #(also or {}) do
        if also[i].key ~= nil and type(also[i].hp) == "number" then note(also[i]) end
    end
    local least = math.huge
    for i = 1, #foes do
        least = math.min(least, now - note(foes[i]).t)
    end
    for _, f in pairs(st.first) do
        if f.hurt then return 0 end
    end
    return least < math.huge and least or 0
end

--- 0.1.63: the player's hostile target as an `also` row for unhurt_for.
local function target_row(player)
    local t = safe(function() return player:get_target() end)
    if not t or safe(function() return t:is_valid() end) ~= true then return {} end
    if safe(function() return t:is_enemy_with(player) end) ~= true then return {} end
    local hp = tonumber(safe(function() return t:get_health() end))
    if not hp then return {} end
    return { { key = key_of(t), hp = hp } }
end

local function sample(foes, hp, now)
    local list = st.samples
    local last = list[#list]
    local s = { t = now, hp = hp, foes = {}, died = {}, units = {} }
    for i = 1, #foes do
        s.foes[foes[i].key] = foes[i].hp
        s.units[foes[i].key] = foes[i].unit
    end
    if last then
        for key, unit in pairs(last.units) do
            if not s.foes[key] and safe(function() return unit:is_valid() end) == true
                and safe(function() return unit:is_dead() or unit:is_dead_or_ghost() end) == true then
                s.died[key] = true
            end
        end
    end
    list[#list + 1] = s
    while #list > 2 and now - list[1].t > F.WINDOW do table.remove(list, 1) end
end

local function enabled(gui)
    return gui.is_on("mfz_flee") == true
end

--- Update tick, while the bot runs. True while the flight owns the tick.
function F.tick(player)
    local gui = require("gui")
    local now = izi.now()
    local run = st.fleeing
    if not player or safe(function() return player:is_dead_or_ghost() end) == true then
        if run then finish(run, "dead", F.COOLDOWN) end
        st.samples, st.first = {}, {}
        return false
    end
    local here = pos(player)
    if not here then return run ~= nil end
    if run then
        if not enabled(gui) then
            finish(run, "turned off", 0)
            return false
        end
        return run_tick(player, run, here, now)
    end
    if not enabled(gui) or safe(function() return player:is_in_combat() end) ~= true then
        st.samples, st.first = {}, {}
        return false
    end
    -- 0.1.77 (plan section 2): no new flee while CONFIRMED rooted / stunned (it could not move); the samples go on
    do
        local ck = package.loaded["combatcheck"]
        if type(ck) == "table" and type(ck.immobilized) == "function" and ck.immobilized(player) == true then return false end
    end
    local foes = attackers_of(player)
    local hp = tonumber(safe(function() return player:get_health() end))
    local max = tonumber(safe(function() return player:get_max_health() end))
    if #foes == 0 or not hp or not max or max <= 0 then
        st.samples, st.first = {}, {}
        return false
    end
    sample(foes, hp, now)
    local unhurt = F.unhurt_for(foes, now, target_row(player))
    -- 0.1.55: a guard far above our level marks a guard post (an enemy town the data does not have)
    local okA, A = pcall(require, "avoidance")
    if okA and type(A) == "table" and type(A.note_attacker) == "function" then
        for i = 1, #foes do pcall(A.note_attacker, foes[i].unit, player) end
    end
    if now < st.cooldown_until then return false end
    local movement = require("movement")
    if (movement.elevator_active and movement.elevator_active())
        or (movement.boat_active and movement.boat_active()) then return false end
    local span, dps_in, dps_out = F.rates(st.samples)
    local foe_hp = 0
    for i = 1, #foes do foe_hp = foe_hp + foes[i].hp end
    local town = town_at(here)
    local my_level = tonumber(safe(function() return player:get_level() end))
    local top_gap = 0
    for i = 1, #foes do
        local lv = tonumber(safe(function() return foes[i].unit:get_level() end))
        if my_level and lv and lv > 0 and lv - my_level > top_gap then top_gap = lv - my_level end
    end
    local yes, why = F.decide({
        town = town, n = #foes, unhurt_s = unhurt, top_gap = top_gap,
        hp = hp, hp_pct = hp / max * 100, foe_hp = foe_hp, span = span, dps_in = dps_in, dps_out = dps_out,
    })
    if not yes then return false end
    run = { t0 = now, sent = -1e9, bad = {}, last_foes = foes, spot = centroid(foes), town = town ~= nil }
    st.fleeing = run
    -- the fight lets go of the character before the run starts
    safe(function() movement.combat_release() end)
    safe(function() movement.nav_stop() end)
    safe(function() core.input.stop_attack() end)
    trail("flee: %s (%.0f%% health)", why, hp / max * 100)
    run.others = bystanders(player, here, foes)
    go(run, here, foes, run.others, now, "start")
    guard(player, run, here, foes, run.others, now)
    state.set_note("Flee", string.format("Running from %d enemies", #foes))
    return true
end

function F.active() return st.fleeing ~= nil end

--- Stop / unload: forget everything.
-- 0.1.46: escape.lua (Frost Nova walk-back, Blink Away) reads the same attacker and bystander lists
F.attackers = attackers_of
F.bystanders = bystanders

function F.reset()
    st.samples, st.fleeing, st.cooldown_until, st.first = {}, nil, 0, {}
    local gd = package.loaded["flee_guard"]
    if type(gd) == "table" and type(gd.reset) == "function" then pcall(gd.reset) end
end

return F
