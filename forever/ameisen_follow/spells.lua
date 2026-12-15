-- ============================================================================
-- Intelligent Ally - spells.lua
-- Spellbook scan, rank grouping, roles and one menu checkbox per spell.
-- ============================================================================
-- First scan WAIT_SEC after the first tick (the book is filled by then), then
-- again on Rescan, when the level changes, or every SCAN_GAP seconds.
-- Every learned rank is grouped under its base spell id (by name when the base
-- id is unknown); the highest owned id of a family is the one cast.
--
-- Name rules copied from products_src/mf_route_tool/spellscan.lua (not
-- required). The first matching rule wins. NOT_ROTATION spells are listed in
-- the menu but default OFF; combat roles and self buffs default ON.
-- ============================================================================

local follow = require("follow")

local spells = {}
-- 3.27.0: a family is named in ENGLISH (L.name_of by spell id on a Korean client) so the
-- rotations, roles and saved box ids are the same in both languages; fam.display is the client's name.
spells.LOC = require("locale")

local WAIT_SEC = 5.0
local SCAN_GAP = 60.0

-- Buffs worth maintaining; exclusive groups keep only the first enabled one.
local BUFF_RULES = {
    { "^Aspect of ", "aspect" }, { "^Seal of ", "seal" },
    { "^Greater Blessing of ", "blessing" }, { "^Blessing of ", "blessing" },
    { "^Trueshot Aura", false }, { " Aura$", "aura" },
    { "^Frost Armor", "armor" }, { "^Ice Armor", "armor" }, { "^Mage Armor", "armor" },
    { "^Molten Armor", "armor" }, { "^Demon Skin", "armor" }, { "^Demon Armor", "armor" },
    { "^Fel Armor", "armor" },
    { "^Lightning Shield", "elem_shield" }, { "^Water Shield", "elem_shield" },
    { "^Earth Shield", false },
    { "^Power Word: Fortitude", false }, { "^Prayer of Fortitude", false },
    { "^Mark of the Wild", false }, { "^Gift of the Wild", false },
    { "^Arcane Intellect", false }, { "^Arcane Brilliance", false },
    { "^Divine Spirit", false }, { "^Prayer of Spirit", false },
    { "^Inner Fire", false }, { "^Shadow Protection", false }, { "^Prayer of Shadow", false },
    { "^Thorns", false }, { "^Omen of Clarity", false },
    { "^Battle Shout", "shout" }, { "^Commanding Shout", "shout" },
    { "^Righteous Fury", false }, { "^Dampen Magic", "magic_mod" }, { "^Amplify Magic", "magic_mod" },
    { "^Power Word: Shield", false }, { "^Ice Barrier", false }, { "^Mana Shield", false },
    { "^Horn of Winter", false }, { "^Rockbiter Weapon", "imbue" }, { "^Flametongue Weapon", "imbue" },
    { "^Frostbrand Weapon", "imbue" }, { "^Windfury Weapon", "imbue" }, { "^Earthliving Weapon", "imbue" },
    { "^Unending Breath", false }, { "^Detect Invisibility", false }, { "^Soul Link", false },
    { "^Water Breathing", false }, { "^Water Walking", false },
}

-- 2.65.0: "^Blessing of " above also caught these, and BUFF_RULES is read
-- before NOT_ROTATION, so they defaulted ON as self-buffs - a self-cast
-- Blessing of Protection puts Forbearance up and blocks Divine Shield.
local NOT_BUFF = { "^Blessing of Protection", "^Blessing of Freedom", "^Blessing of Sacrifice" }

-- Never fired by the rotation by default (listed, box OFF).
local NOT_ROTATION = {
    "^Conjure ", "^Create ", "^Summon ", "^Teleport", "^Portal", "^Ritual of ",
    "^First Aid", "^Cooking", "^Fishing", "^Mining", "^Herbalism", "^Skinning",
    "^Enchanting", "^Tailoring", "^Blacksmithing", "^Alchemy", "^Leatherworking",
    "^Engineering", "^Jewelcrafting", "^Inscription", "^Smelting", "^Disenchant",
    "^Prospecting", "^Milling", "^Riding", "^Apprentice", "^Journeyman", "^Expert",
    "^Artisan", "^Master ", "^Slow Fall", "^Levitate", "^Detect ", "^Find ", "^Track ",
    "^Sense ", "^Revive ", "^Resurrect", "^Redemption", "^Ancestral Spirit", "^Rebirth",
    "^Drink", "^Food", "^Language", "^Opening", "^Pick Lock", "^Pick Pocket", "^Disarm Trap",
    "^Feed Pet", "^Call Pet", "^Dismiss Pet", "^Tame Beast", "^Beast Lore", "^Eyes of the Beast",
    "^Mend Pet", "^Revive Pet", "^Health Funnel", "^Dark Pact", "^Life Tap",
    "Form$", "^Shapeshift", "^Ghost Wolf", "^Stealth", "^Prowl", "^Vanish", "^Sprint", "^Dash",
    "^Attack$", "^Auto Shot$", "^Throw$", "^Hearthstone", "^Astral Recall",
    "Heal", "^Renew", "^Rejuvenation", "^Regrowth", "^Lifebloom", "^Tranquility",
    "^Flash of Light", "^Holy Light", "^Lay on Hands", "^Prayer of Mending", "^Binding Heal",
    "^Cure ", "^Abolish ", "^Remove ", "^Cleanse", "^Purify", "^Dispel ", "^Mass Dispel",
    "^Polymorph", "^Fear$", "^Howl of Terror", "^Psychic Scream", "^Sap", "^Blind",
    "^Hibernate", "^Banish", "^Seduction", "^Shackle", "^Mind Control", "^Repentance",
    "^Freezing Trap", "^Scare Beast", "^Turn Undead", "^Turn Evil", "^Entangling Roots",
    "^Ice Block", "^Divine Shield", "^Divine Protection", "^Blessing of Protection",
    "^Shield Wall", "^Last Stand", "^Retaliation", "^Evasion", "^Feign Death", "^Blink",
    "^Taunt", "^Growl", "^Mocking Blow", "^Challenging", "^Intimidating Shout", "^Disengage",
    "^Fade", "^Invisibility", "^Soulshatter", "^Hand of ", "^Divine Intervention",
    "^Innervate", "^Evocation", "^Cannibalize", "^Shadowmeld", "^Perception", "^Find Treasure",
    "^Stoneskin", "Totem$", "^Totemic", "^Call of the", "^Lesser Invisibility", "^Bandage",
    "^Defensive Stance", "^Battle Stance", "^Berserker Stance", "^Bloodrage", "^Berserker Rage",
    "^Cold Snap", "^Preparation", "^Readiness", "^Shadowform", "^Distract", "^Feint",
}

local INTERRUPT = {
    "^Counterspell$", "^Kick$", "^Pummel$", "^Shield Bash$", "^Spell Lock$", "^Wind Shear$",
    "^Mind Freeze$", "^Rebuke$", "^Silence$", "^Skull Bash$", "^Muzzle$", "^Earth Shock$",
}
local EXECUTE = {
    "^Execute$", "^Hammer of Wrath$", "^Kill Shot$", "^Shadow Word: Death$", "^Victory Rush$",
}
local FINISHER = {
    "^Eviscerate$", "^Ferocious Bite$", "^Rip$", "^Envenom$", "^Rupture$", "^Maim$",
}
local DOT = {
    "^Corruption$", "^Curse of ", "^Immolate$", "^Siphon Life$", "^Unstable Affliction$",
    "^Shadow Word: Pain$", "^Vampiric Touch$", "^Devouring Plague$", "^Holy Fire$",
    "^Serpent Sting$", "^Viper Sting$", "^Scorpid Sting$", "^Hunter's Mark$",
    "^Moonfire$", "^Insect Swarm$", "^Faerie Fire", "^Rend$", "^Sunder Armor$",
    "^Flame Shock$", "^Garrote$", "^Expose Armor$", "^Judgement of the Crusader$",
}
local COOLDOWN = {
    "^Arcane Power$", "^Combustion$", "^Presence of Mind$", "^Icy Veins$",
    "^Recklessness$", "^Death Wish$", "^Sweeping Strikes$", "^Bestial Wrath$",
    "^Rapid Fire$", "^Avenging Wrath$", "^Elemental Mastery$", "^Inner Focus$",
    "^Power Infusion$", "^Adrenaline Rush$", "^Blade Flurry$", "^Cold Blood$",
    "^Bloodlust$", "^Heroism$", "^Shamanistic Rage$", "^Amplify Curse$",
    "^Water Elemental$", "^Feral Spirit$", "^Force of Nature$", "^Tiger's Fury$",
}
local AOE_PATTERNS = {
    "Explosion", "Blizzard", "Flamestrike", "Rain of ", "Hellfire", "^Cleave", "^Whirlwind",
    "^Multi%-Shot", "^Volley", "^Fan of Knives", "^Consecration", "^Holy Nova", "^Hurricane",
    "^Chain Lightning", "^Fire Nova", "^Swipe", "^Thunder Clap", "^Demoralizing Shout",
    "^Demoralizing Roar", "^Seed of Corruption", "^Blast Wave", "^Cone of Cold", "^Frost Nova",
    "^Dragon's Breath", "^Shadowfury", "^Mind Sear", "^Starfall", "^Death and Decay",
    "^Divine Storm", "^Bladestorm", "^Shockwave", "^Holy Wrath",
}
-- Healing spells (the Heal role, 1.1.0). Checked before NOT_ROTATION, which
-- would otherwise list them as "none". Kinds: shield, hot, direct.
local HEALS = {
    { "^Power Word: Shield$", "shield" },
    { "^Renew$", "hot" }, { "^Rejuvenation$", "hot" }, { "^Regrowth$", "hot" },
    { "^Lifebloom$", "hot" }, { "^Riptide$", "hot" }, { "^Earth Shield$", "hot" },
    { "^Flash Heal$", "direct" }, { "^Greater Heal$", "direct" }, { "^Heal$", "direct" },
    { "^Lesser Heal$", "direct" }, { "^Binding Heal$", "direct" }, { "^Prayer of Mending$", "direct" },
    { "^Flash of Light$", "direct" }, { "^Holy Light$", "direct" }, { "^Holy Shock$", "direct" },
    { "^Healing Touch$", "direct" }, { "^Nourish$", "direct" }, { "^Swiftmend$", "direct" },
    { "^Healing Wave$", "direct" }, { "^Lesser Healing Wave$", "direct" }, { "^Chain Heal$", "direct" },
}

-- Racial actives by name: "offensive" ones join the cooldown role, the rest
-- are listed with their box off.
local RACIALS = {
    ["Blood Fury"] = "offensive", ["Berserking"] = "offensive", ["Ancestral Call"] = "offensive",
    ["Fireblood"] = "offensive", ["Rocket Barrage"] = "offensive", ["Bag of Tricks"] = "offensive",
    ["Light's Judgment"] = "offensive", ["Arcane Torrent"] = "mana", ["Mana Tap"] = "mana_tap",
    ["Gift of the Naaru"] = "heal", ["Regeneratin'"] = "heal",
    ["Stoneform"] = "free_cc", ["Will of the Forsaken"] = "free_cc",
    ["Escape Artist"] = "free_cc", ["Every Man for Himself"] = "free_cc",
    ["War Stomp"] = "aoe_stun", ["Arcane Pulse"] = "aoe_stun", ["Bull Rush"] = "aoe_stun",
}

-- Auto BG 2.0.0: battleground utility the PvP rotations use - listed with
-- their box ON even where a PvE rule above would turn them off (totems,
-- Purge, Nature's Swiftness, Elemental Mastery).
local PVP_ON = {
    ["Earthbind Totem"] = "utility", ["Tremor Totem"] = "utility", ["Grounding Totem"] = "utility",
    ["Windfury Totem"] = "utility", ["Strength of Earth Totem"] = "utility",
    ["Shamanistic Rage"] = "cooldown", ["Stormstrike"] = "strike",
    ["Totemic Recall"] = "utility", ["Purge"] = "utility", ["Nature's Swiftness"] = "cooldown",
    ["Elemental Mastery"] = "cooldown", ["Frost Shock"] = "utility",
    ["Heroism"] = "cooldown", ["Bloodlust"] = "cooldown",
    ["Earth Elemental Totem"] = "cooldown", ["Fire Elemental Totem"] = "cooldown",
    ["Wrath of Air Totem"] = "utility", ["Totem of Wrath"] = "utility", ["Gift of the Naaru"] = "heal",
    -- 2.13.3: the water slot (rot_shaman_elemental: poisons, then mana)
    ["Poison Cleansing Totem"] = "utility", ["Mana Spring Totem"] = "utility",
    ["Searing Totem"] = "utility",                -- 2.36.0: the fire slot without Totem of Wrath
    -- 2.51.0 (user's totem matrix): Fire Resistance takes the fire slot against a
    -- Mage / Warlock burst. Without an entry here it gets no Spells-tab box and is
    -- never cast at all - the same reason Searing Totem needed one in 2.36.0.
    ["Fire Resistance Totem"] = "utility",
    -- 2.27.0: the class totems (rot_shaman_elemental CLASS_TOTEMS)
    ["Stoneskin Totem"] = "utility", ["Windwall Totem"] = "utility", ["Frost Resistance Totem"] = "utility",
    -- 2.13.6: Ghost Wolf (the melee disengage) and Water Shield (low mana)
    ["Ghost Wolf"] = "utility", ["Water Shield"] = "utility",
    -- 3.26.0 (Enhancement PvP): cleansing totem / self cures, the defensive shield swap
    ["Disease Cleansing Totem"] = "utility", ["Cure Poison"] = "utility", ["Cure Disease"] = "utility",
    ["Cure Toxins"] = "utility", ["Earth Shield"] = "utility",
    -- 2.2.4: never Grace of Air (the user's choice) - its box defaults off
    ["Grace of Air Totem"] = false,
    -- 2.3.9: the Mage rotation (rot_mage_arcane) - on although PvE rules turn them off
    ["Evocation"] = "utility", ["Cold Snap"] = "cooldown", ["Arcane Intellect"] = "utility",
    -- 3.12.0 (Forever Mage PvP): Polymorph (an off-target healer / second melee) and Blink
    -- (out of a stun or root) - both are on the never-in-rotation list for PvE
    ["Polymorph"] = "utility", ["Blink"] = "defensive",
    -- 2.31.0: the class rotations (rot_classes.lua, from Desktop\BG rotation_*.lua) - stances,
    -- forms, class utility and the emergency defensives (pvp_rot H.emergency), ON
    ["Battle Stance"] = "form", ["Berserker Stance"] = "form", ["Defensive Stance"] = "form",
    ["Cat Form"] = "form", ["Bear Form"] = "form", ["Dire Bear Form"] = "form", ["Moonkin Form"] = "form",
    ["Shadowform"] = "form", ["Bloodrage"] = "utility", ["Berserker Rage"] = "utility",
    ["Life Tap"] = "utility", ["Call Pet"] = "utility", ["Mend Pet"] = "utility", ["Psychic Scream"] = "utility",
    ["Last Stand"] = "defensive", ["Shield Wall"] = "defensive", ["Divine Shield"] = "defensive",
    ["Lay on Hands"] = "defensive", ["Feign Death"] = "defensive", ["Evasion"] = "defensive",
    ["Cloak of Shadows"] = "defensive", ["Desperate Prayer"] = "defensive", ["Ice Block"] = "defensive",
    ["Barkskin"] = "defensive", ["Frenzied Regeneration"] = "defensive",
}

-- Rotation order of the damage roles.
spells.ROLE_ORDER = { "interrupt", "execute", "cooldown", "finisher", "dot", "aoe", "strike", "filler" }

-- 2.11.0: Spells tab sections for a Shaman. Role stays the rotation's job;
-- this is only how the rows are drawn.
spells.SHAMAN_GROUPS = {
    "Totems", "DPS Spells", "Healing Spells", "Interrupt Spells", "Utility Spells", "Racials",
}
local player_class = nil

local function shaman_group(fam)
    local n = fam.name or ""
    if RACIALS[n] or fam.role == "racial" then return "Racials" end
    if n:find("Totem", 1, true) or n == "Totemic Recall" or n:find("^Call of the") then return "Totems" end
    if fam.role == "interrupt" or n == "Earth Shock" or n == "Wind Shear" then return "Interrupt Spells" end
    if fam.role == "heal" or fam.heal then return "Healing Spells" end
    if n == "Frost Shock" or n == "Flame Shock" then return "DPS Spells" end
    if fam.role == "utility" or fam.role == "buff" or fam.role == "none" or n == "Nature's Swiftness" or n == "Purge" then
        return "Utility Spells"
    end
    return "DPS Spells"
end

local families = {}        -- list, sorted by name
local by_key = {}          -- key -> family (kept across rescans: the checkbox lives on)
local first_tick = nil
local last_scan = -1e9
local last_level = nil
local want_rescan = false
local generation = 0
local rotation_rows, view_generation, view_class, view_spec = {}, -1, nil, nil

local function safe(fn)
    local ok, r = pcall(fn)
    if ok then return r end
    return nil
end

local function any_match(name, patterns)
    for i = 1, #patterns do
        if string.find(name, patterns[i]) then return true end
    end
    return false
end

local function buff_group(name)
    for i = 1, #BUFF_RULES do
        if string.find(name, BUFF_RULES[i][1]) then return true, BUFF_RULES[i][2] or nil end
    end
    return false, nil
end

local function is_passive(id)
    -- SPELL_ATTR0_PASSIVE (0x40) in attribute word 0.
    return safe(function() return core.spell_book.spell_has_attribute(id, 0, 0x40) end) == true
end

local function base_cd_ms(id)
    local info = safe(function() return core.spell_book.get_spell_base_cooldown(id) end)
    if type(info) == "table" and type(info.cooldown_ms) == "number" then return info.cooldown_ms end
    return 0
end

-- 3.21.0: racials whose box starts ON (see EXTRA_IDS below)
local ON_IDS = { [1259817] = "cooldown", [20589] = "racial" }

---Role and default box state for a family. First matching rule wins.
local function classify(fam)
    local n = fam.name
    for _, rid in ipairs(fam.ranks or {}) do
        if ON_IDS[rid] then return ON_IDS[rid], true end         -- 3.21.0: Eureka! / Escape Artist on
    end
    if PVP_ON[n] then return PVP_ON[n], true end
    if PVP_ON[n] == false then return "none", false end
    for i = 1, #HEALS do
        if string.find(n, HEALS[i][1]) then
            fam.heal = HEALS[i][2]
            return "heal", true
        end
    end
    local racial = RACIALS[n]
    if racial then
        if racial == "offensive" then return "cooldown", true end
        return "racial", false
    end
    if any_match(n, NOT_BUFF) then return "none", false end
    local is_buff, group = buff_group(n)
    if is_buff then
        fam.group = group
        return "buff", true
    end
    if any_match(n, NOT_ROTATION) then return "none", false end
    if any_match(n, INTERRUPT) then return "interrupt", true end
    if any_match(n, EXECUTE) then return "execute", true end
    if any_match(n, FINISHER) then return "finisher", true end
    if any_match(n, DOT) then return "dot", true end
    if any_match(n, COOLDOWN) then return "cooldown", true end
    if fam.position_cast or any_match(n, AOE_PATTERNS) then return "aoe", true end
    if base_cd_ms(fam.id) >= 2000 then return "strike", true end
    return "filler", true
end

-- TBC SPELL DATABASE: this class's whole spell list and the race's racials
-- for this class (data/tbc_spells, generated by tools/gen_tbc_spells.py: Mage
-- conjures and Shaman totems included) are asked about too, so the list holds
-- every spell the character knows even when get_spells() leaves one out.
-- probe.lua loads the class file and racial table once and keeps only the ids.
local function tbc_ids()
    local ok, probe = pcall(require, "data/tbc_spells/probe")
    if not ok or type(probe) ~= "table" or type(probe.ids) ~= "function" then return nil end
    local me = follow.me()
    if not me then return nil end
    return probe.ids(safe(function() return me:get_class() end), safe(function() return me:get_race_id() end))
end

-- 3.21.0 (user 2026-12-13: "Always use Racials during combat ... Eureka! spellID: 1259817 ... Escape
-- Artist spellid: 20589"): asked about by id on every scan (data/tbc_spells is shared with the frozen
-- products and is not edited), and their boxes start ON.
local EXTRA_IDS = { 1259817, 20589 }

local function scan()
    local raw = safe(function() return core.spell_book.get_spells() end)
    if type(raw) ~= "table" then return end
    local cand, in_cand = {}, {}
    for _, id in pairs(raw) do
        id = tonumber(id)
        if id and not in_cand[id] then in_cand[id] = true; cand[#cand + 1] = id end
    end
    for i = 1, #EXTRA_IDS do
        local id = EXTRA_IDS[i]
        if not in_cand[id] then in_cand[id] = true; cand[#cand + 1] = id end
    end
    local tids = tbc_ids()
    if tids then
        for i = 1, #tids do
            local id = tids[i]
            if not in_cand[id] then in_cand[id] = true; cand[#cand + 1] = id end
        end
    end
    local seen = {}
    for i = 1, #cand do
        local id = cand[i]
        if id and id > 0 and safe(function() return core.spell_book.is_spell_learned(id) end) == true then
            local cname = safe(function() return core.spell_book.get_spell_name(id) end)
            if type(cname) == "string" and cname ~= "" and not string.find(cname, "^Spell %d") then
                local name = spells.LOC.name_of(id, cname)
                -- HIGHEST RANK ONLY (1.4.1): one family per spell NAME. Grouping
                -- by base id listed every rank on clients where each rank is its
                -- own base (Frostbolt 1..14 as fourteen rows). Every learned rank
                -- is kept in fam.ranks (aura checks); the highest id - the
                -- highest rank, ids rise with the rank - is the one cast and shown.
                local key = "n" .. name
                local fam = seen[key]
                if not fam then
                    fam = by_key[key] or { key = key }
                    fam.name, fam.ranks, fam.id = name, {}, 0
                    seen[key] = fam
                end
                fam.ranks[#fam.ranks + 1] = id
                if id > fam.id then fam.id, fam.display = id, cname end
            end
        end
    end
    local list = {}
    for key, fam in pairs(seen) do
        table.sort(fam.ranks)
        -- the enable box keeps its old id: the base of the lowest rank
        if not fam.base then
            local b = safe(function() return core.spell_book.get_base_spell_id(fam.ranks[1]) end)
            fam.base = (type(b) == "number" and b > 0) and b or nil
        end
        fam.rank_count = #fam.ranks
        fam.position_cast = safe(function() return core.spell_book.is_spell_position_cast(fam.id) end) == true
        fam.passive = is_passive(fam.id)
        if not fam.passive then
            fam.role, fam.default_on = classify(fam)
            if not fam.box then
                local box_id = "auto_bg_sp_" .. tostring(fam.base or fam.name)
                fam.box = safe(function() return core.menu.checkbox(fam.default_on, box_id) end)
            end
            by_key[key] = fam
            list[#list + 1] = fam
        end
    end
    table.sort(list, function(a, b) return a.name < b.name end)
    families = list
    generation = generation + 1
end

---Every update tick.
function spells.tick(now)
    if not first_tick then first_tick = now end
    if now - first_tick < WAIT_SEC then return end
    local me = follow.me()
    local level = me and safe(function() return me:get_level() end) or nil
    local cid, sp = require("spec").get(me, now)
    if type(cid) == "number" then player_class = cid end
    if cid ~= view_class or sp ~= view_spec or want_rescan or (level and level ~= last_level) or (now - last_scan) >= SCAN_GAP or last_scan < 0 then
        want_rescan = false
        last_level = level or last_level
        last_scan = now
        scan()
    end
    -- Refresh in the update callback only; rendering reads cached Lua tables.
    if generation ~= view_generation or cid ~= view_class or sp ~= view_spec then
        rotation_rows = {}
        local H = require("pvp_rot")
        for _, fam in ipairs(families) do
            if H.spell_used(fam, cid, sp) then rotation_rows[#rotation_rows + 1] = fam end
        end
        view_generation, view_class, view_spec = generation, cid, sp
    end

end

function spells.request_rescan() want_rescan = true end

---Families for the menu (cached list, rebuilt on scan).
function spells.rows() return families end
function spells.rotation_rows() return rotation_rows end

function spells.generation() return generation end

---Is this family's box ticked?
function spells.enabled(fam)
    if not fam or not fam.box then return false end
    local ok, on = pcall(function() return fam.box:get_state() end)
    if ok and type(on) == "boolean" then return on end
    return fam.default_on == true
end

---1.4.0: flip a family's enable box (window spell toggles). Returns the new state.
function spells.toggle(key)
    local fam = by_key[key]
    if not fam or not fam.box then return nil end
    local on = not spells.enabled(fam)
    pcall(function() fam.box:set(on) end)
    return on
end

---Shaman Spells-tab sections, or nil (other classes keep one list).
function spells.sections()
    if player_class ~= 7 then return nil end
    local buckets = {}
    for i = 1, #spells.SHAMAN_GROUPS do buckets[spells.SHAMAN_GROUPS[i]] = {} end
    for i = 1, #rotation_rows do
        local g = shaman_group(rotation_rows[i])
        local b = buckets[g] or buckets["Utility Spells"]
        b[#b + 1] = rotation_rows[i]
    end
    local out = {}
    for i = 1, #spells.SHAMAN_GROUPS do
        local rows = buckets[spells.SHAMAN_GROUPS[i]]
        if rows and #rows > 0 then out[#out + 1] = { title = spells.SHAMAN_GROUPS[i], rows = rows } end
    end
    return out
end

---Families of one role, in name order.
function spells.of_role(role)
    local out = {}
    for i = 1, #families do
        if families[i].role == role then out[#out + 1] = families[i] end
    end
    return out
end

---Case-insensitive family name match -> best-rank id and the family, or nil.
function spells.find_name(wanted)
    if type(wanted) ~= "string" or wanted == "" then return nil end
    local w = string.lower(wanted)
    for i = 1, #families do
        if string.lower(families[i].name) == w then return families[i].id, families[i] end
    end
    return nil
end

spells._classify = classify                -- read by the tests (2.65.0)
return spells
