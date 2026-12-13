-- Death run (0.7.0, user: "run back into the dungeon when player dies").
--   dead inside a dungeon  -> release the spirit (0.77.0: after RELEASE_DELAY, no wait for a resurrection)
--   ghost                  -> walk (AXIOM) to the dungeon's entrance and through
--                             the portal; entering it brings us back to life
-- The entrance is, in this order: where we were standing outside the last time we
-- walked into this dungeon (kept in a data file), the Entrance field, and the
-- corpse marker the world map shows (core.game_ui.get_corpse_position).
local M = {}

-- 0.77.0 (user 2026-12-12: "If player dies in dungeon release spirit and enter dungeon again."): the spirit is
-- released RELEASE_DELAY s after a death inside a dungeon - before, the run waited for the fight to end and then
-- 20 s more for a resurrection (5 s after a wipe). A ghost the product did not see die (a reload, a manual
-- release) is taken over from the pending file written at the death (PENDING_FILE, PENDING_MAX_S).
local RELEASE_DELAY = 2
local RELEASE_GAP = 3
local PENDING_FILE = "master_farmer/products/auto_dungeon/deathrun_pending.txt"
local PENDING_MAX_S = 3600
local NEAR = 3               -- yd from the entrance spot: step into the portal
local PUSH = { 4, 7, -3, 10 }  -- yd along the way we walked in, tried in turn
local PUSH_S = 4
local FILE = "master_farmer/products/auto_dungeon/entrances.txt"

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < 20000 end
local function point(p) return type(p) == "table" or type(p) == "userdata" end

--- api: now(), release_spirit(), corpse_position(), walk(goal, done) -> sent,
--- direct(goal) -> sent, stop(), read(file), write(file, text), log(text)
function M.new(api)
    local R = {}
    local entries, loaded = {}, false
    local outside = nil          -- last spot seen outdoors, alive
    local run = nil              -- the death being handled

    local function load()
        if loaded then return end
        loaded = true
        local text = api.read(FILE)
        if type(text) ~= "string" then return end
        for key, map, x, y, z, h in text:gmatch("(%d+) (%d+) (%-?[%d.]+) (%-?[%d.]+) (%-?[%d.]+) (%-?[%d.]+)") do
            -- 0.9.2: earlier versions saved the zone map here: such a doorstep is dropped
            local world = tonumber(map)
            if world == 0 or world == 1 or world == 530 then
                entries[tonumber(key)] = { map_id = world, x = tonumber(x), y = tonumber(y), z = tonumber(z),
                    heading = tonumber(h) }
            end
        end
    end

    local function save()
        local rows = {}
        for key, e in pairs(entries) do
            rows[#rows + 1] = string.format("%d %d %.2f %.2f %.2f %.3f", key, e.map_id, e.x, e.y, e.z, e.heading or 0)
        end
        table.sort(rows)
        api.write(FILE, table.concat(rows, "\n") .. "\n")
    end

    --- Every running tick, while alive: remember where the dungeon's door is.
    function R.track(pos, facing, map, in_instance)
        load()
        local now = api.now()
        if not in_instance then
            if point(pos) and finite(pos.x) and finite(pos.y) and finite(pos.z) and type(map) == "number" then
                outside = { x = pos.x, y = pos.y, z = pos.z, map_id = map, heading = tonumber(facing) or 0, t = now }
            end
            return
        end
        -- just walked in: the last outdoor spot is the doorstep
        if outside and now - outside.t <= 120 and type(map) == "number" then
            entries[map] = { map_id = outside.map_id, x = outside.x, y = outside.y, z = outside.z, heading = outside.heading }
            save()
            api.log("Dungeon entrance remembered for the next death run.")
        end
        outside = nil
    end

    function R.entry(instance_map) load() return entries[instance_map] end

    --- 0.77.0: the dungeon a death happened in, kept on disk until the character lives again
    local function pending_write(instance_map, t)
        api.write(PENDING_FILE, instance_map and string.format("%d %.1f\n", instance_map, t) or "\n")
    end
    local function pending_read(now)
        local text = api.read(PENDING_FILE)
        if type(text) ~= "string" then return nil end
        local map, t = text:match("^(%d+) (%-?[%d.]+)")
        map, t = tonumber(map), tonumber(t)
        if map and t and now >= t and now - t <= PENDING_MAX_S then return map end
    end

    function R.reset() if run and run.walking then api.stop() end run = nil end
    function R.active() return run ~= nil end

    local function goal_for(ctx)
        load()
        if entries[run.instance_map] then return entries[run.instance_map] end
        if ctx.field then return ctx.field end
        local c = api.corpse_position()
        if point(c) and finite(c.x) and finite(c.y) and finite(c.z) and (c.x ~= 0 or c.y ~= 0) then
            return { x = c.x, y = c.y, z = c.z, map_id = ctx.map }
        end
    end

    --- One tick. ctx = { dead, ghost, pos, map, in_instance, party_alive,
    --- party_fighting, field }. Returns a status line while the death run owns
    --- the character, nil otherwise.
    function R.tick(ctx)
        local now = api.now()
        if not ctx.dead and not ctx.ghost then
            if run then
                if run.walking then api.stop() end
                if ctx.in_instance and run.released then api.log("Back in the dungeon after a death.") end
                run = nil
                pending_write(nil)
            end
            return nil
        end
        if not run then
            if ctx.in_instance and not ctx.ghost then
                run = { instance_map = ctx.map, since = now, release_at = 0, push = 0 }
                pending_write(ctx.map, now)
            elseif ctx.ghost and not ctx.in_instance then
                -- 0.77.0: a ghost whose dungeon death we did not see (reload, manual release): resume from the file
                local map = pending_read(now)
                if not map then return nil end                       -- died outdoors: not ours
                run = { instance_map = map, since = now, release_at = 0, push = 0, released = true }
                api.log("Resuming the death run to the dungeon after a reload.")
            else
                return nil
            end
        end

        if not ctx.ghost then
            if not ctx.in_instance then return nil end
            local wait = RELEASE_DELAY - (now - run.since)
            if wait > 0 then return string.format("Dead - releasing the spirit in %d s", math.ceil(wait)) end
            if now >= run.release_at then
                run.release_at = now + RELEASE_GAP
                run.released = true
                api.release_spirit()
            end
            return "Releasing the spirit"
        end

        run.released = true
        if ctx.in_instance then return "Ghost inside the dungeon" end
        local goal = goal_for(ctx)
        if not goal then return "Ghost - no dungeon entrance known: walk back in yourself" end
        local pos = ctx.pos
        if not point(pos) then return "Death run" end
        local same_map = goal.map_id == ctx.map
        local d2 = same_map and (pos.x - goal.x) ^ 2 + (pos.y - goal.y) ^ 2 or math.huge

        if d2 > NEAR * NEAR and not run.pushing then
            if run.walking then return "Death run to the dungeon entrance" end
            if now < (run.walk_at or 0) then return "Death run - retrying the route" end
            local mine = run
            run.walking = true
            if not api.walk(goal, function(ok)
                mine.walking = false
                if not ok then mine.walk_at = api.now() + 10 end
            end, same_map) then
                run.walking, run.walk_at = false, now + 2
            end
            return "Death run to the dungeon entrance"
        end

        -- on the doorstep: step through the portal
        if run.pushing and now < run.push_until then return "Stepping through the portal" end
        if run.push >= #PUSH then return "Ghost at the entrance - walk into the portal yourself" end
        if run.walking then api.stop() run.walking = false end
        local heading = goal.heading
        if not heading then heading = math.atan2(goal.y - pos.y, goal.x - pos.x) end
        local yards = PUSH[run.push + 1]
        local spot = { x = goal.x + math.cos(heading) * yards, y = goal.y + math.sin(heading) * yards, z = goal.z }
        if api.direct(spot) then
            run.push, run.pushing, run.push_until, run.walking = run.push + 1, true, now + PUSH_S, true
        end
        return "Stepping through the portal"
    end

    return R
end

return M
