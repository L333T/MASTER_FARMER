-- ============================================================================
-- Master Farmer - Polestar
-- Class reagents: items a class needs for its spells, never sold or deleted
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- Used by vendor.is_protected (vendor.lua) and the Vendor tab's Do Not Sell list
-- (dns.lua) while "Protect class reagents" is ticked. Any bag item whose item
-- class is 5 (Reagent, core.quests.get_item_info().class_id) is protected for
-- every class as well; this table adds the reagents of the character's own
-- class whatever item class the client gives them (totems, Thieves' Tools...).
--
-- EVERY ID IS FROM THE ADDON DATA, NONE IS TYPED FROM MEMORY
--   Each id and name is the "<id>\t<name>;;" line of LibForeverData 2026.11.2
--   Data/Items.lua (_forever_/Interface/AddOns/LibForeverData). Holy Candle
--   17028 and Soul Shard 6265 are also in Polestar_QuestDB Items.lua.
--   tests/test_polestar_dns.lua pins every pair and compares them with the
--   addon file when it is on the machine. Wild Quillvine and Flintweed Seed
--   (the TBC druid rebirth / Gift of the Wild reagents) are NOT in that data,
--   so they are left out rather than guessed.
--
-- Keys are enums.class_id names (common/enums); has() maps the number.
-- ============================================================================

local M = {}

M.REAGENT_CLASS = 5           -- item class "Reagent" (quest_item_info.class_id)

M.by_class = {
    MAGE = {
        { id = 17020, name = "Arcane Powder" },
        { id = 17031, name = "Rune of Teleportation" },
        { id = 17032, name = "Rune of Portals" },
        { id = 17056, name = "Light Feather" },
    },
    PRIEST = {
        { id = 17028, name = "Holy Candle" },
        { id = 17029, name = "Sacred Candle" },
        { id = 17056, name = "Light Feather" },
    },
    PALADIN = {
        { id = 17033, name = "Symbol of Divinity" },
        { id = 21177, name = "Symbol of Kings" },
    },
    DRUID = {
        { id = 17034, name = "Maple Seed" },
        { id = 17035, name = "Stranglethorn Seed" },
        { id = 17036, name = "Ashwood Seed" },
        { id = 17037, name = "Hornbeam Seed" },
        { id = 17038, name = "Ironwood Seed" },
        { id = 17021, name = "Wild Berries" },
        { id = 17026, name = "Wild Thornroot" },
    },
    SHAMAN = {
        { id = 17030, name = "Ankh" },
        { id = 5175, name = "Earth Totem" },
        { id = 5176, name = "Fire Totem" },
        { id = 5177, name = "Water Totem" },
        { id = 5178, name = "Air Totem" },
        { id = 17058, name = "Fish Oil" },
        { id = 17057, name = "Shiny Fish Scales" },
    },
    WARLOCK = {
        { id = 6265, name = "Soul Shard" },
        { id = 5565, name = "Infernal Stone" },
        { id = 16583, name = "Demonic Figurine" },
    },
    ROGUE = {
        { id = 5140, name = "Flash Powder" },
        { id = 5530, name = "Blinding Powder" },
        { id = 5060, name = "Thieves' Tools" },
    },
    -- Hunter: arrows and bullets are already kept (item class 6 / 11 in vendor.lua). Warrior: none.
    HUNTER = {},
    WARRIOR = {},
}

local by_number = nil        -- class_id number -> { [item_id] = name }
local names = nil            -- item_id -> name (every class)

local function build()
    by_number, names = {}, {}
    local ok, enums = pcall(require, "common/enums")
    local ids = ok and type(enums) == "table" and type(enums.class_id) == "table" and enums.class_id or {}
    for cls, list in pairs(M.by_class) do
        local n = ids[cls]
        local set = {}
        for i = 1, #list do
            set[list[i].id] = list[i].name
            names[list[i].id] = list[i].name
        end
        if type(n) == "number" then by_number[n] = set end
    end
end

--- The reagents of one class: an array of { id, name } (empty for an unknown class).
function M.for_class(class_id)
    if by_number == nil then build() end
    local set = by_number[class_id]
    local out = {}
    if set then
        for id, name in pairs(set) do out[#out + 1] = { id = id, name = name } end
        table.sort(out, function(a, b) return a.name < b.name end)
    end
    return out
end

--- Is item_id a reagent of class_id?
function M.has(class_id, item_id)
    if by_number == nil then build() end
    local set = by_number[class_id]
    return set ~= nil and set[item_id] ~= nil
end

--- The name the data gives for item_id (any class), or nil.
function M.name_of(item_id)
    if names == nil then build() end
    return names[item_id]
end

--- Every reagent name of every class, lower case -> array of ids (the Do Not Sell box resolves a typed name with it).
function M.ids_by_name()
    if names == nil then build() end
    local out = {}
    for id, name in pairs(names) do
        local k = name:lower()
        out[k] = out[k] or {}
        out[k][#out[k] + 1] = id
    end
    return out
end

return M
