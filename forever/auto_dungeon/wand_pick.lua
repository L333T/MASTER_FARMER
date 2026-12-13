-- Wand target (0.33.0, user: "If player class is mage then use wand when mana is below 5% then use wand on
-- lowest HP target, If player class is Priest then use wand on lowest HP target"). Pure choice: main.lua says
-- which enemies may be shot (alive, attackable, in wand range, not crowd controlled) and their health.
local M = {}

M.KEEP = 0.10     -- health fraction a rival must be lower by before the wand leaves its current target

--- current: the unit the wand would use now (may be nil); list: enemy units; f.ok(u) -> may be shot,
--- f.hp(u) -> health fraction (nil = unknown), f.same(a, b) -> same unit. Returns the unit to shoot.
function M.pick(current, list, f)
    local best, best_hp
    for _, u in ipairs(list or {}) do
        if f.ok(u) then
            local h = f.hp(u)
            if type(h) == "number" and (not best_hp or h < best_hp) then best, best_hp = u, h end
        end
    end
    if not best then return current end
    if current and f.ok(current) then
        local h = f.hp(current)
        if type(h) == "number" and (f.same(best, current) or h - best_hp < M.KEEP) then return current end
    end
    return best
end

return M
