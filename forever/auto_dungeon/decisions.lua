-- Dungeon decisions use the live IZI/Core declarations. Tooltip healing is
-- an estimate, not a guarantee: never invent an amount when it is unavailable.
local izi = require("common/izi_sdk")
local helper = require("common/utility/spell_helper")
local M = {}
local reported = {}
local function safe(fn, ...)
    if type(fn) ~= "function" then return end
    local ok, value = pcall(fn, ...)
    if ok then return value end
    local message = tostring(value)
    if not reported[message] then
        reported[message] = true
        if core.log_error then pcall(core.log_error, "[Auto Dungeon] " .. message) end
    end
end
local function unit(u, method, ...)
    if u and safe(u.is_valid, u) == true then return safe(u[method], u, ...) end
end
local function gap(a, b)
    return (a.x-b.x)^2 + (a.y-b.y)^2 + (a.z-b.z)^2
end
local healing = {
    [2] = {{635}, {19750}},
    [5] = {{2050}, {2054}, {2060}, {2061}, {139, "hot"}, {17, "shield"}},
    [7] = {{331}, {8004}, {1064, "chain"}, {61295, "hot"}},
    [11] = {{5185}, {8936, "hot"}, {774, "hot"}, {50464}},
}

function M.heal_catalog(class, book)
    local result, seen = {}, {}
    for _, family in ipairs(healing[class] or {}) do
        local name = safe(core.spell_book.get_spell_name, family[1])
        local ids = {family[1]}
        for _, row in ipairs(book) do
            if row.id ~= family[1] and name and row.name == name then ids[#ids+1] = row.id end
        end
        for _, id in ipairs(ids) do
            local spell = safe(izi.spell, id)
            if not seen[id] and spell and safe(spell.is_learned, spell) == true then
                seen[id] = true
                result[#result+1] = {id=id, kind=family[2], family=ids}
            end
        end
    end
    return result
end

function M.need(ally)
    local maximum, health = unit(ally, "get_max_health"), unit(ally, "get_health")
    if not maximum or maximum <= 0 or not health or unit(ally, "is_dead_or_ghost") ~= false then return end
    local incoming = math.max(0, unit(ally, "get_incoming_heals") or 0)
    local absorbs = math.max(0, unit(ally, "get_total_heal_absorbs") or 0)
    return math.max(0, maximum-health-incoming+absorbs), health/maximum, maximum
end

-- Search every ally and every usable rank; an unreachable low-health ally
-- must not prevent healing someone else. Emergency heals favor time to land.
M.MIN_USEFUL = 0.6

--- 0.8.0: a direct heal still being cast on an ally who no longer needs it (somebody else
--- got there first) is not worth its mana.
function M.heal_wasted(spell_id, target, catalog)
    for _, row in ipairs(catalog or {}) do
        if row.id == spell_id then
            if row.kind then return false end            -- HoTs, shields and chain heals are instant or spread
            local maximum, health = unit(target, "get_max_health"), unit(target, "get_health")
            return maximum ~= nil and maximum > 0 and health ~= nil and health / maximum >= 0.95
        end
    end
    return false
end

function M.heal_choice(me, members, catalog, threshold, allowed)
    local origin = unit(me, "get_position")
    if not origin then return end
    local best, best_score
    for _, ally in ipairs(members) do
        local need, fraction, maximum = M.need(ally)
        local pos = unit(ally, "get_position")
        if need and need > 0 and fraction*100 < threshold and pos and gap(origin,pos) <= 40^2 then
            local critical = fraction <= 0.30
            for order, row in ipairs(catalog) do
                local spell = (not allowed or allowed[row.id]) and safe(izi.spell, row.id)
                local active = row.kind and unit(ally, "buff_up", row.family) == true
                local weakened = row.kind == "shield" and unit(ally, "debuff_up", 6788) == true
                if spell and not active and not weakened
                    and safe(spell.is_castable_to_unit, spell, ally, {skip_moving=true}) == true then
                    local amount = safe(helper.get_spell_healing, helper, row.id)
                    local seconds = math.max(0, (safe(spell.cast_time_ms, spell) or 0)/1000)
                    local costs = safe(core.spell_book.get_spell_costs, row.id) or {}
                    local cost = 0
                    for _, entry in ipairs(costs) do
                        if entry.cost_type == 0 then cost = cost + (entry.cost or 0) end
                    end
                    -- HoTs/shields are useful support, but a tooltip's total is
                    -- not an immediate heal. Prefer direct healing in danger.
                    local direct = row.kind ~= "hot" and row.kind ~= "shield"
                    local score = fraction*1000 - (unit(ally,"is_tank") == true and 25 or 0)
                    if critical then
                        score = score + seconds*70 + (direct and 0 or 160)
                        if amount and amount > 0 then score = score - math.min(amount,need)/maximum*100 end
                    -- 0.8.0: out of danger, never a direct heal that would mostly overheal
                    -- (over 40% wasted): wait for the deficit to grow, a smaller rank or a HoT
                    elseif direct and amount and amount > 0 and need < amount * M.MIN_USEFUL then
                        score = nil
                    elseif amount and amount > 0 then
                        local useful = math.min(amount,need)
                        score = score + math.max(0,amount-need)/maximum*180
                            + math.max(0,need-amount)/maximum*90 + cost/math.max(1,useful)*20 + seconds*3
                    else
                        score = score + 80 + order -- no unsupported precision
                    end
                    if score and unit(me,"is_moving") == true and safe(spell.is_usable_while_moving,spell) ~= true then
                        score = score + 30
                    end
                    if score and (not best_score or score < best_score) then
                        best, best_score = {id=row.id, target=ally}, score
                    end
                end
            end
        end
    end
    return best
end

-- The SDK supplies immunity masks. Explicit English aura descriptions cover
-- additional encounter immunities/reflects; unknown or localized descriptions
-- are left to the SDK's per-spell gate, never guessed from a numeric aura ID.
-- 0.10.9: the enemy's immunity by damage school (izi game_object:is_damage_immune with
-- enums.damage_type_flags), or nil when the flags are not there
local function school_immune(target, school)
    local ok, enums = pcall(require, "common/enums")
    local flags = ok and type(enums) == "table" and enums.damage_type_flags or nil
    if not flags or flags[school] == nil then return nil end
    return unit(target, "is_damage_immune", flags[school]) == true
end

-- 0.49.0 (user 2026-12-06: "Check for enemy target Aura's that make them immune to attack and Do NOT
-- cast until Aura is gone"): auras known by name, read from buff.buff_name, for a client whose
-- tooltip text or SDK mask does not say so. IMMUNE_ALL = no damage lands (spells wait, swings too);
-- IMMUNE_SPELLS = spells are absorbed, reflected or ignored (spells wait, swings go on).
M.IMMUNE_ALL = { ["Divine Shield"] = true, ["Ice Block"] = true, ["Banish"] = true, ["Cyclone"] = true,
    ["Divine Intervention"] = true }
M.IMMUNE_SPELLS = { ["Cloak of Shadows"] = true, ["Anti-Magic Shell"] = true, ["Spell Reflection"] = true,
    ["Grounding Totem Effect"] = true, ["Reflection"] = true, ["Spell Immunity"] = true,
    ["Magic Reflection"] = true, ["Arcane Protection"] = true }
local function named_aura(target, list)
    for _, aura in ipairs(unit(target, "get_buffs") or {}) do
        if type(aura) == "table" and list[aura.buff_name] == true then return aura.buff_name end
    end
    return nil
end
M.named_aura = named_aura

--- Immune to spells (not to swings): spells wait until the aura is gone.
function M.spell_immune(target)
    if school_immune(target, "MAGICAL") == true and school_immune(target, "PHYSICAL") == false then return true end
    if named_aura(target, M.IMMUNE_SPELLS) or named_aura(target, M.IMMUNE_ALL) then return true end
    for _, aura in ipairs(unit(target, "get_buffs") or {}) do
        local description = aura.buff_id and safe(core.spell_book.get_spell_description, aura.buff_id)
        if type(description) == "string" then
            local text = description:lower()
            if text:find("immune to all spells", 1, true) or text:find("immune to spells", 1, true)
                or text:find("immune to magic", 1, true) or text:find("immune to all magic", 1, true)
                or text:find("immunity to all spells", 1, true) or text:find("immunity to magic", 1, true) then
                return true
            end
        end
    end
    return false
end

--- A buff on the enemy that Purge / Dispel Magic can take off.
function M.purgeable(target)
    local scan = unit(target, "is_purgable")
    if type(scan) == "table" then return scan.is_purgeable == true end
    local ok, enums = pcall(require, "common/enums")
    local magic = ok and type(enums) == "table" and type(enums.buff_type) == "table" and enums.buff_type.MAGIC or nil
    if magic == nil then return false end
    for _, aura in ipairs(unit(target, "get_buffs") or {}) do
        if type(aura) == "table" and aura.type == magic then return true end
    end
    return false
end

function M.blocked(target)
    -- immune to magic only: it can still be hit (M.spell_immune)
    local magic_only = school_immune(target, "MAGICAL") == true and school_immune(target, "PHYSICAL") == false
    if not magic_only and unit(target,"is_damage_immune") == true then return true end
    if named_aura(target, M.IMMUNE_ALL) then return true end                     -- 0.49.0
    for _, aura in ipairs(unit(target,"get_buffs") or {}) do
        local description = aura.buff_id and safe(core.spell_book.get_spell_description,aura.buff_id)
        if type(description) == "string" then
            local text = description:lower()
            if text:find("immune to all damage",1,true) or text:find("immune to all attacks",1,true)
                or text:find("reflects all spells",1,true) or text:find("reflect all spells",1,true)
                or text:find("avoids all attacks",1,true) then return true end
        end
    end
    return false
end

-- Breakable crowd control on an enemy: a listed debuff, or any debuff whose
-- tooltip says damage ends it ("Any damage will revert / awaken / free ...").
-- Tooltips are read once per spell id; English text only, as M.blocked.
local breaks_on_damage = {}
local function damage_breaks(id)
    local known = breaks_on_damage[id]
    if known ~= nil then return known end
    local description = safe(core.spell_book.get_spell_description, id)
    local text = type(description) == "string" and description:lower() or ""
    known = text:find("any damage", 1, true) ~= nil and text:find("absorb", 1, true) == nil
    breaks_on_damage[id] = known
    return known
end
function M.controlled(target, ids)
    if not target or safe(target.is_valid, target) ~= true then return false end
    if ids and unit(target, "debuff_up", ids) == true then return true end
    for _, aura in ipairs(unit(target, "get_debuffs") or {}) do
        if aura.buff_id and damage_breaks(aura.buff_id) then return true end
    end
    return false
end

-- Dungeon transfer retries (audit D3): a trip that ended without arriving is
-- retried after 30, 60 and 120 s, then given up until the destination changes
-- or the character gets there. Returns start (bool), state, and a status line.
local RETRY = { 30, 60, 120 }
function M.travel_retry(state, key, now, arrived)
    if arrived then return false, nil, "At the dungeon entrance" end
    if not state or state.key ~= key then state = { key = key, fails = 0, next_at = 0 } end
    if state.started then
        state.started = false
        state.fails = state.fails + 1
        state.next_at = now + (RETRY[state.fails] or 0)
    end
    if state.fails > #RETRY then
        return false, state, "Travel to the entrance failed " .. #RETRY + 1 .. " times - check the Entrance field"
    end
    if now < state.next_at then
        return false, state, string.format("Travel failed - retrying in %d s", math.ceil(state.next_at - now))
    end
    state.started = true
    return true, state, "Traveling to the dungeon entrance"
end

-- Party dispel (audit I1): the most hurt ally carrying a debuff one of our
-- dispels removes. catalog = { {id, types = {[buff_type] = true}} } best first.
function M.dispel_choice(members, catalog)
    if not catalog or #catalog == 0 then return nil end
    local best, best_hp
    for _, ally in ipairs(members or {}) do
        for _, aura in ipairs(unit(ally, "get_debuffs") or {}) do
            local kind = aura.type
            for _, row in ipairs(catalog) do
                if kind ~= nil and row.types[kind] then
                    local maximum, health = unit(ally, "get_max_health"), unit(ally, "get_health")
                    local fraction = maximum and maximum > 0 and health and health / maximum or 1
                    if not best_hp or fraction < best_hp then
                        best, best_hp = { id = row.id, target = ally, aura = aura.buff_name }, fraction
                    end
                    break
                end
            end
        end
    end
    return best
end

-- Defensive due (audit 2026-12-05, item 3): health now at or under the row's threshold, or the
-- health the game forecasts once incoming damage lands (game_object:get_health_percentage_inc,
-- izi_sdk, 1..100) at or under INCOMING_RATIO of it - the Mage engine's raw / incoming pairs
-- (85/70, 45/35, 20/15) in one ratio. A missing forecast is no opinion.
M.INCOMING_RATIO = 0.8
--- ratio (optional, 0.48.0): the Casting tab's "Defensives: react to incoming damage at %" / 100.
function M.defend_due(health, future, threshold, ratio)
    if type(health) ~= "number" or type(threshold) ~= "number" then return false end
    if health <= threshold then return true end
    ratio = tonumber(ratio) or M.INCOMING_RATIO
    return type(future) == "number" and future == future and future <= threshold * ratio
end

-- Threat (audit I2): hold damage while close to pulling the mob off the tank.
-- threat = game_object:get_threat_situation(mob); on_me = the mob is on us
-- already (then we fight it, there is nothing left to save).
-- 0.67.0 (audit R11): between THROTTLE_PCT and the hold (95%) a caster throttles to its wand instead of stopping
M.THROTTLE_PCT = 85
function M.threat_throttle(threat, on_me)
    if on_me or type(threat) ~= "table" or threat.is_tanking == true or threat.status == 1 then return false end
    local pct = tonumber(threat.threat_percent) or 0
    return pct >= M.THROTTLE_PCT and pct < 95
end
function M.threat_hold(threat, on_me)
    if on_me or type(threat) ~= "table" or threat.is_tanking == true then return false end
    return threat.status == 1 or (tonumber(threat.threat_percent) or 0) >= 95
end

-- Behind a mob (audit I3): reach * 0.8 yd behind it, by its facing.
function M.behind_point(pos, facing, reach)
    if not pos or type(facing) ~= "number" then return nil end
    local r = (reach or 5) * 0.8
    return { x = pos.x - math.cos(facing) * r, y = pos.y - math.sin(facing) * r, z = pos.z }
end

-- 0.11.0: behind the tank - `yards` past it on the line from the enemy through the tank, so
-- the tank stands between us and the enemy. nil when the two stand on one spot.
function M.behind_tank(tank_pos, enemy_pos, yards)
    if not tank_pos or not enemy_pos then return nil end
    local dx, dy = tank_pos.x - enemy_pos.x, tank_pos.y - enemy_pos.y
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 0.5 then return nil end
    return { x = tank_pos.x + dx / len * yards, y = tank_pos.y + dy / len * yards, z = tank_pos.z }
end

-- Follow spread (audit I7): a few yards nearer or farther by party order, so
-- several followers of one tank do not stand on one spot.
function M.spread_offset(me, guids)
    local list = {}
    for guid in pairs(guids or {}) do list[#list + 1] = guid end
    table.sort(list)
    for index, guid in ipairs(list) do
        if guid == me then return ((index - 1) % 3 - 1) * 2.5 end
    end
    return 0
end

function M.interrupt_order(enemies)
    local result = {}
    for _, enemy in ipairs(enemies) do
        if unit(enemy,"is_active_spell_interruptable") == true
            and (unit(enemy,"is_casting_spell") == true or unit(enemy,"is_channelling_spell") == true) then
            result[#result+1] = {unit=enemy, remaining=unit(enemy,"get_channeling_or_casting_remaining_ms") or math.huge}
        end
    end
    table.sort(result,function(a,b) return a.remaining < b.remaining end)
    return result
end

-- 0.12.0: interrupt candidates, most urgent first - the spell closest to completion (casts
-- and channels alike), a dangerous one counted INTERRUPT_DANGER_MS sooner. Rows:
-- { remaining = ms, danger = boolean, key = string }; ties by key so the order is stable.
M.INTERRUPT_DANGER_MS = 1500
function M.interrupt_rank(rows)
    local function urgency(row) return row.remaining - (row.danger and M.INTERRUPT_DANGER_MS or 0) end
    table.sort(rows, function(a, b)
        local x, y = urgency(a), urgency(b)
        if x ~= y then return x < y end
        return tostring(a.key) < tostring(b.key)
    end)
    return rows
end

function M.spacing(class, role, ids)
    if role == "melee" or role == "hybrid" then return 5,10,0,5 end
    local minimum, maximum = class == 3 and 8 or 0, role == "healer" and 35 or 28
    for _, id in ipairs(ids or {}) do
        local spell = safe(izi.spell,id)
        if spell and safe(spell.is_learned,spell) == true then
            local range = safe(core.spell_book.get_spell_range_data,id)
            if range and type(range.max) == "number" and range.max > 10 then
                -- The first ranged priority defines positioning; short utility
                -- spells never drag a ranged class into melee.
                minimum, maximum = math.max(minimum,range.min or 0), range.max-2
                break
            end
        end
    end
    maximum = math.max(minimum+2,maximum)
    -- 0.21.0 (user: "follow behind the tank by 10 yards when caster"): the follow window is
    -- the follow window (FOLLOW_MIN_YD to FOLLOW_MAX_YD), whatever the spell range (that decides the fight positioning)
    -- 0.34.0 (user: "Player distance from Tank should be 10 - 15 yards maximum"): the window is 10 to 15 yd
    return M.FOLLOW_MIN_YD, math.max(M.FOLLOW_MIN_YD, math.min(M.FOLLOW_MAX_YD,maximum)), minimum, maximum
end

-- The party enemy to fight when the leader has no target of its own: the
-- one hitting this character first, then one hitting a healer, then one on
-- any other non-tank member, then low health and distance. rows hold
-- { unit, victim } where victim is the guid the enemy is attacking (nil when
-- unknown); ctx = { origin, me, tank, healers = {guid}, members = {guid},
-- current = guid of the previous pick or nil }.
-- Callers filter out controlled, immune and unattackable enemies first.
function M.pick_target(rows, ctx)
    local best, best_score
    for _, row in ipairs(rows or {}) do
        local pos = unit(row.unit, "get_position")
        local victim = row.victim
        if pos and gap(ctx.origin, pos) <= 40^2 and (victim == nil or ctx.members[victim]) then
            local score = -math.sqrt(gap(ctx.origin, pos))
            if victim == ctx.me then score = score + 300
            elseif victim and ctx.healers[victim] then score = score + 200
            elseif victim and victim ~= ctx.tank then score = score + 120 end
            local maximum, health = unit(row.unit, "get_max_health"), unit(row.unit, "get_health")
            if maximum and maximum > 0 and health then score = score + (1 - health/maximum) * 60 end
            -- keep the current pick unless another is clearly more urgent
            if ctx.current and unit(row.unit, "get_guid") == ctx.current then score = score + 50 end
            if not best_score or score > best_score then best, best_score = row.unit, score end
        end
    end
    return best
end

-- The leader to follow inside an instance. The party's assigned tank wins
-- while it is visible; when it is dead or out of sight its last position is
-- followed for 12 s, then the best other leader is followed instead of
-- standing still. Returns leader (nil = walk to last.point) and the new last.
-- 0.67.0: the same unit by GUID when both GUIDs are known, else by name (a tank out of sight has no unit / GUID)
local function same_tank(guid_a, name_a, guid_b, name_b)
    if guid_a and guid_b then return guid_a == guid_b end
    return name_a == name_b
end
M.same_tank = same_tank
function M.track_tank(leader, assigned, last, now)
    if assigned then
        if last and not same_tank(last.guid, last.name, assigned.guid, assigned.name) then last = nil end
        if assigned.unit then
            leader = assigned.unit
        elseif not same_tank(unit(leader, "get_guid"), unit(leader, "get_name"), assigned.guid, assigned.name)
            and last and now - last.seen_at <= 12 then
            return nil, last
        end
    end
    local point = unit(leader, "get_position")
    if point then
        last = { name = unit(leader, "get_name") or (assigned and assigned.name),
            guid = unit(leader, "get_guid") or (assigned and assigned.guid),
            point = { x = point.x, y = point.y, z = point.z }, seen_at = now }
    end
    return leader, last
end

-- Resting is skipped while the leader is beyond the leash: catch up first,
-- rest when the group is together again (a meal is cancelled by walking).
function M.rest_leashed(origin, leader_pos, leash)
    return origin ~= nil and leader_pos ~= nil and gap(origin, leader_pos) > leash * leash
end

-- A FLEEING target (no flee flag in the API): hurt (35% or less), moving,
-- and pulling away from the tank at 2 yd/s or more, sampled 0.1-1.5 s
-- apart (0.17.0: was 0.25 s; a flee is seen on the next update). sample = { guid, d, t }; d_tank = its distance from the tank in yd.
-- Returns the new sample and true when it flees.
function M.flee_step(sample, guid, health, moving, d_tank, now)
    if not guid or type(d_tank) ~= "number" then return nil, false end
    if not sample or sample.guid ~= guid then return { guid = guid, d = d_tank, t = now }, false end
    local dt = now - sample.t
    if dt < 0.1 then return sample, false end
    local speed = (d_tank - sample.d) / dt
    local fresh = { guid = guid, d = d_tank, t = now }
    return fresh, dt <= 1.5 and moving == true and type(health) == "number" and health <= 0.35
        and speed >= 2 and d_tank > 5
end

-- A runner stays the target until it dies: for 15 s at most, within 45 yd.
function M.keep_runner(runner, origin, pos, now)
    return runner ~= nil and origin ~= nil and pos ~= nil and now - runner.since <= 15
        and gap(origin, pos) <= 45 * 45
end

-- The party's tanks: the group role (0) first, the tank guess only when
-- nobody has a group role.
function M.party_tanks(members)
    local assigned, guessed = {}, {}
    for _, ally in ipairs(members or {}) do
        local role = unit(ally, "get_group_role")
        if role == 0 then assigned[#assigned + 1] = ally
        elseif unit(ally, "is_tank") == true and (role == nil or role == -1) then guessed[#guessed + 1] = ally end
    end
    return #assigned > 0 and assigned or guessed
end

M.ARRIVE_YD = 5     -- AXIOM arrival tolerance, yards
-- 0.65.0 (user: "Set the leash distance from tank to 8 yards"): was 10 - 15 yd, now inside the 8 yd combat leash
M.FOLLOW_MIN_YD, M.FOLLOW_MAX_YD = 5, 8
-- 0.50.0: `leash` (optional): prefer a spot within that many yards of the leader (the combat leash), on
-- a smaller ring when the first one has none; else the old 35 yd limit.
function M.ranged_point(origin, target, leader, minimum, maximum, safe_point, leash)
    local d2 = gap(origin,target)
    if d2 <= maximum^2 and d2 >= minimum^2 then return end
    local heading = math.atan2(origin.y-target.y,origin.x-target.x)
    -- AXIOM ends a walk within 5 yd of its goal (docs: move_to arrival), so a goal on the
    -- range edge can leave us 5 yd outside it - and the next walk to a goal inside that 5 yd
    -- ends at once, without moving. Aim ARRIVE_YD inside the window instead.
    local radius
    if d2 > maximum^2 then radius = math.max(minimum+2, maximum-M.ARRIVE_YD-1)
    else radius = math.min(maximum-2, minimum+M.ARRIVE_YD+1) end
    local function ring(r, limit)
        local best, best_gap
        for i=0,7 do
            local angle = heading+i*math.pi/4
            local p = {x=target.x+math.cos(angle)*r,y=target.y+math.sin(angle)*r,z=target.z}
            local travel = gap(origin,p)
            if (not leader or gap(p,leader) <= limit^2) and safe_point(p.x,p.y,p.z)
                and (not best_gap or travel < best_gap) then best,best_gap=p,travel end
        end
        return best
    end
    if leader and type(leash) == "number" and leash > 0 then
        local r = radius
        while r >= math.max(minimum, 1) do
            local p = ring(r, leash)
            if p then return p end
            if d2 < minimum^2 then break end          -- too close: only the first ring is outside `minimum`
            r = r - 3
        end
    end
    return ring(radius, 35)
end

return M
