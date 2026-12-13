-- Mage dungeon engine: spell, aura, talent, item and weight tables.
-- Pure data, no host dependency, no API call. Source: docs/AUTO_DUNGEON_MAGE_ENGINE_SOURCES.md.
-- `verified` is one of live | source | observed | unverified. Code never casts an
-- "unverified" entry. Base values are for display; the engine reads live values from the
-- IZI spell object. Plain mutable tables: mage_probe promotes `verified` in memory.
local M = {}

local FOREVER = "F1.60.1"      -- Wowhead Forever pass 2026-11-29 (patch 1.60.1)
local WEB = "web-12-03"       -- page fetched 2026-12-03, build not stated
local TBC = "TBC-data"        -- TBC Anniversary repo list, build not Forever
local NONE = "n/a"            -- no build evidence

M.states = {live = true, source = true, observed = true, unverified = true}
M.spells, M.auras, M.talents = {}, {}, {}

-- ids and levels are lists in rank order; sparse ids use an explicit table.
local function sp(key, name, state, build, ids, levels, extra)
    local s = {key = key, name = name, ids = {}, levels = {}, verified = state, build = build,
        talent = false, school = nil, target = nil, auras = {}}
    for r, id in pairs(ids or {}) do s.ids[r] = id end
    for r, lv in pairs(levels or {}) do s.levels[r] = lv end
    s.level = s.levels[1] or (levels and levels[next(levels)])
    for k, v in pairs(extra or {}) do s[k] = v end
    M.spells[key] = s
    return s
end

-- Fully verified-by-source families (report rows 1, 7-10, 12-20, 22, 23, 28-32, 35-37).
sp("frostbolt", "Frostbolt", "source", FOREVER,
    {116, 205, 837, 7322, 8406, 8407, 8408, 10179, 10180, 10181, 25304},
    {4, 8, 14, 20, 26, 32, 38, 44, 50, 56, 60}, {school = "frost", target = "enemy"})
sp("ice_lance", "Ice Lance", "source", FOREVER, {1312002, 400640, 1240044, 1240045, 1240046, 1240047},
    {20, 28, 34, 42, 48, 56}, {talent = true, school = "frost", target = "enemy", mana = 45, cast_ms = 0,
        cooldown_s = 8, max_range = 30, cd_group = nil})
sp("fire_blast", "Fire Blast", "source", FOREVER, {2136, 2137, 2138, 8412, 8413, 10197, 10199},
    {6, 14, 22, 30, 38, 46, 54}, {school = "fire", target = "enemy", max_range = 20, cooldown_s = 8, cd_group = nil})
sp("fireball", "Fireball", "source", FOREVER, {133, 143, 145, 3140, 8400, 8401, 8402, 10148, 10149, 10150, 10151, 25306},
    {1, 6, 12, 18, 24, 30, 36, 42, 48, 54, 60, 60}, {school = "fire", target = "enemy"})
sp("frostfire_bolt", "Frostfire Bolt", "source", FOREVER, {401502, 1237312, 1237313}, {40, 50, 60},
    {school = "frost", target = "enemy"})
sp("flamestrike", "Flamestrike", "source", FOREVER, {2120, 2121, 8422, 8423, 10215, 10216},
    {16, 24, 32, 40, 48, 56}, {school = "fire", target = "ground", radius = 5, cast_ms = 3000})
sp("cone_of_cold", "Cone of Cold", "source", FOREVER, {120, 8492, 10159, 10160}, {26, 34, 42, 50},
    {school = "frost", target = "cone", max_range = 10})
sp("blizzard", "Blizzard", "source", FOREVER, {10, 6141, 8427, 10185, 10186, 10187}, {20, 28, 36, 44, 52, 60},
    {school = "frost", target = "ground", channel_ms = 8000})
sp("arcane_explosion", "Arcane Explosion", "source", FOREVER, {1449, 8437, 8438, 8439, 10201, 10202},
    {14, 22, 30, 38, 46, 54}, {school = "arcane", target = "self", radius = 10, cast_ms = 0})
sp("frost_nova", "Frost Nova", "source", FOREVER, {122, 865, 6131, 10230}, {10, 26, 40, 54},
    {school = "frost", target = "self", radius = 10, cooldown_s = 25})
sp("counterspell", "Counterspell", "source", FOREVER, {2139}, {24},
    {school = "arcane", target = "enemy", cooldown_s = 30})
sp("blink", "Blink", "source", FOREVER, {1953}, {20}, {school = "arcane", target = "self"})
sp("evocation", "Evocation", "source", FOREVER, {12051}, {20}, {school = "arcane", target = "self"})
sp("polymorph", "Polymorph", "source", FOREVER, {118, 12824, 12825, 12826}, {8, 20, 40, 60},
    {school = "arcane", target = "enemy"})
sp("mana_shield", "Mana Shield", "source", FOREVER, {1463, 8494, 8495, 10191, 10192, 10193},
    {20, 28, 36, 44, 52, 60}, {school = "arcane", target = "self"})
sp("ice_barrier", "Ice Barrier", "source", FOREVER, {11426, 13031, 13032, 13033}, {40, 46, 52, 58},
    {talent = true, school = "frost", target = "self", cooldown_s = 30})
sp("arcane_intellect", "Arcane Intellect", "source", FOREVER, {1459, 1460, 1461, 10156, 10157},
    {1, 14, 28, 42, 56}, {school = "arcane", target = "ally"})
sp("arcane_brilliance", "Arcane Brilliance", "source", FOREVER, {23028}, {56}, {school = "arcane", target = "ally"})
sp("frost_armor", "Frost Armor", "source", FOREVER, {168, 7300, 7301}, {1, 10, 20}, {school = "frost", target = "self"})
sp("ice_armor", "Ice Armor", "source", FOREVER, {7302, 7320, 10219, 10220}, {30, 40, 50, 60},
    {school = "frost", target = "self"})
sp("mage_armor", "Mage Armor", "source", FOREVER, {6117, 22782, 22783}, {34, 46, 58},
    {school = "magic", target = "self"})
sp("conjure_water", "Conjure Water", "source", FOREVER, {5504, 5505, 5506, 6127, 10138, 10139, 10140},
    {4, 10, 20, 30, 40, 50, 60}, {target = "self", combat_ok = false})
sp("conjure_food", "Conjure Food", "source", FOREVER, {587, 597, 990, 6129, 10144, 10145, 28612},
    {6, 12, 22, 32, 42, 52, 60}, {target = "self", combat_ok = false})
sp("conjure_mana_gems", "Conjure Mana Gems (Agate/Jade/Citrine/Ruby)", "source", FOREVER,
    {759, 3552, 10053, 10054}, {28, 38, 48, 58}, {target = "self", combat_ok = false})

-- Unverified: kept present, never cast. IDs are exactly the report's, none invented.
sp("arcane_missiles", "Arcane Missiles", "unverified", TBC, {5143, 5144, 5145, 8416, 8417, 10211, 10212},
    {8, 16, 24, 32, 40, 48, 56}, {school = "arcane", target = "enemy"})   -- rows 2-3: rank 8 has no ID
sp("arcane_blast", "Arcane Blast", "unverified", WEB, {[1] = 400574}, {}, {talent = true, school = "arcane",
    target = "enemy", cast_ms = 1500})   -- rows 4-6: 400573 is not used; level 20/30/57 disputed
sp("arcane_wrath", "Arcane Wrath", "unverified", WEB, {}, {25, 36, 48, 60}, {talent = true, school = "arcane"})
sp("cone_of_cold_r5", "Cone of Cold rank 5", "unverified", FOREVER, {[5] = 10161}, {[5] = 58},
    {school = "frost", target = "cone", family = "cone_of_cold"})
sp("remove_lesser_curse", "Remove Lesser Curse", "unverified", TBC, {475}, {18}, {school = "arcane", target = "ally"})
sp("ice_block", "Ice Block", "unverified", FOREVER, {11958}, {25}, {talent = true, school = "frost", target = "self"})
sp("cold_snap", "Cold Snap", "unverified", FOREVER, {12472}, {30}, {talent = true, school = "frost", target = "self"})
sp("presence_of_mind", "Presence of Mind", "unverified", FOREVER, {12043}, {30}, {talent = true, school = "arcane",
    target = "self"})
sp("arcane_power", "Arcane Power", "unverified", WEB, {12042}, {40}, {talent = true, school = "arcane", target = "self"})
sp("fire_ward", "Fire Ward", "unverified", TBC, {543, 8457, 8458, 10223, 10225}, {20, 30, 40, 50, 60},
    {school = "fire", target = "self"})
sp("frost_ward", "Frost Ward", "unverified", TBC, {6143, 8461, 8462, 10177, 28609}, {22, 32, 42, 52, 60},
    {school = "frost", target = "self"})
-- Spellsteal: a TBC spell (level 70); no Forever source lists it, so it stays unverified. It is cast
-- only while the user's own Spellsteal box is on (opt_in), and only if the character has learned it.
sp("spellsteal", "Spellsteal", "unverified", TBC, {30449}, {70}, {school = "arcane", target = "enemy", opt_in = true})
sp("wand_shoot", "Shoot (wand)", "unverified", NONE, {5019}, {}, {target = "enemy"})
-- Eureka! is the WoW Forever racial of the Gnome (user, 2026-12-03; the shared racial data lists it): next 3 damage
-- abilities cost 10% less mana and deal 10% more. Source-listed, so the engine casts it.
sp("eureka", "Eureka!", "source", FOREVER, {1259817}, {}, {target = "self"})
sp("escape_artist", "Escape Artist", "unverified", NONE, {20589}, {}, {target = "self"})
sp("expansive_mind", "Expansive Mind", "unverified", NONE, {20591}, {}, {target = "self"})
sp("engineering_specialization", "Engineering Specialization", "unverified", NONE, {20593}, {}, {target = "self"})

local function aura(key, id, state, build, extra)
    local a = {key = key, id = id, verified = state, build = build}
    for k, v in pairs(extra or {}) do a[k] = v end
    M.auras[key] = a
end
aura("clearcasting", 12536, "unverified", NONE)                         -- supplied; row 40
aura("missile_barrage", 401736, "unverified", NONE)                     -- supplied; row 41
aura("fingers_of_frost", 401741, "unverified", NONE, {alt_ids = {400669, 400670}})   -- row 42

local function tal(key, name, tree, max_rank, tier, state, build, extra)
    local t = {key = key, name = name, tree = tree, node_id = nil, max_rank = max_rank, tier = tier,
        requires = nil, verified = state, build = build}
    for k, v in pairs(extra or {}) do t[k] = v end
    M.talents[key] = t
end
-- node_id is unknown for every talent (row section 5): Task 3 reads it from the live API.
tal("improved_channeling", "Improved Channeling", "arcane", 5, nil, "unverified", WEB)
tal("arcane_concentration", "Arcane Concentration", "arcane", 5, 2, "unverified", WEB, {spell_id = 11213})
tal("missile_barrage", "Missile Barrage", "arcane", 2, 2, "unverified", WEB, {spell_id = 400588})
tal("arcane_subtlety", "Arcane Subtlety", "arcane", 2, nil, "unverified", WEB)
tal("arcane_meditation", "Arcane Meditation", "arcane", 3, nil, "unverified", WEB)
tal("arcane_blast", "Arcane Blast", "arcane", 1, 3, "unverified", WEB, {spell_id = 400574})
tal("improved_frostbolt", "Improved Frostbolt", "frost", 5, 1, "unverified", WEB, {spell_id = 11070})
tal("precision", "Precision", "frost", 3, 1, "unverified", WEB, {spell_id = 29438})
tal("ice_shards", "Ice Shards", "frost", 5, 2, "unverified", WEB, {spell_id = 11207})
tal("ice_lance", "Ice Lance", "frost", 1, 3, "source", FOREVER, {spell_id = 1312002})
tal("frost_channeling", "Frost Channeling", "frost", 3, 4, "unverified", FOREVER)
tal("shatter", "Shatter", "frost", 3, 4, "unverified", FOREVER, {spell_id = 11170})
tal("ice_block", "Ice Block", "frost", 1, 4, "unverified", FOREVER, {spell_id = 11958})
tal("fingers_of_frost", "Fingers of Frost", "frost", 2, 5, "source", FOREVER, {spell_id = 400647,
    requires = "ice_lance"})
tal("improved_cone_of_cold", "Improved Cone of Cold", "frost", 3, 5, "unverified", FOREVER)
tal("cold_snap", "Cold Snap", "frost", 1, 5, "unverified", FOREVER, {spell_id = 12472})
tal("winters_chill", "Winter's Chill", "frost", 5, 6, "unverified", FOREVER)
tal("ice_barrier", "Ice Barrier", "frost", 1, 7, "source", FOREVER, {spell_id = 11426})
-- Passive talents of report row 51 (Improved Blizzard, Permafrost, Frostbite, Improved Frost Nova,
-- Arctic Reach) are omitted: the report gives no max rank for them and they are never cast.

-- Items, best first (report rows 63-65).
M.items = {
    water = {ids = {8079, 8078, 8077, 3772, 2136, 2288, 5350}, verified = "unverified", build = FOREVER},
    food = {ids = {22895, 8076, 8075, 1487, 1114, 1113, 5349}, verified = "unverified", build = FOREVER},
    mana_gem = {ids = {8008, 8007, 5513, 5514}, names = {"Ruby", "Citrine", "Jade", "Agate"},
        verified = "unverified", build = FOREVER},
}

-- Scoring weights (initial, configurable by mage_score).
M.weights = {damage = 1.0, per_mana = 0.6, per_second = 0.8, targets = 0.7, proc = 0.9, threat_risk = 1.2,
    survival = 1.5, mana_scarcity = 0.8, movement = 0.5, cc_risk = 1.3, safety = 1.4}

-- User's level 30-60 table (report section 7); `rank` is the target rank reached at `level`
-- and held through `level_to`. 21 points at level 30, 51 at level 60. Data only.
M.progression = {}
local function prog(level, level_to, talent, rank)
    M.progression[#M.progression + 1] = {level = level, level_to = level_to, talent = talent, rank = rank}
end
prog(30, 30, "improved_channeling", 5); prog(30, 30, "arcane_concentration", 3); prog(30, 30, "missile_barrage", 2)
prog(30, 30, "improved_frostbolt", 5); prog(30, 30, "precision", 2); prog(30, 30, "ice_shards", 3)
prog(30, 30, "ice_lance", 1)
prog(31, 32, "ice_shards", 5)
prog(33, 34, "frost_channeling", 2)
prog(35, 37, "shatter", 3)
prog(38, 38, "frost_channeling", 3)
prog(39, 39, "precision", 3)
prog(40, 41, "fingers_of_frost", 2)
prog(42, 44, "improved_cone_of_cold", 3)
prog(45, 45, "arcane_blast", 1)
prog(46, 47, "arcane_concentration", 5)
prog(48, 49, "arcane_subtlety", 2)
prog(50, 52, "arcane_meditation", 3)
prog(53, 57, "winters_chill", 5)
prog(58, 58, "cold_snap", 1)
prog(59, 59, "ice_barrier", 1)
prog(60, 60, "ice_block", 1)

-- Inverse index: id -> key, and id -> rank. data.lookup(id) returns key, rank.
M.spell_by_id, M.rank_by_id = {}, {}
for key, s in pairs(M.spells) do
    for rank, id in pairs(s.ids) do
        assert(M.spell_by_id[id] == nil, "duplicate spell id " .. tostring(id))
        M.spell_by_id[id] = key
        M.rank_by_id[id] = rank
    end
end
function M.lookup(id) return M.spell_by_id[id], M.rank_by_id[id] end

return M
