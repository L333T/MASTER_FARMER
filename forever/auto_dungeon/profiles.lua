-- Baseline spell priorities. IZI checks range, resources, cooldown and immunity.
local profiles = {}
local classes = {
    [1] = { "melee", { 23881, 12294, 78 } },
    [2] = { "melee", { 35395, 20271 } },
    [3] = { "ranged", { 3044, 56641 } },
    [4] = { "melee", { 408, 2098, 1752 } },
    [5] = { "ranged", { 8092, 585 } },
    [6] = { "melee", { 49998, 47541, 45462 } },
    [7] = { "ranged", { 51505, 403 } },
    [8] = { "ranged", { 2136, 133, 116, 400574 } },
    [9] = { "ranged", { 17962, 686, 29722 } },
    [10] = { "melee", { 100784, 100780 } },
    [11] = { "ranged", { 5176 } },
    [12] = { "melee", { 162243, 162794 } },
    [13] = { "ranged", { 361469, 362969 } },
}

local healers = {
    [65] = { 19750, 635 },
    [105] = { 5185, 8936, 774 },
    [256] = { 2061, 2060, 17 },
    [257] = { 2061, 2060, 2050 },
    [264] = { 8004, 77472, 331 },
    [270] = { 116670, 124682 },
    [1468] = { 361469, 355936 },
}
local tanks = { [66]=true,[73]=true,[104]=true,[250]=true,[268]=true,[581]=true }

function profiles.select(class, spec)
    if tanks[spec] then return nil end
    if healers[spec] then return "healer", healers[spec] end
    if class == 7 and spec == 263 then return "hybrid", { 17364 } end
    if spec == 103 then return "melee", { 22568, 5221, 1822 } end
    if spec == 255 then return "melee", { 186270, 259489 } end
    local row = classes[class]
    if row then return row[1], row[2] end
end

-- Spec ids this product knows (healers, tanks, the hybrid / melee overrides).
local known_specs = { [262]=true, [263]=true, [264]=true, [102]=true, [103]=true, [255]=true }
function profiles.known_spec(spec)
    return type(spec) == "number" and (healers[spec] ~= nil or tanks[spec] == true or known_specs[spec] == true)
end

-- The spec from the talent trees (tab 1-3 points) when the game reports none:
-- only where it changes the role - healing trees, Feral, the Shaman trees.
-- At least 10 points spent; tank trees are left to the group role.
local by_tab = {
    [2] = { 65 },              -- Paladin: Holy
    [5] = { 256, 257 },        -- Priest: Discipline, Holy
    [7] = { 262, 263, 264 },   -- Shaman: Elemental, Enhancement, Restoration
    [11] = { 102, 103, 105 },  -- Druid: Balance, Feral, Restoration
}
function profiles.spec_from_talents(class, points)
    local specs = by_tab[class]
    if not specs or type(points) ~= "table" then return end
    local best, most, total = nil, 0, 0
    for tab = 1, 3 do
        local n = tonumber(points[tab]) or 0
        total = total + n
        if n > most then best, most = tab, n end
    end
    if total < 10 or not best then return end
    return specs[best]
end

-- C_Spell.GetBaseSpell resolves overrides. It does not reliably group classic ranks.
local shaman_ranks = {
    [403] = {403, 529, 548, 915, 943, 6041, 10391, 10392, 15207, 15208},
    [8042] = {8042, 8044, 8045, 8046, 10412, 10413, 10414, 25454},  -- Earth Shock (data/tbc_spells/shaman.lua)
    [8050] = {8050, 8052, 8053, 10447, 10448, 29228},
    [8232] = {8232, 8235, 10486, 16362, 461636},
    [8512] = {8512, 10613, 10614, 25585, 25587},     -- Windfury Totem
    [8075] = {8075, 8160, 8161, 10442, 25361, 25528}, -- Strength of Earth Totem
    [5675] = {5675, 10495, 10496, 10497, 25570},     -- Mana Spring Totem
    [3599] = {3599, 6363, 6364, 6365, 10437, 10438, 25533}, -- Searing Totem
    [8190] = {8190, 10585, 10586, 10587},      -- Magma Totem
    [8056] = {8056, 8058, 10472, 10473},       -- Frost Shock
}
local shaman_family = {}
for base, ranks in pairs(shaman_ranks) do
    for _, id in ipairs(ranks) do shaman_family[id] = base end
end

function profiles.shaman_family(id)
    return shaman_family[id]
end

function profiles.shaman_ranks(base)
    return shaman_ranks[base]
end

-- 0.10.9: spells that strip a magic buff from an enemy, best rank first
profiles.purges = {
    [7] = {8012, 370},      -- Purge
    [5] = {988, 527},       -- Dispel Magic
}

function profiles.highest_shaman_rank(id, is_learned)
    local ranks = shaman_ranks[shaman_family[id]]
    if ranks then
        for index = #ranks, 1, -1 do
            if is_learned(ranks[index]) then return ranks[index] end
        end
    end
end

--- The lowest learned rank of a Shaman spell family (0.10.18: Rank 1 Earth Shock interrupts).
function profiles.lowest_shaman_rank(id, is_learned)
    local ranks = shaman_ranks[shaman_family[id]]
    if ranks then
        for index = 1, #ranks do
            if is_learned(ranks[index]) then return ranks[index] end
        end
    end
end

local interrupts = {
    [1] = {6552, 72}, -- Pummel, Shield Bash
    [2] = {853},     -- Hammer of Justice (a stun ends the cast) - audit I8
    [3] = {34490, 19503}, -- Silencing Shot, Scatter Shot (I8)
    [4] = {1766},    -- Kick
    [5] = {15487},   -- Silence
    [7] = {8042},    -- Earth Shock
    [8] = {2139},    -- Counterspell
    [11] = {16979, 5211}, -- Feral Charge, Bash (bear form; IZI refuses them outside it) - I8
}

function profiles.utility(class, spec)
    -- Enhancement: Windfury on the main hand, Flametongue on the off hand (audit D8)
    local imbues = class == 7 and (spec == 263 and {8232, 8024} or {8024, 8232, 8033}) or {}
    return interrupts[class] or {}, imbues
end

-- Forever retains the earlier Windfury enchant IDs and also has a new rank-four effect.
local windfury_enchant = {[8232] = 283, [8235] = 284, [10486] = 525, [16362] = 1669, [461636] = 7569}

function profiles.windfury_needs_refresh(spell, enchant, remaining_ms)
    local expected = windfury_enchant[spell]
    if not expected or type(remaining_ms) ~= "number" then return false end
    if remaining_ms <= 0 then return true end
    if type(enchant) ~= "number" or enchant <= 0 then return false end
    return enchant ~= expected or remaining_ms <= 15000
end

-- Party dispels (audit I1): spell, then the debuff types (enums.buff_type
-- names) it removes. Best coverage first; ranks resolve to the highest learned.
profiles.dispels = {
    [2] = { {4987, {"MAGIC", "POISON", "DISEASE"}}, {1152, {"POISON", "DISEASE"}} },   -- Cleanse, Purify
    [5] = { {527, {"MAGIC"}}, {552, {"DISEASE"}}, {528, {"DISEASE"}} },               -- Dispel Magic, Abolish / Cure Disease
    [7] = { {526, {"POISON"}}, {2870, {"DISEASE"}} },                                  -- Cure Poison, Cure Disease
    [8] = { {475, {"CURSE"}} },                                                        -- Remove Lesser Curse
    [11] = { {2782, {"CURSE"}}, {2893, {"POISON"}}, {8946, {"POISON"}} },             -- Remove Curse, Abolish / Cure Poison
}

-- Out-of-combat resurrection of party members (audit I4).
profiles.resurrects = {
    [2] = {7328},   -- Redemption
    [5] = {2006},   -- Resurrection
    [7] = {2008},   -- Ancestral Spirit
}

-- Learned class defensives used before damage cooldowns.
profiles.defensives = {
    [1] = {{12975, 35}, {871, 35}},       -- Last Stand, Shield Wall
    [2] = {{633, 15}, {642, 20}, {498, 35}},
    [3] = {{19263, 35}},                 -- Deterrence
    [4] = {{5277, 35}, {31224, 35}},      -- Evasion, Cloak of Shadows
    [5] = {{13908, 35}},                 -- Desperate Prayer
    [7] = {{30823, 35}},                 -- Shamanistic Rage
    [8] = {{11958, 15}},                 -- Ice Block
    [11] = {{22812, 35}},                -- Barkskin
}

local shaman_totems = {
    [3599] = 1, [8075] = 2, [5394] = 3, [5675] = 3, [8512] = 4,
    [2894] = 1, [2062] = 2, [16190] = 3,
    [8190] = 1, [8227] = 1,
    [2484] = 2, [5730] = 2, [8071] = 2, [8143] = 2,
    [8170] = 3, [8166] = 3, [8184] = 3,
    [6495] = 4, [8177] = 4, [10595] = 4,
    -- 0.10.11: the rest of the totems in data/tbc_spells/shaman.lua (rank 1 ids, checked
    -- against that list and the slots in data/class_spells.lua)
    [1535] = 1, [8181] = 1, [30706] = 1,                 -- Fire Nova, Frost Resistance, Totem of Wrath
    [8835] = 4, [15107] = 4, [25908] = 4, [3738] = 4,    -- Grace of Air, Windwall, Tranquil Air, Wrath of Air
}


function profiles.defaults(class, spec)
    local role, spells = profiles.select(class, spec)
    local result = {melee = {}, ranged = {}, healing = {}, totems = {}}
    if not role then return result end
    if class == 7 then
        -- fire slot (0.6.9, user: "use Magma fire totem"): Magma, Searing until it is learned
        result.totems = spec == 264 and {5394, 5675, 8075, 8512}
            or spec == 263 and {8512, 8075, 5675, 8190, 3599, 5394}
            or {8190, 3599, 5675, 5394, 8075, 8512}
        result.melee = spec == 263 and spells or {}
        result.ranged = spec == 262 and {51505, 421, 403, 8042}
            or spec == 263 and {403, 8050} or {403}
        result.healing = spec == 264 and spells or {8004, 331, 1064}
    elseif role == "healer" then
        result.healing = spells
    else
        result[role] = spells
    end
    if class == 8 then
        -- Mage (2026-12-03). Single Target: the damage spells the Mage engine ranks (Arcane Blast and Ice Lance
        -- are Forever talents, skipped until learned), Cone of Cold for two-target cleaves, Counterspell,
        -- Evocation, Mana Shield and Ice Block. Multi-Target: only spells with a ground or player-centred circle.
        -- Buffs: one armor (the first learned of Ice, Frost), Arcane Intellect, Ice Barrier. Shoot (wand) is
        -- left out on purpose: its id is an unverified engine entry. Learned ranks resolve in main.lua.
        result.rangedsingle = {116, 400574, 5143, 1312002, 2136, 133, 120, 2139, 12051, 1463, 11958}
        result.rangedmulti = {1449, 10, 2120}
        result.buffs = {7302, 168, 1459, 11426}
    end
    if class == 2 then result.healing = {19750,635}
    elseif class == 5 then result.healing = {2061,2060,2054,2050,139,17}
    elseif class == 11 then result.healing = {5185,8936,774} end
    return result
end

function profiles.totem_slot(id)
    return shaman_totems[shaman_family[id] or id]
end

local function distance_squared(a, b)
    return (a.x-b.x)^2 + (a.y-b.y)^2 + (a.z-b.z)^2
end

function profiles.melee_follow_point(origin, enemy, ally, reach, safe)
    if not ally or distance_squared(enemy, ally) > (10 + reach)^2 then return end
    local heading = math.atan2(ally.y - enemy.y, ally.x - enemy.x)
    local best, best_distance
    for _, radius in ipairs({reach * 0.85, reach * 0.45, 0}) do
        for i = 0, 7 do
            local angle = heading + i * math.pi / 4
            local point = {x=enemy.x + radius * math.cos(angle), y=enemy.y + radius * math.sin(angle), z=enemy.z}
            local gap = distance_squared(origin, point)
            if distance_squared(point, ally) <= 100 and (not best_distance or gap < best_distance) and safe(point) then
                best, best_distance = point, gap
            end
        end
    end
    return best
end

-- Crowd control that damage breaks (audit D1, 2026-11-28): the bot must never
-- hit, swing at or splash an enemy under one of these. Every rank is listed;
-- decisions.controlled also reads the debuff's own tooltip ("any damage ...")
-- for anything missing here.
profiles.breakable_control = {
    118, 12824, 12825, 12826, 28271, 28272,      -- Polymorph (and Turtle / Pig)
    6770, 2070, 11297,                           -- Sap
    3355, 14308, 14309,                          -- Freezing Trap (the debuff)
    9484, 9485, 10955,                           -- Shackle Undead
    2637, 18657, 18658,                          -- Hibernate
    20066,                                       -- Repentance
    6358,                                        -- Seduction
    1776, 1777, 8629, 11285, 11286, 38764,       -- Gouge
    2094,                                        -- Blind
    710, 18647,                                  -- Banish
}

-- Active racials supported by the combat policy. Variants are filtered by the spellbook.
profiles.racials = {
    {20572, "burst"}, {33697, "burst"}, {33702, "burst"}, {26297, "burst"},
    {20594, "survival"}, {20549, "melee"},
    {28880, "survival"}, {59542, "survival"}, {59543, "survival"}, {59544, "survival"},
    {59545, "survival"}, {59547, "survival"}, {59548, "survival"},
}

return profiles
