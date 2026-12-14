-- ============================================================================
-- Auto Dungeon - aoe_dispatch.lua: tries the player's saved Multi-Target list
-- (one geometry-verified area spell: ground circle or player-centered circle)
-- before main.lua falls through to its ordinary single-target cast. Gated by
-- the tank-attacker count (engagement.lua), never by the broader pack /
-- party-fighting state the rest of combat already uses - see AGENTS.md:
-- "Strict new engagement facts... distinct from the existing broader
-- encounter.tank_engaged." DPS rotation prompt, 2026-12-01.
--
-- Spell prediction proposes candidate centers. The product checks fixed-center
-- hits and a separate hostile snapshot before casting or requesting a walk.
-- Ground spells hand off our existing walk only when the cast is ready.
-- Player-centered spells can request a short AXIOM reposition with three attackers.
local engagement = require("engagement")
local casting = require("spell_cast")
local vec3 = require("common/geometry/vector_3")
local catalog = require("spell_catalog")
local spell_prediction = require("common/modules/spell_prediction")
local M = {}
-- spell_helper (live stub, colon calls): line of sight to the ground point and its own castable
-- check for a position; absent in a mock host, then only izi's checks run.
local okh, spell_helper = pcall(require, "common/utility/spell_helper")
if not okh or type(spell_helper) ~= "table" then spell_helper = nil end

-- Generous scan bounds for spell_prediction's own search - not a range
-- authority. spell:is_castable_to_position / is_castable_to_unit are the
-- real, final gate before any cast is sent.
local MAX_RANGE = 40
-- 0.86.0 (user 2026-12-14: "follow a casting DPS ... With intelligent combat movement logic to get within frost nova,
-- arcane explosion and other spells"): 30 yd (was 15). A caster following a ranged DPS stands at casting range from
-- the pack; a self-centred area spell (Arcane Explosion, Consecration, Thunder Clap ...) now walks in from there. The
-- walk still needs 2+ enemies on the tank and a spot that hits the spell's minimum (coverage), as before.
local REPOSITION_RANGE = 30
-- 0.54.0 (user: "Change Blizzard logic to be castable from the spells max range instead of the previous 20
-- yard setting"): 0.49.0's 20 yd Blizzard cap is gone; every ground spell uses spell.maximum_range.

-- The spell's own cast time in seconds (izi_spell:cast_time_ms, live stub; spell_prediction's
-- cast_time is in seconds - the official Blizzard example passes 0.2), so MOST_HITS and the
-- fixed-center list judge where moving hostiles will stand when the cast lands. Capped: a
-- prediction further out than this is a guess. Remembered per spell id for hit_count.
local MAX_PREDICT = 3
local cast_secs = {}
local function remember_cast_time(spell, id)
    local ms = spell and type(spell.cast_time_ms) == "function" and select(2, pcall(spell.cast_time_ms, spell)) or nil
    local s = type(ms) == "number" and ms == ms and ms > 0 and ms / 1000 or 0
    cast_secs[id] = math.min(s, MAX_PREDICT)
    return cast_secs[id]
end
M.remember_cast_time = remember_cast_time

local function point_ok(point)
    if type(point) ~= "table" and type(point) ~= "userdata" then return false end
    for _, value in ipairs({ "x", "y", "z" }) do
        local coord = point[value]
        if type(coord) ~= "number" or coord ~= coord or math.abs(coord) == math.huge then return false end
    end
    return true
end

local function native_point(p)
    return type(p.is_zero) == "function" and p or vec3.new(p.x, p.y, p.z)
end

local function eligible(ctx, enemy)
    return not ctx.controlled(enemy)
        and (engagement.tank_attacking(ctx.tank, enemy) or engagement.party_engaged(enemy, ctx.member_ids or {}))
end

-- Threat gate (audit 2026-12-05, item 1): the saved Multi-Target list follows the Mage engine's
-- rule (mage_threat.lua): no area spell in the first AOE_DELAY s of a pull (ctx.pull_since), and
-- none onto an enemy on which our own threat (me:get_threat_situation(enemy), game_object.lua)
-- is status 1+ or AOE_PCT % or more - it would come off the tank. An enemy already on us has
-- nothing left to lose; an unreadable threat table is no opinion.
M.AOE_DELAY, M.AOE_PCT = 1.0, 80
local function threat_high(ctx, enemy)
    local mine = ctx.unit(ctx.me, "get_guid")
    local victim = ctx.unit(ctx.unit(enemy, "get_target"), "get_guid")
    if mine and victim == mine then return false end
    local t = ctx.unit(ctx.me, "get_threat_situation", enemy)
    if type(t) ~= "table" then return false end
    -- 0.48.0: the Casting tab's (learned) limit, ctx.aoe_threat_pct; the default without it
    return (tonumber(t.status) or 0) ~= 0 or (tonumber(t.threat_percent) or 0) >= (tonumber(ctx.aoe_threat_pct) or M.AOE_PCT)
end
function M.pull_settled(ctx)
    return type(ctx.pull_since) ~= "number" or type(ctx.now) ~= "number"
        or ctx.now - ctx.pull_since >= (tonumber(ctx.aoe_delay) or M.AOE_DELAY)
end
M.threat_high = threat_high

-- 0.67.0 (audit T4): mana and value gates. Under AOE_MANA_PCT mana an area spell needs AOE_LOW_MANA_HITS
-- enemies; a pack whose every enemy is under AOE_FINISH_HP of its health is finished one at a time.
M.AOE_MANA_PCT, M.AOE_LOW_MANA_HITS, M.AOE_FINISH_HP = 35, 4, 0.15
-- an unreadable value is no opinion (nil), never an error that stops the area spells
local function read(ctx, u, method, ...)
    if ctx.safe then return ctx.safe(ctx.unit, u, method, ...) end
    return ctx.unit(u, method, ...)
end
function M.low_mana(ctx)
    local maximum, current = read(ctx, ctx.me, "get_max_power", 0), read(ctx, ctx.me, "get_power", 0)
    if type(maximum) ~= "number" or maximum <= 0 or type(current) ~= "number" then return false end
    return current * 100 < M.AOE_MANA_PCT * maximum
end
function M.pack_spent(ctx)
    local seen = false
    for _, enemy in ipairs(ctx.pack or {}) do
        local maximum, health = read(ctx, enemy, "get_max_health"), read(ctx, enemy, "get_health")
        if type(maximum) == "number" and maximum > 0 and type(health) == "number" and health > 0 then
            seen = true
            if health > M.AOE_FINISH_HP * maximum then return false end
        end
    end
    return seen
end
--- 0.67.0 (audit S1): may the shared engine cast its own area spells this tick? The pull has settled, no pack
--- enemy has our threat high (it would come off the tank), the pack is worth it, and low mana needs a big pack.
--- ctx: unit, me, pack, now, pull_since, aoe_delay, aoe_threat_pct.
function M.engine_aoe_ok(ctx)
    if not M.pull_settled(ctx) or M.pack_spent(ctx) then return false end
    if M.low_mana(ctx) and #(ctx.pack or {}) < M.AOE_LOW_MANA_HITS then return false end
    for _, enemy in ipairs(ctx.pack or {}) do
        if threat_high(ctx, enemy) then return false end
    end
    return true
end

--- The number of distinct eligible hostiles a circle at `center` would hit, by the live
--- spell_prediction's own fixed-center list; nil when the circle is vetoed (an unengaged,
--- controlled or unreadable hostile inside it).
local function hit_count(ctx, center, id, radius)
    if not point_ok(center) then return nil end
    center = native_point(center)
    local margin = radius + 1
    for _, enemy in ipairs(ctx.hostiles or {}) do
        if ctx.alive(enemy) and not eligible(ctx, enemy) then
            local p = ctx.unit(enemy, "get_position")
            if not point_ok(p) then return nil end
            if math.abs(p.z - center.z) <= margin and (p.x - center.x)^2 + (p.y - center.y)^2 <= margin^2 then
                return nil
            end
        end
    end
    local data = spell_prediction:new_spell_data(id, radius, radius, cast_secs[id] or 0, 0,
        spell_prediction.prediction_type.MOST_HITS, spell_prediction.geometry_type.CIRCLE, center)
    local hits = spell_prediction:get_circle_list(center, data, false)
    local count, seen = 0, {}
    for _, hit in ipairs(hits or {}) do
        if not eligible(ctx, hit.obj) or threat_high(ctx, hit.obj) then return nil end
        local guid = ctx.unit(hit.obj, "get_guid")
        if guid and not seen[guid] then
            seen[guid], count = true, count + 1
        end
    end
    return count
end

local function coverage(ctx, center, id, radius, minimum)
    local count = hit_count(ctx, center, id, radius)
    return count ~= nil and count >= minimum
end

-- Blizzard-style ground circles (2026-12-02, user: "the cast x, y, z that will get the most
-- hits"): spell_prediction's suggestion is only ONE candidate. Every eligible hostile's own
-- position and the midpoints of the first few pairs are scored too, each by the same
-- fixed-center get_circle_list, and the highest distinct-hit count wins. Ties keep the
-- earlier candidate (the prediction's), so prediction-only situations behave as before.
local MAX_CANDIDATES, PAIR_SOURCES = 12, 6
local function candidate_centers(ctx, suggested, id)
    local list, seen = {}, {}
    local function add(p)
        if #list >= MAX_CANDIDATES or not point_ok(p) then return end
        local k = string.format("%d,%d,%d", math.floor(p.x * 2), math.floor(p.y * 2), math.floor(p.z))
        if not seen[k] then seen[k] = true list[#list + 1] = p end
    end
    add(suggested)
    local spots = {}
    for _, enemy in ipairs(ctx.hostiles or ctx.pack or {}) do
        if ctx.alive(enemy) and eligible(ctx, enemy) then
            local p = ctx.unit(enemy, "get_position")
            if point_ok(p) then spots[#spots + 1] = p add(p) end
            -- a spell with a cast time lands where a walking enemy WILL be: game_object:predict_position
            -- (izi_sdk live stub, seconds) adds that spot as one more candidate; the fixed-center
            -- verification still decides.
            local ahead = cast_secs[id] or 0
            if ahead > 0 and type(enemy.predict_position) == "function" then
                add(ctx.safe(enemy.predict_position, enemy, ahead))
            end
        end
    end
    for i = 1, math.min(#spots, PAIR_SOURCES) do
        for j = i + 1, math.min(#spots, PAIR_SOURCES) do
            add(vec3.new((spots[i].x + spots[j].x) / 2, (spots[i].y + spots[j].y) / 2, (spots[i].z + spots[j].z) / 2))
        end
    end
    return list
end

-- The eligible hostiles a circle at `center` covers (own 2D check on their positions) and how far the
-- farthest one stands from the center; Blizzard's channel lasts seconds, so the click that keeps
-- every covered enemy furthest from the circle's edge is the one that keeps hitting them.
local function covered(ctx, center, radius)
    local list, far = {}, 0
    for _, enemy in ipairs(ctx.hostiles or ctx.pack or {}) do
        if ctx.alive(enemy) and eligible(ctx, enemy) then
            local p = ctx.unit(enemy, "get_position")
            if point_ok(p) and math.abs(p.z - center.z) <= radius + 1 then
                local d2 = (p.x - center.x)^2 + (p.y - center.y)^2
                if d2 <= radius ^ 2 then
                    list[#list + 1] = p
                    if d2 > far then far = d2 end
                end
            end
        end
    end
    return list, math.sqrt(far)
end

-- Highest distinct-hit count first; among equals the click with the largest margin to the circle's
-- edge (a centroid of the covered enemies is tried for each candidate and kept only when the
-- same enemies are still hit with a clearly bigger margin: > 0.5 yd).
local function best_center(ctx, suggested, id, radius)
    local best, best_n, best_slack
    local function consider(center, n)
        local list, far = covered(ctx, center, radius)
        local slack = radius - far
        if #list == 0 then slack = 0 end
        if not best_n or n > best_n or (n == best_n and slack > (best_slack or 0) + 0.5) then
            best, best_n, best_slack = center, n, slack
        end
        return list, slack
    end
    for _, center in ipairs(candidate_centers(ctx, suggested, id)) do
        local n = hit_count(ctx, center, id, radius)
        if n then
            local list, slack = consider(center, n)
            if #list >= 2 then
                local sx, sy, sz = 0, 0, 0
                for _, p in ipairs(list) do sx, sy, sz = sx + p.x, sy + p.y, sz + p.z end
                local mid = vec3.new(sx / #list, sy / #list, sz / #list)
                local m = hit_count(ctx, mid, id, radius)
                if m and m >= n then consider(mid, m) end
            end
        end
    end
    return best and { center = best, hits = best_n } or nil
end

-- AXIOM ends a walk within 5 yd of its goal: stand ARRIVE_YD + 1 inside the spell's range,
-- and never inside the area itself (radius + 3), on the side we already are.
local ARRIVE_YD = 5
--- 0.71.0: `reach` given = a step OUT of the circle to that distance from its centre (the Mage stood in it)
local function stand_point(ctx, center, radius, range, reach)
    local o = ctx.origin
    local d2 = (o.x - center.x)^2 + (o.y - center.y)^2
    if not reach and d2 <= (range - 2)^2 then return nil end    -- already in range: not a distance problem
    reach = reach or math.max(radius + 3, range - ARRIVE_YD - 1)
    local heading = math.atan2(o.y - center.y, o.x - center.x)
    local best, best_d
    for i = 0, 7 do
        local angle = heading + i * math.pi / 4
        local p = { x = center.x + math.cos(angle) * reach, y = center.y + math.sin(angle) * reach, z = center.z }
        local travel = (p.x - o.x)^2 + (p.y - o.y)^2
        if ctx.safe_point(p.x, p.y, p.z) and (not ctx.destination_allowed or ctx.destination_allowed(p))
            and (not best_d or travel < best_d) then best, best_d = p, travel end
    end
    return best
end

local function ground_valid(ctx, id, center, radius, minimum)
    return function()
        if not ctx.alive(ctx.me) or not ctx.unit(ctx.tank, "get_guid") then return false end
        if ctx.izi.enemies then
            local current = ctx.safe(ctx.izi.enemies, 60)
            if type(current) ~= "table" then return false end
            ctx.hostiles = current
        end
        local mode = engagement.mode(engagement.tank_attacker_count(ctx.tank, ctx.hostiles or ctx.pack))
        return mode ~= "none" and mode ~= "single" and (not ctx.allow or ctx.allow(id))
            and ctx.safe(coverage, ctx, center, id, radius, minimum) == true
    end
end

local function cast_at(ctx, spell, center, opts, id, label)
    local result = ctx.safe(function()
        local sent, meta = casting.position(spell, id, center, opts, label, ctx.target)
        if sent == true then return { meta = meta } end
    end)
    if not result then return false end
    local q = type(result.meta) == "table" and result.meta.cast_position
    if ctx.report_drift and point_ok(q)
        and (q.x - center.x)^2 + (q.y - center.y)^2 + (q.z - center.z)^2 > 1 then
        ctx.report_drift(center, q)
    end
    return true
end

-- 0.71.0: a structured session-log event (ctx.log(event, fields)); absent in a mock host
local function log(ctx, event, fields)
    if ctx.log then ctx.safe(ctx.log, event, fields) end
end
M.log = log

M.STEP_OUT_YD = 4      -- 0.71.0: a Mage in its Blizzard circle steps this far past the edge (mage_aoe.CLEAR_YD is 3)
local function ground_cast(ctx, spell, center, radius, minimum, id, hits)
    local opts = { use_prediction = false, aoe_radius = radius, min_hits = minimum }
    local safe, nav = ctx.safe, ctx.nav
    local stationary = safe(spell.is_usable_while_moving, spell) == false
    if spell_helper and id then
        if safe(spell_helper.is_spell_in_line_of_sight_position, spell_helper, id, ctx.me, center) == false then
            local range = tonumber(spell.maximum_range)
            if nav and nav.sight and range and range > 0 and ctx.safe_point then
                local valid = ground_valid(ctx, id, center, radius, minimum)
                local function allowed(x, y, z)
                    return ctx.safe_point(x, y, z) and (not ctx.destination_allowed or ctx.destination_allowed(vec3.new(x, y, z)))
                end
                if nav.sight(ctx.origin, center, "ground:" .. id, ctx.now, ctx.world_key, allowed, ctx.clock, ctx.world_fn,
                    function() if valid() then return center end end, function() return ctx.unit(ctx.me, "get_position") end,
                    range, math.max(0, tonumber(spell.minimum_range) or 0)) then return true, "moving" end
            end
            return
        end
        if safe(spell_helper.is_spell_castable_position, spell_helper, id, ctx.me, ctx.target, center, true, false) == false then return end
    end
    -- 0.71.0 (user: "DO NOT waste mana by casting a partial blizzard"): a channel starts only when it can run to the
    -- end (mage_aoe.blizzard_gate, main.lua's ground_gate); a Mage inside the circle steps out of it first
    if ctx.ground_gate then
        local ok, why = ctx.ground_gate(id, center, radius, minimum)
        if not ok then
            log(ctx, "aoe.wait", { spell = id, reason = why, hits = hits })
            if why == "inside_circle" and nav and ctx.safe_point then
                -- a short exact step (AXIOM move_direct, nav.direct: only on a line it says is clear) to STEP_OUT_YD
                -- past the edge; a routed walk ends up to ARRIVE_YD short of its goal, so it aims ARRIVE_YD further
                local range = tonumber(spell.maximum_range) or MAX_RANGE
                local near = safe(stand_point, ctx, center, radius, range, radius + M.STEP_OUT_YD)
                if near and nav.direct then
                    local stepped, step_why = nav.direct(native_point(near))
                    if stepped or step_why == "pending" then
                        log(ctx, "aoe.step_out", { spell = id, to = near, how = "direct" })
                        return true, "moving"
                    end
                end
                local out = safe(stand_point, ctx, center, radius, range, radius + M.STEP_OUT_YD + ARRIVE_YD)
                if out and nav.move(ctx.origin, out, ctx.safe_point, ctx.now, ctx.world_key, ctx.clock, ctx.world_fn,
                    nil, nil, ground_valid(ctx, id, center, radius, minimum)) then
                    log(ctx, "aoe.step_out", { spell = id, to = out, how = "walk" })
                    return true, "moving"
                end
            end
            return
        end
    end
    local our_walk = nav and ((nav.owns_movement and nav.owns_movement())
        or (nav.movement_pending and nav.movement_pending()))
    if stationary and our_walk then
        local probe = { use_prediction = false, aoe_radius = radius, min_hits = minimum, skip_moving = true }
        if safe(spell.is_castable_to_position, spell, ctx.target, center, probe) ~= true then return end
        if not nav.release() or ctx.unit(ctx.me, "is_moving") ~= false then return true, "holding" end
    elseif stationary and ctx.unit(ctx.me, "is_moving") == true then
        return
    end
    if safe(spell.is_castable_to_position, spell, ctx.target, center, opts) ~= true then return end
    -- face the spot first (user 2026-12-02: the Mage cast Blizzard facing away): while the turn is
    -- being made nothing is cast; a walk of ours was stopped above
    if ctx.face_point and ctx.face_point(center) then return true, "holding" end
    if cast_at(ctx, spell, center, opts, id, "Blizzard / area spell") then
        -- 0.67.0 (audit S4): remembered so a channel (Blizzard) is re-checked every tick while it runs
        M.ground = { id = id, center = center, radius = radius, at = ctx.now }
        log(ctx, "aoe.cast", { spell = id, kind = "ground", hits = hits, min_hits = minimum, radius = radius, center = center })
        if ctx.on_ground_cast then ctx.safe(ctx.on_ground_cast, id, hits) end
        return true, "cast"
    end
end

--- 0.67.0 (audit S4): a ground channel under way (Blizzard, 8 s) is stopped when its circle would now hit a
--- crowd-controlled or unengaged enemy, or one whose threat on us is high, or no enemy at all. ctx as try_aoe
--- (unit, alive, safe, controlled, tank, member_ids, hostiles, me). True = cancel it.
-- 0.71.0: an EMPTY circle is kept EMPTY_GRACE_S (enemies walking through, the tank turning the pack) - the channel's
-- mana is already spent, so stopping it at once saved nothing. An unsafe circle (nil) still stops at once.
M.EMPTY_GRACE_S = 2.0
function M.ground_channel_veto(ctx)
    local g = M.ground
    if not g then return false end
    local count = hit_count(ctx, g.center, g.id, g.radius)
    if count == nil then return true, "unsafe_circle" end
    if count > 0 then g.empty_since = nil return false end
    local now = tonumber(ctx.now)
    if not now then return true, "empty_circle" end
    g.empty_since = g.empty_since or now
    if now - g.empty_since >= M.EMPTY_GRACE_S then return true, "empty_circle" end
    return false
end
function M.ground_done() M.ground = nil end

local function reposition_valid(ctx, spell, dest, id, radius, minimum)
    return function()
        if not ctx.alive(ctx.me) or not ctx.unit(ctx.tank, "get_guid")
            or (ctx.destination_allowed and not ctx.destination_allowed(dest)) then return false end
        if ctx.izi.enemies then
            local current = ctx.safe(ctx.izi.enemies, 60)
            if type(current) ~= "table" then return false end
            ctx.hostiles = current
        end
        -- 0.65.0: 2 or more on the tank (was 3), as the walk's start
        local mode = engagement.mode(engagement.tank_attacker_count(ctx.tank, ctx.hostiles or ctx.pack))
        return (mode == "multi" or mode == "multi3")
            and (not ctx.allow or ctx.allow(id))
            and ctx.safe(spell.is_castable_to_unit, spell, ctx.me, { skip_moving = true, skip_facing = true }) == true
            and ctx.safe(coverage, ctx, dest, id, radius, minimum) == true
    end
end

--- ctx: unit, alive, safe, izi, nav, controlled (encounter.controlled), me, target, tank,
--- pack, member_ids, origin, now, order (saved Multi-Target spell ids), selected_spells,
--- safe_point, world_key, world_fn, clock, allow(id) (optional extra per-spell veto, e.g.
--- immune/interrupt-held), pull_since (optional: when the fight began; AOE_DELAY applies),
--- aoe_delay / aoe_threat_pct (optional, 0.48.0: the Casting tab's effective values). Returns true when a cast (or a reposition walk toward one) was
--- sent this tick.
function M.try_aoe(ctx)
    local unit, safe, izi = ctx.unit, ctx.safe, ctx.izi
    if not ctx.tank or not ctx.target or not ctx.order or #ctx.order == 0 then return false end
    if not unit(ctx.tank, "get_guid") then return false end
    local mode = engagement.mode(engagement.tank_attacker_count(ctx.tank, ctx.pack))
    if mode == "none" or mode == "single" then return false end
    if not M.pull_settled(ctx) then return false end
    if M.pack_spent(ctx) then return false end                -- 0.67.0: finish a dying pack one at a time
    local low_mana = M.low_mana(ctx)
    if not point_ok(ctx.origin) then return false end
    ctx.origin = native_point(ctx.origin)
    for _, listed in ipairs(ctx.order) do
        -- 0.71.0: the rank actually cast (mage_aoe.cast_rank: Rank 1 Blizzard / Arcane Explosion to save mana); the
        -- Spells tab row (radius, hits) stays the listed id's
        local id = ctx.rank_of and ctx.rank_of(listed) or listed
        if not ctx.allow or ctx.allow(id) then
            local spell = safe(izi.spell, id)
            if spell and safe(spell.is_learned, spell) == true then
                local row = ctx.selected_spells[listed] or ctx.selected_spells[id]
                local footprint = row and catalog.footprint(row)
                -- An explicit, verified radius is required for every family (audit
                -- 2026-12-01, item 2): a spell with a ground/self flag but no catalog
                -- radius (e.g. a ground-targeted spell nobody has measured yet) is
                -- skipped rather than cast with a guessed 10-yard footprint.
                local radius = row and row.radius
                local min_hits = (row and row.min_hits) or 2
                if low_mana then min_hits = math.max(min_hits, M.AOE_LOW_MANA_HITS) end   -- 0.67.0
                if footprint and not radius and ctx.report_skip then ctx.report_skip(id, row and row.name) end
                -- 0.65.0 (user: "Move player into range for spells like Arcane Explosion"): a self-centred spell
                -- walks in from 2 tank-held enemies (was 3 and only with 3+ on the tank)
                local reposition_min_hits = min_hits
                if footprint == "ground_circle" and radius then
                    local range = tonumber(spell.maximum_range)
                    if not range or range <= 0 then range = MAX_RANGE end
                    local search = spell_prediction:new_spell_data(id, range, radius, remember_cast_time(spell, id), 0,
                        spell_prediction.prediction_type.MOST_HITS, spell_prediction.geometry_type.CIRCLE, ctx.origin)
                    local candidate = safe(spell_prediction.get_cast_position, spell_prediction, ctx.target, search)
                    local found = safe(best_center, ctx, candidate and candidate.cast_position, id, radius)
                    local center = found and found.center
                    if center and found.hits >= min_hits then
                        local acted, action = ground_cast(ctx, spell, center, radius, min_hits, id, found.hits)
                        if acted then return true, action end
                        -- not castable from where we stand: walk to the right distance for
                        -- the best spot (range minus the walk's 5 yd arrival), then cast
                        local reach = tonumber(spell.maximum_range) or (ctx.range_of and tonumber(ctx.range_of(id)))
                        local probe = { use_prediction = false, aoe_radius = radius, min_hits = min_hits, skip_moving = true }
                        if reach and reach > 0 and ctx.nav and ctx.safe_point
                            and safe(spell.is_castable_to_position, spell, ctx.target, center, probe) ~= true then
                            local stand = safe(stand_point, ctx, center, radius, reach)
                            if stand and ctx.nav.move(ctx.origin, stand, ctx.safe_point, ctx.now, ctx.world_key, ctx.clock,
                                ctx.world_fn, nil, nil, ground_valid(ctx, id, center, radius, min_hits)) then
                                return true, "moving"
                            end
                        end
                    end
                elseif footprint == "player_circle" and radius then
                    local in_place_ok = safe(coverage, ctx, ctx.origin, id, radius, min_hits)
                    if in_place_ok then
                        if safe(spell.is_castable_to_unit, spell, ctx.me, {}) == true
                            and casting.target(spell, id, ctx.me, "Area spell on self") == true then
                            M.last_self_cast = ctx.now        -- 0.67.0: main.lua steps back out (ae_step_out)
                            log(ctx, "aoe.cast", { spell = id, kind = "self", hits = safe(hit_count, ctx, ctx.origin, id, radius),
                                min_hits = min_hits, radius = radius })
                            return true
                        end
                    elseif (mode == "multi" or mode == "multi3") and ctx.nav then
                        local wide_data = spell_prediction:new_spell_data(id, REPOSITION_RANGE, radius, 0, 0,
                            spell_prediction.prediction_type.MOST_HITS, spell_prediction.geometry_type.CIRCLE, ctx.origin)
                        local wide = safe(spell_prediction.get_most_hits_position, spell_prediction, ctx.origin, wide_data, ctx.target)
                        local dest = wide and wide.cast_position
                        local d2 = point_ok(dest) and ((dest.x - ctx.origin.x)^2 + (dest.y - ctx.origin.y)^2)
                        if d2 and d2 > 4 and d2 <= REPOSITION_RANGE^2 and math.abs(dest.z - ctx.origin.z) < 6
                            and (not ctx.destination_allowed or ctx.destination_allowed(dest))
                            and ctx.safe_point(dest.x, dest.y, dest.z)
                            and safe(coverage, ctx, dest, id, radius, reposition_min_hits)
                            and safe(spell.is_castable_to_unit, spell, ctx.me, { skip_moving = true, skip_facing = true }) == true then
                            -- 0.67.0 (audit S2): AXIOM ends a routed walk up to ARRIVE_YD short of its goal, so a step
                            -- shorter than that "arrived" at once and never moved; it goes as one straight move_direct
                            -- step (nav.direct: inside a dungeon only on a line AXIOM says is clear)
                            if d2 <= (ARRIVE_YD + 1)^2 and ctx.nav.direct then
                                local stepped, why = ctx.nav.direct(native_point(dest))
                                if stepped or why == "pending" then return true, "moving" end
                            end
                            if ctx.nav.move(ctx.origin, dest, ctx.safe_point, ctx.now, ctx.world_key, ctx.clock,
                                ctx.world_fn, nil, nil, reposition_valid(ctx, spell, dest, id, radius, reposition_min_hits)) then
                                return true, "moving"
                            end
                        end
                    end
                end
            end
        end
    end
    return false
end

M.REPOSITION_RANGE = REPOSITION_RANGE
return M
