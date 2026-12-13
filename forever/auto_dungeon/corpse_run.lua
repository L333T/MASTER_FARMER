-- Corpse run (0.28.0, user: "Add Corpse run to Auto Dungeon").
--   dead outdoors      -> wait a little for a resurrection, then release the spirit
--   ghost outdoors     -> walk (AXIOM) to the corpse the world map shows, then take the
--                         resurrection once the game allows it (core.input.resurrect_corpse)
-- A death inside a dungeon belongs to deathrun.lua (its corpse is behind the portal): this module
-- stays out of it. When the character is alive again after a corpse run, tick() reports it once
-- (resumed = true) so the caller can restart the dungeon trip that the death interrupted.
local M = {}

local WAIT = 8               -- s a resurrection spell or prompt gets before the spirit is released
local RELEASE_GAP = 3
local NEAR = 25              -- yd from the corpse: stop and take the resurrection (the game allows 40)
local RETRIEVE_GAP = 2
local RETRY_WALK = 8

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < 20000 end
local function point(p) return type(p) == "table" or type(p) == "userdata" end

--- api: now(), release_spirit(), corpse_position(), delay(), retrieve(), walk(goal, done, same_map) -> sent,
--- stop(), log(text)
function M.new(api)
    local R = {}
    local run = nil

    function R.active() return run ~= nil end
    --- The corpse the ghost is walking to (for the line on screen), or nil.
    function R.target() return run and run.corpse or nil end
    function R.reset() if run and run.walking then api.stop() end run = nil end

    --- ctx = { dead, ghost, pos, map, in_instance }. Returns status, resumed. A status line means the
    --- corpse run owns the character this tick.
    function R.tick(ctx)
        local now = api.now()
        if not ctx.dead and not ctx.ghost then
            if run then
                if run.walking then api.stop() end
                local was = run
                run = nil
                if was.released then
                    api.log("Back alive after the corpse run.")
                    return nil, true
                end
            end
            return nil
        end
        if ctx.in_instance then
            if run then R.reset() end
            return nil
        end
        if not run then run = { since = now, release_at = 0, retrieve_at = 0, walk_at = 0 } end

        if not ctx.ghost then
            local wait = WAIT - (now - run.since)
            if wait > 0 then return string.format("Dead - releasing in %d s unless resurrected", math.ceil(wait)) end
            if now >= run.release_at then
                run.release_at = now + RELEASE_GAP
                run.released = true
                api.release_spirit()
            end
            return "Releasing the spirit"
        end

        run.released = true
        local corpse = api.corpse_position()
        if not (point(corpse) and finite(corpse.x) and finite(corpse.y) and finite(corpse.z)
            and (corpse.x ~= 0 or corpse.y ~= 0)) then
            return "Ghost - no corpse on the map: walk to it yourself"
        end
        run.corpse = { x = corpse.x, y = corpse.y, z = corpse.z }
        local pos = ctx.pos
        if not point(pos) or not finite(pos.x) or not finite(pos.y) then return "Corpse run" end
        local d2 = (pos.x - corpse.x) ^ 2 + (pos.y - corpse.y) ^ 2
        if d2 > NEAR * NEAR then
            local yards = math.floor(math.sqrt(d2) + 0.5)
            if run.walking then return string.format("Corpse run: %d yd to the corpse", yards) end
            if now < run.walk_at then return "Corpse run - retrying the route" end
            local mine = run
            run.walking = true
            if not api.walk({ x = corpse.x, y = corpse.y, z = corpse.z, map_id = ctx.map }, function(ok)
                mine.walking = false
                if not ok then mine.walk_at = api.now() + RETRY_WALK end
            end, true) then
                run.walking, run.walk_at = false, now + 2
            end
            return string.format("Corpse run: %d yd to the corpse", yards)
        end

        if run.walking then api.stop() run.walking = false end
        local delay = api.delay()
        if type(delay) == "number" and delay > 0 then
            return string.format("At the corpse - resurrecting in %d s", math.ceil(delay))
        end
        if now >= run.retrieve_at then
            run.retrieve_at = now + RETRIEVE_GAP
            api.retrieve()
        end
        return "Resurrecting at the corpse"
    end

    return R
end

return M
