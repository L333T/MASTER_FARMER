-- Spell-specific checks shared by the automatic and saved rotations.
local M = {}
local PRESENCE = 12043
local cone_ranks = { [120]=true, [8492]=true, [10159]=true, [10160]=true, [10161]=true, [27087]=true }
local nukes = {}
-- Fireball, Frostbolt, Pyroblast, Scorch and Arcane Blast in the Forever spell catalog.
for _, id in ipairs({
    133,143,145,3140,8400,8401,8402,10148,10149,10150,10151,25306,27070,38692,
    116,205,837,7322,8406,8407,8408,10179,10180,10181,25304,27071,27072,38697,
    11366,12505,12522,12523,12524,12525,12526,18809,27132,33938,
    2948,8444,8445,8446,10205,10206,10207,27073,27074,30451,
}) do nukes[id] = true end

local pending, retry_at = nil, 0
function M.reset()
    pending, retry_at = nil, 0
end

local function point(p)
    return p and type(p.x) == "number" and type(p.y) == "number" and type(p.z) == "number"
end

-- Self-target castability cannot tell whether the forward cone will hit.
-- Check units in world space, including height and the mage's actual heading.
local function inside(origin, facing, p)
    if not point(p) then return false end
    local x, y, z = p.x - origin.x, p.y - origin.y, p.z - origin.z
    local flat = x*x + y*y
    local forward = x * math.cos(facing) + y * math.sin(facing)
    return flat + z*z <= 100 and flat > 0 and forward >= 0 and 2*forward*forward + 1e-9 >= flat
end
-- The same 10-yard, 90-degree frontal test, for the Mage engine's cone scoring (mage_engine).
M.in_cone = inside

function M.cone_hits(me, id, helper)
    if not me or not me:is_valid() or me:get_class() ~= 8 then return false end
    local origin, facing = me:get_position(), me:get_rotation()
    if not point(origin) or type(facing) ~= "number" or not helper then return false end
    local target = me:get_target()
    if not target or not target:is_valid() or target:is_dead() or not me:can_attack(target)
        or not target:is_in_combat() or target:is_cc_weak() or not inside(origin, facing, target:get_position()) then return false end
    local guid = target:get_guid()
    if not guid then return false end
    local enemies = me:get_enemies_in_range_if(10, false)
    if type(enemies) ~= "table" then return false end
    local hit = false
    for _, enemy in pairs(enemies) do
        if enemy:is_valid() and not enemy:is_dead() and me:can_attack(enemy) then
            if inside(origin, facing, enemy:get_position()) and helper:is_spell_in_line_of_sight(id, me, enemy) then
                if not enemy:is_in_combat() or enemy:is_cc_weak() then return false end
                if enemy:get_guid() == guid then hit = true end
            end
        end
    end
    return hit
end

function M.applies(id)
    return pending or id == PRESENCE or cone_ranks[id] or nukes[id]
end

function M.is_cone(id)
    return cone_ranks[id] == true
end

-- Only the preparatory cast may send Presence. The caller reports success
-- for the selected damage spell only when that spell actually enters the queue.
function M.before(me, spell, id, target, send_presence)
    if id == PRESENCE then return false end
    if not me or not me:is_valid() then return false end
    if not me.get_class or me:get_class() ~= 8 then return true end
    local now = core.time()
    if pending then
        if now >= pending.until_time then
            pending = nil
        elseif id == pending.id and target:is_valid() and target:get_guid() == pending.guid then
            if me:buff_up(PRESENCE) ~= true then return false, "preparing" end
            return true
        elseif spell:skips_gcd() ~= true then
            return false, "preparing"
        end
    end
    if not nukes[id] or now < retry_at or not me:is_in_combat() or me:buff_up(PRESENCE) ~= false
        or not target:is_valid() or not me:can_attack(target) or target:is_dead()
        or not spell:is_learned() then return true end
    local ms = spell:cast_time_ms()
    if type(ms) ~= "number" or ms <= 0 or ms >= 10000 then return true end
    local guid = target:get_guid()
    if guid and send_presence(me, spell, id, target) then
        pending = { id = id, guid = guid, until_time = now + 1.5 }
        retry_at = now + 8
        return false, "preparing"
    end
    return true
end

function M.reserved()
    if pending and core.time() >= pending.until_time then pending = nil end
    return pending ~= nil
end

function M.sent(id)
    if pending and pending.id == id then pending = nil end
end

return M
