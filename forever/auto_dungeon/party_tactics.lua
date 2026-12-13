-- 0.70.0 (user 2026-12-12: "more intelligent navigation to use in dungeons, that will ensure player stays with the
-- party members, attacks correct targets, interrupts targets correctly. Checking player position for target LoS,
-- range, enemy prediction ..."). Pure decisions, no API calls of their own: main.lua passes what it read.
--
--   * Shared interrupts: several Auto Dungeon characters in one party each saw the same enemy cast and all kicked it
--     at once - one kick landed, the others were wasted cooldowns (the next cast then went through). Every character
--     now computes the same owner for a cast from the same party: the kick-capable damage dealers (KICK_CLASSES, no
--     tank, no healer) within reach of the caster, ordered by GUID, picked by a hash of the cast's key. The owner kicks
--     as before; the others kick only in the cast's last moments (BACKUP_MS) or, for a dangerous cast, after
--     DANGER_GRACE_S - so a cast the owner could not kick (cooldown, out of range, a human player) is still stopped.
--   * Where an enemy will be (future_position): get_movement_direction x get_movement_speed (live stub
--     game_object.lua 404 / 427, runtime present in the capture), the same reading forever_questing/geometry.lua uses.
--   * Sight-aware choice (sighted): a ranged character choosing a NEW focus prefers enemies its spell line of sight
--     reaches; only when none does is the whole list kept (the sight walk then brings it into view).
local M = {}

-- Classes with a baseline interrupt a damage dealer uses: Warrior (Pummel / Shield Bash), Rogue (Kick),
-- Shaman (Earth Shock), Mage (Counterspell). Others (Silence, Hammer of Justice, Feral Charge) depend on a talent
-- or form and are not counted on - when one of them was the owner a cast would only be kicked late.
M.KICK_CLASSES = { [1] = true, [4] = true, [7] = true, [8] = true }
M.KICK_REACH_YD = 35          -- a kicker farther from the caster than this is not counted on
M.BACKUP_MS = 200             -- a non-owner kicks only within margin + BACKUP_MS of the cast's end
M.DANGER_GRACE_S = 0.3        -- a non-owner kicks a dangerous cast this long after it was first seen
M.PREDICT_MAX_S = 2.5         -- no prediction further ahead than this

local function gap2(a, b)
    local dz = (a.z or 0) - (b.z or 0)
    return (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + dz * dz
end

--- A stable string hash (Lua 5.1: no bit operators), the same on every client.
function M.hash(s)
    s = tostring(s or "")
    local h = 7
    for i = 1, #s do h = (h * 31 + s:byte(i)) % 2147483647 end
    return h
end

--- The kick-capable damage dealers near a caster, by GUID. rows: { guid, class, role, pos, alive } where role is
--- the group role (0 tank, 1 healer, 2 damage, nil / -1 unknown). Every character applies the SAME rule to itself
--- and to the others (else two clients would disagree on the list and both own a cast); `me` is in addition left
--- out when it has no interrupt learned. tank_guid (optional): the party's tank, never counted whatever its role says.
function M.kickers(rows, caster_pos, me_guid, me_can_kick, tank_guid)
    local list, seen = {}, {}
    for _, r in ipairs(rows or {}) do
        local guid = r.guid
        if guid and not seen[guid] and r.alive ~= false and guid ~= tank_guid
            and M.KICK_CLASSES[r.class] == true and r.role ~= 0 and r.role ~= 1
            and (not caster_pos or not r.pos or gap2(r.pos, caster_pos) <= M.KICK_REACH_YD ^ 2)
            and (guid ~= me_guid or me_can_kick == true) then
            seen[guid] = true
            list[#list + 1] = guid
        end
    end
    table.sort(list, function(a, b) return tostring(a) < tostring(b) end)
    return list
end

--- The kicker that owns a cast (by the cast's key), nil for an empty list.
function M.kick_owner(cast_key, kickers)
    if not kickers or #kickers == 0 then return nil end
    return kickers[(M.hash(cast_key) % #kickers) + 1]
end

--- May this character kick the cast now? owner: the owner's GUID (nil = no sharing); row: { remaining (ms),
--- danger }; seen_at: when the cast was first seen; margin: the Casting tab's interrupt margin (ms).
--- Returns true (go on with the usual timing), false (leave it to the owner for now).
function M.share_allows(owner, me_guid, row, seen_at, now, margin)
    if owner == nil or owner == me_guid then return true end
    local remaining = tonumber(row and row.remaining)
    if not remaining then return false end
    if remaining <= (tonumber(margin) or 0) + M.BACKUP_MS then return true end
    if row.danger and seen_at and now - seen_at >= M.DANGER_GRACE_S then return true end
    return false
end

--- Where a unit will be in `t` seconds from its position, moving flag, movement direction and speed (yd/s).
--- The direction need not be of length 1; nil / zero direction or speed = where it stands.
function M.future_position(pos, moving, dir, speed, t)
    if type(pos) ~= "table" or type(pos.x) ~= "number" then return nil end
    t = tonumber(t) or 0
    if t <= 0 or moving ~= true then return pos end
    if t > M.PREDICT_MAX_S then t = M.PREDICT_MAX_S end
    speed = tonumber(speed)
    if type(dir) ~= "table" or type(dir.x) ~= "number" or not speed or speed <= 0 then return pos end
    local dx, dy, dz = dir.x, dir.y or 0, dir.z or 0
    local len = math.sqrt(dx * dx + dy * dy + dz * dz)
    if len < 1e-6 then return pos end
    local d = speed * t / len
    return { x = pos.x + dx * d, y = pos.y + dy * d, z = (pos.z or 0) + dz * d }
end

--- The candidates whose sight(unit) is not false; all of them when every one is out of sight.
function M.sighted(list, sight)
    if type(sight) ~= "function" then return list end
    local seen = {}
    for _, u in ipairs(list or {}) do
        if sight(u) ~= false then seen[#seen + 1] = u end
    end
    if #seen == 0 then return list end
    return seen
end

return M
