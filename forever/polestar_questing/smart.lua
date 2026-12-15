-- ============================================================================
-- Master Farmer - Polestar Questing
-- Smart rotation - built from the spells ticked in the Spells tab
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================
-- WHAT THIS IS (2.64.0)
--   The Spells tab lists every class spell the character knows, from
--   data/class_spells.lua filtered by the spellbook scan, plus the race's
--   castable racials. This file turns the ticked ones into the rotation, the
--   same for every class, driven by each spell's role:
--
--     combat, one action per call, highest first:
--       heal -> defensive -> interrupt (target, then any caster in the pack)
--       -> racials -> in-combat buffs (seal, shields, forms, stances)
--       -> resource -> opener -> execute -> control -> debuffs / DoTs
--       -> totems -> cooldowns -> AoE -> finishers -> damage -> filler
--
--     upkeep (in AND out of combat): every ticked buff, aura, armor, form,
--     stance, weapon imbue and - out of combat - the pet.
--
--   Within a role the class list's order is the priority. Spells that
--   cannot coexist share a group (one aura, one seal, one armor...) and only
--   the first ticked, known member of a group is used.
--
-- NON-BLOCKING
--   Nothing here waits. A call casts at most one spell and returns; the
--   caller's cascade (Rotation Only, grinding, questing) keeps its tick. A
--   spell that fails is set aside for FAIL_GAP so the next call falls
--   through to the next one instead of hammering it. Cast-time spells:
--     * Rotation Only - the player steers, so they are skipped while moving
--       and the bot never stops, turns or holds the character.
--     * Grinding / Questing - movement.prepare_cast holds the walker for the
--       cast, exactly as the mage rotation did.
-- ============================================================================

---@type izi_api
local izi = require("common/izi_sdk")

---@type enums
local enums = require("common/enums")

local spellbook = require("spellbook")
local picks = require("picks")
local auras = require("auras")
local range = require("spell_range")
local state = require("state")
local catalog = require("data/class_spells")
local castpct = require("castpct")      -- 2026-12-10: Defensive Spell Cast % (per-spell Health / Mana %)
local spellcheck = require("spellcheck")   -- 2.246.0: spell_helper gate on every cast
local why_not = {}          -- 2.251.0: spell name -> why try() passed it over (diagnostic)
local swing_press = {}      -- 1.9.2: next-swing ability -> izi.now() of its last press (swingtimer)
-- READY TIMING (2.253.0): a spell waits - without the 1.5 s fail gap - for
-- its resource and the global cooldown, and fires on the first tick both
-- are there. The 03:33 Rogue log showed Sinister Strike tried every ~1.65 s
-- (FAIL_GAP 1.5 + a tick): energy-short attempts were refused and the spell
-- then sat out 1.5 s even after the energy was back.
local POWER_NAMES = { [0] = "mana", [1] = "rage", [2] = "focus", [3] = "energy", [6] = "runic power" }
-- 2.254.0: only these are pooled. Type 4 is COMBO POINTS - a finisher lists
-- "5" there, and Slice and Dice / Eviscerate waited for 5 points (03:38 log);
-- the finisher rules own combo points.
local GCD_LATENCY = 0.30     -- s after a GCD cast before the next GCD spell is tried
local last_gcd_cast = -1e9
local stuck_direct = nil     -- 2.254.0: id the spell queue failed to send - cast directly next
-- 2.252.0: pcall that keeps both return values (izi's ok, reason)
local function safe2(fn)
    local ok, a, b = pcall(fn)
    if ok then return a, b end
    return nil, tostring(a)
end
local racial_data = require("data/racials")

local smart = {}

local FAIL_GAP = 0.3          -- seconds a failed spell is skipped (1.2.64: was 1.5 - three refused spells = 3 s of nothing at a fight's start)
local BUFF_FAIL_GAP = 8.0     -- a buff that failed (no reagent, no rage...) waits longer
local UPKEEP_GAP = 1.0        -- seconds between two buff casts
local SEAL_REACH = 8
local SEAL_LATCH = 3.0

local function safe(fn, ...)
    local ok, r = pcall(fn, ...)
    if ok then
        return r
    end
    -- 0.1.34 (audit API-03): reported once per site (errsite.lua), no longer swallowed
    local okr, es = pcall(require, "errsite")
    if okr and type(es) == "table" then es.report("smart", r) end
    return nil
end

-- Lazy modules: each of these requires something that sits above this file in
-- the load order, or is not needed until the first fight.
local mods = {}
local function mod(name)
    local m = mods[name]
    if m then return m end
    local ok, r = pcall(require, name)
    if ok and type(r) == "table" then
        mods[name] = r
        return r
    end
    return nil
end


-- Flight-recorder probe (2.68.0). Free unless the Crash Recorder box is ticked:
-- then each one is a disk line, and the last line before a crash names the
-- native call the game died in.
local probe_el = nil
local function xprobe(tag)
    if probe_el == nil then
        local ok, m = pcall(require, "errorlog")
        probe_el = (ok and type(m) == "table" and type(m.probe) == "function") and m or false
    end
    if probe_el then
        pcall(probe_el.probe, tag)
    end
end

local function mark_dirty()
    local s = mod("settings")
    if s and type(s.mark_dirty) == "function" then
        pcall(s.mark_dirty)
    end
end

-- ============================================================================
-- SETTINGS (Spells tab sliders)
-- ============================================================================
local function slider(key, fallback)
    local gui = mod("gui")
    if gui and type(gui.slider) == "function" then
        local v = gui.slider(key, fallback)
        if type(v) == "number" then
            return v
        end
    end
    return fallback
end

local function rotation_only()
    local gui = mod("gui")
    return gui ~= nil and type(gui.is_on) == "function" and gui.is_on("rotation_only") == true
end

-- ============================================================================
-- THE LIST - catalog entries this character knows, rebuilt after each scan
-- ============================================================================
local SELF_ROLES = {
    buff = true, cbuff = true, form = true, seal = true, imbue = true, pet = true,
    petheal = true, heal = true, defensive = true, resource = true, cooldown = true,
    totem = true, control = true,
}

-- Channelled spells hold the walker for the whole channel.
-- 2.293.0: abilities that replace the next melee swing (see try)
local NEXT_SWING = { ["Heroic Strike"] = true, ["Cleave"] = true, ["Maul"] = true, ["Raptor Strike"] = true }

local CHANNEL = {
    ["Mind Flay"] = true, ["Drain Life"] = true, ["Drain Soul"] = true,
    ["Arcane Missiles"] = true, ["Evocation"] = true, ["Health Funnel"] = true,
    ["Blizzard"] = true, ["Rain of Fire"] = true, ["Hurricane"] = true,
    ["Starshards"] = true,
    ["Mend Pet"] = true,          -- 2.284.0: 5 s channel (was cast on the move)
}
-- 1.9.2: a channel's real length where it is not the generic 3 s (Blizzard: 8 s)
local CHANNEL_S = { ["Blizzard"] = 8.0 }
local function channel_seconds(name) return CHANNEL_S[name] or 3.0 end

-- Forms and stances, for "which one am I in" and for the spells that need one.
local FORM_OF = {
    ["Cat Form"] = "cat", ["Bear Form"] = "bear", ["Dire Bear Form"] = "bear",
    ["Moonkin Form"] = "moonkin", ["Tree of Life"] = "tree",
    ["Travel Form"] = "travel", ["Aquatic Form"] = "travel",
    ["Flight Form"] = "travel", ["Swift Flight Form"] = "travel",
}
local STANCE_OF = { ["Battle Stance"] = "battle", ["Defensive Stance"] = "defensive", ["Berserker Stance"] = "berserker" }
-- 2.296.0: the stance by spell id (bar info on modern clients, the aura) and
-- by the class-global form id get_shapeshift_form_id answers (17/18/19).
local STANCE_BY_SPELL = { [2457] = "battle", [71] = "defensive", [2458] = "berserker" }
local STANCE_BY_FORM_ID = { [17] = "battle", [18] = "defensive", [19] = "berserker" }

local built = { scan = -1, class = nil, race = nil, list = {}, by_role = {}, rows = {}, groups = {} }
local spell_cache = {}         -- best-rank id -> izi spell

-- "Other known spells" (2.194.0): never listed, they are not abilities to tick.
-- PET UTILITY (2.225.0): a ticked "other" spell is cast on cooldown in every
-- fight (racials.lua), so Feed Pet went off every second at the hunter's
-- target. Pet care is pets.lua's job; these are never fight spells.
local OTHER_SKIP = { ["Comprehend Scroll"] = true,      -- 1.2.174: comprehend.lua casts it, on scrolls only
    ["Attack"] = true, ["Auto Shot"] = true, ["Shoot"] = true,
    ["Feed Pet"] = true, ["Dismiss Pet"] = true, ["Tame Beast"] = true, ["Beast Training"] = true,
    ["Call Pet"] = true, ["Revive Pet"] = true, ["Mend Pet"] = true,
    -- UTILITY (2.240.0): a ticked one went off in every fight - Conjure Mana
    -- Agate 106 times in one session, ahead of Frostbolt. Blink or a Teleport
    -- ticked here would have fired mid-fight, Polymorph on the target itself.
    ["Blink"] = true, ["Slow Fall"] = true, ["Polymorph"] = true, ["Amplify Magic"] = true,
    ["Dampen Magic"] = true, ["Remove Lesser Curse"] = true, ["Remove Curse"] = true,
    ["Arcane Brilliance"] = true, ["Arcane Intellect"] = true, ["Evocation"] = true,
    ["Hearthstone"] = true, ["Unstuck"] = true,
    -- 1.2.66 (user): Ghost Wolf is the shaman's MOUNT (movement/mount.lua casts it for travel) and never a fight spell; a
    -- ticked "other" spell is cast on cooldown in every fight. The shaman's totem utilities and cures are not fight spells either.
    ["Ghost Wolf"] = true, ["Call of the Elements"] = true, ["Totemic Recall"] = true, ["Cure Poison"] = true,
    ["Cure Disease"] = true }
-- ...and every spell whose name starts with one of these (item makers,
-- travel, gathering trackers, rituals).
local OTHER_SKIP_PREFIX = { "Conjure ", "Teleport", "Portal", "Create ", "Find ", "Ritual of ", "Track " }
-- 2.303.0: USABLE SPELLS ONLY. WoW Forever answers is_usable_spell true for
-- passives, so the daaa22 13:19 scan listed Armor Proficiency, Block, Dodge,
-- Parry, Languages, Engineering Specialization, Expansive Mind, Mining and
-- Smelting. Passives, weapon / armor skills, languages and professions (a
-- crafting window, not a fight spell) are never listed.
local NOT_A_SPELL = {
    ["Block"] = true, ["Dodge"] = true, ["Parry"] = true, ["Languages"] = true, ["Dual Wield"] = true,
    ["Expansive Mind"] = true, ["Eureka!"] = false, ["Defense"] = true, ["Unarmed"] = true,
    ["Plate Mail"] = true, ["Mail"] = true, ["Leather"] = true, ["Cloth"] = true, ["Shield"] = true,
    ["Wands"] = true, ["Bows"] = true, ["Guns"] = true, ["Crossbows"] = true, ["Thrown"] = true,
    ["Daggers"] = true, ["Fist Weapons"] = true, ["Staves"] = true, ["Polearms"] = true,
    ["One-Handed Swords"] = true, ["Two-Handed Swords"] = true, ["One-Handed Axes"] = true,
    ["Two-Handed Axes"] = true, ["One-Handed Maces"] = true, ["Two-Handed Maces"] = true,
    ["Swords"] = true, ["Axes"] = true, ["Maces"] = true,
    ["Mining"] = true, ["Smelting"] = true, ["Herbalism"] = true, ["Skinning"] = true, ["Fishing"] = true,
    ["Cooking"] = true, ["First Aid"] = true, ["Tailoring"] = true, ["Leatherworking"] = true,
    ["Blacksmithing"] = true, ["Alchemy"] = true, ["Enchanting"] = true, ["Engineering"] = true,
    ["Jewelcrafting"] = true, ["Inscription"] = true, ["Disenchant"] = true, ["Prospecting"] = true,
    ["Milling"] = true, ["Basic Campfire"] = true, ["Survey"] = true, ["Archaeology"] = true,
    ["Diplomacy"] = true, ["The Human Spirit"] = true, ["Every Man for Himself"] = false,
    -- 1.2.66 (user: "remove spells from the spells tab that aren't castable"): passives and gathering skills the Forever client
    -- answers is_usable_spell true for (Spells tab, "Other known spells")
    ["Ancestral Knowledge"] = true, ["Artisan's Precision"] = true, ["Bait and Tackle"] = true, ["Big Game Hunter"] = true,
    ["Gardening"] = true, ["Shamanistic Focus"] = true, ["Thundering Strikes"] = true, ["Elemental Devastation"] = true,
    ["Dual Wield Specialization"] = true, ["Toughness"] = true, ["Nature's Guidance"] = true, ["Improved Ghost Wolf"] = true,
}
local NOT_A_SPELL_SUFFIX = { " Proficiency", " Specialization", " Specialisation", " Mastery", " Resistance" }
local NOT_A_SPELL_PREFIX = { "Language", "Apprentice ", "Journeyman ", "Expert ", "Artisan ", "Master " }

local function other_skipped(name)
    if type(name) ~= "string" then return true end
    if OTHER_SKIP[name] then return true end
    if NOT_A_SPELL[name] then return true end
    for i = 1, #NOT_A_SPELL_SUFFIX do
        local x = NOT_A_SPELL_SUFFIX[i]
        if #name > #x and name:sub(-#x) == x then return true end
    end
    for i = 1, #NOT_A_SPELL_PREFIX do
        local x = NOT_A_SPELL_PREFIX[i]
        if name:sub(1, #x) == x then return true end
    end
    for i = 1, #OTHER_SKIP_PREFIX do
        local p = OTHER_SKIP_PREFIX[i]
        if name:sub(1, #p) == p then return true end
    end
    return false
end
smart.NEVER_CAST_OTHER = OTHER_SKIP
smart.other_skipped = other_skipped

--- A passive spell (SPELL_ATTR0_PASSIVE, attribute 0 flag 0x40). A client
--- that does not answer leaves it listed.
local function is_passive(id)
    return safe(function() return core.spell_book.spell_has_attribute(id, 0, 0x40) end) == true
end

-- CASTABLE ONLY (2.196.0). WoW Forever does not answer the passive attribute,
-- and the list showed Armor Proficiency, Dodge, Engineering Specialization,
-- Expansive Mind and Languages - passives. An "other" spell is listed only
-- once core.spell_book.is_usable_spell has said true for one of its ranks
-- (a passive never is; an active one is whenever it could be cast). Sticky
-- for the session, so a spell short of mana at one scan does not drop out.
local seen_usable = {}

local function castable(fam, ranks)
    if seen_usable[fam.name] then return true end
    for k = #ranks, 1, -1 do
        local id = ranks[k]
        if safe(function() return core.spell_book.is_usable_spell(id) end) == true then
            seen_usable[fam.name] = true
            return true
        end
    end
    return false
end

-- One line per change of what the scan found (2.194.0), so a log says which
-- spells the Spells tab has - there was no way to tell a missing spell from a
-- spell the scan never saw.
local book_report = nil

local function report_book(cls, n_class, rows, other_names)
    local racial_names, totem_names = {}, {}
    for i = 1, #rows do
        if rows[i].role == "racial" then racial_names[#racial_names + 1] = rows[i].name end
        if rows[i].role == "totem" then
            totem_names[#totem_names + 1] = rows[i].name .. " (" .. tostring(rows[i].id) .. ")"
        end
    end
    local book_n, fam_n = 0, 0
    if type(spellbook.counts) == "function" then book_n, fam_n = spellbook.counts() end
    local text = string.format("Spells tab: %d class spell(s); racials: %s; other known spells (%d): %s",
        n_class, #racial_names > 0 and table.concat(racial_names, ", ") or "none",
        #other_names, #other_names > 0 and table.concat(other_names, ", ") or "none")
    text = text .. "; learned totems: " .. (#totem_names > 0 and table.concat(totem_names, ", ") or "none")
    if text == book_report then return end
    book_report = text
    require("actlog").console(string.format("[Master Farmer - Polestar Questing] %s (book: %d ids, %d spells, class %s).",
        text, book_n or 0, fam_n or 0, tostring(cls)))
    local el = mod("errorlog")
    if el and type(el.trail) == "function" then
        pcall(el.trail, "spells", "%s (book %d ids, %d spells)", text, book_n or 0, fam_n or 0)
    end
end

local function player_class(player)
    return safe(player.get_class, player)
end

local function default_on(def)
    if def.elemental_on then
        local sh = mod("rotations/shaman")
        return sh and sh.elemental() == true or false
    end
    return def.on ~= false
end

local function build(player)
    if not player or not spellbook.ready() then
        return built
    end
    local cls = player_class(player)
    local race = safe(player.get_race_id, player)
    local scan = type(spellbook.scan_count) == "function" and spellbook.scan_count() or 0
    if built.scan == scan and built.class == cls and built.race == race then
        return built
    end

    local list, by_role, rows, groups = {}, {}, {}, {}
    local row_of = {}
    local defs = catalog.for_class(cls)

    -- Which catalog the character's class id resolved to. Worth a line, because
    -- get_class() reporting the wrong number is indistinguishable from a short
    -- Spells tab otherwise, and a wrong catalog is what puts another class's
    -- abilities on the page.
    if built.class ~= cls then
        require("actlog").console(string.format(
            "[Master Farmer - Polestar Questing] Class %s -> %s spell catalog (%d entries).",
            tostring(cls), tostring(catalog.class_key(cls) or "none"), #defs))
    end
    for i = 1, #defs do
        local def = defs[i]
        local name, role = def[1], def[2]
        local fam = spellbook.family(name)
        -- HARD-CODED ID (2.229.0): a catalog `id = <spell id>` is used when the
        -- scan has no family by that name but the character knows the id
        -- (Eviscerate 2098 for the rogue).
        if not fam and type(def.id) == "number" then
            -- duplicate (audit D1): spell known -> spellbook.id_in_book is the copy to keep
            local known = safe(function() return core.spell_book.is_spell_learned(def.id) end) == true
                or safe(function() return core.spell_book.has_spell(def.id) end) == true
            if known then fam = { id = def.id, ranks = { def.id }, name = name } end
        end
        if fam then
            local ids = (type(fam.ranks) == "table" and #fam.ranks > 0) and fam.ranks or { fam.id }
            if role == "defensive" then castpct.note_default(name, def.hp) end   -- 2026-12-10: its default %
            local e = {
                def = def, name = name, role = role, id = fam.id, ids = ids,
                self = def.self == true or (SELF_ROLES[role] == true and def.enemy ~= true),
                key = name .. "|" .. role,
            }
            list[#list + 1] = e
            local bucket = by_role[role]
            if not bucket then
                bucket = {}
                by_role[role] = bucket
            end
            bucket[#bucket + 1] = e
            if def.g then
                local g = groups[def.g]
                if not g then
                    g = {}
                    groups[def.g] = g
                end
                g[#g + 1] = e
            end
            if not row_of[name] then
                local row = {
                    name = name, role = role, ranks = #ids, id = fam.id, group = def.g,
                    default = default_on(def), tip = def.tip,
                    section = def.sec or catalog.section_of(role),   -- 2026-12-10: Evocation under Defensive Spell Cast %
                    slot = def.slot, purpose = def.purpose,
                }
                row_of[name] = row
                rows[#rows + 1] = row
            end
        end
    end

    -- Racials this race can actually cast.
    local rdefs = racial_data.for_race(race)
    for i = 1, #rdefs do
        local d = rdefs[i]
        local known = false
        for k = 1, #d.ids do
            if spellbook.name_of_id(d.ids[k]) then
                known = true
                break
            end
        end
        if known and not row_of[d.label] then
            local row = { name = d.label, role = "racial", ranks = 1, group = nil,
                default = d.default ~= false, tip = d.tooltip, section = "racial" }
            row_of[d.label] = row
            rows[#rows + 1] = row
        end
    end

    -- EVERY OTHER KNOWN SPELL (2.194.0). The tab showed only this class's
    -- catalog and the listed racials, so a spell the scan found but nobody
    -- catalogued (a WoW Forever racial, say) never appeared. Every remaining
    -- family in the book is listed here, unticked; ticked, racials.lua uses
    -- it on cooldown in a fight. Passive spells, spells the game never
    -- reported usable (2.196.0) and auto attacks are left out.
    local racial_ids = {}
    for i = 1, #(racial_data.list or {}) do
        local ids = racial_data.list[i].ids or {}
        for k = 1, #ids do racial_ids[ids[k]] = true end
    end
    local extra, other_names = {}, {}
    local fams = (type(spellbook.all_families) == "function" and spellbook.all_families()) or {}
    for i = 1, #fams do
        local fam = fams[i]
        local ranks = (type(fam.ranks) == "table" and #fam.ranks > 0) and fam.ranks or { fam.id }
        local is_racial = false
        for k = 1, #ranks do
            if racial_ids[ranks[k]] then is_racial = true break end
        end
        if not is_racial and not row_of[fam.name] and not other_skipped(fam.name) and not is_passive(fam.id)
            and castable(fam, ranks) then
            local desc = safe(function() return core.spell_book.get_spell_description(fam.id) end)
            local tip = (type(desc) == "string" and desc ~= "") and desc
                or "Found in your spell book; not in the class catalog."
            -- DPS OR HEALING (2.242.0), from the spell's own description: a
            -- spell that deals damage is a DPS spell cast at the target, one
            -- that only heals is cast on the player below the heal line. It is
            -- never taken for an AoE spell. Unticked by default either way.
            local use = smart.spell_use(desc)
            local section = (use == "heal" and "other_heal") or (use == "dps" and "other_dps") or "other"
            local row = { name = fam.name, role = section, ranks = #ranks, id = fam.id, group = nil,
                default = false, tip = tip, section = section }
            row_of[fam.name] = row
            rows[#rows + 1] = row
            extra[#extra + 1] = { key = "other:" .. fam.name, label = fam.name,
                kind = use == "heal" and "heal" or "offensive",
                use = use,                     -- 2026-12-06: "dps" / "heal" / other (racials.wants: the pull)
                default = false, extra = true, ids = ranks, tooltip = tip }
            other_names[#other_names + 1] = fam.name
        end
    end
    local rmod = mod("racials")
    if rmod and type(rmod.set_extra) == "function" then
        rmod.set_extra(extra)
    end
    report_book(cls, #list, rows, other_names)

    built = { scan = scan, class = cls, race = race, list = list, by_role = by_role,
        rows = rows, groups = groups }
    spell_cache = {}
    -- 2.274.0: the adaptive rotation's profile for this character (adapt.lua)
    local ad = mod("adapt")
    if ad and type(ad.sync) == "function" then pcall(ad.sync, player, list) end
    return built
end

local function spell_of(e)
    local sp = spell_cache[e.id]
    if sp == nil then
        sp = safe(izi.spell, e.id) or false
        spell_cache[e.id] = sp
    end
    return sp or nil
end

-- ============================================================================
-- ENABLED / GROUPS
-- ============================================================================
--- Ticked in the Spells tab? An untouched spell uses its catalog default.
function smart.is_enabled(name, default)
    local st = picks.state(name)
    if type(st) == "boolean" then
        return st
    end
    return default ~= false
end

local function shaman_imbue_choice(group)
    if group ~= "imbue" or built.class ~= enums.class_id.SHAMAN then return nil end
    local gm = mod("gui")
    if gm and type(gm.shaman_imbue) == "function" then return gm.shaman_imbue() end
end

local function enabled(e)
    local selection = shaman_imbue_choice(e.def.g)
    if selection ~= nil then return selection == e.name end
    return smart.is_enabled(e.name, default_on(e.def))
end

--- The member of a group in use: the first ticked one this character knows.
local function chosen(g)
    local members = built.groups[g]
    if not members then
        return nil
    end
    for i = 1, #members do
        if enabled(members[i]) then
            return members[i]
        end
    end
    return nil
end

local function usable(e)
    if not enabled(e) then
        return false
    end
    if e.def.g and chosen(e.def.g) ~= e then
        return false
    end
    return true
end

-- ============================================================================
-- CONTEXT - one reusable table, reset every call (no per-tick closures)
-- ============================================================================
local P, T, PACK = nil, nil, nil
local memo = {}

local function pct(v)
    if type(v) ~= "number" then return nil end
    if v >= 0 and v <= 1.5 then return v * 100 end
    return v
end

local function health_of(u)
    if not u then return 100 end
    -- 2.306.0 (audit IZI-2): get_health / get_max_health first (exact); then
    -- get_health_percentage as is (1..100, izi_sdk.lua:72). pct()'s 0..1.5
    -- rescale read a unit at 1% as 100% - no execute, no emergency heal.
    local cur, mx = safe(u.get_health, u), safe(u.get_max_health, u)
    if type(cur) == "number" and type(mx) == "number" and mx > 0 then
        return cur / mx * 100
    end
    local v = safe(u.get_health_percentage, u)
    if type(v) == "number" and v == v then return v end
    return 100
end

local c = {}
--- 0.1.49: the player and the target this rotation pass works on (ice_lance.lua reads auras, casts and hostility).
function c.player() return P end
function c.target() return T end
function c.elemental()
    if built.class ~= enums.class_id.SHAMAN then return false end
    local sh = mod("rotations/shaman")
    return sh and sh.elemental() == true or false
end

function c.hp()
    if memo.hp == nil then memo.hp = health_of(P) end
    return memo.hp
end

function c.thp()
    if memo.thp == nil then memo.thp = T and health_of(T) or 100 end
    return memo.thp
end

function c.mana()
    if memo.mana == nil then
        -- power.lua (2.202.0): izi first, native get_power (mana 0) as fallback.
        local pw = mod("power")
        local v = pw and pw.mana_pct(P) or pct(safe(P.mana_pct, P)) or 100
        memo.mana = v
    end
    return memo.mana
end

function c.rage()
    if memo.rage == nil then
        local r = safe(P.rage_current, P)
        if type(r) ~= "number" then
            local pt = enums.power_type and enums.power_type.RAGE
            r = type(pt) == "number" and safe(P.power_current, P, pt) or nil
        end
        memo.rage = type(r) == "number" and r or 0
    end
    return memo.rage
end

--- 2.303.0: how many OTHER ticked, known melee / damage specials this
--- character has (Overpower, Mortal Strike, Shield Slam, Sinister Strike...).
--- A resource dump (Heroic Strike, Cleave, Maul) keeps its high threshold
--- only when there is something to save the resource for; at level 6 a
--- warrior has none, rage never reached 50, and Heroic Strike - the only
--- damage special - was never cast (daaa22 13:19 session, 30+ fights).
local DUMP_NAMES = { ["Heroic Strike"] = true, ["Cleave"] = true, ["Maul"] = true, ["Slam"] = true }
function c.specials()
    if memo.specials == nil then
        local n = 0
        local list = built.by_role.damage or {}
        for i = 1, #list do
            local e = list[i]
            if not DUMP_NAMES[e.name] and e.def.either ~= true and e.def.melee == true and usable(e) then
                n = n + 1
            end
        end
        memo.specials = n
    end
    return memo.specials
end

function c.cp()
    if memo.cp == nil then
        local n = safe(P.combo_points_current, P)
        if type(n) ~= "number" then n = safe(P.get_combo_points_target, P) end
        memo.cp = type(n) == "number" and n or 0
    end
    return memo.cp
end

function c.dist()
    if memo.dist == nil then
        memo.dist = T and (safe(P.distance_to, P, T) or 99) or 99
    end
    return memo.dist
end

--- 1.8.5: is the target in the cone in front of the player for spell `id`?
--- spell_helper:is_spell_within_angle (spellcheck.within_angle) first; when
--- that cannot answer, the player's facing (get_rotation) against the bearing
--- to the target, within `half_deg` degrees either side (30 when not given;
--- 1.20.2: Cone of Cold passes 45 - its 90 degree arc).
function c.facing(id, half_deg)
    if not T then return false end
    local cp, tp = safe(P.get_position, P), safe(T.get_position, T)
    if not cp or not tp then return false end
    local v = spellcheck.within_angle(id, P, T, cp, tp)
    if v ~= nil then return v == true end
    local rot = tonumber(safe(P.get_rotation, P))
    if not rot then return false end
    local bearing = math.atan2(tp.y - cp.y, tp.x - cp.x)
    local diff = math.abs(((bearing - rot + math.pi) % (2 * math.pi)) - math.pi)
    return diff <= math.rad(tonumber(half_deg) or 30)          -- 1.20.2: the spell's half arc (Cone of Cold 45)
end

function c.in_combat()
    if memo.combat == nil then memo.combat = safe(P.is_in_combat, P) == true end
    return memo.combat
end

--- 2.276.0: is the target moving (a fleeing mob)?
function c.tmoving()
    if memo.tmoving == nil then memo.tmoving = T ~= nil and safe(T.is_moving, T) == true end
    return memo.tmoving
end

--- 1.2.56: is the target a caster - it has a mana pool (get_max_power MANA > 0) or is casting right now? A caster is
--- shot with Lightning Bolt even next to the player (a melee caster is a healer / bolt thrower, not a bruiser).
function c.tcaster()
    if memo.tcaster == nil then
        local v = false
        if T then
            if safe(T.is_casting_spell, T) == true or safe(T.is_channeling_or_casting, T) == true then
                v = true
            else
                local pt = enums.power_type and enums.power_type.MANA
                local m = type(pt) == "number" and safe(T.get_max_power, T, pt) or nil
                v = type(m) == "number" and m > 0
            end
        end
        memo.tcaster = v
    end
    return memo.tcaster
end

--- 1.2.56: is the target running away? Its distance from the (standing) player grows at FLEE_SPEED yd/s or more while it
--- moves; the flag then holds FLEE_HOLD s. Sampled whenever a spell condition asks (the Lightning Bolt rule asks every tick).
local FLEE_SPEED, FLEE_HOLD = 2.5, 2.5
local flee_mem = { guid = nil, d = 0, t = 0, on_until = 0 }
function c.tfleeing()
    if memo.tflee ~= nil then return memo.tflee end
    local v = false
    if T and safe(T.is_moving, T) == true then
        local g, d, now = safe(T.get_guid, T), c.dist(), izi.now()
        local f = flee_mem
        local movement = package.loaded["movement/combat"]
        if movement and movement.chasing_fleeing and movement.chasing_fleeing(g) then
            v = true
        elseif f.guid ~= g then
            flee_mem = { guid = g, d = d, t = now, on_until = 0 }
        else
            local dt = now - f.t
            if dt >= 0.4 then
                local speed = (d - f.d) / dt
                f.d, f.t = d, now
                if not c.moving() and dt <= 2 and speed >= FLEE_SPEED and d >= 4 then f.on_until = now + FLEE_HOLD end
            end
            v = now < f.on_until
        end
    end
    memo.tflee = v
    return v
end

function c.moving()
    if memo.moving == nil then memo.moving = safe(P.is_moving, P) == true end
    return memo.moving
end

--- Enemies in the pack within `r` yards of the player.
-- 1.15.0 AOE COUNTS BY SPLASH RANGE (improvement 6 of the API-dump review):
-- izi's unit:get_enemies_in_splash_range(r) (.api common/izi_sdk.lua: enemies
-- within r yd PLUS their hit radius - a big mob at 11 yd centre is inside a
-- 10 yd Arcane Explosion) counted for the pack being fought only: a mob in the
-- splash list that is not in PACK (an unpulled one beside the fight) never
-- counts, so AoE never pulls more. Without izi's call: the old centre-distance
-- count. Memoised per tick like before.
local function pack_set()
    local s = memo.pack_set
    if s then return s end
    s = {}
    if type(PACK) == "table" then
        for i = 1, #PACK do
            local g = safe(PACK[i].get_guid, PACK[i])
            if g ~= nil then s[g] = true end
        end
    end
    memo.pack_set = s
    return s
end

--- Pack members in `unit`'s splash range `r` (izi), or nil without the call.
local function splash_in_pack(unit, r)
    if not unit then return nil end
    local list = safe(unit.get_enemies_in_splash_range, unit, r)
    if type(list) ~= "table" then return nil end
    local s, n, seen = pack_set(), 0, {}
    for i = 1, #list do
        local g = safe(list[i].get_guid, list[i])
        if g ~= nil and s[g] and not seen[g] then seen[g] = true n = n + 1 end
    end
    return n, seen
end

--- 1.2.169: the units the crowd-control checks look at: every living enemy around
--- (targeting.area_units); the pull only when that cannot be read.
function c.area_units()
    if memo.area == nil then
        local tg = mod("targeting")
        local list = tg and type(tg.area_units) == "function" and safe(tg.area_units, P) or nil
        memo.area = (type(list) == "table" and #list > 0) and list or false
    end
    return memo.area or PACK
end

function c.near(r)
    local key = "n" .. r
    local v = memo[key]
    if v ~= nil then return v end
    local n = splash_in_pack(P, r)
    if n == nil then
        n = 0
        if type(PACK) == "table" then
            for i = 1, #PACK do
                local d = safe(P.distance_to, P, PACK[i])
                if type(d) == "number" and d <= r then n = n + 1 end
            end
        end
    end
    memo[key] = n
    return n
end

--- Enemies in the pack within `r` yards of the target (the target counts).
function c.near_target(r)
    local key = "t" .. r
    local v = memo[key]
    if v ~= nil then return v end
    local n, seen = splash_in_pack(T, r)
    if n ~= nil then
        local tg = T and safe(T.get_guid, T) or nil
        if T and not (tg ~= nil and seen[tg]) then n = n + 1 end     -- the target itself
    else
        n = 0
        if T and type(PACK) == "table" then
            for i = 1, #PACK do
                local u = PACK[i]
                local d = safe(T.distance_to, T, u)
                if type(d) == "number" and d <= r then n = n + 1 end
            end
        end
    end
    if n == 0 and T then n = 1 end
    memo[key] = n
    return n
end

--- 0.1.81: where an entry's `at` area lands - "fire_totem": the Shaman's current Fire totem (rotations/shaman
--- fire_totem_pos: the totem we placed, still in the slot, its age matching our drop). nil when it cannot be trusted.
function c.blast_pos(at)
    if at ~= "fire_totem" then return nil end
    local key = "bp" .. at
    local v = memo[key]
    if v == nil then
        local sh = mod("rotations/shaman")
        v = sh and type(sh.fire_totem_pos) == "function" and safe(sh.fire_totem_pos, P) or false
        if type(v) ~= "table" then v = false end
        memo[key] = v
    end
    return v or nil
end

--- 0.1.81: pack enemies within `r` yd of the `at` area (c.blast_pos), or nil when that position is not known.
function c.blast_hits(at, r)
    local pos = c.blast_pos(at)
    if not pos then return nil end
    local key = "bh" .. at .. tostring(r)
    local v = memo[key]
    if v ~= nil then return v end
    local geo = mod("geometry")
    if not geo or type(geo.distance_flat) ~= "function" then return nil end
    v = 0
    if type(PACK) == "table" then
        for i = 1, #PACK do
            local u = PACK[i]
            local at_u = u and safe(u.get_position, u)
            local d = at_u and safe(geo.distance_flat, pos, at_u)
            if type(d) == "number" and d <= (r or 10) and safe(u.is_dead_or_ghost, u) ~= true then v = v + 1 end
        end
    end
    memo[key] = v
    return v
end

local function ranks_of(name)
    local fam = spellbook.family(name)
    if not fam then
        -- A hard-coded catalog id (2.229.0) stands in for a missing family.
        local list = built.list
        for i = 1, #list do
            if list[i].name == name then return list[i].ids end
        end
        return nil
    end
    return (type(fam.ranks) == "table" and #fam.ranks > 0) and fam.ranks or { fam.id }
end

--- 1.7.12: is the named spell learned (in the spell book scan)?
function c.known(name) return spellbook.family(name) ~= nil end

--- 1.7.12: seconds of cooldown left on the named spell's learned rank (core
--- .spell_book.get_spell_cooldown); 0 when ready, unknown, or only the GCD.
function c.cd_left(name)
    local fam = spellbook.family(name)
    local id = fam and fam.id
    if not id then return 0 end
    local ok, cd = pcall(core.spell_book.get_spell_cooldown, id)
    cd = ok and tonumber(cd) or 0
    if cd <= 1.6 then return 0 end
    return cd
end

--- 1.7.12: the Spells tab box of `name` (its catalog default when never set).
function c.ticked(name, default) return smart.is_enabled(name, default) end

--- 0.1.81: can the named spell be cast right now - learned, off cooldown, not school locked / silenced
--- (combatcheck.cast_blocked) and paid for? The Fireball / slowing-bolt choice asks it: a ticked Frostbolt under a
--- Frost school lock is not a slow the mage can open with.
function c.can_cast(name)
    local key = "cc" .. tostring(name)
    local v = memo[key]
    if v ~= nil then return v end
    v = false
    local fam = spellbook.family(name)
    local id = fam and fam.id
    if id and c.cd_left(name) <= 0 then
        v = true
        local ck = mod("combatcheck")
        if ck and type(ck.cast_blocked) == "function" and safe(ck.cast_blocked, P, id) ~= nil then v = false end
        local costs = v and safe(function() return core.spell_book.get_spell_costs(id) end) or nil
        if type(costs) == "table" then
            for i = 1, #costs do
                local k = costs[i]
                if type(k) == "table" and (k.required_buff_id or 0) == 0 and tonumber(k.cost) and k.cost > 0
                    and POWER_NAMES[tonumber(k.cost_type) or -1] then
                    local have = tonumber(safe(P.get_power, P, k.cost_type))
                    if have and have < k.cost then v = false end
                end
            end
        end
    end
    memo[key] = v
    return v
end

--- 2026-12-06: stacks of the player's buff called `name`, 0 when absent (Forever proc auras whose ids are unconfirmed:
--- Fingers of Frost, Missile Barrage, Arcane Blast - read by name through auras.buff_stacks_named).
function c.buff_stacks(name)
    local key = "bs" .. tostring(name)
    local v = memo[key]
    if v == nil then
        v = auras.buff_stacks_named(P, name)
        memo[key] = v
    end
    return v
end

--- Is the named buff (any rank) on the player?
function c.buff(name)
    local ids = ranks_of(name)
    return ids ~= nil and auras.buff_up(P, ids) == true
end

--- Stealthed (2.227.0)? izi stealth_up first, then the Stealth / Prowl buff.
function c.stealthed()
    if memo.stealth == nil then
        local v = safe(P.stealth_up, P)
        if type(v) ~= "boolean" then v = c.buff("Stealth") or c.buff("Prowl") end
        memo.stealth = v == true
    end
    return memo.stealth
end

--- In the target's rear arc (2.227.0)? izi is_behind_unit; unreadable = no.
function c.behind()
    if memo.behind == nil then
        local v = T and safe(P.is_behind_unit, P, T) or nil
        if type(v) ~= "boolean" and T then v = safe(P.is_behind, P, T) end
        memo.behind = v == true
    end
    return memo.behind
end

-- 3.1.0: DAGGER IN THE MAIN HAND - the main-hand item (inventory slot 16),
-- its item info: weapon class 2, subclass 15 (localised "Dagger" only as a
-- fallback). Cached per item id; read at most every 2 s.
local DAGGER_CLASS, DAGGER_SUB = 2, 15
local dagger_memo = { id = nil, v = false, t = -1e9 }
local function dagger_equipped(player)
    if not player then return false end
    local now = izi.now()
    if (now - dagger_memo.t) < 2 then return dagger_memo.v end
    dagger_memo.t = now
    local info = safe(player.get_item_at_inventory_slot, player, 16)
    local obj = type(info) == "table" and info.object or (type(info) == "userdata" and info or nil)
    local id = obj and safe(obj.get_item_id, obj) or nil
    if type(id) ~= "number" or id <= 0 then
        dagger_memo.id, dagger_memo.v = nil, false
        return false
    end
    if id == dagger_memo.id then return dagger_memo.v end
    local ii = safe(function() return core.quests.get_item_info(id) end)
    local v = false
    local read = false     -- audit 1.19.0: the info answered (not an empty first call)
    if type(ii) == "table" then
        if type(ii.class_id) == "number" and type(ii.subclass_id) == "number" then
            v = ii.class_id == DAGGER_CLASS and ii.subclass_id == DAGGER_SUB
            read = true
        elseif type(ii.item_sub_type) == "string" then
            v = string.lower(ii.item_sub_type):find("dagger", 1, true) ~= nil
            read = true
        end
    end
    -- audit 1.19.0: an item the game has not loaded answers {} - cached as "no
    -- dagger" for that id, Backstab / Ambush / Gouge were never used until the
    -- weapon changed. Only a real answer is cached; else asked again in 2 s.
    dagger_memo.id, dagger_memo.v = read and id or nil, v
    return v
end
smart.dagger_equipped = dagger_equipped

--- 3.1.0: a dagger in the main hand?
function c.dagger()
    if memo.dagger == nil then memo.dagger = dagger_equipped(P) end
    return memo.dagger
end

--- 3.1.0: a tougher mob - elite, rare elite, world boss, rare (classification
--- 1-4) or a boss, or a higher level than the player.
function c.tough()
    if memo.tough == nil then
        local v = false
        if T then
            local cl = safe(T.get_classification, T)
            -- 1.2.82: elite .. rare by the enum (ELITE 1, RARE_ELITE 2, WORLD_BOSS 3, RARE 4), numbers only as the fallback
            local okc, ce = pcall(require, "common/enums")
            local K = okc and type(ce) == "table" and ce.classification or nil
            local lo = (type(K) == "table" and type(K.ELITE) == "number") and K.ELITE or 1
            local hi = (type(K) == "table" and type(K.RARE) == "number") and K.RARE or 4
            if type(cl) == "number" and cl >= lo and cl <= hi then v = true end
            if safe(T.is_boss, T) == true then v = true end
            local tl, pl = safe(T.get_level, T), safe(P.get_level, P)
            if type(tl) == "number" and type(pl) == "number" and tl > pl then v = true end
        end
        memo.tough = v
    end
    return memo.tough
end

--- 1.76.0: the target's level minus the player's (0 when either is unknown).
function c.tlevel_gap()
    if memo.tgap == nil then
        local v = 0
        if T then
            local tl, pl = safe(T.get_level, T), safe(P.get_level, P)
            if type(tl) == "number" and type(pl) == "number" then v = tl - pl end
        end
        memo.tgap = v
    end
    return memo.tgap
end

--- Is the named debuff (any rank) on the target?
function c.debuff(name)
    local ids = ranks_of(name)
    return T ~= nil and ids ~= nil and auras.debuff_up(T, ids) == true
end

function c.tdebuff_any(ids)
    return T ~= nil and auras.debuff_up(T, ids) == true
end

function c.self_debuff_id(id)
    return auras.debuff_up(P, { id }) == true
end

--- Is the target of this creature type ("UNDEAD", "DEMON", ...)?
function c.ttype(name)
    if not T then return false end
    local want = enums.creature_type and enums.creature_type[name]
    if type(want) ~= "number" then return false end
    return safe(T.get_creature_type, T) == want
end

--- Is any spell of group `g` up on the player (a seal, an aura...)?
function c.group_up(g)
    local members = built.groups[g]
    if not members then return false end
    for i = 1, #members do
        if auras.buff_up(P, members[i].ids) == true then
            return true
        end
    end
    return false
end

function c.heal_pct() return slider("sp_heal", 50) end
-- 2026-12-10 (user): the "Defensives below %" slider is gone - each defensive spell has its own Health / Mana %
-- (castpct.lua, Spells tab "Defensive Spell Cast %"). c.def_pct(name) is that spell's %; without a name, the generic default.
function c.def_pct(name) return name and castpct.value(name) or castpct.GENERIC.default end
function c.cast_pct(name) return castpct.value(name) end
function c.aoe_n() return slider("sp_aoe", 3) end
function c.wand_pct() return slider("sp_wand", 20) end
function c.melee_yards()
    local m = slider("melee_yards", 5)
    if m < 1 then m = 1 elseif m > 5 then m = 5 end
    return m
end

--- The druid form / warrior stance the player is in ("caster" when none).
function c.form()
    if memo.form ~= nil then return memo.form end
    local f = nil
    if built.class == enums.class_id.WARRIOR then
        -- 2.296.0: STANCE READ FIXED. get_shapeshift_form_id is a class-global
        -- form id (Battle Stance 17), not the bar index 1-3 this read it as,
        -- and the aura fallback found nothing: the stance was "unknown" and
        -- every stance-gated ability refused (the 01:04 warrior session: Rend
        -- and Charge "wrong form / stance" in every fight). Now: the active
        -- bar index -> that entry's name / spell id, then the form id, then
        -- the stance auras by spell id.
        local idx = safe(core.spell_book.get_shapeshift_form)
        if type(idx) == "number" and idx > 0 then
            local info = safe(core.spell_book.get_shapeshift_form_info, idx)
            if type(info) == "table" then
                f = STANCE_OF[info.name] or STANCE_BY_SPELL[tonumber(info.spell_id) or -1]
            end
        end
        if not f then
            local fid = safe(core.spell_book.get_shapeshift_form_id)
            f = type(fid) == "number" and STANCE_BY_FORM_ID[fid] or nil
        end
        if not f then
            for id, st in pairs(STANCE_BY_SPELL) do
                if auras.buff_up(P, { id }) == true then f = st break end
            end
        end
        if not f then
            for name, st in pairs(STANCE_OF) do
                if c.buff(name) then f = st break end
            end
        end
    else
        for name, form in pairs(FORM_OF) do
            local ids = ranks_of(name)
            if ids and auras.buff_up(P, ids) == true then
                f = form
                break
            end
        end
        f = f or "caster"
    end
    memo.form = f or false
    return memo.form
end

local function begin(player, target, pack)
    P, T, PACK = player, target, pack
    for k in pairs(memo) do memo[k] = nil end
end

-- ============================================================================
-- CASTING
-- ============================================================================
local fail_until = {}          -- entry key -> time
local either_next = {}         -- audit R3: def.either tries the player on the next tick
local last_cast = {}           -- entry key -> time
local imbue_cast_name
local imbue_cast_at = -1e9     -- 2.282.0: last main-hand imbue cast (see MAIN-HAND IMBUE)
local last_upkeep = -1e9
local seal_cast_at = -1e9
-- The wand is auto-repeat: casting Shoot again while it is firing stops it.
-- So it is started once per target and left alone; any other cast (which
-- stops the wand anyway) clears the latch.
local wand_guid = nil
local shot_guid = nil
-- 2026-12-05 (Polestar Party logs, Dun Modr, two mages): the wand latch outlived the wand. Shoot was started once per
-- target, and a self cast (Frost Nova, Cone of Cold, Evocation), a Blink or a walk stopped it in game without clearing the
-- latch, so at 4-19% mana the logs read "nothing cast ... Frostbolt: role condition (damage); Shoot: role condition
-- (filler)" until the fight ended or the mage died. t = when Shoot was last started; GRACE = s before the client's
-- "auto-repeat off" answer is believed (it may lag the start); IDLE_S = s of a fight with nothing cast before the wand
-- fires whatever the mana ("nothing cast for 24 s" with the target out of every spell's reach).
local WAND = { t = -1e9, GRACE = 1.0, IDLE_S = 2.0 }
-- 2026-12-05: channels (Evocation 12051) and the wand (Shoot 5019) report cast time 0, so spellcheck's moving gate let
-- them go out on the move: "Can't do that while moving" (gate ct 0, moving true). They ask it to stand still.
local STAND_OPTS = { stand = true }

local function form_ok(def)
    local need = def.form
    if need == nil then return true end
    local f = c.form()
    if not f then return false end          -- unreadable stance: do not offer
    if type(need) == "string" then return f == need end
    for i = 1, #need do
        if need[i] == f then return true end
    end
    return false
end

local function ctype_ok(def)
    local list = def.ctype
    if not list then return true end
    for i = 1, #list do
        if c.ttype(list[i]) then return true end
    end
    return false
end

local function cast_seconds(sp)
    local ms = safe(sp.cast_time_ms, sp)
    if type(ms) == "number" and ms > 0 then return ms / 1000 end
    local ct = safe(sp.cast_time, sp)
    if type(ct) == "number" and ct > 0 then
        return ct > 20 and ct / 1000 or ct
    end
    return 0
end

local function note(label)
    local rot = mod("rotation")
    if rot and type(rot.set_last_action) == "function" then
        rot.set_last_action(label)
    end
    state.last_action = label
    if type(state.report_action) == "function" then
        state.report_action(label)
    end
end

--- SPELL QUEUE CASTING (2.249.0, castq.lua): off. 1.2.166 removed its Spells-tab box,
--- which did nothing.
local function queue_on()
    -- 2.312.0: OFF - the Slave Pens correction. Its crashes stopped once the
    -- izi spell queue (common/modules/spell_queue) was replaced by core
    -- casts; every cast now goes the direct way (spellcheck core casts).
    return nil
end

--- Queue entry `e` (priority 1) after the castability check: spell_helper
--- (spellcheck) normally; izi's own check with skip_casting while the current
--- cast is still finishing (queue ahead). Returns ok, soft - soft = not a
--- failure (already queued, or the off-GCD queue is busy this frame).
local function queue_cast(cq, e, sp, unit, pos)
    -- 2.250.0: izi's FULL castable check gates every queued spell (range,
    -- facing, resource, cooldown, line of sight) - the queue path skips
    -- cast_safe, so this is its only gate. spell_helper only advises.
    local ahead = safe(P.is_casting, P) == true
    -- 2.251.0: ALLOW MOVEMENT for instants and spells usable on the move.
    -- 2.249.0 queued everything with movement blocked: the queue then held
    -- a melee Rogue's strikes for as long as it kept stepping after its
    -- target - it cast nothing. Cast-time spells still wait (prepare_cast
    -- has already stopped the walk for them).
    local ct = tonumber(safe(function() return cast_seconds(sp) end)) or 0
    local allow_move = ct <= 0 or safe(sp.is_usable_while_moving, sp) == true
    -- 2.311.0: check_los = false - izi's two line-of-sight traces are rays
    local opts = { skip_facing = e.self == true, skip_moving = allow_move, check_los = false }
    if ahead then
        opts.skip_casting, opts.skip_gcd, opts.skip_moving = true, true, true
    end
    local okc, reason
    if pos then
        okc, reason = safe2(function() return sp:is_castable_to_position(unit, pos, opts) end)
    else
        okc, reason = safe2(function() return sp:is_castable_to_unit(unit, opts) end)
    end
    if okc ~= true then
        why_not[e.name .. "#izi"] = "izi: " .. tostring(reason or "not castable")
        if ahead then return false, true end
        return false, false, "izi"
    end
    if not ahead then
        local okg
        if pos then
            okg = spellcheck.can_cast_at(sp, P, unit, pos)
        else
            okg = spellcheck.can_cast(sp, P, unit, { self = e.self == true or unit == P })
        end
        if not okg then return false, false end
    end
    local ok, why = cq.cast(e.id, sp, unit, pos, e.name, allow_move)
    if ok then
        spellcheck.cast_done(sp)
        return true, false
    end
    if why == "requeue_gap" then return true, true end
    return false, why == "fast_queue_busy"
end

--- Cast entry `e` at `unit` (or at `pos` for a ground spell). One attempt,
--- no waiting. Returns true when the cast went out.
local function cast(e, unit, pos)
    -- Auto Shot is a toggle via auto_attack_helper (id 75), not a cast.
    -- cast_safe fails and FAIL_GAP then silences the hunter rotation.
    if e.name == "Auto Shot" and unit and not pos then
        local aa = require("common/utility/auto_attack_helper")
        local types = aa and aa.ATTACK_TYPE
        if type(types) == "table" and type(types.RANGED) == "number" then
            local ok_s = safe(function() return aa:start_attack(unit, types.RANGED) end)
            if ok_s == true then
                shot_guid = safe(unit.get_guid, unit)
                last_cast[e.key] = izi.now()
                note(e.name)
                return true
            end
        end
    end
    local sp = spell_of(e)
    if not sp then return false end
    if safe(sp.cooldown_up, sp) == false then return false end

    local hands_off = rotation_only()
    local ct = CHANNEL[e.name] and channel_seconds(e.name) or cast_seconds(sp)
    local locked = false
    -- Backpedalling (2.97.0): only what can be cast on the move, and no cast
    -- lock that would fight the backward walk.
    local mv_bp = mod("movement")
    if mv_bp and type(mv_bp.backpedaling) == "function" and mv_bp.backpedaling() then
        if ct > 0 and safe(sp.is_usable_while_moving, sp) ~= true then return false end
        hands_off = true
    end
    if ct > 0 and safe(sp.is_usable_while_moving, sp) ~= true then
        if hands_off then
            -- The player is steering: never stop them to cast.
            if c.moving() then return false end
        else
            local mv = mod("movement")
            if mv then
                local facing_unit = unit
                if e.self then facing_unit = nil end
                if pos and type(mv.prepare_ground) == "function" then
                    mv.prepare_ground(pos, ct + 0.2, CHANNEL[e.name] == true)
                    locked = true
                elseif CHANNEL[e.name] and type(mv.prepare_channel) == "function" then
                    mv.prepare_channel(facing_unit, ct + 0.2)
                    locked = true
                elseif type(mv.prepare_cast) == "function" then
                    mv.prepare_cast(facing_unit, ct + 0.2)
                    locked = true
                end
            end
        end
    end

    -- A hold can defer its stop while AXIOM is awaiting a path or on a fresh
    -- leg. Wait for ownership to be released before facing or casting.
    if locked and mv_bp and type(mv_bp.is_moving) == "function" and mv_bp.is_moving() then
        return false
    end

    -- 1.2.81: a cast of a cast time at an enemy: the Movement Handler faces it for the cast (+0.2 s), a light pause if still moving
    if not hands_off and not e.self and unit and ct > 0 and not pos then
        local fa = package.loaded["movement/facing"]
        if type(fa) == "table" and type(fa.for_cast) == "function" then pcall(fa.for_cast, P, unit, ct) end
    end
    local meta                      -- the refusal's reason
    local ok
    xprobe("sm:cast " .. e.name)
    local cq = queue_on()
    -- 2.254.0: a spell the queue just failed to send is cast directly
    if cq and stuck_direct == e.id then cq = nil end
    stuck_direct = nil
    local direct = cq == nil
    if cq then
        local soft, qwhy
        ok, soft, qwhy = queue_cast(cq, e, sp, unit, pos)
        if ok ~= true and soft then
            xprobe("sm:cast done")
            if locked then
                local mv = mod("movement")
                if mv and type(mv.release) == "function" then pcall(mv.release) end
            end
            return false
        end
        -- 2.252.0: izi's castable check refused the queued cast. The Rogue's
        -- Sinister Strike was refused that way at 0.1 yd with 105 energy
        -- (03:29 log) while the direct casts below worked on 2.240 - try them.
        if ok ~= true and qwhy == "izi" then direct = true end
    end
    if direct then
        -- 2026-12-05: a channel or the wand must stand still (STAND_OPTS above)
        local stand = (CHANNEL[e.name] or e.name == "Shoot") and STAND_OPTS or nil
        if pos then
            ok, meta = safe2(function()
                return spellcheck.cast_position(sp, pos, e.name, { min_hits = 1, aoe_radius = 8, stand = stand ~= nil or nil })
            end)
        else
            -- audit R2: one send per tick (spellcheck.cast is the same call)
            ok, meta = safe2(function() return spellcheck.cast_safe(sp, unit, e.name, stand) end)
        end
        -- the refusal's own reason ("core: moving", "core: out of range", "spell_helper", an error)
        if ok ~= true then
            local why = meta
            if type(meta) == "table" then why = meta.reason end
            why_not[e.name] = "cast refused (" .. tostring(why or why_not[e.name .. "#izi"] or "no reason given") .. ")"
        end
    end
    xprobe("sm:cast done")
    local now = izi.now()
    if ok == true then
        last_cast[e.key] = now
        if built.class == enums.class_id.SHAMAN and e.role == "totem" then
            local sh = mod("rotations/shaman")
            if sh then sh.totem_cast(e, P, c) end
        end
        local cqm = mod("castq")
        -- 2026-12-05: Shoot counts as a GCD cast whatever the client says, so the next spell waits GCD_LATENCY
        -- after it ("Shoot" then "Frostbolt" in the same second: "Another action is in progress")
        if e.name == "Shoot" or not (cqm and type(cqm.off_gcd) == "function" and cqm.off_gcd(e.id, sp)) then
            last_gcd_cast = now
        end
        if e.role == "imbue" then imbue_cast_at, imbue_cast_name = now, e.name end    -- 2.282.0
        if e.role == "defensive" and not smart.DEF.FREE[e.name] then smart.def_cast_t = now end    -- 2026-12-05: DEF.BLOCK_S
        if e.name == "Shoot" then
            wand_guid = unit and safe(unit.get_guid, unit) or nil
            WAND.t = now
        elseif e.name == "Auto Shot" then
            shot_guid = unit and safe(unit.get_guid, unit) or nil
        else
            -- 2026-12-05: any other cast stops the wand in game, a self cast too (it used to keep the latch)
            wand_guid = nil
        end
        -- FROST NOVA, THEN BACK OFF (2.97.0): mage only, never in Rotation
        -- Only (the player steers there).
        if e.name == "Frost Nova" and built.class == enums.class_id.MAGE and not rotation_only() then
            -- 0.1.46 (user 2026-12-08): only to a place escape.lua checked - no cliff or drop, no slope it cannot
            -- climb, not toward another mob or attacker, the target still in casting range; none fits: no walk-back
            local okE, esc = pcall(require, "escape")
            if okE and type(esc) == "table" and type(esc.nova_walk) == "function" then
                pcall(esc.nova_walk, P, 2.5)
            end
        end
        note(e.name)
        return true
    end
    if locked then
        local mv = mod("movement")
        if mv and type(mv.release) == "function" then pcall(mv.release) end
    end
    fail_until[e.key] = now + (SELF_ROLES[e.role] and e.role ~= "heal" and e.role ~= "defensive"
        and BUFF_FAIL_GAP or FAIL_GAP)
    return false
end

smart._cast, smart._why_not = cast, why_not            -- tests

--- Line of sight to `unit` (2.78.0): no cast is sent into a wall.
local function sees(unit)
    local mv = mod("movement")
    if not mv or type(mv.has_los) ~= "function" then return true end
    xprobe("sm:los")
    return mv.has_los(P, unit) == true
end

local function in_reach(e, unit)
    if e.self then return true end
    if not unit then return false end
    local def = e.def
    if type(def.min) == "number" and def.min > 0 then
        -- The spell's own minimum range when the spellbook reports one
        -- (2.120.0), but never inside the catalog's: the Hunter's 11-yard
        -- melee band (2.222.0) is wider than the game's 8-yard dead zone.
        local mn = def.min
        local sp0 = spell_of(e)
        local real = sp0 and tonumber(safe(function() return sp0.minimum_range end)) or nil
        if real and real > mn and real < 20 then mn = real end
        if c.dist() <= mn then
            return false
        end
    end
    if not sees(unit) then
        return false
    end
    if def.melee then
        return range.melee(unit, 5) == true
    end
    -- 2026-12-10 (user: "Remove the Ranged attack distance slider and the logic. Always use the spells own max
    -- distance"): casters cast at the spell's own reach. Only the Hunter's "Shooting distance" slider (the same key,
    -- the only class that still has the row) limits its ranged shots; melee and self spells never are.
    local cap = slider("ranged_yards", nil)
    if type(cap) == "number" and cap > 0 then
        local d = (unit == T) and c.dist() or (safe(P.distance_to, P, unit) or 99)
        if d > cap + 0.5 then
            return false
        end
    end
    local sp = spell_of(e)
    xprobe("sm:range " .. e.name)
    return range.spell(unit, sp) == true
end

-- ============================================================================
-- ROLE CONDITIONS
-- ============================================================================
--- SPELL PREDICTION (2.248.0): predicted hits of AoE entry `e` and, for a
--- ground spell, the most-hits cast position (predict.lua). nil without it.
local function predicted(e)
    local pr = mod("predict")
    if not pr or type(pr.hits) ~= "function" then return nil end
    local sp0 = spell_of(e)
    local ct = sp0 and tonumber(safe(function() return cast_seconds(sp0) end)) or 0
    local mr = sp0 and tonumber(safe(function() return sp0.maximum_range end)) or nil
    return pr.hits(e, P, T, ct, mr)
end

local aoe_count
aoe_count = function(e)
    local def = e.def
    local self_centred = def.center == "self" or def.self
    -- 2.248.0: the spell_prediction count first, the radius count without it
    local h = predicted(e)
    if type(h) == "number" then
        -- 1.46.0 (Arcane Explosion, Blast Wave, Whirlwind, Consecration...):
        -- a self-centred spell's circle is drawn ON the player, and
        -- get_circle_list answers everything its geometry covers - spell_data
        -- carries exception_player_included / exception_target_included, and
        -- what the module does with them by default is in no stub, so the
        -- count can include the player and the pet. That is 2 free "hits" at
        -- the player's own feet, enough to fire a 3-enemy AoE at a single
        -- mob. The bot's own pack count is the authority on how many ENEMIES
        -- are inside the radius, so it caps the prediction. For a ground or
        -- target-centred spell the circle is somewhere else and the
        -- prediction stands on its own.
        if self_centred then
            local mine = c.near(def.r or 10)
            if type(mine) == "number" and mine < h then return mine end
        end
        return h
    end
    if self_centred then
        return c.near(def.r or 10)
    end
    return c.near_target(def.r or 10)
end
-- 0.1.77 (plan section 1/4): an AoE counts only the enemies it can damage - an untouchable or immune add never inflates
-- the count; a pack that shrinks to one leaves the single-target entries to decide
c.aoe_raw = aoe_count
aoe_count = function(e)
    local n = c.aoe_raw(e)
    local ck = mod("combatcheck")
    if type(n) ~= "number" or n <= 0 or not ck or type(ck.immune_in) ~= "function" then return n end
    local def = e.def
    local centre = (def.center == "self" or def.self) and P or T
    local key = "imm" .. tostring(e.key)
    local bad = memo[key]
    if bad == nil then
        bad = ck.immune_in(centre, def.r or 10, PACK, e.id, e.name)
        memo[key] = bad
    end
    n = n - bad
    if n < 0 then n = 0 end
    return n
end

-- MAIN-HAND IMBUE (2.282.0). item_has_enchant / item_enchant_id /
-- item_enchant_expiration belong to the ITEM game object and take no slot.
-- They were called on the PLAYER with slot 16 - a player is no item, the
-- answer was "no enchant", and a Shaman recast Rockbiter Weapon every tick.
-- Now, in this order:
--   1. GetWeaponEnchantInfo (the game's own; temporary enchants only),
--   2. the main-hand item (get_item_at_inventory_slot(16).object): an
--      enchant with time left, or an enchant id / flag,
--   3. unreadable (no item object): nil - never guessed.
-- And an imbue cast within IMBUE_HOLD s is not recast on a "missing" answer
-- (Rockbiter lasts 5 min): a client that cannot tell recasts on schedule,
-- never every tick. What each source answered is logged once.
local IMBUE_HOLD = 270
local imbue_logged = false

local function mainhand_item()
    local info = safe(P.get_item_at_inventory_slot, P, 16)
    if type(info) == "table" and info.object ~= nil then return info.object end
    if type(info) == "userdata" then return info end
    return nil
end

local function mainhand_imbued()
    local wei = nil
    local gw = rawget(_G, "GetWeaponEnchantInfo")
    if type(gw) == "function" then
        local ok, has_main = pcall(gw)
        if ok and type(has_main) == "boolean" then wei = has_main end
    end
    local item = mainhand_item()
    local has, id, exp
    if item ~= nil then
        has = safe(item.item_has_enchant, item)
        id = safe(item.item_enchant_id, item)
        exp = safe(item.item_enchant_expiration, item)
    end
    if not imbue_logged then
        imbue_logged = true
        local el = mod("errorlog")
        if el and type(el.trail) == "function" then
            pcall(el.trail, "rotation", "imbue check: GetWeaponEnchantInfo=%s, main-hand item=%s, has_enchant=%s, enchant_id=%s, expiration=%s",
                tostring(wei), item ~= nil and "yes" or "none", tostring(has), tostring(id), tostring(exp))
        end
    end
    if wei ~= nil then return wei end
    if item == nil then return nil end
    if type(exp) == "number" and exp > 0 then return true end
    if type(id) == "number" and id > 0 then return true end
    if has == true then return true end
    return false
end

local COND = {}

function COND.heal(e)
    local threshold = e.def.hp or c.heal_pct()
    if built.class == enums.class_id.SHAMAN then
        local sh = mod("rotations/shaman")
        if sh and sh.is_melee() then
            threshold = math.max(threshold, c.near(8) >= 2 and 65 or 50)
        end
    end
    if e.def.hot and c.buff(e.name) then return false end
    if c.hp() < threshold then return true end
    -- 0.1.85 (user 2026-12-11, Health Prediction docs): in combat the forecast DEF.FORECAST_S s ahead
    -- (adapt.health_in = health minus health_prediction:get_incoming_damage) also meets the threshold, as for defensives
    if not c.in_combat() then return false end
    local ad = mod("adapt")
    local f = ad and type(ad.health_in) == "function" and ad.health_in(P, smart.DEF and smart.DEF.FORECAST_S or 1.5) or nil
    return type(f) == "number" and f < threshold
end

-- MANA SHIELD (user 2026-12-05: "Mana Shield is spam casting. It should be cast when the player's health is 30% or lower, then
-- continue DPS"): at its Health % or lower only (2026-12-10: Defensive Spell Cast %, 20-50, default 30), never while a Mana
-- Shield is already up, and not again within MANA_SHIELD_GAP s of the last cast (an aura that cannot be read must not turn
-- into a cast every tick).
local MANA_SHIELD_GAP = 8
smart.DEF = { BLOCK_S = 1.5, FORECAST_S = 1.5, FREE = { ["Mana Shield"] = true, ["Shamanistic Rage"] = true,
    ["Psychic Scream"] = true, ["Intimidating Shout"] = true, ["Howl of Terror"] = true, ["Death Coil"] = true } }
function COND.defensive(e)
    if e.name == "Mana Shield" then
        if c.hp() > castpct.value("Mana Shield") or c.buff("Mana Shield") then return false end
        local last = last_cast[e.key]
        return last == nil or (izi.now() - last) >= MANA_SHIELD_GAP
    end
    if e.name == "Shamanistic Rage" and c.in_combat() then
        local sh = mod("rotations/shaman")
        if sh and sh.is_melee() and (c.mana() < 40 or c.hp() <= castpct.value("Shamanistic Rage")) then return true end
    end
    -- 2026-12-05 (izi_spell audit, izi cast_defensive's filters): one defensive cooldown at a time - none within
    -- DEF.BLOCK_S s of the last one (Lay on Hands no longer follows Divine Shield in the same second) - and the
    -- threshold is also met by the health forecast DEF.FORECAST_S s ahead (health_prediction's incoming damage,
    -- adapt.health_in), so a cooldown goes up before a heavy hit, not after it. Fears and Mana Shield are not blocked.
    local D = smart.DEF
    if not D.FREE[e.name] and (izi.now() - (smart.def_cast_t or -1e9)) < D.BLOCK_S then return false end
    -- 2026-12-10: the spell's own Health % (castpct.lua); a catalog hp of 100+ means "always" (its `when` decides)
    local th = (type(e.def.hp) == "number" and e.def.hp >= 100) and e.def.hp or castpct.value(e.name)
    if c.hp() < th then return true end
    if not c.in_combat() then return false end
    local ad = mod("adapt")
    local f = ad and type(ad.health_in) == "function" and ad.health_in(P, D.FORECAST_S) or nil
    return type(f) == "number" and f < th
end

function COND.interrupt(e)
    -- 0.1.50: a Mage's Counterspell is counterspell.lua's (any interruptible cast, least time left first)
    if e.name == "Counterspell" and built.class == enums.class_id.MAGE then return false end
    if T == nil or safe(T.is_valid, T) ~= true then return false end
    -- 0.1.77: the cast observation (combatcheck.cast_of): interruptible with time left, not already queued against
    local ck = mod("combatcheck")
    local obs = ck and type(ck.cast_of) == "function" and ck.cast_of(T) or nil
    if obs == nil then
        return safe(T.is_channeling_or_casting, T) == true and safe(T.is_active_spell_interruptable, T) == true
    end
    if not obs.interruptible or obs.rem <= 0 then return false end
    if obs.key and smart.IRQ and smart.IRQ.sent[obs.key] then return false end
    return true
end

function COND.cleanse(e)
    local sh = mod("rotations/shaman")
    return sh and sh.utility_needed(e.name, P, T) == true
end
COND.purge = COND.cleanse

function COND.resource(e)
    return c.in_combat()
end

function COND.opener(e)
    return T ~= nil and not c.in_combat()
end

function COND.execute(e)
    return T ~= nil and c.thp() < (e.def.thp or 20)
end

function COND.control(e)
    return c.in_combat()
end

--- 2026-12-06 (Forever mage plan): procs - Ice Lance on a frozen / Fingers of Frost target, Arcane Missiles on Missile
--- Barrage. The entry's own `when` decides; in combat with a target, in list order.
function COND.proc(e)
    return T ~= nil and c.in_combat()
end

function COND.debuff(e)
    if not T then return false end
    if c.thp() < (e.def.thp or 25) then return false end
    if auras.debuff_up(T, e.ids) == true then return false end
    -- 2.274.0: not into a fight shorter than half the DoT (adapt.lua)
    local ad = mod("adapt")
    if ad and ad.dot_worth(e, T) == false then return false end
    return true
end

function COND.totem(e)
    if not c.in_combat() or not T then return false end
    if built.class == enums.class_id.SHAMAN then
        local sh = mod("rotations/shaman")
        local needed = sh and sh.totem_needed(e, P, c)
        if needed ~= nil then return needed end
    end
    local last = last_cast[e.key]
    return last == nil or (izi.now() - last) >= (e.def.recast or 60)
end

function COND.cooldown(e)
    if not c.in_combat() or not T then return false end
    if not (c.thp() >= 50 or c.near(10) >= 2) then return false end
    -- 2.274.0: combat_forecast - not for a fight too short for it (adapt.lua)
    local ad = mod("adapt")
    if ad and ad.cooldown_worth(e, T) == false then return false end
    return true
end

function COND.aoe(e)
    -- The Spells-tab "Area of effect at enemies" slider is the count.
    -- A catalog `n` is only the fallback when that slider is missing.
    -- 1.7.25: a spell its class module casts itself (Mage Blizzard) is not
    -- cast here too
    if e.def.module then return false end
    local need = c.aoe_n()
    if type(need) ~= "number" then need = e.def.n or 3 end
    return T ~= nil and aoe_count(e) >= need
end

function COND.finisher(e)
    if not T then return false end
    if e.def.thp and c.thp() < e.def.thp then return false end
    local cp = c.cp()
    local need = e.def.cp or 4
    -- 2.303.0: low-level mobs die before 4 points - finish earlier on a
    -- dying target instead of losing the points with the kill
    return cp >= need or (cp >= 2 and c.thp() < 35) or (cp >= 1 and c.thp() < 12)
end

--- Low on mana with a ticked wand: spells wait, the wand fires.
local function wand_time()
    if memo.wand ~= nil then return memo.wand end
    local on = false
    local list = built.by_role.filler
    -- 2.197.0: only with a wand in the ranged slot (targeting caches it 2 s).
    local tg = mod("targeting")
    local has_wand = tg ~= nil and type(tg.has_wand_equipped) == "function"
        and tg.has_wand_equipped(P) == true
    if list and has_wand and c.mana() < c.wand_pct() then
        for i = 1, #list do
            if list[i].name == "Shoot" and usable(list[i]) then
                on = true
                break
            end
        end
    end
    memo.wand = on
    return on
end

-- 2026-10-28 (user: "Player sometimes doesnt cast for a few seconds during
-- combat", mage): wand_time() blocked EVERY damage spell below the wand slider,
-- and Shoot fires once per target guid and then not again (the wand repeats by
-- itself), so the rotation cast nothing at all. The 10-27 logs are full of
-- "nothing cast for 3 s / 4 s / 9 s / 57 s" at mana 18-21% with "Frostbolt:
-- role condition (damage); Shoot: role condition (filler)".
-- The wand is still the filler at genuinely low mana, but a nuke we can pay for
-- COMFORTABLY - this cast and another after it - goes out instead of dead air.
-- At the bottom of the bar nothing is affordable twice, so the wand does the
-- work exactly as before.
local WAND_AFFORD = 2            -- casts of its own cost we must still have
local function affordable_now(e)
    local costs = safe(function() return core.spell_book.get_spell_costs(e.id) end)
    if type(costs) ~= "table" then return false end
    local want = 0
    for i = 1, #costs do
        local k = costs[i]
        if type(k) == "table" and (k.required_buff_id or 0) == 0 and tonumber(k.cost) and k.cost > 0
            and (tonumber(k.cost_type) or -1) == 0 then                   -- mana only
            want = want + k.cost
        end
    end
    if want <= 0 then return false end                                    -- no mana cost: not our case
    local have = tonumber(safe(P.get_power, P, 0))
    if not have then return false end
    return have >= want * WAND_AFFORD
end

function COND.damage(e)
    if T == nil then return false end
    if not wand_time() then return true end
    return affordable_now(e)
end

function COND.filler(e)
    if not T then return false end
    if e.name == "Shoot" then
        -- 2026-12-05: below the wand slider, or nothing else cast for WAND.IDLE_S s (COND.wand_idle)
        if not wand_time() and not COND.wand_idle() then return false end
        local g = safe(T.get_guid, T)
        if g == nil or g ~= wand_guid then return true end
        -- latched on this target: started again only when the client says the wand is off (a walk, a Blink, a
        -- cast stopped it), after WAND.GRACE. A client that cannot answer keeps the latch (a second Shoot while it
        -- fires toggles it off).
        local on = safe(function() return core.spell_book.is_auto_repeat_spell(e.id) end)
        if on == false and (izi.now() - WAND.t) >= WAND.GRACE then
            wand_guid = nil
            return true
        end
        return false
    end
    if e.name == "Auto Shot" then
        local g = safe(T.get_guid, T)
        return g == nil or g ~= shot_guid
    end
    return true
end

--- Is the seal worth casting right now: in combat, hitting a live target.
function COND.seal(e)
    if not T or not c.in_combat() then return false end
    if safe(T.is_dead_or_ghost, T) == true then return false end
    if c.dist() > SEAL_REACH then return false end
    if (izi.now() - seal_cast_at) < SEAL_LATCH then return false end
    return not c.group_up("seal")
end

-- 0.1.18 (log 2026-12-06 13:50-14:49, 917 x "A more powerful spell is already active", Arcane Intellect 1460 every
-- second for 59 min): the rank-id lists hold only the ranks THIS character knows, so a higher rank (or the group
-- version) cast by someone else was never seen and the lower rank was sent again and again. A buff is up when an
-- aura of its NAME - or of the group version that does not stack with it - is on the player, whatever the rank.
-- smart._upk.last / the client's refusal: a self buff the server answers with "more powerful" is held for smart._upk.HOLD s.
-- (a field of smart, not a main-chunk local: smart.lua is at the audit's 185-local cap)
smart._upk = { last = nil, HOLD = 600, SAME = {
    ["Arcane Intellect"] = { "Arcane Intellect", "Arcane Brilliance" },
    ["Arcane Brilliance"] = { "Arcane Intellect", "Arcane Brilliance" },
    ["Power Word: Fortitude"] = { "Power Word: Fortitude", "Prayer of Fortitude" },
    ["Divine Spirit"] = { "Divine Spirit", "Prayer of Spirit" },
    ["Shadow Protection"] = { "Shadow Protection", "Prayer of Shadow Protection" },
    ["Mark of the Wild"] = { "Mark of the Wild", "Gift of the Wild" },
    ["Blessing of Might"] = { "Blessing of Might", "Greater Blessing of Might" },
    ["Blessing of Wisdom"] = { "Blessing of Wisdom", "Greater Blessing of Wisdom" },
    ["Blessing of Kings"] = { "Blessing of Kings", "Greater Blessing of Kings" },
    ["Blessing of Sanctuary"] = { "Blessing of Sanctuary", "Greater Blessing of Sanctuary" },
    ["Blessing of Light"] = { "Blessing of Light", "Greater Blessing of Light" },
} }
function smart._upk.named_up(name)
    if not P or type(name) ~= "string" then return false end
    local names = smart._upk.SAME[name] or { name }
    local list = safe(P.get_buffs, P)
    if type(list) ~= "table" then return false end
    for i = 1, #list do
        local b = list[i]
        if type(b) == "table" and type(b.buff_name) == "string" then
            for k = 1, #names do
                if b.buff_name == names[k] then return true end
            end
        end
    end
    return false
end
--- 0.1.18: the server refused the last upkeep buff as weaker than one already on the player - hold it smart._upk.HOLD s.
function smart._upk.check_refusal(now)
    if not smart._upk.last then return false end
    local ev = mod("events")
    if ev and type(ev.since) == "function" and ev.since("stronger_at", smart._upk.last.t) == true then
        fail_until[smart._upk.last.key] = now + smart._upk.HOLD
        local el = mod("errorlog")
        if el and type(el.trail) == "function" then
            pcall(el.trail, "buff", "%s refused (a more powerful spell is active) - not cast again for %d s",
                tostring(smart._upk.last.name), smart._upk.HOLD)
        end
        smart._upk.last = nil
        return true
    end
    if now - smart._upk.last.t > 5 then smart._upk.last = nil end
    return false
end
smart._fail_until = fail_until                         -- tests

--- Buff-type roles: missing from the player?
local function buff_missing(e)
    local role = e.role
    if role == "imbue" then
        local selection = shaman_imbue_choice(e.def.g)
        local explicit = selection == e.name
        if not (explicit and imbue_cast_name ~= e.name)
            and (izi.now() - imbue_cast_at) < IMBUE_HOLD then return false end
        local imbued = mainhand_imbued()
        if explicit and imbue_cast_name ~= e.name then
            return imbued ~= nil -- Apply the selected spell once, even over a different imbue.
        end
        return imbued == false
    end
    if role == "form" then
        -- 0.1.13: spellguard put up a resistance aura for an incoming spell - the ticked aura waits
        if e.def.g == "aura" and (smart.aura_hold_until or -1e9) > izi.now() then return false end
        local want = FORM_OF[e.name] or STANCE_OF[e.name]
        if want then
            if want == "cat" or want == "bear" then
                -- Feral forms are for fighting: taken when combat starts.
                if not c.in_combat() then return false end
            end
            local cur = c.form()
            if cur == false then return false end   -- unreadable: never guess
            return cur ~= want
        end
    end
    -- 1.29.0: Arcane Intellect and Arcane Brilliance do not stack - either one up is the buff
    if e.name == "Arcane Intellect" or e.name == "Arcane Brilliance" then
        local ab = ranks_of("Arcane Brilliance")
        local ai = ranks_of("Arcane Intellect")
        if (ab and auras.buff_up(P, ab) == true) or (ai and auras.buff_up(P, ai) == true) then return false end
        return not smart._upk.named_up(e.name)                -- 0.1.18: a rank this mage does not know
    end
    -- 1.2.25: Lightning Shield burns its charges in a fight and was recast every ~20 s (45 mana each at level 13): the 22:25 log
    -- went from 100 % to 1 % mana in one two-mob pull. In a fight it is only recast with mana to spare; Water Shield gives mana back.
    if e.name == "Lightning Shield" and c.in_combat() and c.mana() < 50 then return false end
    if auras.buff_up(P, e.ids) == true then return false end
    return not smart._upk.named_up(e.name)                    -- 0.1.18: any rank / the group version by name
end

smart._buff_missing = buff_missing                     -- tests

local no_cast = { since = nil, seen = -1e9, logged = -1e9 }
local NO_CAST_S, NO_CAST_GAP = 3.0, 10.0
no_cast.TICK_GAP = 2.0       -- s without a rotation tick: not one stretch of "nothing cast"

--- Seconds of fight with nothing cast at `t`, nil out of combat. 1.2.167: the rotation is not
--- ticked between fights, so a gap in the ticks starts the count again (a log read "416 s").
function no_cast.elapsed(t, fighting)
    if not fighting then
        no_cast.since = nil
        return nil
    end
    if t - no_cast.seen > no_cast.TICK_GAP then no_cast.since = nil end
    no_cast.seen = t
    no_cast.since = no_cast.since or t
    return t - no_cast.since
end
smart._no_cast = no_cast                               -- tests

--- 2026-12-05: a fight with a target and nothing cast for WAND.IDLE_S s, with a wand equipped: the wand fires
--- whatever the mana (the 07:09 rifleman stood 26 yd away, out of Fire Blast's reach, for 24 s of nothing).
function COND.wand_idle()
    if no_cast.since == nil or (izi.now() - no_cast.since) < WAND.IDLE_S then return false end
    local tg = mod("targeting")
    return tg ~= nil and type(tg.has_wand_equipped) == "function" and tg.has_wand_equipped(P) == true
end
--- Is `e` ready to go out this tick? false + why while it waits for its
--- resource or the global cooldown (no fail gap for either).
local function ready_now(e)
    if e.name == "Auto Shot" then return true end      -- a toggle, not a GCD cast
    local cq = mod("castq")
    local id = e.id
    local sp = spell_of(e)
    local off = cq and type(cq.off_gcd) == "function" and cq.off_gcd(id, sp) or false
    -- 2026-12-05: the wand is never started under the GCD - the spell that waits for the GCD would cut its shot
    -- ("Another action is in progress" right after "Shoot")
    if e.name == "Shoot" then off = false end
    if not off then
        local t = izi.now()
        if t - last_gcd_cast < GCD_LATENCY then return false, "just cast, waiting for the GCD" end
        local g = tonumber(safe(P.gcd_remains, P))
        if g and g > 0.05 then
            -- with the spell queue, the next spell is queued in the GCD's last moments
            local window = (queue_on() and cq and cq.QUEUE_WINDOW) or 0
            if g > window then return false, string.format("GCD %.1f s", g) end
        end
    end
    local costs = safe(function() return core.spell_book.get_spell_costs(id) end)
    if type(costs) == "table" then
        for i = 1, #costs do
            local k = costs[i]
            if type(k) == "table" and (k.required_buff_id or 0) == 0 and tonumber(k.cost) and k.cost > 0
                and POWER_NAMES[tonumber(k.cost_type) or -1] then
                local have = tonumber(safe(P.get_power, P, k.cost_type))
                if have and have < k.cost then
                    return false, string.format("pooling %s %d/%d", POWER_NAMES[k.cost_type] or ("power " .. k.cost_type),
                        have, k.cost)
                end
            end
        end
    end
    return true
end

-- Used only by the shaman's per-slot choice. built.list contains learned ranks.
-- An unavailable preferred totem must not suppress an affordable ready alternative.
function c.attacking_me()
    if memo.attacking_me == nil then
        local targeting = mod("targeting")
        memo.attacking_me = targeting and type(targeting.attackers) == "function"
            and tonumber(safe(targeting.attackers, P)) or 0
    end
    return memo.attacking_me
end

function c.totem_available(name)
    memo.totem_available = memo.totem_available or {}
    if memo.totem_available[name] ~= nil then return memo.totem_available[name] end
    local available = false
    for _, e in ipairs(built.list or {}) do
        if e.name == name and e.role == "totem" then
            local sh = mod("rotations/shaman")
            local opening = sh and sh.opening_totem and sh.opening_totem(name, c)
            available = (enabled(e) or opening) and ready_now(e) and c.cd_left(name) <= 0
                and (type(e.def.when) ~= "function" or e.def.when(c)) or false
            break
        end
    end
    memo.totem_available[name] = available
    return available
end
function c.totem_aoe_safe()
    local ck = mod("combatcheck")
    return ck and ck.breaks_cc(P, 10, c.area_units(), T) == nil or false
end
--- 1.2.170: no idle enemy within 10 yd of the player (an area totem would pull it).
function c.totem_pull_safe()
    local ck = mod("combatcheck")
    if not ck then return true end
    return ck.unpulled_near(safe(P.get_position, P), 10, c.area_units(), T) == nil
end
function c.totem_control_safe()
    local ck = mod("combatcheck")
    return ck and ck.slow_immune(T) ~= true and ck.slowed(T) ~= true and ck.held(T) ~= true or false
end

-- 2.270.0 (IZI game_object extensions):
--   * a damage spell is never cast into a target that is damage immune
--     (is_damage_immune - an evading mob running home, a bubble);
--   * a spell with a cast time is skipped when the target is under
--     TTD_HP % health and time_to_die says it dies before the cast lands -
--     the next instant / the auto attack finishes it. Above TTD_HP the
--     forecast is too young to trust.
local TTD_HP = 35
-- 2026-12-05 (Polestar Party logs, Dun Modr): "nothing cast for 24 s at Dark Iron Rifleman (25.6 yd): Frostbolt /
-- Fireball: target dies before the cast lands". The rifleman had fled at 3% and stood there 25 s losing no health; the
-- forecasts still held the damage seen before it ran, and two mages watched it until it died of something else. A
-- forecast is believed only while the target's health is really falling: a drop seen within DRAIN.S s (a DoT ticks
-- every 3 s, an ally swings every 2-3 s). Sampled every combat tick (smart.combat) and when asked.
local DRAIN = { S = 3.5, guid = nil, hp = nil, fell_t = -1e9 }
function DRAIN.sample()
    if not T then return end
    local g = safe(T.get_guid, T)
    local hp = tonumber(safe(T.get_health, T)) or c.thp()
    if g ~= DRAIN.guid then
        DRAIN.guid, DRAIN.hp, DRAIN.fell_t = g, hp, -1e9
        return
    end
    if type(hp) == "number" and type(DRAIN.hp) == "number" and hp < DRAIN.hp then DRAIN.fell_t = izi.now() end
    DRAIN.hp = hp
end
function DRAIN.falling()
    DRAIN.sample()
    return (izi.now() - DRAIN.fell_t) < DRAIN.S
end
smart._drain = DRAIN                                   -- tests
-- PP 0.2.98 / PQ 0.1.107 (user 2026-12-15: "rotation should never stop if player is out of range to cast a shorter range spell
-- when target is frozen ... continue to cast Frostbolt until target is in range to cast Ice Lance"; logs 2026-12-14/15: 17 of 40
-- "nothing cast for 3-4 s" lines read "Frostbolt: target dies before the cast lands" beside "Ice Lance: cast refused / GCD" at
-- 12-34 yd): the skip leaves the kill to an INSTANT - so it holds only while one can go out now (DIES.instant_ready: an enabled
-- instant damage spell, its own rule true, off cooldown, the target in its reach), and never once nothing was cast for
-- DIES.IDLE_S s. Otherwise the cast-time spell goes out: Frostbolt keeps casting until Ice Lance is in range.
local DIES = { IDLE_S = 1.5, ROLES = { "execute", "finisher", "proc", "damage", "filler" } }
function DIES.instant_ready(skip)
    for _, role in ipairs(DIES.ROLES) do
        local bucket = built.by_role[role]
        for i = 1, #(bucket or {}) do
            local e = bucket[i]
            if e ~= skip and not e.self and usable(e) then
                local sp = spell_of(e)
                local ct = sp and tonumber(safe(function() return cast_seconds(sp) end)) or nil
                if ct == 0 and (tonumber(c.cd_left(e.name)) or 0) <= 0
                    and (e.def.when == nil or safe(e.def.when, c) == true) and in_reach(e, T) then
                    return true, e.name
                end
            end
        end
    end
    return false
end
smart._dies = DIES                                     -- tests
local function dies_before(e)
    if not T then return false end
    local hp = c.thp()
    if type(hp) ~= "number" or hp > TTD_HP then return false end
    if not DRAIN.falling() then return false end       -- 2026-12-05: nothing is draining it
    if no_cast.since ~= nil and izi.now() - no_cast.since >= DIES.IDLE_S then return false end   -- 0.2.98: never a stall
    if not DIES.instant_ready(e) then return false end  -- 0.2.98: no instant can finish it now - cast this one
    local sp = spell_of(e)
    local ct = sp and tonumber(safe(function() return cast_seconds(sp) end)) or 0
    -- 2.274.0: health_prediction's incoming damage kills it first (adapt.lua)
    local ad = mod("adapt")
    if ad and ad.dies_first(T, ct) == true then return true end
    -- 1.16.0 (improvement 7): izi's own forecast, only with real damage data
    local ck = mod("combatcheck")
    if ck and ct > 0 and ck.dies_within(T, ct + 0.2) == true then return true end
    -- 2.315.0: IZI's time_to_die is fed by izi.on_update (no longer called);
    -- the health_prediction answer above stands alone
    return false
end

-- 1.16.0 (improvements 7, 9 and 10 of the API-dump review, combatcheck.lua):
--   * CROWD CONTROL: a control / sap spell or a snare is never cast into a
--     target immune to it, a snare never onto a target already slowed or
--     held; an AoE / control spell never goes off where a crowd-controlled
--     pack member (a sheep, a sap - CC that breaks on damage) would be hit.
--   * TIME TO DEATH: no DoT on a target izi forecasts dead within DOT_TTD s
--     (only with real data, has_time_to_die_data).
--   * FACING: the player is turned to the target first when izi says it is
--     not in front (is_looking_at_unit) - for at most FACE.MAX s per target,
--     then the cast goes out anyway (a wrong answer never blocks a fight).
local CK = {
    CC_ROLES = { control = true, sap = true },
    SNARES = { ["Wing Clip"] = true, ["Hamstring"] = true, ["Concussive Shot"] = true, ["Piercing Howl"] = true },
    DOT_TTD = 6,
    FACE = { guid = nil, since = 0, MAX = 0.8 },
}
--- 0.1.77: what the entry is meant to do to its target, for combatcheck.immune_for.
function c.action_kind(e)
    if e.role == "interrupt" then return "interrupt" end
    if CK.CC_ROLES[e.role] then return "cc" end
    if CK.SNARES[e.name] then return "snare" end
    return "damage"
end
--- 0.1.77: an immunity skip is logged once per spell, target and reason (a change of decision, not every tick).
c.skip_said = {}
function c.note_skip(e, why)
    local g = T and safe(T.get_guid, T) or nil
    local k = tostring(e.name) .. "|" .. tostring(g)
    if c.skip_said[k] == why then return end
    c.skip_said[k] = why
    local n = 0
    for _ in pairs(c.skip_said) do n = n + 1 end
    if n > 64 then c.skip_said = { [k] = why } end
    local el = mod("errorlog")
    if el and type(el.trail) == "function" then
        pcall(el.trail, "act", "skip %s on %s (%s): %s", tostring(e.name), tostring(safe(T.get_name, T)), tostring(g), tostring(why))
    end
end
local function ck_refuse(e)
    local ck = mod("combatcheck")
    if not ck or not T then return nil end
    local def, role = e.def, e.role
    if CK.CC_ROLES[role] or CK.SNARES[e.name] then
        -- 0.1.77: the spell's own crowd-control category (combatcheck.CC_OF), CC.ANY for an unknown one
        local cat = type(ck.CC_OF) == "table" and ck.CC_OF[e.name] or nil
        local mask = cat and type(ck.cc_mask) == "function" and ck.cc_mask(cat) or nil
        if ck.cc_immune(T, mask) == true then return "target immune to crowd control" end
    end
    if CK.SNARES[e.name] then
        if ck.slow_immune(T) == true then return "target immune to slows" end
        if ck.held(T) == true or ck.slowed(T) == true then return "target already slowed / held" end
    end
    -- 0.1.81: def.area - a damage entry that hits an area (Whirlwind, Fire Nova) is checked like an AoE entry; def.at
    -- puts the area somewhere else (Fire Nova: its Fire totem), and an unknown position defers the cast
    if role == "aoe" or role == "control" or def.area == true then
        local u
        if def.at then
            local pos = c.blast_pos(def.at)
            if not pos then return "area position unknown (" .. tostring(def.at) .. ")" end
            u = ck.breaks_cc_at(pos, def.r or 10, c.area_units())
        else
            local centre = (def.center == "self" or def.self) and P or T
            u = ck.breaks_cc(centre, def.r or 10, c.area_units(), T)
        end
        if u then return "would break crowd control on " .. tostring(safe(u.get_name, u)) end
    end
    if role == "debuff" and ck.dies_within(T, CK.DOT_TTD) == true then return "target dies before the DoT ticks" end
    if not rotation_only() and not e.self and not def.ground and e.name ~= "Auto Shot" then
        local f = ck.facing(P, T)
        local F = CK.FACE
        if f == false then
            local g = safe(T.get_guid, T)
            local t = izi.now()
            if g ~= F.guid then F.guid, F.since = g, t end
            -- 1.2.64 (user: "instantly begin attacking"): the turn is started and the cast goes out in the same tick; only after
            -- the client REFUSED a cast for facing (face_refused, 4 s) does a spell wait for the turn - 0.4 s at most
            -- (was 0.8 s, and 2.5 s after a refusal, before every spell of every fight)
            local mv = mod("movement")
            if mv and type(mv.face) == "function" then pcall(mv.face, T) end
            -- 1.2.83: a cast is never sent in the SAME frame as a turn that is still under way: it waits for the turn, 0.4 s at most
            -- (log 17:37:50: a 118 degree turn + a cast in one frame was the last thing before the connection dropped)
            if (t - F.since) < 0.4 then
                return "turning to face the target"
            end
        elseif f == true then
            F.guid = nil
        end
    end
    return nil
end

--- 1.2.170 PULL SAFETY: does entry `e` hit an area? Ground and "aoe" spells, and the
--- self-centred controls and shouts (Frost Nova, Thunder Clap).
function c.hits_area(e)
    local def = e.def
    return def.ground == true or e.role == "aoe" or def.area == true      -- 0.1.81: def.area (Whirlwind, Fire Nova)
        or ((e.role == "control" or e.role == "debuff") and def.self == true)
end

--- Why casting area entry `e` centred on `pos` would pull, or nil.
function c.would_pull(e, pos)
    local ck = mod("combatcheck")
    local u = ck and pos and ck.unpulled_near(pos, e.def.r or 10, c.area_units(), T)
    if u then return "would pull " .. tostring(safe(u.get_name, u)) end
    return nil
end

--- 1.2.171: why a SELF-CAST area entry would break crowd control, or nil. ck_refuse never ran
--- for self spells (Arcane Explosion, Frost Nova, Cone of Cold, Thunder Clap).
function c.self_would_break(e)
    local ck = mod("combatcheck")
    local u = ck and ck.breaks_cc(P, e.def.r or 10, c.area_units(), T)
    if u then return "would break crowd control on " .. tostring(safe(u.get_name, u)) end
    return nil
end

-- Polestar Questing 0.1.83 / Party 0.2.63 (user 2026-12-11: "keep casting until the enemy target is dead ... a casting
-- class should stay within there casting range, and use instant cast spells on fleeing enemy targets"). While the target
-- runs (c.tfleeing: movement/combat's chase flag or the rotation's own sample) a targeted spell with a cast time or a
-- channel goes out only when it lands: the player stands still and the target, at its measured speed away
-- (movement/combat C.flee_speed, else FLEE.SPEED yd/s), is still inside the spell's own maximum range
-- (izi spell.maximum_range, else FLEE.RANGE) when the cast ends. Otherwise the entry is skipped, so the instants further
-- down the list (Fire Blast, Frost Shock, Shadow Word: Pain, Arcane Shot ...) fire on the move. Instants and spells
-- usable while moving are never held by it. smart.FLEE.refuse(e) -> reason or nil.
smart.FLEE = { SPEED = 4.0, RANGE = 30, SLACK = 0.25, EDGE = 1.0 }
function smart.FLEE.refuse(e)
    if not T or e.self or e.role == "heal" or not c.tfleeing() then return nil end
    local sp = spell_of(e)
    if not sp then return nil end
    local ct = CHANNEL[e.name] and channel_seconds(e.name) or (tonumber(safe(function() return cast_seconds(sp) end)) or 0)
    if ct <= 0 or safe(sp.is_usable_while_moving, sp) == true then return nil end
    if c.moving() then return "target fleeing: instants only while chasing" end
    local mc = package.loaded["movement/combat"]
    local g = safe(T.get_guid, T)
    local v = mc and type(mc.flee_speed) == "function" and tonumber(mc.flee_speed(g)) or nil
    if not v or v <= 0 then v = smart.FLEE.SPEED end
    local mx = tonumber(safe(function() return sp.maximum_range end))
    if not mx or mx <= 0 then mx = smart.FLEE.RANGE end
    local d = tonumber(c.dist()) or 99
    if d + v * (ct + smart.FLEE.SLACK) <= mx - smart.FLEE.EDGE then return nil end
    return string.format("target fleeing: %.1f s cast would land out of range (%.0f yd, %.1f yd/s)", ct, d, v)
end

local function try(e, role_cond, opening)
    if not opening and not usable(e) then why_not[e.name] = "unticked / not in use" return false end
    if built.class == enums.class_id.SHAMAN then
        local sh = mod("rotations/shaman")
        if sh and not sh.allow(e, P, c, T) then why_not[e.name] = "Shaman spell priority" return false end
    end
    local now = izi.now()
    if (fail_until[e.key] or 0) > now then why_not[e.name] = "failed, retry soon" return false end
    local def = e.def
    if not form_ok(def) then why_not[e.name] = "wrong form / stance" return false end
    -- 1.7.12: def.any_time - the spell's own `when` alone decides (Icy Veins: in combat)
    if role_cond and not def.any_time and not role_cond(e) then why_not[e.name] = "role condition (" .. tostring(e.role) .. ")" return false end
    if def.when and safe(def.when, c) ~= true then why_not[e.name] = "its condition" return false end
    if not ctype_ok(def) then why_not[e.name] = "creature type" return false end
    if not e.self and e.role ~= "heal" and T then
        -- 0.1.77 (plan 2026-12-11 section 1): immunity judged for the PROPOSED action (combatcheck.immune_for). The old
        -- unmasked is_damage_immune() answer rejected every targeted spell - a root or an interrupt into a physically
        -- immune mob too. Damage: its own school mask (PHYSICAL / MAGICAL), the spell's own combat-log IMMUNE, or both
        -- kinds for Holy / mixed / the wand; crowd control: is_cc_immune(its category); snare: is_slow_immune;
        -- interrupt: never on immunity. A skipped spell leaves the next enabled entry eligible on the same target.
        local ck0 = mod("combatcheck")
        if ck0 and type(ck0.immune_for) == "function" then
            local why = ck0.immune_for(T, c.action_kind(e), e.id, e.name)
            if why then
                why_not[e.name] = why
                c.note_skip(e, why)
                return false
            end
        end
        if dies_before(e) then why_not[e.name] = "target dies before the cast lands" return false end
    end
    if not e.self and e.role ~= "heal" and T then
        local why = ck_refuse(e)                 -- 1.16.0: CC / immunity / DoT / facing
        if why then why_not[e.name] = why return false end
    end
    do                                           -- 0.1.83: a fleeing target - only what lands
        local why = smart.FLEE.refuse(e)
        if why then why_not[e.name] = why return false end
    end
    -- 1.2.171: crowd control for self-cast area spells
    if e.self and def.self and c.hits_area(e) then
        local why = c.self_would_break(e)
        if why then why_not[e.name] = why return false end
    end
    -- 1.2.170: self spells too; a ground spell is judged where it lands (below)
    if c.hits_area(e) and not def.ground then
        local why
        if def.at then                                  -- 0.1.81: Fire Nova - around its Fire totem, unknown = deferred
            local pos = c.blast_pos(def.at)
            why = pos and c.would_pull(e, pos) or (not pos and ("area position unknown (" .. tostring(def.at) .. ")")) or nil
        else
            local centre = (def.center == "self" or def.self) and P or T
            why = centre and c.would_pull(e, safe(centre.get_position, centre))
        end
        if why then why_not[e.name] = why return false end
    end
    -- 2.293.0: NEXT-SWING ABILITIES (Heroic Strike, Cleave, Maul, Raptor
    -- Strike) replace the next melee swing; pressed again while queued they
    -- are UN-queued (the 23:51 warrior session cast Heroic Strike every
    -- 0.1-0.4 s, toggling it). Not while the game says it is queued
    -- (is_current_spell), nor within one weapon swing of the last cast.
    if NEXT_SWING[e.name] then
        local queued = safe(function() return core.spell_book.is_current_spell(e.id) end) == true
        if queued then
            why_not[e.name] = "queued on the next swing"
            return false
        end
        -- 1.9.2 SWING TIMER (swingtimer.lua): once per swing, pressed in the
        -- window before the swing it replaces; without it the weapon-speed gap
        local stm = mod("swingtimer")
        if stm and type(stm.queue_ok) == "function" then
            local okq, why = stm.queue_ok(P, swing_press[e.name])
            if not okq then
                why_not[e.name] = why or "waiting for the swing"
                return false
            end
        else
            local spd = tonumber(safe(P.get_attack_speed, P)) or 2.6
            if spd <= 0 or spd > 10 then spd = 2.6 end
            if (izi.now() - (last_cast[e.key] or -1e9)) < spd then
                why_not[e.name] = "queued on the next swing"
                return false
            end
        end
    end
    local rdy, rwhy = ready_now(e)
    if not rdy then why_not[e.name] = rwhy return false end
    -- 2.274.0 / 1.9.2: in melee, a cast-time spell goes out right after a
    -- swing or when it ends before the next one - the swing timer
    -- (swingtimer.lua: combat log swings, the Swing Timer addon,
    -- auto_attack_helper); adapt.lua's check when the swing timer is not there
    if not e.self and e.role ~= "heal" and T and not CHANNEL[e.name] and range.melee(T, 5) == true then
        local sp1 = spell_of(e)
        local ct1 = sp1 and tonumber(safe(function() return cast_seconds(sp1) end)) or 0
        if ct1 > 0 then
            local stm = mod("swingtimer")
            local ad = mod("adapt")
            local sh = built.class == enums.class_id.SHAMAN and mod("rotations/shaman")
            local enhance = sh and type(sh.is_melee) == "function" and sh.is_melee()
            local okc
            if enhance then
                okc = stm and type(stm.melee_filler_ok) == "function" and stm.melee_filler_ok(P, ct1) == true
            elseif stm and type(stm.cast_ok) == "function" then okc = stm.cast_ok(P, ct1)
            elseif ad then okc = ad.swing_ok(P, ct1) ~= false end
            -- 1.2.64: never in the opener (target above 95 % health) - the first cast goes out at once
            if okc == false and (enhance or not (type(c.thp()) == "number" and c.thp() >= 95)) then
                why_not[e.name] = "waiting for the swing"
                return false
            end
        end
    end
    why_not[e.name] = "cast refused"
    -- EITHER (2.244.0): a spell whose target is not known (Eureka!) - the
    -- enemy first, then the player.
    -- audit R3: one target per tick - the enemy, then the player on a later tick
    if def.either then
        if T and not either_next[e.key] then
            if cast(e, T) == true then return true end
            either_next[e.key] = true
            return false
        end
        either_next[e.key] = nil
        fail_until[e.key] = nil
        return cast(e, P) == true
    end
    local unit = e.self and P or T
    if not in_reach(e, unit) then why_not[e.name] = "out of reach / not in sight" return false end
    local pos = nil
    if def.ground then
        -- 2.248.0: the spell_prediction MOST_HITS position first (predict.lua)
        local _, ppos = predicted(e)
        pos = ppos
        -- 2.245.0: aimed where the target WILL be when the spell lands - its
        -- cast time (a channel: 1 s into it) plus 0.3 s, at most 2 s ahead -
        -- by the documented future position (geometry.future_position).
        local sp0 = spell_of(e)
        local lead = (sp0 and tonumber(safe(function() return cast_seconds(sp0) end)) or 0)
            + (CHANNEL[e.name] and 1.0 or 0.3)
        if lead > 2.0 then lead = 2.0 end
        local geo = mod("geometry")
        pos = pos or (T and geo and type(geo.future_position) == "function" and geo.future_position(T, lead)) or nil
        if not pos then pos = T and safe(T.get_position, T) or nil end
        if not pos then return false end
        -- 1.2.168: crowd control is checked where the spell LANDS (ck_refuse looked around the target)
        local ck = mod("combatcheck")
        local held = ck and ck.breaks_cc_at(pos, def.r or 10, c.area_units())
        if held then
            why_not[e.name] = "would break crowd control on " .. tostring(safe(held.get_name, held))
            return false
        end
        local why = c.would_pull(e, pos)               -- 1.2.170
        if why then why_not[e.name] = why return false end
    end
    local cast_r = cast(e, unit, pos)
    if cast_r == true and NEXT_SWING[e.name] then
        swing_press[e.name] = tonumber(safe(function() return izi.now() end))     -- 1.9.2
    end
    return cast_r
end

smart._try, smart._begin, smart._c = try, begin, c     -- tests

-- ============================================================================
-- UPKEEP - buffs, forms, stances, imbues, pet
-- ============================================================================
-- Runs before the main casting guard. Cancellation and interrupt are separate
-- ticks: no retained native target and no repeated stop on the same enemy cast.
function COND.flee_control(sh)
    if not T or not sh.is_melee() or not c.in_combat() or not c.tfleeing() then return false end
    if not c.debuff("Frost Shock") then
        for _, e in ipairs(built.by_role.damage or {}) do
            if e.name == "Frost Shock" and try(e) then return true end
        end
    end
    for _, e in ipairs(built.by_role.totem or {}) do
        if e.name == "Earthbind Totem" and try(e, COND.totem) then return true end
    end
    return false
end

local interrupt_cancel_key, interrupt_cancel_at = nil, -1e9
--- 0.1.30 (user 2026-12-06: "ensure Mage rotation uses Counterspell spellid: 2139 to interrupt enemy target spells anytime
--- they are casting a interruptible spell"). IRQ holds the two pieces (one main-chunk local budget, see THROW):
---   IRQ.bucket  a Mage's interrupt list always carries Counterspell as spell 2139 when 2139 is learned and Counterspell is
---               ticked (default on) - the catalog's name lookup may have resolved another id or none at all;
---   IRQ.turn    Counterspell (any interrupt) refused only for facing - izi's is_castable_to_unit checks facing unless
---               skip_facing - turns the player to the caster (movement/facing, which never turns during a walk or a
---               backpedal), and the next tick casts. Before, a caster beside or behind the player was never interrupted.
smart.IRQ = { CS_ID = 2139, list = {}, sent = {},
    cs = { name = "Counterspell", role = "interrupt", id = 2139, ids = { 2139 }, key = "Counterspell|interrupt",
        def = { on = true } } }
function smart.IRQ.bucket(bucket)
    local I = smart.IRQ
    if built.class ~= enums.class_id.MAGE then return bucket end
    -- 0.1.50: Counterspell left to counterspell.lua (CS.tick at the top of combat_reaction); the rest of the bucket stays
    local out = I.list
    for k = #out, 1, -1 do out[k] = nil end
    for k = 1, #bucket do
        if bucket[k].name ~= "Counterspell" then out[#out + 1] = bucket[k] end
    end
    return out
end
function smart.IRQ.facing_only(sp, unit)
    return safe(function() return sp:is_castable_to_unit(unit,
        {skip_casting=true, skip_channeling=true, skip_moving=true, check_los=true, skip_facing=true}) end) == true
end
function smart.IRQ.turn(unit)
    -- 0.1.33 (audit TC-02): in Rotation Only the player steers - the bot never turns the character (an AXIOM walk is
    -- not what moves it there, so FA.face would allow the turn)
    local g = mod("gui")
    if type(g) == "table" and type(g.is_on) == "function" and g.is_on("rotation_only") == true then return false end
    local fa = package.loaded["movement/facing"]
    return type(fa) == "table" and type(fa.face) == "function" and safe(fa.face, P, unit) == true
end
function smart.combat_reaction(player, target)
    if not player or safe(player.is_valid, player) ~= true or not spellbook.ready() then return false end
    build(player)
    -- 0.1.50: the Mage's Counterspell first - any visible caster of an interruptible spell (counterspell.lua)
    if built.class == enums.class_id.MAGE then
        -- 0.1.51 (log 2026-12-08: "escape blink: no fresh AXIOM survey" 7 times as the mage died): escape.lua's ground
        -- survey is kept fresh on every combat update, also while a cast holds the rotation (it ticked only there)
        local esc = mod("escape")
        if esc and type(esc.tick) == "function" then pcall(esc.tick, player) end
        local cs = mod("counterspell")
        if cs and type(cs.tick) == "function" then
            local okc, spent = pcall(cs.tick, player, target)
            if okc and spent == true then return true end
        end
    end
    local sh = built.class == enums.class_id.SHAMAN and mod("rotations/shaman") or nil
    local bucket = smart.IRQ.bucket(built.by_role.interrupt or {})
    local busy = safe(player.is_channeling_or_casting, player) == true
    local candidates, seen = {}, {}
    -- 0.1.77 (plan section 3): one cast observation for every interrupt path (combatcheck.cast_of): GUID, spell id,
    -- cast / channel kind and start time; a cast already queued against is not asked for again
    local ckc = mod("combatcheck")
    local I = smart.IRQ
    local tnow = izi.now()
    for k, at in pairs(I.sent) do if tnow - at > 10 then I.sent[k] = nil end end
    local function add(unit)
        if not unit or safe(unit.is_valid, unit) ~= true or safe(unit.is_dead, unit) == true
            or safe(player.can_attack, player, unit) ~= true then return end
        local obs = ckc and type(ckc.cast_of) == "function" and ckc.cast_of(unit) or nil
        if not obs or not obs.interruptible or obs.rem <= 0 then return end
        local guid = obs.guid
        if not guid or seen[guid] then return end
        if obs.key and I.sent[obs.key] then return end
        seen[guid] = true
        candidates[#candidates + 1] = {unit=unit, channel=obs.kind == "channel", key=obs.key, obs=obs}
    end
    if #bucket > 0 then
        add(target)
        local targeting = mod("targeting")
        if targeting and type(targeting.threats) == "function" and safe(player.is_in_combat, player) == true then
            for _, unit in ipairs(targeting.threats(player, 40) or {}) do add(unit) end
        end
    end
    -- Check channeling enemies first, then other interruptible casts.
    for pass = 1, 2 do
        for _, candidate in ipairs(candidates) do
            if candidate.channel == (pass == 1) then
                begin(player, candidate.unit)
                -- Shamans use Earth Shock first; other learned interrupts are fallbacks.
                for priority = 1, (sh and 2 or 1) do
                    for _, e in ipairs(bucket) do
                        if (not sh or (e.name == "Earth Shock") == (priority == 1))
                            and usable(e) and (not sh or sh.allow(e, P, c, T)) and ready_now(e)
                            and in_reach(e, candidate.unit) and (fail_until[e.key] or 0) <= izi.now() then
                            local sp = spell_of(e)
                            local ready = sp and safe(function() return sp:is_castable_to_unit(candidate.unit,
                                {skip_casting=true, skip_channeling=true, skip_moving=true, check_los=true}) end) == true
                            local turn = sp and not ready and smart.IRQ.facing_only(sp, candidate.unit)
                            -- 0.1.77: re-read the cast right before acting - a changed cast (another member kicked it, a
                            -- second cast of the same spell) discards this decision
                            local same = ckc and type(ckc.same_cast) == "function" and ckc.same_cast(candidate.obs) or false
                            if (ready or turn) and same then
                                if busy then
                                    -- an unreadable cast identity never justifies stopping the player's own cast
                                    if candidate.key == nil then return false end
                                    if interrupt_cancel_key == candidate.key then return izi.now() - interrupt_cancel_at < 0.6 end
                                    if not pcall(core.input.cancel_spells) then return false end
                                    interrupt_cancel_key, interrupt_cancel_at = candidate.key, izi.now()
                                    state.set_note("Interrupt", "Stopping cast for " .. e.name)
                                    return true
                                end
                                if turn then
                                    if smart.IRQ.turn(candidate.unit) then
                                        state.set_note("Interrupt", "Turning to the caster for " .. e.name)
                                        return true
                                    end
                                elseif cast(e, candidate.unit) then
                                    state.set_note("Interrupt", e.name)
                                    if candidate.key then I.sent[candidate.key] = izi.now() end
                                    local el = mod("errorlog")
                                    if el and type(el.trail) == "function" then
                                        pcall(el.trail, "interrupt", "%s queued on %s spell %d (%s, %d ms left)", e.name,
                                            tostring(candidate.obs.guid), candidate.obs.id, candidate.obs.kind, candidate.obs.rem)
                                    end
                                    return true
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    if #candidates == 0 then interrupt_cancel_key = nil end
    if not sh then return false end
    if target and safe(target.is_valid, target) ~= true then target = nil end
    begin(player, target)
    if busy then return false end
    if COND.flee_control(sh) then return true end
    -- Utility still works with no enemy selected (self cleanses).
    for _, role in ipairs({"cleanse", "purge"}) do
        for _, e in ipairs(built.by_role[role] or {}) do
            if (role ~= "purge" or target and safe(player.can_attack, player, target) == true)
                and try(e, COND[role]) then return true end
        end
    end
    return false
end

local UPKEEP_ROLES = { "form", "buff", "cbuff", "imbue" }

local function is_resting()
    local healing = mod("healing")
    if healing and type(healing.is_resting) == "function" and healing.is_resting() == true then
        return true
    end
    local cons = mod("data/consumables")
    if cons then
        if type(cons.FOOD_AURA_IDS) == "table" and auras.buff_up(P, cons.FOOD_AURA_IDS) then return true end
        if type(cons.DRINK_AURA_IDS) == "table" and auras.buff_up(P, cons.DRINK_AURA_IDS) then return true end
    end
    return false
end

local pet_fail_until = 0

-- HUNTER PET (2.222.0): Call Pet 883 / Revive Pet 982, hard-coded, so a
-- dismissed pet is called and a dead one revived whether or not the spell
-- scan found them (pets.hunter_pet). The Spells-tab "Call Pet" tick still
-- switches pet handling off.
local HUNTER_PET = {
    call = { name = "Call Pet", role = "pet", id = 883, ids = { 883 }, self = true,
        key = "Call Pet|hunter", def = {} },
    revive = { name = "Revive Pet", role = "pet", id = 982, ids = { 982 }, self = true,
        key = "Revive Pet|hunter", def = {} },
    cast = function(x) return cast(x, P) == true end,
}

-- ============================================================================
-- MEND PET HOLD (2.284.0)
-- ============================================================================
-- Once Mend Pet is cast (out of combat), the Hunter does not move until the
-- pet is at MEND_TO % health: the channel lock holds it while it channels,
-- and Mend Pet is cast again when a channel ends with the pet still below.
-- Let go when the pet is healed, dies or is gone, a fight starts, a recast
-- fails (no mana), or after MEND_MAX s.
local MEND = { active = false, deadline = 0, MEND_TO = 90, MEND_MAX = 40 }

local function mend_trail(fmt, ...)
    local el = mod("errorlog")
    if el and type(el.trail) == "function" then pcall(el.trail, "pet", fmt, ...) end
end

local function mend_hold(pets, heal)
    if not MEND.active then return nil end
    local now = izi.now()
    local hp = pets.health_pct(P)
    local mv = mod("movement")
    local done = nil
    if not pets.alive(P) or hp == nil then done = "no pet"
    elseif hp >= MEND.MEND_TO then done = string.format("pet at %.0f%%", hp)
    elseif now > MEND.deadline then done = "time limit"
    elseif safe(P.is_in_combat, P) == true then done = "combat" end
    if done then
        MEND.active = false
        mend_trail("Mend Pet hold over: %s", done)
        if mv and type(mv.release) == "function" then pcall(mv.release) end
        return nil
    end
    if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
    state.set_note("Pet", string.format("Mend Pet - pet %.0f%% (to %d%%)", hp, MEND.MEND_TO))
    if safe(P.is_channeling_or_casting, P) == true then
        if mv and type(mv.prepare_channel) == "function" then pcall(mv.prepare_channel, P, 1.0) end
        return true
    end
    if heal and cast(heal, P) then
        MEND.deadline = math.max(MEND.deadline, now + 6)
        return true
    end
    if heal and (fail_until[heal.key] or 0) > now then
        MEND.active = false
        mend_trail("Mend Pet hold over: the recast failed (pet %.0f%%)", hp)
        return nil
    end
    return true                    -- waiting on the GCD
end

-- ============================================================================
-- HUNTER PET AGGRO (2.284.0, GUI "Pet Takes Aggro", Hunters only)
-- ============================================================================
-- With a living pet: the pet is sent in and the Hunter holds every attack of
-- its own - spells here, Auto Shot in targeting.start_auto_attack - until the
-- mob targets the pet, or targets the Hunter, or HPA.WAIT s pass. Then, while
-- the option is on, a mob within HPA.CLOSE yd of the Hunter starts the
-- back-jump: backward for HPA.BACK s, a jump HPA.JUMP_AT s in (still moving
-- backward), then stop - the Mage's Frost Nova back-off (movement.backpedal)
-- with its own timing; at most once every HPA.GAP s.
local HPA = { guid = nil, since = 0, released = false, bp_t = -1e9,
    WAIT = 6.0, CLOSE = 5, BACK = 2.5, JUMP_AT = 0.5, GAP = 4.0 }   -- 2.288.0: BACK 1.5 -> 2.5 s

local function hpa_on(player)
    if built.class ~= enums.class_id.HUNTER then return false end
    local g = mod("gui")
    if not (g and type(g.is_on) == "function" and g.is_on("hunter_pet_aggro") == true) then return false end
    local pets = mod("pets")
    return pets ~= nil and pets.alive(player or P) == true
end

--- True while the Hunter holds its own attacks so the pet takes the aggro.
function smart.hunter_pet_hold(player, target)
    if not player or not target or not spellbook.ready() then return false end
    build(player)
    if not hpa_on(player) then return false end
    local now = izi.now()
    local g = safe(target.get_guid, target)
    if g == nil then return false end
    if g ~= HPA.guid then HPA.guid, HPA.since, HPA.released = g, now, false end
    if HPA.released then return false end
    local tt = safe(target.get_target, target)
    local tg = (type(tt) == "table" or type(tt) == "userdata") and safe(tt.get_guid, tt) or nil
    local pets = mod("pets")
    local pet = pets and pets.get(player)
    local pg = pet and safe(pet.get_guid, pet) or nil
    local me = safe(player.get_guid, player)
    local why = nil
    if tg ~= nil and pg ~= nil and tg == pg then why = "the pet has the aggro"
    elseif tg ~= nil and me ~= nil and tg == me then why = "it attacks the hunter"
    elseif now - HPA.since >= HPA.WAIT then why = "waited " .. HPA.WAIT .. " s" end
    if why then
        HPA.released = true
        mend_trail("pet aggro on %s: %s after %.1f s - attacking", tostring(safe(target.get_name, target)),
            why, now - HPA.since)
        return false
    end
    return true
end

--- The back-jump: a mob within HPA.CLOSE yd. True when it started one.
local function hunter_back_jump()
    if not T or not hpa_on(P) or rotation_only() then return false end
    local now = izi.now()
    if now - HPA.bp_t < HPA.GAP then return false end
    if safe(T.is_dead_or_ghost, T) == true then return false end
    local d = c.dist()
    if type(d) ~= "number" or d > HPA.CLOSE then return false end
    local mv = mod("movement")
    if not (mv and type(mv.backpedal) == "function") then return false end
    if type(mv.backpedaling) == "function" and mv.backpedaling() then return false end
    HPA.bp_t = now
    if mv.backpedal(HPA.BACK, HPA.JUMP_AT) then
        mend_trail("back-jump: %s at %.1f yd", tostring(safe(T.get_name, T)), d)
        state.set_note("Hunter", "Back-jump")
        return true
    end
    return false
end

local function pet_upkeep()
    local pets = mod("pets")
    if not pets then return false end
    if built.class == enums.class_id.HUNTER and type(pets.hunter_pet) == "function"
        and smart.is_enabled("Call Pet", true) then
        local r = pets.hunter_pet(P, HUNTER_PET)
        if r ~= nil then return r == true end
    end
    local summon = nil
    local members = built.by_role.pet
    if members then
        for i = 1, #members do
            if usable(members[i]) then
                summon = members[i]
                break
            end
        end
    end
    if not summon then return false end
    if izi.now() < pet_fail_until then return false end
    if built.class == enums.class_id.HUNTER then
        pcall(pets.passive, P)
    end
    local heal = nil
    local hl = built.by_role.petheal
    if hl and hl[1] and usable(hl[1]) then heal = hl[1] end
    local revive = nil
    if built.class == enums.class_id.HUNTER and spellbook.family("Revive Pet") then
        revive = { name = "Revive Pet", role = "pet", id = spellbook.family("Revive Pet").id,
            ids = ranks_of("Revive Pet"), self = true, key = "Revive Pet|pet", def = {} }
    end
    local function learned(x) return x ~= nil end
    -- 2.284.0: a Mend Pet under way holds the Hunter until the pet is healed
    if built.class == enums.class_id.HUNTER and heal then
        local held = mend_hold(pets, heal)
        if held ~= nil then return held end
    end
    -- pets.maintain calls cast_self(spell, player, label).
    local function cast_self(x)
        if cast(x, P) then
            if built.class == enums.class_id.HUNTER and heal and x == heal then
                MEND.active, MEND.deadline = true, izi.now() + MEND.MEND_MAX
                mend_trail("Mend Pet: holding still until the pet is at %d%%", MEND.MEND_TO)
            end
            return true
        end
        pet_fail_until = izi.now() + 15
        return false
    end
    local acted = pets.maintain(P, {
        summon = summon, summon_label = summon.name,
        revive = revive,
        heal = heal, heal_ids = heal and heal.ids or nil,
        heal_label = heal and heal.name or nil,
        heal_pct = slider("pet_heal_pct", 50),
        learned = learned, cast_self = cast_self,
        min_level = (built.class == enums.class_id.HUNTER) and 10 or nil,
    })
    return acted == true
end

-- 1.29.0 (user): a mage that knows Arcane Brilliance and carries Arcane
-- Powder 17020 casts the highest known rank of Arcane Brilliance in place of
-- Arcane Intellect (the Arcane Intellect tick governs both).
local ARCANE_POWDER = 17020
local brilliance_e = nil
local function brilliance_swap(e)
    if e.name ~= "Arcane Intellect" or built.class ~= enums.class_id.MAGE or not enabled(e) then return e end
    local fam = spellbook.family("Arcane Brilliance")
    if not fam then return e end
    local bags = mod("bags")
    local n = bags and type(bags.count) == "function" and tonumber(safe(bags.count, ARCANE_POWDER)) or 0
    if not n or n < 1 then return e end
    local ids = (type(fam.ranks) == "table" and #fam.ranks > 0) and fam.ranks or { fam.id }
    if not brilliance_e or brilliance_e.id ~= fam.id or brilliance_e.def ~= e.def then
        brilliance_e = { def = e.def, name = "Arcane Brilliance", role = "buff", id = fam.id, ids = ids,
            self = true, key = "Arcane Brilliance|buff" }
    end
    return brilliance_e
end
smart._brilliance_swap = brilliance_swap

local function upkeep_step(in_combat)
    local now = izi.now()
    if (now - last_upkeep) < UPKEEP_GAP then return false end
    smart._upk.check_refusal(now)
    for r = 1, #UPKEEP_ROLES do
        local role = UPKEEP_ROLES[r]
        if not (role == "cbuff" and not in_combat) then
            local bucket = built.by_role[role]
            if bucket then
                for i = 1, #bucket do
                    local e = brilliance_swap(bucket[i])
                    if try(e, buff_missing) then
                        smart._upk.last = { key = e.key, name = e.name, t = now }
                        last_upkeep = now
                        state.set_note("Buff", e.name)
                        return true
                    end
                end
            end
        end
    end
    return false
end

--- Keep every ticked buff up. Called every tick by all three modes, in and
--- out of combat. Returns true when it cast something.
-- ============================================================================
-- BUFF RANDOMS (2.91.0)
-- ============================================================================
-- With "Buff Randoms" ticked, a mage out of combat hands Arcane Intellect
-- (spell 1459, Rank 1 - see random_buff) to
-- friendly players nearby who have neither it nor Arcane Brilliance. Never
-- in a fight, while resting or mounted, or under RANDOM.MANA mana; one player
-- per RANDOM.GAP; a player buffed is left alone for RANDOM.DONE, one that
-- could not be buffed (too low for the rank, out of reach) for RANDOM.FAIL.
-- audit H1 (2026-11-28): one table - smart.lua was at 195 of the 200 main-chunk locals Lua 5.1 allows
local RANDOM = { RANGE = 30, GAP = 4.0, DONE = 600, FAIL = 300, MANA = 50, SPELL_ID = 1459 }   -- SPELL_ID: Arcane Intellect, Rank 1
-- 0.1.5 (log 2026-12-04, 32 x "A more powerful spell is already active"): a stranger's Arcane Intellect / Arcane Brilliance of ANY
-- rank counts - the rank-id lists only hold the ranks THIS mage knows, so a higher-rank buff was never seen and the cast was refused
-- by the game. The aura NAME is read too.
RANDOM.NAMES = { ["Arcane Intellect"] = true, ["Arcane Brilliance"] = true }
RANDOM.has_named = function(unit)
    local list = safe(unit.get_buffs, unit)
    if type(list) ~= "table" then return false end
    for i = 1, #list do
        local b = list[i]
        if type(b) == "table" and RANDOM.NAMES[b.buff_name] then return true end
    end
    return false
end
-- 0.1.5: no random buff while an NPC window is open (it was cast every 4 s through a 4 minute trainer step in Ironforge)
RANDOM.window_open = function()
    if safe(function() return core.quests.is_gossip_frame_shown() end) == true then return true end
    local ts = safe(function() return core.quests.get_num_trainer_services() end)
    if type(ts) == "number" and ts > 0 then return true end
    local vs = safe(function() return core.game_ui.get_vendor_item_count() end)
    return type(vs) == "number" and vs > 0
end
local random_spell = nil
local random_next = 0
local random_seen = {}         -- guid -> time before which the player is skipped
local random_seen_n = 0

local function buff_randoms_on()
    local gui = mod("gui")
    return gui ~= nil and type(gui.is_on) == "function" and gui.is_on("buff_randoms") == true
end

local function random_buff()
    if built.class ~= enums.class_id.MAGE or not buff_randoms_on() then return false end
    local now = izi.now()
    if now < random_next then return false end
    random_next = now + 1.0
    if c.mana() < RANDOM.MANA then return false end
    if RANDOM.window_open() then return false end
    local ai = nil
    local list = built.by_role.buff
    if list then
        for i = 1, #list do
            if list[i].name == "Arcane Intellect" then ai = list[i] break end
        end
    end
    if not ai then return false end
    -- Rank 1, spell 1459, for strangers (2.92.0): any level can take it, so
    -- a low-level player never refuses the cast the way a high rank would.
    local known = false
    for i = 1, #ai.ids do
        if ai.ids[i] == RANDOM.SPELL_ID then known = true break end
    end
    if not known then return false end
    if random_spell == nil then
        random_spell = safe(izi.spell, RANDOM.SPELL_ID) or false
    end
    local sp = random_spell or nil
    if not sp or safe(sp.cooldown_up, sp) == false then return false end
    local ai_ids = ai.ids
    local ab_ids = ranks_of("Arcane Brilliance")
    local targeting = mod("targeting")
    local objs = targeting and type(targeting.visible_objects) == "function" and targeting.visible_objects() or nil
    if type(objs) ~= "table" then return false end
    local mv = mod("movement")
    local my_guid = safe(P.get_guid, P)
    local best, best_d = nil, nil
    for i = 1, #objs do
        local u = objs[i]
        if u and safe(u.is_valid, u) == true and safe(u.is_player, u) == true then
            local g = safe(u.get_guid, u)
            if g ~= nil and g ~= my_guid and (random_seen[g] or 0) <= now
                and safe(u.is_dead_or_ghost, u) ~= true
                and safe(P.can_attack, P, u) ~= true then
                local d = safe(P.distance_to, P, u)
                if type(d) == "number" and d <= RANDOM.RANGE and (best_d == nil or d < best_d)
                    and auras.buff_up(u, ai_ids) ~= true
                    and not (ab_ids and auras.buff_up(u, ab_ids) == true)
                    and not RANDOM.has_named(u) then
                    best, best_d = u, d
                end
            end
        end
    end
    if not best then return false end
    if mv and type(mv.has_los) == "function" and mv.has_los(P, best) ~= true then return false end
    local g = safe(best.get_guid, best)
    if random_seen_n > 200 then random_seen, random_seen_n = {}, 0 end
    random_seen_n = random_seen_n + 1
    random_next = now + RANDOM.GAP
    local ok = safe(function() return spellcheck.cast_safe(sp, best, "Arcane Intellect") end)
    if ok == true then
        random_seen[g] = now + RANDOM.DONE
        state.set_note("Buff", "Arcane Intellect on " .. tostring(safe(best.get_name, best) or "a player"))
        note("Arcane Intellect")
        return true
    end
    random_seen[g] = now + RANDOM.FAIL
    return false
end

--- 1.2.62 (user: "all the player buffs cast before the player uses a mount"): the name of the first ticked buff / form / imbue
--- that is missing and could be cast now, or nil. Casts nothing. A buff that failed recently (fail_until), one the class
--- cannot cast in its form, or one short of mana does not count - the mount does not wait for what cannot be cast.
function smart.buffs_pending(player)
    if not player or not spellbook.ready() then return nil end
    build(player)
    if #built.list == 0 then return nil end
    begin(player, nil, nil)
    if is_resting() then return nil end
    local now = izi.now()
    for r = 1, #UPKEEP_ROLES do
        local role = UPKEEP_ROLES[r]
        local bucket = role ~= "cbuff" and built.by_role[role] or nil
        if bucket then
            for i = 1, #bucket do
                local e = brilliance_swap(bucket[i])
                local def = e.def
                if usable(e) and (fail_until[e.key] or 0) <= now and form_ok(def) and not def.any_time
                    and (not def.when or safe(def.when, c) == true) and buff_missing(e) then
                    local rdy, why = ready_now(e)
                    if rdy or not (type(why) == "string" and why:find("pooling", 1, true)) then return e.name end
                end
            end
        end
    end
    return nil
end

function smart.upkeep(player)
    if not player or not spellbook.ready() then return false end
    if safe(player.is_mounted, player) == true then return false end
    -- 1.2.63 (user): no buff casts while riding (a mount, Ghost Wolf, Travel Form) - they wait for the next fight, so the
    -- player is not dismounted and mounted again for them
    do
        local mt = package.loaded["movement/mount"]
        if type(mt) == "table" and type(mt.riding) == "function" and safe(mt.riding, player) == true then return false end
    end
    -- 2.240.0: never over a cast or a channel. Ice Barrier went out during a
    -- Frostbolt cast (twice, 1 s apart); during Evocation, Blizzard or Arcane
    -- Missiles an instant cancels the channel. smart.combat already waited.
    if safe(player.is_channeling_or_casting, player) == true then return false end
    build(player)
    if #built.list == 0 then return false end
    begin(player, nil, nil)
    if is_resting() then return false end
    local fighting = c.in_combat()
    -- In a fight a heal comes before a rebuff: leave it to the combat
    -- rotation while health is under the heal line.
    if fighting and c.hp() < c.heal_pct() then return false end
    if upkeep_step(fighting) then return true end
    if not fighting and pet_upkeep() then return true end
    if not fighting and random_buff() then return true end
    return false
end

-- ============================================================================
-- ROTATION ORDER (1.9.2, ported from Forever's priority.lua)
-- ============================================================================
-- With "Use My Rotation Order" (mfz_rotation_order, default off) the enabled
-- Spells-tab rows are tried lowest order number first - one callback per
-- spell, the first that casts wins the tick. A class spell keeps its own
-- checks through try(): its role condition (a buff / form / imbue only while
-- missing, an interrupt only at a caster, ...), its `when`, range, resource
-- and the GCD; a racial or other castable spell goes through the existing
-- racials tick (racials.tick_one: the same checks and caster). The recorder
-- (priority.lua) gets every invocation, its result and why it failed. Off:
-- COMBAT_ORDER below runs exactly as before.
local UPKEEP_SET = { form = true, buff = true, cbuff = true, imbue = true }
local function role_cond(e)
    if UPKEEP_SET[e.role] then return buff_missing end
    return COND[e.role]
end
-- 0.1.81: EVERY catalog entry of a spell, in catalog order. One Spells-tab row and one saved number per spell; at that
-- number each entry is tried with its own role condition and `when` (Earth Shock: interrupt, then damage; Whirlwind:
-- aoe, then damage), and the first that casts wins. Only the first entry was kept before, so a spell lost its other uses.
local entry_of = setmetatable({}, { __mode = "k" })
local function entries_by_name()
    local m = entry_of[built]
    if m then return m end
    m = {}
    for i = 1, #built.list do
        local e = built.list[i]
        local l = m[e.name]
        if not l then l = {} m[e.name] = l end
        l[#l + 1] = e
    end
    entry_of[built] = m
    return m
end
-- 0.1.81: pet rows (summon, Mend Pet / Health Funnel) stay with the pet maintenance (pet_upkeep / pets.maintain): out of
-- combat only, as smart.upkeep runs it, and only for what that policy calls for - never a summon over a living pet
local pack_interrupt                       -- defined below (forward declaration)
smart.PET_ROLES = { pet = true, petheal = true }
function smart.priority_entry(e, player, target, ctx)
    if e.role == "cbuff" and not c.in_combat() then return false, "combat buff - out of combat" end
    if e.role == "interrupt" and pack_interrupt() then return true end
    if smart.PET_ROLES[e.role] then
        if c.in_combat() then return false, "pet upkeep runs out of combat" end
        if pet_upkeep() then return true end
        return false, "pet maintenance: nothing needed"
    end
    local ok = try(e, role_cond(e)) == true
    return ok, (not ok) and why_not[e.name] or nil
end
local function priority_combat(player, target, ctx, pr)
    local rows = pr.sorted(built.rows, function(row)
        local on, active = smart.row_state(row)
        return on and active
    end)
    if #rows == 0 then return false end
    local by_name = entries_by_name()
    pr.begin_tick(T and "combat" or "no target")
    local winner, win_i = nil, nil
    for i = 1, #rows do
        local row = rows[i]
        local list = by_name[row.name]
        local ok, why = false, nil
        if list then
            for k = 1, #list do
                ok, why = smart.priority_entry(list[k], player, target, ctx)
                if ok then break end
            end
        else
            local rm = mod("racials")
            ok = rm ~= nil and type(rm.tick_one) == "function" and rm.tick_one(player, target, ctx, row.name) == true
            if not ok then why = "not wanted / not ready now (racial or other spell)" end
        end
        pr.invoke(row.name, row.id, ok, why, false)
        if ok then
            winner, win_i = row.name, i
            break
        end
    end
    -- skipped but ready: lower in the order than the winner (recording only)
    if winner and pr.recording() then
        for i = win_i + 1, #rows do
            local l = by_name[rows[i].name]
            local e = l and l[1]
            if e and usable(e) and ready_now(e) then pr.note_skipped(rows[i].name, rows[i].id, winner) end
        end
    end
    pr.end_tick(winner, T and safe(T.get_name, T) or nil)
    if winner then
        no_cast.since = nil
        return true
    end
    return false
end

-- ============================================================================
-- COMBAT
-- ============================================================================
local COMBAT_ORDER = {
    { "interrupt", COND.interrupt }, { "heal", COND.heal }, { "defensive", COND.defensive },
    { "totem", function(e)
        local sh = built.class == enums.class_id.SHAMAN and mod("rotations/shaman")
        return sh and sh.urgent_totem(e, c) and COND.totem(e)
    end },
    { "cleanse", COND.cleanse }, { "purge", COND.purge },
    { "totem", function(e)
        local sh = built.class == enums.class_id.SHAMAN and mod("rotations/shaman")
        return sh and sh.opening_totem and sh.opening_totem(e.name, c) and COND.totem(e)
    end, true },
    "racials", "upkeep",
    { "seal", COND.seal },
    "adapt_kill",
    { "resource", COND.resource }, { "opener", COND.opener }, { "execute", COND.execute },
    { "control", COND.control }, { "proc", COND.proc }, { "debuff", COND.debuff }, { "totem", COND.totem },
    { "cooldown", COND.cooldown }, { "aoe", COND.aoe }, { "finisher", COND.finisher },
    { "damage", COND.damage }, { "filler", COND.filler },
}

-- KILL NOW (2.274.0, adapt.lua): a ticked damage / filler / finisher /
-- execute spell whose damage takes the target's remaining health is tried
-- before the rest of the rotation, the fastest cast first.
local KILL_ROLES = { "execute", "finisher", "proc", "damage", "filler" }   -- 2026-12-06: a killing Ice Lance too
local KILL_SKIP = { ["Shoot"] = true, ["Auto Shot"] = true, ["Attack"] = true }
local kill_pool = {}
local function adapt_kill(ad)
    if not T or type(ad.killers) ~= "function" then return false end
    for i = #kill_pool, 1, -1 do kill_pool[i] = nil end
    local cond_of = {}
    for r = 1, #KILL_ROLES do
        local bucket = built.by_role[KILL_ROLES[r]]
        if bucket then
            for k = 1, #bucket do
                local e = bucket[k]
                if not KILL_SKIP[e.name] and not e.self then
                    kill_pool[#kill_pool + 1] = e
                    cond_of[e] = KILL_ROLES[r]
                end
            end
        end
    end
    if #kill_pool == 0 then return false end
    local list = ad.killers(kill_pool, P, T)
    for i = 1, #list do
        local e = list[i]
        local role = cond_of[e]
        local cond = (role == "finisher" and COND.finisher) or (role == "execute" and COND.execute) or nil
        if try(e, cond) then
            note(e.name .. " (kill)")
            return true
        end
    end
    return false
end

local ADAPT_ORDERED = { damage = true, filler = true, finisher = true, execute = true }

--- The AoE bucket sorted by predicted hits, most first (stable).
local aoe_sorted = {}
local function aoe_by_hits(bucket)
    local n = #bucket
    for i = 1, n do
        local e = bucket[i]
        local h = (T and enabled(e)) and aoe_count(e) or 0
        aoe_sorted[i] = { e = e, h = type(h) == "number" and h or 0, i = i }
    end
    for i = #aoe_sorted, n + 1, -1 do aoe_sorted[i] = nil end
    table.sort(aoe_sorted, function(a, b)
        if a.h ~= b.h then return a.h > b.h end
        return a.i < b.i
    end)
    local out = {}
    for i = 1, n do out[i] = aoe_sorted[i].e end
    return out
end

--- Interrupt any caster in the pack, not only the current target.
--- 0.1.13 (user 2026-12-05, spellguard.lua): interrupt `unit`'s cast now with a ticked interrupt spell, through
--- smart's own gates (learned, cooldown, range, form). true when one went out.
function smart.interrupt_unit(player, unit, pack)
    if not player or not unit or not spellbook.ready() then return false end
    build(player)
    local bucket = smart.IRQ.bucket(built.by_role.interrupt or {})
    if #bucket == 0 then return false end
    begin(player, unit, pack)
    local ck = mod("combatcheck")
    local obs = ck and type(ck.cast_of) == "function" and ck.cast_of(unit) or nil
    for k = 1, #bucket do
        if try(bucket[k], COND.interrupt) then
            if obs and obs.key then smart.IRQ.sent[obs.key] = izi.now() end     -- 0.1.77: queued for this cast instance
            return true
        end
    end
    return false
end

--- 0.1.13: hold the Paladin aura upkeep for `seconds` (a resistance aura put up against an incoming spell).
function smart.hold_aura_group(seconds)
    smart.aura_hold_until = izi.now() + (tonumber(seconds) or 0)
end

pack_interrupt = function()
    local bucket = built.by_role.interrupt
    if not bucket or type(PACK) ~= "table" then return false end
    local keep = T
    for i = 1, #PACK do
        local u = PACK[i]
        if u and safe(u.is_channeling_or_casting, u) == true then
            -- 2.306.0 (audit IZI-3): the per-tick memo (distance, target HP,
            -- immunity...) belongs to T - cleared when T is swapped and back,
            -- or the add's values were used for the real target
            T = u
            for k0 in pairs(memo) do memo[k0] = nil end
            local ck = mod("combatcheck")
            local obs = ck and type(ck.cast_of) == "function" and ck.cast_of(u) or nil
            for k = 1, #bucket do
                if try(bucket[k], COND.interrupt) then
                    if obs and obs.key then smart.IRQ.sent[obs.key] = izi.now() end   -- 0.1.77
                    T = keep
                    for k0 in pairs(memo) do memo[k0] = nil end
                    return true
                end
            end
            T = keep
            for k0 in pairs(memo) do memo[k0] = nil end
        end
    end
    T = keep
    return false
end

-- ============================================================================
-- ROGUE THROW (2.224.0)
-- ============================================================================
-- With "Throw" ticked (Spells tab), Throw (2764) known and a throwing weapon
-- in the ranged slot, a rogue pulls each new target from THROW.STAND yards
-- (inside Throw's 30), once, then holds position until the mob reaches melee
-- and only then starts the ticked melee rotation. rotations/rogue.lua asks
-- smart.rogue_throw_range for its engage distance, which is what makes
-- combat movement stop at the throw distance and stay there.
--   * not thrown within THROW.PLAN s of getting ready (line of sight, a
--     failing cast) -> given up for that target, the rogue closes in;
--   * the mob not in melee THROW.WAIT s after the throw (a caster, a runner,
--     an evading mob) -> the rogue closes in.
local THROW = { ID = 2764, RANGE = 30, STAND = 28, PLAN = 6.0, WAIT = 8.0, MELEE = 5 }   -- audit H1: one main-chunk local
local RT = { guid = nil, plan_t = nil, thrown_t = nil, done = false,
    e = { name = "Throw", role = "pull", id = THROW.ID, ids = { THROW.ID },
        key = "Throw|pull", def = { on = true } } }

local function throw_ready(player)
    if built.class ~= enums.class_id.ROGUE then return false end
    if not smart.is_enabled("Throw", true) then return false end
    -- A Stealth opener comes first (2.228.0).
    if smart.is_enabled("Stealth", true) and spellbook.family("Stealth") ~= nil
        and safe(player.is_in_combat, player) ~= true then
        return false
    end
    local known = spellbook.family("Throw") ~= nil
        or safe(function() return core.spell_book.is_spell_learned(THROW.ID) end) == true
    if not known then return false end
    local tg = mod("targeting")
    return tg ~= nil and type(tg.has_thrown_equipped) == "function"
        and tg.has_thrown_equipped(player) == true
end

--- Follow the target: a new GUID starts a new pull - only to open a fight.
--- A target picked up while already in combat (an add) is fought in melee;
--- the rogue never walks back out to throw.
local function throw_track(player, target)
    local g = target and safe(target.get_guid, target) or nil
    if g == nil then return nil end
    if g ~= RT.guid then
        RT.guid, RT.plan_t, RT.thrown_t = g, nil, nil
        RT.done = safe(player.is_in_combat, player) == true
    end
    return g
end

--- Can this rogue throw-pull at all right now (ticked, known, equipped)?
function smart.rogue_can_throw(player)
    if not player or not spellbook.ready() then return false end
    build(player)
    return throw_ready(player)
end

--- The rogue's engage distance while a throw pull is under way, else nil.
function smart.rogue_throw_range(player, target)
    if not player or not target or not spellbook.ready() then return nil end
    build(player)
    if built.class ~= enums.class_id.ROGUE then return nil end
    if throw_track(player, target) == nil or RT.done then return nil end
    local now = izi.now()
    local d = safe(player.distance_to, player, target)
    if type(d) == "number" and d <= THROW.MELEE then
        RT.done = true                         -- it came to us: melee now
        return nil
    end
    if RT.thrown_t then
        if (now - RT.thrown_t) >= THROW.WAIT then
            RT.done = true
            state.set_note("Throw", "mob did not come - closing in")
            return nil
        end
        return THROW.STAND                     -- hold: let it come
    end
    if not throw_ready(player) then return nil end
    if RT.plan_t and (now - RT.plan_t) >= THROW.PLAN then
        RT.done = true
        state.set_note("Throw", "no throw landed - closing in")
        return nil
    end
    return THROW.STAND
end

--- Throw at T when the pull calls for it. True when it cast. While waiting
--- for the mob it returns false: the rotation still runs (Evasion on an add),
--- and its melee spells cannot reach from here anyway.
local function rogue_throw()
    if built.class ~= enums.class_id.ROGUE or not T then return false end
    if throw_track(P, T) == nil or RT.done then return false end
    if RT.thrown_t then
        if c.dist() > THROW.MELEE and (izi.now() - RT.thrown_t) < THROW.WAIT then
            state.set_note("Throw", "waiting for the mob to reach melee")
        end
        return false
    end
    if not throw_ready(P) then return false end
    local d = c.dist()
    if d > THROW.RANGE or d <= THROW.MELEE then return false end
    RT.plan_t = RT.plan_t or izi.now()
    if not sees(T) then return false end
    if (fail_until[RT.e.key] or 0) > izi.now() then return false end
    if cast(RT.e, T) then
        RT.thrown_t = izi.now()
        return true
    end
    return false
end

-- ============================================================================
-- ROGUE STEALTH OPENER (2.228.0)
-- ============================================================================
-- With "Stealth" ticked and known, a rogue opening a fight (not in combat)
-- casts Stealth once the target is within STEALTH_AT yards, walks in with
-- no auto attack (targeting.start_auto_attack holds it while stealthed and
-- out of combat), steps into the target's rear arc (movement/combat
-- behind_step, asked through rogue.combat_profile want_behind) and opens
-- with Backstab. Nothing else is cast while it sneaks in, so Stealth holds.
--   * Backstab unticked / unknown           -> no positioning; the first
--     ticked melee spell opens from Stealth;
--   * not behind BEHIND_MAX s after reaching melee -> open with the rotation
--     (Sinister Strike);
--   * Stealth refused / not yet castable    -> no opener for this target;
--   * the fight has begun some other way    -> normal rotation.
-- The Throw pull (above) is skipped while a Stealth opener is wanted.
local STEALTH_AT = 25
local STEALTH_MELEE = 5
-- PICK POCKET (2.256.0): a stealthed Rogue on a HUMANOID target tries Pick
-- Pocket (921) once, within PP_RANGE, then opens at once - whether it
-- worked or not. Cast directly (not queued, no GCD hold) so the opener is
-- not delayed; a loot window it opens is emptied and closed.
local PICK_POCKET = 921
local PP_RANGE = 5
local BEHIND_MAX = 4.0
local SO = { guid = nil, reached_t = nil, done = false, pp = false, pp_loot = 0, sap = false }
-- SAP (2.277.0): while stealthed and sneaking in, a pack member other than
-- the target - humanoid, alive, not in combat, within SAP_NEAR yd of the
-- target and in melee reach of the rogue - is sapped, once per pull.
local SAP_NEAR = 10
local SAP_REACH = 5

local function entry_named(name)
    local list = built.list
    for i = 1, #list do
        if list[i].name == name then return list[i] end
    end
    return nil
end

local function stealth_entry()
    local e = entry_named("Stealth")
    if e and usable(e) then return e end
    return nil
end

local function backstab_entry()
    local e = entry_named("Backstab")
    if e and usable(e) then return e end
    return nil
end

local function is_stealthed(player)
    local v = safe(player.stealth_up, player)
    if type(v) == "boolean" then return v end
    local ids = ranks_of("Stealth")
    return ids ~= nil and auras.buff_up(player, ids) == true
end

--- Is a Stealth opener wanted on `target` (rogue, Stealth ticked + known,
--- not yet in combat, not given up on this target)?
local function stealth_wanted(player, target)
    if built.class ~= enums.class_id.ROGUE or not player or not target then return false end
    local g = safe(target.get_guid, target)
    if g == nil then return false end
    if g ~= SO.guid then
        SO.guid, SO.reached_t, SO.pp, SO.sap = g, nil, false, false
        SO.done = safe(player.is_in_combat, player) == true
    end
    if SO.done then return false end
    if safe(player.is_in_combat, player) == true then
        SO.done = true
        return false
    end
    return stealth_entry() ~= nil or is_stealthed(player)
end

--- 3.1.0: the Stealth opener and whether it needs the rear arc. Dagger:
--- Ambush (Backstab when Ambush is not known / unticked), from behind.
--- No dagger: Cheap Shot, no positioning. nil when none is usable.
local function stealth_opener(player)
    if dagger_equipped(player) then
        local a = entry_named("Ambush")
        if a and usable(a) then return a, true end
        local b = backstab_entry()
        if b then return b, true end
    end
    local cs = entry_named("Cheap Shot")
    if cs and usable(cs) then return cs, false end
    return nil, false
end

-- ROGUE GOUGE (3.1.0): opening without Stealth (or already in combat) with
-- a dagger: Gouge (incapacitates GOUGE_HOLD s), step behind, Backstab. Any
-- damage breaks Gouge, so nothing else is cast and auto attack is held
-- (smart.rogue_hold_auto) until Backstab. Once per target; Gouge on
-- cooldown / refused, or not behind in time -> the normal rotation.
local GOUGE_HOLD = 3.5
local GO = { guid = nil, t = nil, done = false }

local function gouge_reset(target)
    local g = target and safe(target.get_guid, target) or nil
    if g ~= GO.guid then GO.guid, GO.t, GO.done = g, nil, false end
end

local function gouge_active(target)
    gouge_reset(target)
    return GO.t ~= nil and not GO.done and (izi.now() - GO.t) <= GOUGE_HOLD
end

--- movement: should the rogue step behind `target` now? (combat profile)
function smart.rogue_wants_behind(player, target)
    if not player or not target or not spellbook.ready() then return false end
    build(player)
    if built.class ~= enums.class_id.ROGUE then return false end
    -- 3.1.0: the Gouge window - Backstab from behind
    if gouge_active(target) then return true end
    if not stealth_wanted(player, target) or not is_stealthed(player) then return false end
    local op, need_behind = stealth_opener(player)
    if not (op and need_behind) then return false end
    return not SO.reached_t or (izi.now() - SO.reached_t) < BEHIND_MAX
end

--- 3.1.0: no auto attack now - stealthed before the opener, or the target is
--- Gouged and Backstab has not landed (a swing would break either).
function smart.rogue_hold_auto(player, target)
    if not player or not target or built.class ~= enums.class_id.ROGUE then return false end
    if gouge_active(target) then return true end
    return safe(player.is_in_combat, player) ~= true and is_stealthed(player)
end

--- Is a Stealth opener under way or wanted (the Throw pull stands aside)?
function smart.rogue_stealth_wanted(player, target)
    if not player or not target or not spellbook.ready() then return false end
    build(player)
    return stealth_wanted(player, target)
end

--- 2.256.0: a Pick Pocket loot window is emptied and closed (never waited on).
local function pick_pocket_loot()
    if (SO.pp_loot or 0) < izi.now() then return end
    local n = safe(function() return core.game_ui.get_loot_item_count() end)
    if type(n) ~= "number" or n <= 0 then return end
    for _, i in ipairs(require("lootorder").order(n)) do   -- quest items first (lootorder.lua)
        pcall(function() core.input.loot_item(i) end)
    end
    pcall(function() core.input.close_loot() end)
    SO.pp_loot = 0
end

--- Per combat decision. True = handled (cast, or holding Stealth).
local function rogue_stealth()
    pick_pocket_loot()
    if not stealth_wanted(P, T) then return false end
    local now = izi.now()
    local d = c.dist()
    if not is_stealthed(P) then
        if d > STEALTH_AT then return false end
        local e = stealth_entry()
        if e and (fail_until[e.key] or 0) <= now and cast(e, P) then
            state.set_note("Stealth", "sneaking in")
            return true
        end
        SO.done = true                     -- cannot stealth now: open normally
        return false
    end
    if d <= STEALTH_MELEE then SO.reached_t = SO.reached_t or now end
    -- SAP (2.277.0): the add next to the target, before the opener
    if not SO.sap and type(PACK) == "table" then
        local e = entry_named("Sap")
        if e and usable(e) and (fail_until[e.key] or 0) <= now then
            local humanoid = enums.creature_type and enums.creature_type.HUMANOID
            local tg = safe(T.get_guid, T)
            for i = 1, #PACK do
                local u = PACK[i]
                if u and safe(u.get_guid, u) ~= tg and safe(u.is_dead_or_ghost, u) ~= true
                    and safe(u.is_in_combat, u) ~= true
                    and type(humanoid) == "number" and safe(u.get_creature_type, u) == humanoid then
                    local dt = tonumber(safe(T.distance_to, T, u))
                    local dp = tonumber(safe(P.distance_to, P, u))
                    if dt and dp and dt <= SAP_NEAR and dp <= SAP_REACH then
                        local rdy = ready_now(e)
                        if not rdy then return true end      -- hold Stealth for the energy
                        SO.sap = true
                        if cast(e, u) then
                            state.set_note("Stealth", "sapped " .. tostring(safe(u.get_name, u)))
                            local el = mod("errorlog")
                            if el and type(el.trail) == "function" then
                                pcall(el.trail, "rotation", "Sap on %s (%.1f yd from the target)",
                                    tostring(safe(u.get_name, u)), dt)
                            end
                            return true
                        end
                        break
                    end
                end
            end
        end
    end
    -- PICK POCKET (2.256.0), then straight on to the opener this same tick
    if not SO.pp and d <= PP_RANGE and c.ttype("HUMANOID") then
        SO.pp = true
        local known = safe(function() return core.spell_book.is_spell_learned(PICK_POCKET) end) == true
        if known then
            local sp = safe(izi.spell, PICK_POCKET)
            -- audit R2: one send per tick
            local ok = sp and safe(function() return spellcheck.cast_safe(sp, T, "Pick Pocket") end) == true
            SO.pp_loot = now + 2.0
            local el = mod("errorlog")
            if el and type(el.trail) == "function" then
                pcall(el.trail, "rotation", "Pick Pocket on %s (%.1f yd): %s - opening now",
                    tostring(safe(T.get_name, T)), d, ok and "cast" or "refused")
            end
        end
    end
    -- 3.1.0: Ambush (dagger, from behind) or Cheap Shot (no dagger)
    local op, need_behind = stealth_opener(P)
    if op and need_behind then
        if d <= STEALTH_MELEE and c.behind() then
            if try(op, nil) then
                SO.done = true
                state.set_note("Stealth", "opened with " .. op.name)
                return true
            end
        end
        if SO.reached_t and (now - SO.reached_t) >= BEHIND_MAX then
            -- could not get behind: Cheap Shot from the front, else the rotation
            local cs = entry_named("Cheap Shot")
            if cs and usable(cs) and d <= STEALTH_MELEE and try(cs, nil) then
                SO.done = true
                state.set_note("Stealth", "not behind - opened with Cheap Shot")
                return true
            end
            SO.done = true
            state.set_note("Stealth", "not behind - opening from the front")
            return false
        end
        state.set_note("Stealth", d <= STEALTH_MELEE and "getting behind" or "sneaking in")
        return true                        -- hold: nothing that breaks Stealth
    end
    if op then
        -- Cheap Shot: no positioning - in melee it opens (waiting for energy)
        if d <= STEALTH_MELEE then
            if try(op, nil) then
                SO.done = true
                state.set_note("Stealth", "opened with " .. op.name)
                return true
            end
            if SO.reached_t and (now - SO.reached_t) >= BEHIND_MAX then
                SO.done = true
                return false
            end
        end
        state.set_note("Stealth", "sneaking in")
        return true
    end
    -- No opener: the first ticked melee spell opens once in reach.
    if d <= STEALTH_MELEE then
        SO.done = true
        return false
    end
    return true
end

--- 3.1.0: Gouge -> Backstab (dagger, no Stealth opener). True = handled.
local function rogue_gouge()
    if built.class ~= enums.class_id.ROGUE or not T or not P then return false end
    gouge_reset(T)
    if GO.done then return false end
    if c.stealthed() then return false end            -- the Stealth opener's turn
    if not c.dagger() then GO.done = true return false end
    local go, bs = entry_named("Gouge"), backstab_entry()
    if not (go and usable(go) and bs) then GO.done = true return false end
    local now = izi.now()
    if not GO.t then
        if c.dist() > STEALTH_MELEE then return false end   -- walking in
        if (fail_until[go.key] or 0) > now then GO.done = true return false end
        if try(go, nil) then
            GO.t = now
            pcall(function() core.input.stop_attack() end)   -- a swing would break it
            state.set_note("Rogue", "Gouge - stepping behind for Backstab")
            return true
        end
        local _, why = ready_now(go)
        if type(why) == "string" and why:find("energy", 1, true) then return true end   -- wait for it
        GO.done = true                                    -- cooldown / refused
        return false
    end
    if (now - GO.t) > GOUGE_HOLD then
        GO.done = true
        state.set_note("Rogue", "Gouge over - not behind in time")
        return false
    end
    if c.behind() then
        if try(bs, nil) then
            GO.done = true
            state.set_note("Rogue", "Backstab after Gouge")
        end
        return true                                       -- or waiting for the energy
    end
    state.set_note("Rogue", "Gouged - getting behind")
    return true                                           -- hold: nothing breaks Gouge
end

--- One combat decision. `ctx.enemies` is the pack the caller scanned.
local snap_at = -1e9
function COND.ranked_totems(bucket, sh)
    if not bucket or not sh or type(sh.totem_priority) ~= "function" then return bucket end
    local ranked = {}
    for _, entry in ipairs(bucket) do
        local score = sh.totem_priority(entry, P, c)
        if score then ranked[#ranked + 1] = {entry = entry, score = score} end
    end
    table.sort(ranked, function(a, b)
        if a.score == b.score then return a.entry.name < b.entry.name end
        return a.score > b.score
    end)
    local ordered = {}
    for _, row in ipairs(ranked) do ordered[#ordered + 1] = row.entry end
    return ordered
end

--- Run the same combat totem passes for callers with a custom damage rotation.
function smart.combat_totems(player, target, ctx)
    if not player or not target or not spellbook.ready() then return false end
    build(player)
    if built.class ~= enums.class_id.SHAMAN then return false end
    local sh = mod("rotations/shaman")
    if not sh then return false end
    begin(player, target, ctx and ctx.enemies or nil)
    for _, step in ipairs(COMBAT_ORDER) do
        if type(step) == "table" and step[1] == "totem" then
            for _, e in ipairs(COND.ranked_totems(built.by_role.totem, sh) or {}) do
                if try(e, step[2], step[3]) then return true end
            end
        end
    end
    return false
end

function smart.combat(player, target, ctx)
    if not player or not spellbook.ready() then return false end
    build(player)
    if #built.list == 0 then return false end
    -- The pet goes in first (2.225.0): before the "already casting" return,
    -- so a hunter opening with a cast still sends the pet at the mob.
    local pets = mod("pets")
    if pets and target and (built.class == enums.class_id.HUNTER or built.class == enums.class_id.WARLOCK) then
        xprobe("sm:pet attack")
        pcall(pets.attack, player, target)
    end
    -- QUEUE AHEAD (2.249.0): with the spell queue the next spell is picked in
    -- the last moments of a cast (castq.may_queue), so it goes out the moment
    -- the cast ends. Never during a channel.
    local cq = queue_on()
    if cq and type(cq.check_stuck) == "function" then
        local purged = cq.check_stuck(function(msg)
            require("actlog").console_warn("[Master Farmer - Polestar Questing] " .. msg)
            local el = mod("errorlog")
            if el and type(el.trail) == "function" then pcall(el.trail, "rotation", "%s", msg) end
        end)
        if purged then
            -- 2.254.0: the stuck spell may go again at once, the direct way
            last_gcd_cast = -1e9
            stuck_direct = purged
        end
        cq = queue_on()
    end
    -- 2.274.0: the adaptive rotation reads every frame of the fight - the
    -- target's health drops after a cast, kill times (adapt.lua)
    local ad = mod("adapt")
    if ad and type(ad.tick) == "function" then
        local prof = ad.profile()
        if not prof or prof.guid ~= safe(player.get_guid, player) then pcall(ad.sync, player, built.list) end
        pcall(ad.tick, player, target)
        if not ad.enabled() then ad = nil end
    end
    if cq then
        if not cq.may_queue(player) then return true end
    elseif safe(player.is_channeling_or_casting, player) == true then
        return true
    end
    begin(player, target, ctx and ctx.enemies or nil)
    DRAIN.sample()                                     -- 2026-12-05: the target's health history (dies_before)

    -- 1.2.25 FIGHT SNAPSHOT: every 3 s of a fight one line with the numbers a death or a mana crash needs (own health / mana,
    -- the target, how many enemies are around, the shield, the totems). The log had none of this between "engage" and "killed".
    do
        local tnow = izi.now()
        if (tnow - snap_at) >= 3.0 and c.in_combat() then
            snap_at = tnow
            local okn, text, d = pcall(function()
                local tn = target and safe(target.get_name, target) or "?"
                local sh = ranks_of("Lightning Shield")
                local ws = ranks_of("Water Shield")
                local tt = {}
                for slot = 1, 4 do
                    local okt, info = pcall(function() return core.spell_book.get_totem_info(slot) end)
                    tt[slot] = (okt and type(info) == "table" and info.have_totem == true) and tostring(info.totem_name or "?") or "-"
                end
                local dd = { hp = c.hp(), mana = c.mana(), target = tn, thp = c.thp(), dist = c.dist(), near8 = c.near(8),
                    near10 = c.near(10), pack = type(PACK) == "table" and #PACK or 0,
                    lshield = sh and auras.buff_up(P, sh) == true or false, wshield = ws and auras.buff_up(P, ws) == true or false,
                    totems = table.concat(tt, "/"), moving = safe(P.is_moving, P) == true,
                    esp = (function() local es = package.loaded["esp"] return type(es) == "table" and type(es.brief) == "function" and es.brief() or nil end)() }
                return string.format("hp %d%% mana %d%% vs %s %d%% (%.0f yd), %d enemies near, totems %s",
                    dd.hp or -1, dd.mana or -1, tostring(tn), dd.thp or -1, dd.dist or -1, dd.pack, dd.totems), dd
            end)
            if okn then require("actlog").event("combat", "snap", text, d) end
        end
    end

    -- 2.284.0: a fight ends a Mend Pet hold (pet upkeep runs out of combat only)
    if MEND.active and c.in_combat() then
        MEND.active = false
        mend_trail("Mend Pet hold over: combat")
        local mvh = mod("movement")
        if mvh and type(mvh.release) == "function" then pcall(mvh.release) end
    end
    -- 2.284.0: Hunter "Pet Takes Aggro" - hold for the pet, then back-jump
    if target and smart.hunter_pet_hold(player, target) then
        state.set_note("Hunter", "Pet taking aggro")
        return true
    end
    if hunter_back_jump() then return true end

    -- Rogue Stealth opener (2.228.0), else the throw pull (2.224.0), else
    -- (3.1.0) Gouge -> Backstab with a dagger.
    if rogue_stealth() then return true end
    if rogue_throw() then return true end
    if rogue_gouge() then return true end

    -- 1.9.2: the user's rotation order (mfz_rotation_order, default off)
    -- replaces the role order; off, COMBAT_ORDER runs as it always has
    local pr = mod("priority")
    local gm = mod("gui")
    local prio = pr ~= nil and gm ~= nil and type(gm.is_on) == "function" and gm.is_on("mfz_rotation_order") == true
    local sh = built.class == enums.class_id.SHAMAN and mod("rotations/shaman")
    if sh then
        for _, entry in ipairs(built.by_role.interrupt or {}) do
            if try(entry, COND.interrupt) then return true end
        end
        if pack_interrupt() then return true end
        if COND.flee_control(sh) then return true end
        if target and c.tcaster() and c.tfleeing() then
            local frost = entry_named("Frost Shock")
            local bolt = entry_named("Lightning Bolt")
            if frost and try(frost) then return true end
            if bolt and try(bolt) then return true end
        elseif sh.pull_range and sh.pull_range(player, target) then
            local bolt = entry_named("Lightning Bolt")
            if bolt and try(bolt) then return true end
        end
    end
    if prio and priority_combat(player, target, ctx, pr) then return true end
    local enhancement = sh and sh.is_melee()

    -- Spells cast at their own range (in_reach). They are not held back until
    -- the walk finishes: the moment the focused target is in range, the
    -- ticked spell fires.
    for i = 1, prio and 0 or #COMBAT_ORDER do
        local step = COMBAT_ORDER[i]
        if step == "racials" then
            local racials = mod("racials")
            xprobe("sm:racials")
            if racials and type(racials.tick) == "function" and racials.tick(player, target, ctx) then
                return true
            end
        elseif step == "upkeep" then
            if upkeep_step(true) then return true end
        elseif step == "adapt_kill" then
            if ad and adapt_kill(ad) then
                no_cast.since = nil
                return true
            end
        else
            local role, cond = step[1], step[2]
            if role == "interrupt" and pack_interrupt() then return true end
            local bucket = built.by_role[role]
            if role == "totem" then bucket = COND.ranked_totems(bucket, sh) end
            -- MOST HITS FIRST (2.248.0): the AoE spells in the order of their
            -- predicted hits (spell_prediction), list order among equals.
            if bucket and role == "aoe" and #bucket > 1 then
                bucket = aoe_by_hits(bucket)
            end
            -- 2.274.0: most damage per second of casting first (adapt.lua)
            if bucket and ad and ADAPT_ORDERED[role] and #bucket > 1
                and not (enhancement and role == "damage") then
                local pw = mod("power")
                local mana = (pw and type(pw.has_mana) == "function" and pw.has_mana(P)) and c.mana() or nil
                local okd, ordered = pcall(ad.order, bucket, role, P, T, mana)
                if okd and type(ordered) == "table" then bucket = ordered end
            end
            if bucket then
                for k = 1, #bucket do
                    local e = bucket[k]
                    if try(e, cond, step[3]) then
                        if role == "seal" then seal_cast_at = izi.now() end
                        no_cast.since = nil
                        return true
                    end
                end
            end
        end
    end
    -- NOTHING CAST (2.251.0): in a fight with a target and no spell for
    -- NO_CAST_S, say why each spell was passed over (every NO_CAST_GAP).
    do
        local t = izi.now()
        local idle = no_cast.elapsed(t, T ~= nil and c.in_combat() == true)
        if idle and idle >= NO_CAST_S and t - no_cast.logged >= NO_CAST_GAP then
            no_cast.logged = t
            local parts = {}
            for i = 1, #built.list do
                local e = built.list[i]
                if not SELF_ROLES[e.role] or e.role == "heal" then
                    parts[#parts + 1] = e.name .. ": " .. tostring(why_not[e.name] or "not tried")
                end
            end
            local el = mod("errorlog")
            if el and type(el.trail) == "function" then
                pcall(el.trail, "rotation", "nothing cast for %.0f s at %s (%.1f yd, power %s, combo %s, queue %s): %s",
                    idle, tostring(safe(T.get_name, T)), c.dist() or -1, (function()
                        -- 2.261.0: mana % for mana users (get_power(3) is energy: 0 on a mage)
                        local pw = mod("power")
                        if pw and type(pw.has_mana) == "function" and pw.has_mana(P) then
                            return string.format("mana %.0f%%", c.mana())
                        end
                        -- 2.295.0: rage for warriors (power 3 is energy: always 0 on one)
                        if safe(P.get_class, P) == 1 then
                            return "rage " .. tostring(safe(P.get_power, P, 1))
                        end
                        return tostring(safe(P.get_power, P, 3))
                    end)(),
                    tostring(c.cp()), queue_on() and "on" or "off", table.concat(parts, "; "))
            end
        end
    end
    return false
end

-- ============================================================================
-- REACH OF THE TICKED DAMAGE SPELLS (2.90.0)
-- ============================================================================
local reach_cache = { scan = -1, yards = nil }

--- The longest range among the ticked, ranged damage spells, or nil.
function smart.max_range(player)
    if not player or not spellbook.ready() then return nil end
    build(player)
    -- audit 1.19.0: picks.count() answers (on, off); the on count alone stayed
    -- the same when one spell was unticked and another ticked (stale reach)
    local pk_on, pk_off = picks.count()
    if reach_cache.scan == built.scan and reach_cache.picks == pk_on and reach_cache.picks_off == pk_off then
        return reach_cache.yards
    end
    local best = nil
    local roles = { "damage", "debuff", "filler" }
    for r = 1, #roles do
        local bucket = built.by_role[roles[r]]
        if bucket then
            for i = 1, #bucket do
                local e = bucket[i]
                if not e.self and not e.def.melee and enabled(e) then
                    local sp = spell_of(e)
                    local yd = sp and tonumber(safe(function() return sp.maximum_range end)) or nil
                    if yd and yd > 5 and (best == nil or yd > best) then
                        best = yd
                    end
                end
            end
        end
    end
    reach_cache.scan, reach_cache.picks, reach_cache.picks_off, reach_cache.yards = built.scan, pk_on, pk_off, best
    return best
end

-- ============================================================================
-- CLASS SHAPE
-- ============================================================================
--- Does the ticked set make this character fight in melee? nil = no opinion
--- (the class module decides).
function smart.is_melee(player)
    if not player or not spellbook.ready() then return nil end
    build(player)
    if built.class == enums.class_id.DRUID then
        local f = chosen("form")
        local want = f ~= nil and FORM_OF[f.name] or nil
        if want ~= "cat" and want ~= "bear" then return false end
        -- 0.1.33 (audit TC-04): melee range only once the player IS in a Cat / Bear form (its aura is up); a shift that
        -- failed or has not landed yet keeps the caster's range, so the druid does not walk into melee in caster form
        for name, form in pairs(FORM_OF) do
            if form == "cat" or form == "bear" then
                local ids = ranks_of(name)
                if ids and auras.buff_up(player, ids) == true then return true end
            end
        end
        return false
    end
    -- Shaman stands at Lightning Bolt range and melees only once the mob
    -- has closed. Stormstrike being ticked does not pull the approach in.
    if built.class == enums.class_id.SHAMAN then
        return false
    end
    return nil
end

-- ============================================================================
-- SPELLS TAB
-- ============================================================================
--- The rows the Spells tab draws: every known class spell and racial, with
--- whether it is ticked and whether it is the group's active member.
--- 2.242.0: what an uncatalogued spell is for, from its description:
--- "dps" (it deals damage), "heal" (it heals and deals no damage) or nil.
--- Never "aoe": area damage is only what the class catalog says it is.
function smart.spell_use(desc)
    if type(desc) ~= "string" or desc == "" then return nil end
    local d = desc:lower()
    -- 0.1.63 (user 2026-12-09 "Ensure all spells are cast at max range"; log 18:31): "Absorbs 165 Frost damage" made
    -- Frost / Fire Ward a DPS spell - cast as the pull from 27 yd while the mob ran in to 5 yd before the first
    -- Frostbolt. A spell that absorbs, wards off or reduces damage TAKEN is not a damage spell.
    if d:find("absorb", 1, true) or d:find("damage taken", 1, true) or d:find("reduces damage", 1, true)
        or d:find("reduces the damage", 1, true) then
        return nil
    end
    if d:find("damage", 1, true) then return "dps" end
    if d:find("heal", 1, true) or d:find("restores %d") and d:find("health", 1, true) then return "heal" end
    return nil
end

function smart.rows(player)
    if not player or not spellbook.ready() then return nil end
    build(player)
    return built.rows
end

function smart.row_state(row)
    local selection = shaman_imbue_choice(row.group)
    local on
    if selection ~= nil then on = row.name == selection
    else on = smart.is_enabled(row.name, row.default) end
    local active = on
    if on and row.group then
        local ch = chosen(row.group)
        active = ch ~= nil and ch.name == row.name
    end
    return on, active
end

function smart.toggle(row)
    if shaman_imbue_choice(row.group) ~= nil then return end
    local on = smart.is_enabled(row.name, row.default)
    picks.set(row.name, not on)
    fail_until = {}
    mark_dirty()
end

function smart.class_key(player)
    return catalog.class_key(player and player_class(player) or nil)
end

-- 2.274.0: adapt.lua judges spells by the same cast time the casting uses.
do
    local ad = mod("adapt")
    if ad and type(ad.set_cast_time_fn) == "function" then
        ad.set_cast_time_fn(function(e)
            if CHANNEL[e.name] then return channel_seconds(e.name) end
            local sp = spell_of(e)
            return sp and cast_seconds(sp) or 0
        end)
    end
end

-- For offline tests: the condition context and its per-call reset.
smart._c = c
smart._begin = begin

function smart.reset()
    built = { scan = -1, class = nil, race = nil, list = {}, by_role = {}, rows = {}, groups = {} }
    spell_cache = {}
    fail_until = {}
    last_cast = {}
end

--- 2.271.0 (callbacks.lua, izi.on_spell_cancel): a cast of `id` was cancelled
--- or interrupted. It is not "failed" (no back-off) and it used no global
--- cooldown, so the rotation may cast it - or anything else - at once.
function smart.cast_cancelled(id)
    local list = built and built.list
    if type(list) == "table" then
        for k = 1, #list do
            local e = list[k]
            if e and e.id == id then
                fail_until[e.key] = nil
                last_cast[e.key] = nil
            end
        end
    end
    last_gcd_cast = -1e9
end

return smart
