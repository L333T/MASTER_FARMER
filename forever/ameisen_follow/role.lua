-- ============================================================================
-- Auto BG - role.lua
-- Menu defaults from the player's class and talent spec: melee, caster or hybrid.
-- ============================================================================
-- Combat distances follow the current class/spec automatically.
-- Actual attack range is resolved from the chosen spell by pvp.lua.

local spec = require("spec")

local M = {}

-- class id -> role with no talent points, then per spec index (spec.SPECS order)
local CLASS_ROLE = {
    [1] = "melee", [4] = "melee",                        -- Warrior, Rogue
    [5] = "caster", [8] = "caster", [9] = "caster",      -- Priest, Mage, Warlock
    [3] = "caster",                                      -- Hunter: ranged distances
    [2] = "hybrid", [7] = "hybrid", [11] = "hybrid",     -- Paladin, Shaman, Druid
}
local SPEC_ROLE = {
    [2] = { "caster", "hybrid", "melee" },               -- Holy, Protection, Retribution
    [7] = { "caster", "melee", "caster" },               -- Elemental, Enhancement, Restoration
    [11] = { "caster", "melee", "caster" },              -- Balance, Feral Combat, Restoration
}

-- Automatic role distances (yd); actual spell reach is resolved in pvp.lua.
M.DEFAULTS = {
    melee  = { engage = 40, attack = 10, follow = 5, mount = 50 },
    caster = { engage = 50, attack = 30, follow = 10, mount = 60 },
    hybrid = { engage = 45, attack = 25, follow = 8, mount = 60 },
}
local SHAMAN_CASTER_ATTACK = 36                          -- Lightning with Storm Reach

local st = { role = nil }

function M.role_of(cid, sp)
    local per = SPEC_ROLE[cid]
    if per and sp and per[sp] then return per[sp] end
    return CLASS_ROLE[cid] or "hybrid"
end

--- Default distances for this class / spec.
function M.defaults_for(cid, sp)
    local role = M.role_of(cid, sp)
    local d = M.DEFAULTS[role]
    local out = { engage = d.engage, attack = d.attack, follow = d.follow, mount = d.mount }
    if cid == 7 and role == "caster" then out.attack = SHAMAN_CASTER_ATTACK end
    return out, role
end

-- Reapply combat distances from the current class/spec, never saved slider values.
-- Mount distance remains a separate travel preference.
function M.tick(me, menu, force)
    if not me then return end
    local cid, sp = spec.get(me)
    if not cid then return end
    local vals, role = M.defaults_for(cid, sp)
    st.role = role
    menu.set_distances({ engage = vals.engage, attack = vals.attack, follow = vals.follow })
end

function M.role() return st.role end

return M
