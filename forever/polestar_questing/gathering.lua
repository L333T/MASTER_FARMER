local esp = require("esp")
local targeting = require("targeting")
local movement = require("movement")
local nav = require("movement/nav")
local axiom = require("movement/axiom")
local mount = require("movement/mount")
local professions = require("professions")
local state = require("state")
local izi = require("common/izi_sdk")

local M = {}
local active, next_scan, selection
local skipped = {}
local held, told = {}, {}     -- 1.2.186: veins left for a mob pack (guid -> until), and which were logged
local PACK_MOBS = 4           -- this many mobs on the way, or at the node, is a large pack
local NODE_YD = 35            -- "at the node"
local HELD_S = 300            -- a vein turned back from is not tried again for this long
local mining_reach, herb_reach = 2.5, 4
local timeout = 25            -- s with no progress (1.2.175: no longer the whole walk)
local GAIN = 2                -- yd closer that counts as progress
local NEAR, STILL_S = 5, 2    -- a walk that ends within NEAR yd and gains nothing for STILL_S: used from there

local function call(fn, ...)
    local ok, value = pcall(fn, ...)
    if ok then return value end
end

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "gather", fmt, ...) end
end

--- 1.2.175: still walking closer keeps the vein; the limit runs only while nothing is gained.
local function progress(job, d, now, reach)
    job.d = d
    if not job.best or d < job.best - GAIN then
        job.best = d
        if d > reach then job.expires = math.max(job.expires, now + timeout) end
    end
    if not job.near_d or d < job.near_d - 0.3 then job.near_d, job.near_t = d, now end
    if d > NEAR then job.short = nil end
end

local function set_down()
    if nav.mode() == "gather" then movement.nav_stop() end
end

function M.cancel()
    if active then
        local direct = active.direct
        if direct and direct == axiom.client() then axiom.stop(direct) end
        set_down()
    end
    active, selection = nil, nil
end

local function finish(now)
    if active then skipped[active.guid] = now + 30 end
    M.cancel()
end

local function harvest_kind(unit)
    local id
    if call(unit.is_casting_spell, unit) == true then
        id = call(unit.get_active_spell_id, unit)
    elseif call(unit.is_channelling_spell, unit) == true then
        id = call(unit.get_active_channel_spell_id, unit)
    end
    if not id or id == 0 then return nil end
    local name = call(core.spell_book and core.spell_book.get_spell_name, id)
    if name == "Mining" then return "ore" end
    if name == "Herb Gathering" or name == "Herbalism" then return "herb" end
end

local function mining_progress(now)
    active.attempts = 0
    active.expires = now + timeout
    active.retry = math.max(active.retry or 0, now + 1)
end

-- A successful player cast also covers mining with auto-loot enabled.
function M.spell_succeeded(spell_id)
    if active and active.kind == "ore" and active.used and type(spell_id) == "number"
        and call(core.spell_book and core.spell_book.get_spell_name, spell_id) == "Mining" then
        mining_progress(izi.now())
    end
end

local function claimed_by_other(node, players, player_guid)
    for _, unit in ipairs(players) do
        local guid = call(unit.get_guid, unit)
        if guid and guid ~= player_guid and harvest_kind(unit) == node.kind then
            local target = call(unit.get_active_spell_target, unit)
            local target_guid = target and call(target.is_valid, target) == true and call(target.get_guid, target)
            if target_guid == node.guid then return true end
            if not target_guid then
                local pos = call(unit.get_position, unit)
                if pos and (pos.x-node.x)^2 + (pos.y-node.y)^2 + (pos.z-node.z)^2 <= 25 then return true end
            end
        end
    end
    return false
end

-- Observe during the main loop's casting guard, when tick() does not run.
function M.observe(player)
    if active and active.used and harvest_kind(player) == active.kind then active.harvesting = true end
end

local function ready_to_gather(player, now)
    mount.suppress(3)
    local mounted = call(player.is_mounted, player)
    if mounted ~= false then
        if mounted == true then mount.dismount(player, "gathering") end
        return false
    end
    local form = call(core.spell_book.get_shapeshift_form_id)
    if form ~= 0 then
        if type(form) == "number" and form > 0 and now >= (active.form_retry or 0) then
            active.form_retry = now + 1
            call(core.input.cancel_shapeshift_form)
        end
        return false
    end
    return mount.ready_for_npc(player, 3)
end

--- 1.2.186 NO WALKING INTO A PACK (user; action logs 2026-11-30: deaths on the way to
--- Copper Veins). `route` is the walk AXIOM is on; without one the straight line is judged.
--- An elite counts as two.
local function safe_route(origin, node, enemies, route)
    if esp.inside(node.x, node.y, 5) then return false end
    local path = { origin }
    for _, p in ipairs(route or {}) do path[#path + 1] = p end
    path[#path + 1] = node
    local on_way, at_node = 0, 0
    for _, enemy in ipairs(enemies) do
        if enemy.hostile and not enemy.trivial then
            local weight = enemy.elite and 2 or 1
            local radius = enemy.elite and 32 or 24
            if math.abs(enemy.z - node.z) <= 8 and (enemy.x - node.x)^2 + (enemy.y - node.y)^2 <= NODE_YD^2 then
                at_node = at_node + weight
            end
            for i = 2, #path do
                local a, b = path[i - 1], path[i]
                local dx, dy = b.x - a.x, b.y - a.y
                local length2 = dx * dx + dy * dy
                local t = length2 > 0 and ((enemy.x - a.x) * dx + (enemy.y - a.y) * dy) / length2 or 0
                t = math.max(0, math.min(1, t))
                if math.abs(enemy.z - (a.z + t * (b.z - a.z))) <= 8
                    and (enemy.x - a.x - t * dx)^2 + (enemy.y - a.y - t * dy)^2 <= radius^2 then
                    on_way = on_way + weight
                    break
                end
            end
            if on_way >= PACK_MOBS or at_node >= PACK_MOBS then return false end
        end
    end
    return true
end

--- What is left of the gather walk AXIOM is on, when it ends at this node.
local function walked_route(target)
    if nav.mode() ~= "gather" then return nil end
    local c = axiom.client()
    if not c or not axiom.current_path then return nil end
    local points = axiom.current_path(c)
    local last = points and points[#points]
    if not last or (last.x - target.x)^2 + (last.y - target.y)^2 > 100 then return nil end
    local out = {}
    for i = math.max(1, axiom.path_index and axiom.path_index(c) or 1), #points do out[#out + 1] = points[i] end
    return out
end

local function say_pack(guid, name, what)
    if told[guid] then return end
    told[guid] = true
    trail("%s %s: a mob pack is in the way", tostring(name), what)
end

local function query_nodes(c, points, candidates, rings, origin, now, retried)
    local batch = {client = c, sent = now, nodes = candidates, x = origin.x, y = origin.y, z = origin.z,
        rings = rings, retried = retried}
    selection = batch
    -- 1.2.176: a query only - the walk in progress is not stopped (it was, every 2 s)
    if axiom.check_gather_spots(c, points, rings, origin, function(ok, rows)
        batch.done = true
        batch.rows = ok and type(rows) == "table" and rows or nil
    end) then return true end
    selection = nil
    return false
end

local function choose_nodes(nodes, origin, enemies, available, ore, herb, now)
    local c = axiom.client()
    if selection then
        local batch = selection
        if batch.client == c and now - batch.sent < 2.5 and not batch.done then return nil end
        selection = nil
        if batch.done and batch.client == c and now - batch.sent < 3 and batch.rows
            and (origin.x-batch.x)^2 + (origin.y-batch.y)^2 + (origin.z-batch.z)^2 <= 900 then      -- walking meanwhile
            local ranked, uncertain, points = {}, {}, {}
            for index, node in ipairs(batch.nodes) do
                local row = batch.rows[index]
                if row and row.reachable and type(row.walk) == "number" and #(row.rings or {}) < 4 then
                    ranked[#ranked + 1] = {node = node, walk = row.walk}
                elseif row and row.gave_up and available[node.guid] and not skipped[node.guid]
                    and safe_route(origin, node, enemies) and #points < 3 then
                    uncertain[#uncertain + 1] = node
                    points[#points + 1] = {x = node.x, y = node.y, z = node.z}
                end
            end
            if #ranked == 0 and #points > 0 and not batch.retried
                and query_nodes(c, points, uncertain, batch.rings, origin, now, true) then return nil end
            table.sort(ranked, function(a, b) return a.walk < b.walk end)
            if #ranked == 0 then next_scan = now + 5 end          -- 1.2.176: nothing reachable: not at once again
            local result = {}
            for _, row in ipairs(ranked) do result[#result + 1] = row.node end
            return result
        end
        if batch.retried then next_scan = now + 5 return {} end
        return nodes
    end
    local points, candidates, rings = {}, {}, {}
    if not c then return nodes end
    for _, node in ipairs(nodes) do
        if #points >= 8 then break end
        if available[node.guid] and not skipped[node.guid]
            and ((node.kind == "ore" and ore) or (node.kind == "herb" and herb))
            and not held[node.guid] then
            if safe_route(origin, node, enemies) then
                points[#points + 1] = {x = node.x, y = node.y, z = node.z}
                candidates[#candidates + 1] = node
            else
                say_pack(node.guid, node.name, "ignored")
            end
        end
    end
    if #points == 0 then return nodes end
    for _, mob in ipairs(enemies) do
        if #rings >= 64 then break end
        if mob.hostile and not mob.trivial then
            rings[#rings + 1] = {x = mob.x, y = mob.y, z = mob.z, r = mob.elite and 32 or 24}
        end
    end
    if not query_nodes(c, points, candidates, rings, origin, now, false) then return nodes end
end

local function final_approach(job, origin, pos, now)
    if job.direct or job.line_pending then return true end
    if job.line_clear == false then return false end
    if job.line_clear == nil then
        job.line_pending = true
        job.line_at = now
        if not nav.raycast(origin, pos, function(ok, hit)
            if active == job then
                job.line_pending = nil
                job.line_clear = ok == true and hit == false
            end
        end) then job.line_pending = nil return false end
        return true
    end
    if job.direct_tries and job.direct_tries >= 2 then return false end
    local c = axiom.client()
    if not c then return false end
    movement.nav_stop()
    if axiom.path_pending(c) or axiom.moving(c) then return true end
    -- 2026-12-06: move_direct is "for the last yard or two" (AXIOM docs): the step goes toward the spot within mining
    -- reach of the node (not into the rock), at most axiom.DIRECT_STEP_YD per step; nothing left to walk = mine from here
    local dx, dy, dz = pos.x - origin.x, pos.y - origin.y, pos.z - origin.z
    local d = math.sqrt(dx * dx + dy * dy + dz * dz)
    local go = math.min(d - (mining_reach - 0.5), tonumber(axiom.DIRECT_STEP_YD) or 2)
    if d < 0.1 or go < 0.3 then return false end
    local target = { x = origin.x + dx / d * go, y = origin.y + dy / d * go, z = origin.z + dz / d * go }
    job.direct, job.direct_tries = c, (job.direct_tries or 0) + 1
    local sent = axiom.move_direct(c, target, function()
        if active == job then job.direct, job.line_clear = nil, nil end
    end)
    if not sent then job.direct = nil end
    return sent
end

function M.tick(player, mining, herbing, yards)
    if not (mining or herbing) or call(player.is_in_combat, player) ~= false
        or movement.npc_holding() or movement.transport_blocked() then
        M.cancel()
        return false
    end

    local now = izi.now()
    if active and ((active.kind == "ore" and not mining) or (active.kind == "herb" and not herbing)) then
        M.cancel()
        return false
    end
    if active and active.used then
        local count = call(core.game_ui.get_loot_item_count)
        if type(count) == "number" and count > 0 then
            for _, slot in ipairs(require("lootorder").order(count)) do pcall(require("run_stats").loot_item, slot) end
            pcall(core.input.close_loot)
            if active.kind ~= "ore" then finish(now) return false end
            mining_progress(now)
            active.used = nil
        end
    end
    if active and active.harvesting then
        if harvest_kind(player) == active.kind then return true end
        if active.kind ~= "ore" then finish(now) return false end
        active.harvesting = nil
        active.retry = math.max(active.retry or 0, now + 1)
    end
    if active and now >= active.expires then
        trail("%s given up %.1f yd away (nothing gained or mined for %d s)", tostring(active.name), active.d or -1, timeout)
        finish(now)
        return false
    end
    if not active and now < (next_scan or 0) then return false end
    next_scan = now + 1

    local ore = mining and (active and active.kind == "ore" or professions.known("mining"))
    local herb = herbing and (active and active.kind == "herb" or professions.known("herbalism"))
    if not (ore or herb) then M.cancel() return false end

    local origin = call(player.get_position, player)
    if not origin then M.cancel() return false end
    local enemies = esp.enemies()
    local available, players = {}, {}
    local player_guid = call(player.get_guid, player)
    for _, object in ipairs(targeting.visible_objects() or {}) do
        if call(object.is_valid, object) == true then
            if call(object.is_player, object) == true then
                players[#players + 1] = object
            elseif call(object.is_basic_object, object) == true and call(object.can_be_used, object) == true then
                local guid = call(object.get_guid, object)
                if guid then available[guid] = object end
            end
        end
    end
    for guid, expires in pairs(skipped) do if expires <= now then skipped[guid] = nil end end
    for guid, expires in pairs(held) do if expires <= now then held[guid], told[guid] = nil, nil end end

    if active and not available[active.guid] then finish(now) return false end

    local route
    if active then
        local object = available[active.guid]
        local pos = call(object.get_position, object)
        if pos then
            route = walked_route(pos)
            if not safe_route(origin, pos, enemies, route) then
                held[active.guid], told[active.guid] = now + HELD_S, nil
                say_pack(active.guid, active.name, "turned back from")
                finish(now)
                return false
            end
        end
    end

    local range = math.max(25, math.min(esp.RADIUS, tonumber(yards) or esp.RADIUS))
    local nodes = esp.nodes(nil, range, true)
    if not active then
        nodes = choose_nodes(nodes, origin, enemies, available, ore, herb, now)
        if not nodes then return false end              -- 1.2.176: the quest goes on while AXIOM answers
    end
    for _, node in ipairs(nodes) do
        local object = available[node.guid]
        if object and not skipped[node.guid] and not held[node.guid] and (not active or active.guid == node.guid)
            and ((node.kind == "ore" and ore) or (node.kind == "herb" and herb)) then
            local pos = call(object.get_position, object)
            if pos and claimed_by_other({guid=node.guid, kind=node.kind, x=pos.x, y=pos.y, z=pos.z}, players, player_guid) then
                if active then finish(now) return false end
                skipped[node.guid] = now + 30
                return false
            end
            local clear = pos and (active or safe_route(origin, pos, enemies))
            if pos and not clear then say_pack(node.guid, node.name, "ignored") end
            if clear and (pos.x-origin.x)^2 + (pos.y-origin.y)^2 <= range^2 then
                active = active or {guid=node.guid, kind=node.kind, name=node.name, expires=now+timeout, attempts=0}
                local d2 = (pos.x-origin.x)^2 + (pos.y-origin.y)^2 + (pos.z-origin.z)^2
                state.set_note("Gathering", node.name)
                local reach = node.kind == "ore" and mining_reach or herb_reach
                local d = math.sqrt(d2)
                progress(active, d, now, reach)
                -- 1.2.175: the walk ended just short of the reach: mine from here
                if d > reach and d <= NEAR and now - active.near_t >= STILL_S
                    and call(player.is_moving, player) == false then
                    active.short = true
                end
                if d2 > reach^2 and not active.short then
                    active.ready = nil
                    if node.kind == "ore" and d2 <= 25 and math.abs(pos.z-origin.z) <= 1.5 then
                        if active.line_pending and now - active.line_at > 2.5 then finish(now) return false end
                        -- a blocked line this close is often the rock itself: mine from here
                        if not final_approach(active, origin, pos, now) then active.short = true end
                    elseif not movement.nav_to(pos, false, "gather") then finish(now) return false end
                else
                    if active.direct then
                        axiom.stop(active.direct)
                        active.direct = nil
                    end
                    movement.nav_stop()
                    if movement.is_moving() or call(player.is_moving, player) ~= false then
                        active.ready = nil
                        return true
                    end
                    if not ready_to_gather(player, now) then
                        active.ready = nil
                        return true
                    end
                    active.ready = active.ready or now + 1
                    if now >= active.ready and now >= (active.retry or 0) then
                        if active.attempts >= 3 then finish(now) return false end
                        active.attempts = active.attempts + 1
                        active.used, active.retry = true, now + 3
                        trail("%s %.1f yd away: using it (try %d)", tostring(node.name), d, active.attempts)
                        pcall(core.input.use_object, object)
                    end
                end
                return true
            end
        end
    end

    if active then finish(now) end
    return false
end

return M
