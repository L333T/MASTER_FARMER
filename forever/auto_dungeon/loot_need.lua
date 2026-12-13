-- Compare group loot with the equipment it would replace. All item reads are injected.
-- A nil decision asks prompts.lua to retry while the item data is loading.
local M = {}

local SLOT = { HEAD = 1, NECK = 2, SHOULDER = 3, SHIRT = 4, CHEST = 5, WAIST = 6, LEGS = 7, FEET = 8,
    WRIST = 9, HAND = 10, FINGER1 = 11, FINGER2 = 12, TRINKET1 = 13, TRINKET2 = 14,
    BACK = 15, MAINHAND = 16, OFFHAND = 17, RANGED = 18, TABARD = 19 }
M.SLOT = SLOT

-- equip_loc -> the slots it may go in (two = compare with the weaker one)
local LOC = {
    INVTYPE_BODY = { SLOT.SHIRT }, INVTYPE_TABARD = { SLOT.TABARD },
    INVTYPE_HEAD = { SLOT.HEAD }, INVTYPE_NECK = { SLOT.NECK }, INVTYPE_SHOULDER = { SLOT.SHOULDER },
    INVTYPE_CHEST = { SLOT.CHEST }, INVTYPE_ROBE = { SLOT.CHEST }, INVTYPE_WAIST = { SLOT.WAIST },
    INVTYPE_LEGS = { SLOT.LEGS }, INVTYPE_FEET = { SLOT.FEET }, INVTYPE_WRIST = { SLOT.WRIST },
    INVTYPE_HAND = { SLOT.HAND }, INVTYPE_CLOAK = { SLOT.BACK },
    INVTYPE_FINGER = { SLOT.FINGER1, SLOT.FINGER2 }, INVTYPE_TRINKET = { SLOT.TRINKET1, SLOT.TRINKET2 },
    INVTYPE_WEAPON = { SLOT.MAINHAND }, INVTYPE_WEAPONMAINHAND = { SLOT.MAINHAND },
    INVTYPE_2HWEAPON = { SLOT.MAINHAND }, INVTYPE_WEAPONOFFHAND = { SLOT.OFFHAND },
    INVTYPE_SHIELD = { SLOT.OFFHAND }, INVTYPE_HOLDABLE = { SLOT.OFFHAND },
    INVTYPE_RANGED = { SLOT.RANGED }, INVTYPE_RANGEDRIGHT = { SLOT.RANGED },
    INVTYPE_THROWN = { SLOT.RANGED }, INVTYPE_RELIC = { SLOT.RANGED },
}

-- class ids: 1 Warrior 2 Paladin 3 Hunter 4 Rogue 5 Priest 7 Shaman 8 Mage 9 Warlock 11 Druid
-- armour subclass: 1 cloth 2 leather 3 mail 4 plate; highest usable type from level 40, below 40
local ARMOUR = { [1] = { 4, 3 }, [2] = { 4, 3 }, [3] = { 3, 2 }, [7] = { 3, 2 }, [4] = { 2, 2 },
    [11] = { 2, 2 }, [5] = { 1, 1 }, [8] = { 1, 1 }, [9] = { 1, 1 } }
local ANY_ARMOUR_LOC = { INVTYPE_CLOAK = true, INVTYPE_NECK = true, INVTYPE_FINGER = true,
    INVTYPE_TRINKET = true, INVTYPE_HOLDABLE = true, INVTYPE_BODY = true, INVTYPE_TABARD = true }

-- weapon subclass: 0 1h axe 1 2h axe 2 bow 3 gun 4 1h mace 5 2h mace 6 polearm 7 1h sword
-- 8 2h sword 10 staff 13 fist 15 dagger 16 thrown 18 crossbow 19 wand
local WEAPONS = {
    [1] = { [0]=1,[1]=1,[4]=1,[5]=1,[7]=1,[8]=1,[6]=1,[10]=1,[15]=1,[13]=1,[2]=1,[3]=1,[18]=1,[16]=1 },
    [2] = { [0]=1,[1]=1,[4]=1,[5]=1,[7]=1,[8]=1,[6]=1 },
    [3] = { [0]=1,[1]=1,[7]=1,[8]=1,[6]=1,[10]=1,[15]=1,[13]=1,[2]=1,[3]=1,[18]=1,[16]=1 },
    [4] = { [15]=1,[7]=1,[4]=1,[13]=1,[0]=1,[2]=1,[3]=1,[18]=1,[16]=1 },
    [5] = { [4]=1,[15]=1,[10]=1,[19]=1 },
    [7] = { [0]=1,[1]=1,[4]=1,[5]=1,[10]=1,[15]=1,[13]=1 },
    [8] = { [7]=1,[15]=1,[10]=1,[19]=1 },
    [9] = { [7]=1,[15]=1,[10]=1,[19]=1 },
    [11] = { [4]=1,[5]=1,[10]=1,[15]=1,[13]=1,[6]=1 },
}
local SHIELD = { [1] = true, [2] = true, [7] = true }
local RELIC = { [2] = 7, [11] = 8, [7] = 9 }          -- armour subclass: libram, idol, totem

-- Stat weights by what the spec does. Keys are get_item_stats' renamed tokens; the
-- spell-power family has several names across clients, so each is listed.
local SPELL = { spell_power = 1, spell_damage_done = 1, spell_healing_done = 0.5,
    hit_spell_rating = 0.8, crit_spell_rating = 0.7, haste_spell_rating = 0.7 }
local function with(base, extra)
    local out = {}
    for k, v in pairs(base) do out[k] = v end
    for k, v in pairs(extra) do out[k] = v end
    return out
end
local WEIGHTS = {
    strength = { strength = 1, attack_power = 0.5, agility = 0.5, crit_rating = 0.8, hit_rating = 0.8,
        haste_rating = 0.6, expertise_rating = 0.8, armor_penetration_rating = 0.4, stamina = 0.2,
        damage_per_second = 3.5 },
    agility = { agility = 1, attack_power = 0.5, ranged_attack_power = 0.4, strength = 0.4,
        crit_rating = 0.8, hit_rating = 0.8, haste_rating = 0.6, expertise_rating = 0.6,
        armor_penetration_rating = 0.4, stamina = 0.2, damage_per_second = 3 },
    enhancement = { strength = 1, agility = 0.8, attack_power = 0.5, intellect = 0.3,
        crit_rating = 0.8, hit_rating = 0.9, haste_rating = 0.7, expertise_rating = 0.8,
        stamina = 0.2, damage_per_second = 3.5 },
    tank = { stamina = 1, armor = 0.05, defense_skill_rating = 1, dodge_rating = 0.8,
        parry_rating = 0.7, block_rating = 0.4, block_value = 0.3, strength = 0.4, agility = 0.6,
        expertise_rating = 0.5, hit_rating = 0.4, damage_per_second = 1 },
    caster = with(SPELL, { intellect = 0.5, spirit = 0.15, stamina = 0.1, crit_rating = 0.7,
        hit_rating = 0.8, haste_rating = 0.7 }),
    healer = with(SPELL, { spell_healing_done = 1, intellect = 0.8, spirit = 0.5,
        mana_regeneration = 1.5, power_regen0 = 1.5, crit_rating = 0.5, haste_rating = 0.6,
        hit_spell_rating = 0, hit_rating = 0, stamina = 0.1 }),
}
-- spec id -> weight set; a class without a known spec gets its class default
local SPEC = { [71] = "strength", [72] = "strength", [73] = "tank", [65] = "healer", [66] = "tank",
    [70] = "strength", [253] = "agility", [254] = "agility", [255] = "agility", [259] = "agility",
    [260] = "agility", [261] = "agility", [256] = "healer", [257] = "healer", [258] = "caster",
    [262] = "caster", [263] = "enhancement", [264] = "healer", [62] = "caster", [63] = "caster",
    [64] = "caster", [265] = "caster", [266] = "caster", [267] = "caster", [102] = "caster",
    [103] = "agility", [104] = "tank", [105] = "healer" }
local CLASS = { [1] = "strength", [2] = "strength", [3] = "agility", [4] = "agility", [5] = "healer",
    [7] = "enhancement", [8] = "caster", [9] = "caster", [11] = "caster" }
-- Weapon DPS can be absent from the stat table. Use the displayed value when it is
-- available, and give wand damage weight for casters and healers.
WEIGHTS.caster.wand_dps = 0.5
WEIGHTS.healer.wand_dps = 0.5

local function equipment_details(lines, min_level, level)
    local result = {}
    for _, line in ipairs(lines) do
        for _, side in ipairs({ "left", "right" }) do
            local text = line[side .. "_text"]
            if type(text) == "string" then
                local lower = text:lower():match("^%s*(.-)%s*$")
                local r, g, b = line[side .. "_r"], line[side .. "_g"], line[side .. "_b"]
                local red = type(r) == "number" and type(g) == "number" and type(b) == "number"
                    and r > 0.9 and g < 0.25 and b < 0.25
                local required = tonumber(lower:match("^requires level (%d+)$"))
                local level_only = type(min_level) == "number" and min_level > level and required == min_level
                if red and lower ~= "" and not level_only then result.blocked = text end
                local dps = tonumber(((lower:match("([%d.,]+) damage per second") or ""):gsub(",", ".")))
                result.dps = dps or result.dps
                if lower:match("^use:") or lower:match("^equip:") or lower:match("^chance on hit:") then
                    result.has_effect = true
                end
                if lower == "unique-equipped" then
                    result.unique = true
                else
                    local category = lower:match("^unique%-equipped:%s*(.+)$")
                    if category then
                        local name, limit = category:match("^(.-)%s*%((%d+)%)$")
                        result.category, result.limit = name or category, tonumber(limit) or 1
                    end
                end
            end
        end
    end
    return result
end

function M.weight_set(class, spec)
    return CLASS[class] and (SPEC[spec] or CLASS[class])
end

local function usable(class, level, info)
    local loc, cls, sub = info.equip_loc, info.class_id, info.subclass_id
    if not LOC[loc] then return false, "not a gear slot" end
    if cls == 2 then
        return (WEAPONS[class] or {})[sub] ~= nil, "weapon type not used by this class"
    end
    if cls ~= 4 then return false, "not wearable gear" end
    if loc == "INVTYPE_SHIELD" then return SHIELD[class] == true, "class cannot use shields" end
    if loc == "INVTYPE_RELIC" then return RELIC[class] == sub, "relic of another class" end
    if ANY_ARMOUR_LOC[loc] or sub == 0 then return true end
    local kind = ARMOUR[class]
    local highest = kind and (level >= 40 and kind[1] or kind[2])
    return highest ~= nil and sub >= 1 and sub <= highest, "class cannot wear this armor"
end

local function score(item, weights, set)
    local stats, dps = item.stats, item.details.dps
    if type(stats) ~= "table" and not dps then return nil end
    stats = stats or {}
    local total, role_value = 0, 0
    for key, value in pairs(stats) do
        if type(value) == "number" and weights[key] and key ~= "damage_per_second" then
            local benefit = value * weights[key]
            total = total + benefit
            if key ~= "stamina" and key ~= "armor" and (set ~= "enhancement" or key ~= "intellect") then
                role_value = role_value + benefit
            end
        end
    end
    if item.info.class_id == 2 then
        local key = item.info.subclass_id == 19 and "wand_dps" or "damage_per_second"
        local benefit = (tonumber(stats.damage_per_second) or dps or 0) * (weights[key] or 0)
        total, role_value = total + benefit, role_value + benefit
    end
    if total == 0 and item.details.has_effect then return nil end
    return total, role_value
end

local function item_details(item, level)
    if type(item.info) ~= "table" or type(item.info.class_id) ~= "number"
        or type(item.info.subclass_id) ~= "number" or type(item.info.equip_loc) ~= "string"
        or type(item.tooltip) ~= "table" or #item.tooltip == 0 then return nil end
    return equipment_details(item.tooltip, item.info.min_level, level)
end

local function unique_conflict(candidate, slot, worn)
    local details = candidate.details
    if not details.unique and not details.category then return false end
    local item_id = candidate.link:match("item:(%d+)")
    local matches = 0
    for other = 1, 19 do
        if other ~= slot and (candidate.info.equip_loc ~= "INVTYPE_2HWEAPON" or other ~= SLOT.OFFHAND) then
            local item = worn(other)
            if item == nil then return nil end
            if item then
                local same = item_id and item.link:match("item:(%d+)") == item_id or item.link == candidate.link
                if details.unique and same then return true end
                if details.category and not item.details then return nil end
                if details.category and item.details.category == details.category then
                    matches = matches + 1
                    if matches >= details.limit then return true end
                end
            end
        end
    end
    return false
end

--- Returns true for Need, false for a known refusal, and nil for incomplete item data.
function M.decide(roll, link, ctx, api)
    if type(roll) ~= "table" or roll.can_need ~= true then return false, "Need not allowed" end
    if type(link) ~= "string" or link == "" then return nil, "item link not loaded" end
    if not ctx.class or type(ctx.level) ~= "number" then return nil, "player data not loaded" end
    local set = M.weight_set(ctx.class, ctx.spec)
    if not set then return false, "unknown class" end
    local weights = WEIGHTS[set]
    local info = api.info(link)
    if type(info) ~= "table" or type(info.equip_loc) ~= "string" then return nil, "item data not loaded" end
    local loc, slots = info.equip_loc, LOC[info.equip_loc]
    if not slots then return false, "not wearable gear" end
    if type(info.min_level) ~= "number" then return nil, "required level not loaded" end
    local effective_level = math.max(ctx.level, info.min_level)
    local item = { link = link, info = info, tooltip = api.tooltip(link) }
    item.details = item_details(item, ctx.level)
    if not item.details then return nil, "item tooltip or type not loaded" end
    local can_use, why = usable(ctx.class, effective_level, info)
    if not can_use then return false, why end
    if item.details.blocked then return false, "tooltip: " .. item.details.blocked end
    item.stats = api.stats(link)
    local value, role_value = score(item, weights, set)
    if not value then return nil, "upgrade stats or effect value unavailable" end
    if value <= 0 or (role_value <= 0 and set ~= "tank") then
        return false, "no upgrade stats for this specialization"
    end

    local cache = {}
    local function worn(slot)
        local equipped = cache[slot]
        if equipped == nil then
            equipped = api.worn(slot)
            if equipped then equipped.details = item_details(equipped, ctx.level) end
            cache[slot] = equipped
        end
        return equipped
    end

    local hand_slot = slots[1] == SLOT.MAINHAND or slots[1] == SLOT.OFFHAND
    if hand_slot then
        local mh, oh = worn(SLOT.MAINHAND), worn(SLOT.OFFHAND)
        if mh == nil or oh == nil or (mh and not mh.details) or (oh and not oh.details) then
            return nil, "equipped weapon data not loaded"
        end
        local two_handed = mh and mh.info.equip_loc == "INVTYPE_2HWEAPON"
        local dual = not two_handed and ((oh and oh.info.class_id == 2) or ctx.dual_wield)
        if slots[1] == SLOT.OFFHAND then
            if two_handed then return false, "a two-hander occupies both hands" end
            if loc == "INVTYPE_WEAPONOFFHAND" and not dual then return false, "dual wield unavailable" end
        elseif loc == "INVTYPE_WEAPON" and mh and dual then
            slots = { SLOT.MAINHAND, SLOT.OFFHAND }
        end
    end

    local function worn_value(slot)
        local equipped = worn(slot)
        if equipped == false then return 0 end
        if equipped and equipped.details then return score(equipped, weights, set) end
    end
    local best, best_slot, incomplete
    for _, slot in ipairs(slots) do
        local current = worn_value(slot)
        local conflict = unique_conflict(item, slot, worn)
        if current and loc == "INVTYPE_2HWEAPON" then
            local offhand = worn_value(SLOT.OFFHAND)
            current = offhand and current + offhand
        end
        if conflict == nil or current == nil then
            incomplete = true
        elseif not conflict and (best == nil or current < best) then
            best, best_slot = current, slot
        end
    end
    if best and value - best > 1e-6 then
        local future = info.min_level > ctx.level and string.format(", usable at level %d", info.min_level) or ""
        return true, string.format("slot %d upgrade (%.1f vs %.1f worn%s)", best_slot, value, best, future)
    end
    if incomplete then return nil, "equipped item comparison pending" end
    if not best then return false, "unique-equipped restriction" end
    return false, string.format("not an upgrade (%.1f vs %.1f worn)", value, best)
end

return M
