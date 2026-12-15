-- ============================================================================
-- Master Farmer - Polestar Questing
-- GUI - the tabs, the stats pop-up and the travel pop-up; class auto-detect
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- Folder: Polestar_Questing
-- ============================================================================

---@type color

local color = require("common/color")

-- Every colour this file draws with, built once (2.27.0). They were created
-- inside the draw functions - 54 call sites, every frame - and the GUI draw
-- was the largest source of garbage in the plugin: about 83 KB a frame, 60%
-- of everything allocated, in the 20:25 session log.
local COLOR_CACHE = {}
local function C(r, g, b, a)
    a = a or 255
    local key = ((r * 256 + g) * 256 + b) * 256 + a
    local c = COLOR_CACHE[key]
    if c == nil then
        c = color.new(r, g, b, a)
        COLOR_CACHE[key] = c
    end
    return c
end

---@type vec2
local vec2 = require("common/geometry/vector_2")

---@type enums
local enums = require("common/enums")

---@type izi_api
local izi = require("common/izi_sdk")

local identity = require("version")
local ui = require("ui")
-- The bot modes (were modes.lua, removed in 2.217.0 with the unused Path
-- mode; Gathering added in 2.237.0). gui.mode() returns one of these;
-- main.lua reads them as gui.modes.
local modes = { GRIND = "grind", QUEST = "quest" }
local state = require("state")
local spellbook = require("spellbook")
local loader = require("loader")

local gui = {}

local FONT_SMALL = enums.window_enums.font_id.FONT_SMALL

local CLASS_LABELS = {
    "Warrior", "Paladin", "Hunter", "Rogue", "Priest",
    "Shaman", "Mage", "Warlock", "Druid",
}

local CLASS_IDS = {
    enums.class_id.WARRIOR,
    enums.class_id.PALADIN,
    enums.class_id.HUNTER,
    enums.class_id.ROGUE,
    enums.class_id.PRIEST,
    enums.class_id.SHAMAN,
    enums.class_id.MAGE,
    enums.class_id.WARLOCK,
    enums.class_id.DRUID,
}

local factions = require("data/factions")

-- The window id carries no version (1.39.0), so saved size, position and tab
-- survive a release.

local menu = ui.new({
    native_chrome = true,
    font = "", -- readable built-in typeface; no decorative font pack
    id = "mfz_main",                       -- 1.39.0: fixed (was "mfz_<version>_main")
    name = "MASTER FARMER",
    version = identity.version,
    header_text = identity.description,
    subtitle = identity.description,
    footer = "Contact Us On Discord: 1stblizz",
    header_hints = {
        { key = "Numpad 0", command = "Start" },
        { key = "Numpad 1", command = "Pause" },
        { key = "Numpad 2", command = "Stop" },
        { key = "Numpad 4", command = "Show / Hide GUI" },
    },
    size = { w = 960, h = 695 },
    fit_to_screen = true,
    restore_label = "Polestar Questing",
    close_tooltip = "Stops the bot and closes the product. While the stats pop-up is up it only hides this window.",
    position = { x = 80, y = 180 },
    nav = "top",
    product = "Polestar Automated Questing",
    tabs = {
        { id = "general", label = "General" },
        { id = "questing", label = "Questing" },
        { id = "class", label = "Spells" },
        { id = "healing", label = "Resting" },   -- id kept: saved settings and code refer to it
        { id = "settings", label = "Settings" },
        { id = "navigation", label = "Navigation" },
        { id = "vendor", label = "Vendor" },
        { id = "party", label = "Party" },       -- Polestar Party: mode switch, party status (party/gui_party)
    },
})

-- 0.2.49 (user 2026-12-11: "remove any minimum distance settings"): the Party tab's leash slider (mfpp_party_leash) is gone;
-- every follow / wait distance is fixed in party/constants.

menu:checkbox("mfz_enable", false, {
    label = "Start Bot",
    tab = "general",
    skip_draw = true,
    tooltip = "Internal run flag. Set by Start after Grind or Quest and a profile are chosen.",
})
-- One switch for all looting, on the always-visible General tab: grinding,
-- questing and path mode all loot through loot.lua.
menu:checkbox("mfz_mount", true, {
    label = "Use Mount",
    tab = "general",
    tooltip = "Questing and grinding: mount (or Travel Form, or a shaman's Ghost Wolf) before every walk to a destination more than 100 yards away - cast once the player has moved 15 yards on foot without combat, after the buffs are up. A class mount spell, a mount in the bags or the mount list, from level 30, outdoors and out of combat. Dismounts for a fight; no buffs are cast while mounted.",
})
-- 1.2.73: the ESP (esp.lua) - a 360-degree, 200-yard scan of enemies, quest targets and gathering nodes
menu:checkbox("mfz_esp", false, {
    label = "ESP",
    tab = "general",
    tooltip = "Shows the 200-yard ESP scan ring, enemy markers (green ordinary, yellow a pack or higher level, red an elite or much higher level near), quest targets in cyan and herb / ore nodes with their names. Mining and herbing scan for nodes during quest travel even when the overlay is off.",
})
-- 1.30.0 (user): the local A* fallback (movement/astar) - raycasts, so off by default
-- 1.32.0 (user: "Remove Raycast and traceline rules"): on by default
menu:checkbox("mfz_astar", true, {
    label = "Off-mesh Path Fallback",
    tab = "general",
    tooltip = "When Axiom cannot reach a spot within 15 yards (off its navmesh), search a short local path with game raycasts and walk it through AXIOM. Budgeted per frame; on by default.",
})
menu:checkbox("mfz_loot", true, {
    label = "Auto Loot Corpses",
    tab = "general",
    tooltip = "After each kill, walk to the corpse and auto loot everything on it (core.input.loot_object). Also picks up any lootable corpse within 15 yards. Anything attacking you is fought first. Turn off to leave corpses alone.",
})
menu:checkbox("mfz_rotation_only", false, {
    label = "Rotation Only (no movement)",
    tab = "general",
    tooltip = "Fight your current target with the Spells tab rotation. The bot does not move. Pause holds it until Start, or until you untick and tick it again.",
})
-- 1.9.1: Auto Load - while the bot is not started, press Start every 15 s
-- (gui.auto_load_tick, from the update tick).
menu:checkbox("mfz_auto_load", false, {
    label = "Auto Load",
    tab = "general",
    tooltip = "While the bot is not running, press Start by itself 15 seconds after this is checked (and again every 15 seconds if Start is blocked). Your own Stop or Pause holds it until you press Start or tick this again.",
})

menu:combobox("mfz_class", 7, CLASS_LABELS, {
    label = "Class Rotation",
    tooltip = "Hidden selector. Synced to the loaded player class.",
})

local SHAMAN_IMBUES = { "Automatic", "None", "Flametongue Weapon",
    "Windfury Weapon", "Frostbrand Weapon", "Rockbiter Weapon" }

menu:combobox("mfz_shaman_imbue", 1, SHAMAN_IMBUES, {
    label = "Shaman Weapon Imbue",
    class_id = enums.class_id.SHAMAN,
    tab = "class",             -- 1.2.195: there is no "spells" tab
    tooltip = "Main-hand imbue. Automatic uses the imbue ticked in the spell list; any other choice overrides those ticks.",
})

-- 0.2.49 (as Polestar Questing 0.1.70): "Stop and Turn on Sharp Turns" (mfz_sharp_turn_stop) removed with movement/pivot.lua -
-- since audit L4 no turn was ever started (AXIOM steers its own corners), so the box changed nothing.

-- 0.1.61 (R3, AXIOM "Walk options" jump_fences): per walk, never the player's global setting. Off by default.
menu:checkbox("mfz_jump_fences", false, {
    label = "Jump Low Fences",
    tab = "general",
    tooltip = "Quest and travel walks let AXIOM NAV jump low fences and low rocks instead of going round them. "
        .. "Fights, NPC visits and indoor walks never jump. AXIOM's own Jump fences setting is left as it is.",
})

menu:checkbox("mfz_eat_drink", true, {
    label = "Eat / Drink",
    tab = "healing",
    tooltip = "Out of combat: when health or mana falls to the percentages set below, stop and eat / drink until that resource is full. Uses the highest-ranked food and water in the bags. Untick to turn eating and drinking off.",
})
-- Shown only while Eat / Drink is ticked (ui.lua visible_if). 10-90%: the
-- old 20-35% range was too narrow to be worth a slider.
local function eat_drink_on()
    local v = menu:get("mfz_eat_drink")
    return v == true
end
menu:slider_int("mfz_eat_hp", 10, 90, 50, {        -- 1.7.8: default 50 (the rest starts at 50 % or lower)
    label = "Eat when Health below %",
    tab = "healing",
    visible_if = eat_drink_on,
    tooltip = "Out of combat, sit and eat when health falls to this percentage or lower, and keep eating until health is full.",
})
menu:slider_int("mfz_drink_mana", 10, 90, 50, {    -- 1.7.8: default 50
    label = "Drink when Mana below %",
    tab = "healing",
    visible_if = eat_drink_on,
    tooltip = "Out of combat, sit and drink when mana falls to this percentage or lower, and keep drinking until mana is full. Classes without mana never drink.",
})
menu:checkbox("mfz_potions", true, {
    label = "Use Potions",
    tab = "healing",
    tooltip = "Drink a health or mana potion at the levels set below.",
})
local function potions_on()
    return menu:get("mfz_potions") == true
end
menu:slider_int("mfz_hp_pot", 10, 60, 35, {
    label = "Health Potion %",
    tab = "healing",
    visible_if = potions_on,
    tooltip = "A health potion is used below this health.",
})
menu:slider_int("mfz_mp_pot", 5, 50, 20, {
    label = "Mana Potion %",
    tab = "healing",
    visible_if = potions_on,
    tooltip = "A mana potion is used below this mana.",
})

-- PP 0.2.92 (user 2026-12-15, docs/FOREVER_CONSUMABLES_CLAUDE_PROMPT.txt): Well Fed food, flasks and elixirs (party/consumables)
-- PP 0.2.96 (user 2026-12-15: "Change the 'Well Fed' UI Enable/Disable name to 'Use Food Buffs'"): label only; the id and its
-- saved value are kept
menu:checkbox("mfz_cons_food", true, {
    label = "Use Food Buffs",
    tab = "healing",
    tooltip = "Keep the Well Fed food buff up: out of combat and standing still, eat Baked Salmon, Lobster Stew, Nightfin Soup or Spotted Yellowtail when Well Fed is missing, and wait the full 15 seconds. These meals are never eaten as ordinary rest food.",
})
menu:checkbox("mfz_cons_flasks", true, {
    label = "Use Flasks",
    tab = "healing",
    tooltip = "When no flask is active, use the first ticked flask below that is in the bags. An active flask is never replaced.",
})
menu:checkbox("mfz_cons_elixirs", true, {
    label = "Use Elixirs",
    tab = "healing",
    tooltip = "Drink each ticked elixir below when its own buff is gone and one is in the bags. Mongoose, Owl and Grizzly share one critical strike bonus: only one of them is kept up.",
})
do
    local function flasks_on() return menu:get("mfz_cons_flasks") == true end
    local function elixirs_on() return menu:get("mfz_cons_elixirs") == true end
    local okC, cons = pcall(require, "party/consumables")
    if okC and type(cons) == "table" then
        for _, f in ipairs(cons.FLASKS) do
            menu:checkbox(cons.opt_id("flask", f.key), f.on == true, {
                label = f.name, tab = "healing", visible_if = flasks_on,
                tooltip = string.format("Use %s (level %d) when the flask slot is empty. Higher in the list = tried first.", f.name, f.lvl),
            })
        end
        for _, e in ipairs(cons.ELIXIRS) do
            menu:checkbox(cons.opt_id("elixir", e.key), e.on == true, {
                label = e.name, tab = "healing", visible_if = elixirs_on,
                tooltip = string.format("Keep %s (level %d) up out of combat.", e.name, e.lvl),
            })
        end
    end
end

-- 3.0.3: enemies are searched for within this many yards of the player
-- (grinding, and guide "grind to N xp" steps)
menu:slider_int("mfz_pull_radius", 10, 50, 50, {
    label = "Pull Radius (yd)",
    tab = "general",           -- 1.2.195: "grind" was never drawn
    tooltip = "Guide 'grind to level / XP' steps: enemies within this many yards of the character are pulled.",
})
-- 0.2.77 (user 2026-12-13): "Attack Any Level", "Attack within 5 levels" and "Attack within 3 levels" (mfz_atk_any / _5 / _3)
-- are removed with their sync / band functions; targeting.level_fit holds the built-in level rules
-- (Polestar Questing 0.1.36 / 0.1.39, plus the party rule targeting.party_near).
-- 1.2.200: flee.lua
menu:checkbox("mfz_flee", true, {
    label = "Flee When Overwhelmed",
    tab = "general",
    tooltip = "Run when, from your health and the damage coming in, you would die before killing what is attacking you - "
        .. "one enemy or many. Runs away from them and around other hostile mobs. Mobs can be faster than you: after 20 "
        .. "seconds it fights again.",
})
-- 0.1.57 (user 2026-12-09): Grind while Questing - targeting.path_band / quest/engine IS.path_threat
menu:checkbox("mfz_grind_questing", true, {
    label = "Grind while Questing",
    tab = "general",
    tooltip = "While walking to quest goals, attack enemies whose aggro range is on your path when they are from 3 levels "
        .. "below to 3 levels above your character. Higher enemies are walked around. Unticked, the bot only fights "
        .. "what attacks it or what the quest needs.",
})
-- 2.273.0: travel steers around the aggro range of hostile mobs at or below
-- the player's level (targeting.scan_enemies -> movement danger map).

-- Every questing setting lives on the Questing tab, under Enable Questing.
-- There is no quest list to pick from: guide decides what comes next.
menu:checkbox("mfz_skip_trivial", true, {
    label = "Skip Grey Quests",
    tab = "questing",
    tooltip = "Skip a quest the NPC reports as trivial (grey). The bot moves on to the step's next goal; advance the Polestar guide yourself if the whole step was that quest.",
})
-- DEBUG LOGGING (0.1.48, user: "replace the logic for logging game play and errors ... remove all other logging
-- logic and GUI elements and replace with a GUI option named 'Debug Logging'"). The Action Log, Action Log: Verbose
-- and Record Spell Sequence boxes are gone; this one box drives actlog.lua (events, the detail trail written with
-- each incident, state on change, settings, a session summary). Off by default: nothing is written then, and a
-- Lua error is still reported once to the console.
menu:checkbox("mfz_debug_logging", false, {
    label = "Debug Logging",
    tab = "settings",
    tooltip = "Writes a session log for Claude to read: what the bot decided and why, every problem (error, stuck, failed walk, death, stall) with the bot's state and the detailed trail of the seconds before it (code stages, spells tried, native calls, gate reasons), state changes, setting changes and a summary at the end. Files: scripts_log/mfz_debug/session_<date>_<time>.jsonl and _summary.json. Give Claude the summary and the log.",
})

menu:slider_int("mfz_death_blacklist_count", 1, 10, 2, {
    label = "Deaths before blacklisting an area",
    tab = "general",
    tooltip = "Blacklist an area after this many nearby deaths within one hour. Applies when recording the next death.",
})
menu:checkbox("mfz_vendor_sell", true, {
    label = "Sell at Vendor",
    tab = "vendor",
    tooltip = "Walk to the zone merchant when free bag slots drop to the trigger.",
})
menu:checkbox("mfz_repair", true, {
    label = "Repair at Vendor",
    tab = "vendor",
    tooltip = "Walk to the zone merchant when equipped durability is at or below the trigger.",
})
menu:checkbox("mfz_sell_grey", true, {
    label = "Sell Grey",
    tab = "vendor",
    tooltip = "Sell grey (poor) items at a vendor visit.",
})
menu:checkbox("mfz_sell_white", true, {
    label = "Sell White",
    tab = "vendor",
    tooltip = "Sell white (common) items at a vendor visit.",
})
menu:checkbox("mfz_sell_green", false, {
    label = "Sell Green",
    tab = "vendor",
    tooltip = "Off by default. Greens can be upgrades.",
})
menu:checkbox("mfz_delete_junk", true, {
    label = "Delete Grey Items When Bags Are Full",
    tab = "vendor",
    tooltip = "When the bags are full and loot is left on a corpse, delete the cheapest grey item so the loot fits (the guide rule: a nearly full cheap stack goes first). Greys only - never food, drink, consumables, ammo or quest items. Deleting cannot be undone.",
})
menu:slider_int("mfz_max_shards", 0, 40, 0, {
    label = "Max Soul Shards",
    tab = "vendor",
    class_id = enums.class_id.WARLOCK,
    tooltip = "Keep at most this many Soul Shards and delete the rest (out of combat). 0 = no cap.",
})
menu:slider_int("mfz_bag_free", 1, 10, 5, {
    label = "Vendor at Free Slots",
    tab = "vendor",
    tooltip = "Default 5. With Sell ticked: out of combat, at this many free bag slots or fewer, the bot walks to the closest repair vendor (one in sight, else the nearest from the Polestar Codex) - with Repair at Vendor unticked, the nearest vendor - sells (never the Do Not Sell list), repairs and buys with the settings on this tab, then goes back. No free slot at all always goes.",
})
menu:slider_int("mfz_repair_pct", 45, 50, 45, {
    label = "Repair at Durability %",
    tab = "vendor",
    tooltip = "A repair trip starts below this durability or at a broken item. 45 is the lowest; raise it up to 50.",
})
menu:slider_int("mfz_conjure_water", 5, 60, 20, {
    label = "Conjured Water",
    tab = "vendor",
    class_id = enums.class_id.MAGE,
    tooltip = "Mage: when usable water in your bags drops below 5, conjure until you carry this many. Set from 5 to 60.",
})
menu:slider_int("mfz_conjure_food", 5, 60, 20, {
    label = "Conjured Food",
    tab = "vendor",
    class_id = enums.class_id.MAGE,
    tooltip = "Mage: when usable food in your bags drops below 5, conjure until you carry this many. Set from 5 to 60.",
})
-- Follow-up E (2026-12-05): the Do Not Sell list (dns.lua draws it under these two; the list itself is kept in settings.lua,
-- per character - a text_input keeps no free text, so this box saves nothing).
menu:checkbox("mfz_protect_reagents", true, {
    label = "Protect class reagents",
    tab = "vendor",
    tooltip = "On: your class's reagents (Arcane Powder, Soul Shards, candles, seeds, totems...) and every item of the Reagent item class are never sold or deleted. They are listed below as auto.",
})
menu:text_input("mfz_dns_input", false, {
    label = "Do Not Sell: item id, name or link",
    tab = "vendor",
    tooltip = "Type an item id (17020), a name (Arcane Powder) or paste an item link, then click Add below. A name must match an item in your bags or a class reagent.",
})
menu:checkbox("mfz_show_gui", true, {
    label = "Show GUI",
    tab = "settings",
    tooltip = "Unticking hides this window at once. Numpad 4 shows it again.",
})
-- 0.1.2: sleepbag.lua. On by default.
menu:checkbox("mfz_cozy_bag", true, {
    label = "Use Cozy Bag",
    tab = "settings",
    tooltip = "Use the Cozy Sleeping Bag (item 211527) from your bags until you have Well-Rested (aura 429959). "
        .. "The bag goes down on your own position; once the Resting aura (1331671) is on, nothing runs for 3 minutes so Well-Rested builds up. Only out of combat with no enemy near, outside towns and buildings; "
        .. "a bag that cannot be placed is skipped and tried again away from that spot.",
})
-- Party 0.2.16: quest/ps_travel.lua (from Polestar Questing 0.1.23-0.1.40). All on by default.
menu:checkbox("mfz_always_fly", true, {
    label = "Always Use Flight Paths",
    tab = "general",
    tooltip = "Take every flight Polestar's route suggests (walk to its flight master, fly, carry on after landing), "
        .. "and fly toward any goal over 500 yd away when a known flight point lands clearly closer. Off: only goals over 1000 yd, "
        .. "and only when the flight leaves at most 60% of the walk.",
})
menu:checkbox("mfz_learn_fp", true, {
    label = "Learn Nearby Flight Paths",
    tab = "general",
    tooltip = "Out of combat, a flight point of your faction within 150 yd that this character has not learned is visited: "
        .. "talk to its flight master, open the map, close it. Each flight point once; known ones are saved per character.",
})
menu:checkbox("mfz_mage_teleport", true, {
    label = "Teleports & Hearth",
    tab = "general",
    tooltip = "Do what Polestar's route arrow (and its minimap hearth button) suggests: \"Cast <spell>\" casts that spell if this "
        .. "character knows it (a mage's Teleport: <city> also needs a Rune of Teleportation), \"Hearth to <place>\" uses the "
        .. "Hearthstone, \"Ask <npc> to teleport you to <place>\" talks to that NPC and picks the place. A step's Teleport goal "
        .. "counts when the next goal is over 1000 yd away. Out of combat, dismounted, standing still; 3 tries each.",
})
-- 0.1.44 (finding 6): quest/polestar.lua optional_taken. Off by default.
menu:checkbox("mfz_optional_near", false, {
    label = "Do Optional Goals Nearby",
    tab = "general",
    tooltip = "Polestar's optional goals are passed by default. On: an optional goal within 150 yd of you when its step "
        .. "comes up is done like any other goal. Polestar never waits on an optional goal, so the step can still move on "
        .. "without it.",
})
menu:checkbox("mfz_auto_reply", false, {
    label = "Auto Reply",
    tab = "settings",
    tooltip = "Automatically reply to incoming whispers using the chat response dictionary. Replies are delayed at about 28 words per minute.",
})

menu:checkbox("mfz_mining", false, {
    label = "Enable Mining",
    tab = "general",
    tooltip = "Harvest nearby ore deposits when it is safe to leave the quest route.",
})
menu:checkbox("mfz_herbing", false, {
    label = "Enable Herbing",
    tab = "general",
    tooltip = "Harvest nearby herbs when it is safe to leave the quest route.",
})
-- 1.2.179: how far from the guide waypoint quest items and quest targets are looked for
menu:slider_int("mfz_quest_item_range", 10, 300, 150, {
    label = "Quest Item Range (yards)",
    tab = "general",
    tooltip = "Ground quest items are taken within this distance of the step's Polestar waypoint "
        .. "(of your character when the step has none).",
})
menu:slider_int("mfz_quest_target_range", 10, 250, 100, {
    label = "Quest Target Range (yards)",
    tab = "general",
    tooltip = "Quest enemies are hunted within this distance of the step's Polestar waypoint "
        .. "(of your character when the step has none).",
})

menu:slider_int("mfz_gather_range", 25, 200, 200, {
    label = "Mining and Herbing Range (yards)",
    tab = "general",
    tooltip = "Maximum distance from your character to ore or herbs worth gathering while questing.",
})

-- SPELLS TAB SETTINGS (2.64.0). The tab lists the known class spells and
-- racials; these four tune how smart.lua uses them.
-- ENGAGE DISTANCE (2.90.0): how close the bot gets before the rotation starts
-- on a target. Melee classes (and a Cat / Bear druid, a Stormstrike shaman)
-- use the melee distance; casters and hunters the ranged one, capped just
-- inside the longest ticked damage spell's own range.
-- BUFF RANDOMS (2.91.0): mages only.
local function is_mage()
    local ok, cid = pcall(function() return menu:player_class() end)
    return ok and cid == enums.class_id.MAGE
end
menu:checkbox("mfz_buff_randoms", false, {
    label = "Buff Nearby Players",
    tab = "class",
    visible_if = is_mage,
    tooltip = "Out of combat, cast Arcane Intellect (Rank 1, spell 1459) on friendly players within 30 yards who do not have it (or Arcane Brilliance). Not in a fight, while resting or under 50% mana; one player every 4 s, each player at most once per 10 minutes.",
})
-- STRAFE COMBAT (2.212.0): rogues only. class_id is the same per-class gate
-- the Spells-tab sliders use, so no other class ever sees the row. strafe.lua
-- checks the class again at run time, because a menu element is saved per
-- account and a tick made on a rogue is still set when a mage logs in.
-- 2.284.0: Hunter - the pet takes the aggro first, back-jump at 5 yd
-- (smart.lua HUNTER PET AGGRO). Hunters only, off by default.
-- 1.7.12 (user): on-use trinkets (trinkets.lua) - each slot's "Use:" effect
-- decides when: a heal / mana / defensive one when low, an escape one under a
-- stun / fear, an attack one at the target, a burst buff at a fresh target.
-- 1.7.13 (user): minimap click to walk (mapwalk.lua), with the bot stopped
menu:checkbox("mfz_minimap_walk", true, {
    label = "Minimap Click to Walk (while stopped)",
    tab = "general",
    tooltip = "With the bot stopped: left-click a spot on the minimap and the character walks there with Axiom Navigation (stops within 3 yards, or after 15 seconds without progress). A new click replaces the goal; Start hands over to the guide.",
})
menu:checkbox("mfz_use_trinkets", true, {
    label = "Use Trinkets",
    tab = "class",
    tooltip = "Use equipped on-use trinkets in combat. Each trinket's Use: effect decides when: a heal below 45% health, mana below 35% mana, a damage shield / armor below 60% health, a stun / fear breaker when you lose control, a damage trinket on your target, a stat buff at the start of a fight. Passive trinkets are left alone.",
})
-- 1.7.15 (user): Mage Blink Away (rotations/mage.lua escape, movement/locks.lua)
menu:checkbox("mfz_blink_away", true, {
    label = "Blink Away",
    tab = "class",
    class_id = enums.class_id.MAGE,
    tooltip = "Mage: when an enemy fighting you comes within 5 yards and Blink is ready - turn away from it, run, Blink after 0.25 s, stop after 1.5 s, face the enemy again and go on with the rotation (at most once every 3 s).",
})
menu:checkbox("mfz_hunter_pet_aggro", false, {
    label = "Pet Takes Aggro",
    tab = "class",
    class_id = enums.class_id.HUNTER,
    tooltip = "With a pet out: the pet is sent in and you hold your own attacks (Auto Shot too) until the mob is on the pet "
        .. "(or attacks you, or 6 s pass). If the mob gets within 5 yd of you, you walk backward for 2.5 s with a jump "
        .. "0.5 s in, then stop (at most once every 4 s).",
})
-- 2.294.0: the same for Warriors, in their own box (a menu element is saved
-- per account: one shared box ticked on a rogue would switch warriors on).
menu:checkbox("mfz_strafe_combat_warrior", false, {
    label = "Strafe in Combat",
    tab = "class",
    class_id = enums.class_id.WARRIOR,
    tooltip = "In combat, once in melee range of the target, tap strafe right and left (0.2-0.5 s each, random) so the warrior does not stand still. Stops the moment the target leaves melee range, so the bot can chase it.",
})
menu:checkbox("mfz_strafe_combat", false, {
    label = "Strafe in Combat",
    tab = "class",
    class_id = enums.class_id.ROGUE,
    tooltip = "In combat, once in melee range of the target, tap strafe right and left (0.2-0.5 s each, random) so the rogue does not stand still. Stops the moment the target leaves melee range, so the bot can chase it.",
})
-- Spells-tab sliders, one saved element per class (2.129.0). The menu
-- stores a slider by its id for the whole account, so a single mfz_sp_heal
-- was the mage's value on a hunter. class_id hides every other class's row.
local class_slider_ids = {}

-- 1.2.177: talent points on the guide's recommended build (talents.lua). Off by default: a
-- point cannot be taken back without a paid respec.
menu:checkbox("mfz_auto_talents", false, {
    label = "Auto Talents",
    tab = "settings",
    tooltip = "Spend talent points on a recommended leveling build (the Polestar addon's talent builds, "
        .. "read from its files), one at a time, out of combat. "
        .. "With points already spent it follows the build that matches them. A spent point can only be "
        .. "undone with a respec at a trainer. Off by default.",
})

-- 2.274.0: adaptive rotation (adapt.lua)
menu:checkbox("mfz_adaptive", true, {
    label = "Adaptive Rotation",
    tab = "class",
    tooltip = "Learns, per character, what kills fastest and casts that: reads every spell you cast and the damage it does, "
        .. "orders the ticked damage spells by damage per second of casting (by damage per mana when low on mana), "
        .. "casts a spell that kills the target now first, skips DoTs and cooldowns in fights too short for them, "
        .. "and in melee waits for the swing instead of clipping it. Saved per character (scripts_data/mfz/adapt_<guid>.txt) "
        .. "and updated when new spells or ranks are learned. Untick for the plain Spells-tab order.",
})

-- 1.9.2 ROTATION ORDER (priority.lua; smart.lua priority_combat). Off by
-- default: a user who never ticks it keeps the built-in role order.
menu:checkbox("mfz_rotation_order", false, {
    label = "Use My Rotation Order",
    tab = "class",
    tooltip = "Fight with the enabled spells in an order of 1 to 10 (by default the built-in role order: heals 1, defensives 2, interrupts 3, racials 4, buffs 5 ... damage / filler 10): lowest number first, the first spell whose own checks pass (buff missing, range, resource, cooldown, its condition) is cast. Off: the bot's built-in role order.",
})

local function add_class_slider(class_id, key, min_v, max_v, default, label, tip)
    local id = string.format("mfz_%s_%d", key, class_id)
    menu:slider_int(id, min_v, max_v, default, {
        label = label,
        tab = "class",
        class_id = class_id,
        tooltip = tip,
    })
    local map = class_slider_ids[class_id]
    if not map then
        map = {}
        class_slider_ids[class_id] = map
    end
    map[key] = id
end

-- 2026-12-10 (user): no "Ranged attack distance (yd)" row (casters use the spell's own maximum range, rotation.lua
-- combat_range) and no "Defensives below %" row (each defensive spell has its own Health / Mana % in the Spells tab,
-- section "Defensive Spell Cast %", castpct.lua). The Hunter keeps its "Shooting distance" row.
local TIP_MELEE = "How close this class walks before it starts swinging."
local TIP_SHOOT = "The Hunter closes to this distance, then uses the ranged weapon (13-40 yd, never past the weapon's real reach). Default 25. A mob at 11 yd or closer is fought in melee at 3 yd."
local TIP_HEAL = "Ticked healing spells are cast on yourself below this health."
local TIP_AOE = "Ticked area spells are used when at least this many enemies are in reach."
local TIP_WAND = "With a wand equipped, Shoot once mana drops below this. 0 never wands; higher values start wanding sooner."
local TIP_PET = "Mend Pet is cast when the pet's health drops below this."
local TIP_FUNNEL = "Health Funnel is cast when the pet's health drops below this."

-- Not named C: that upvalue is the colour helper, and a second local C here
-- shadowed it for the rest of the file. The Spells list and the mini window
-- then called the class-id table (gui.draw: attempt to call upvalue 'C').
local class_ids = enums.class_id
-- Melee classes.
add_class_slider(class_ids.WARRIOR, "melee_yards", 1, 5, 5, "Melee attack distance (yd)", TIP_MELEE)
add_class_slider(class_ids.WARRIOR, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)

add_class_slider(class_ids.PALADIN, "melee_yards", 1, 5, 5, "Melee attack distance (yd)", TIP_MELEE)
add_class_slider(class_ids.PALADIN, "sp_heal", 20, 90, 50, "Self-heal below %", TIP_HEAL)
add_class_slider(class_ids.PALADIN, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)

add_class_slider(class_ids.ROGUE, "melee_yards", 1, 5, 5, "Melee attack distance (yd)", TIP_MELEE)
add_class_slider(class_ids.ROGUE, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)

-- Hunter: shooting distance, then melee only after the mob closes. No wand.
add_class_slider(class_ids.HUNTER, "ranged_yards", 13, 40, 25, "Shooting distance (yd)", TIP_SHOOT)
add_class_slider(class_ids.HUNTER, "melee_yards", 1, 3, 3, "Melee distance (yd)", TIP_MELEE)
add_class_slider(class_ids.HUNTER, "pet_heal_pct", 20, 90, 50, "Mend Pet below %", TIP_PET)
add_class_slider(class_ids.HUNTER, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)

-- Casters.
add_class_slider(class_ids.PRIEST, "sp_heal", 20, 90, 50, "Self-heal below %", TIP_HEAL)
add_class_slider(class_ids.PRIEST, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)
add_class_slider(class_ids.PRIEST, "sp_wand", 0, 100, 20, "Wand below mana %", TIP_WAND)

add_class_slider(class_ids.SHAMAN, "melee_yards", 1, 5, 5, "Melee distance (yd)", TIP_MELEE)
add_class_slider(class_ids.SHAMAN, "sp_heal", 20, 90, 50, "Self-heal below %", TIP_HEAL)
add_class_slider(class_ids.SHAMAN, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)

add_class_slider(class_ids.MAGE, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)
add_class_slider(class_ids.MAGE, "sp_wand", 0, 60, 20, "Wand below mana %", TIP_WAND)

add_class_slider(class_ids.WARLOCK, "sp_heal", 20, 90, 45, "Drain Life below %", TIP_HEAL)
add_class_slider(class_ids.WARLOCK, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)
add_class_slider(class_ids.WARLOCK, "pet_heal_pct", 20, 90, 50, "Health Funnel below %", TIP_FUNNEL)
add_class_slider(class_ids.WARLOCK, "sp_wand", 0, 100, 20, "Wand below mana %", TIP_WAND)

-- Druid stands at range until Cat or Bear, so both distances are kept.
add_class_slider(class_ids.DRUID, "melee_yards", 1, 5, 5, "Melee attack distance (yd)", TIP_MELEE)
add_class_slider(class_ids.DRUID, "sp_heal", 20, 90, 50, "Self-heal below %", TIP_HEAL)
add_class_slider(class_ids.DRUID, "sp_aoe", 2, 6, 3, "Area of effect at enemies", TIP_AOE)

-- 1.2.198: the rows of the two long tabs, in groups. A "#" entry is a heading;
-- a control of the tab that is not listed follows at the end.
menu:set_layout("general", {
    "#Travel", "mfz_mount", "mfz_always_fly", "mfz_learn_fp", "mfz_mage_teleport", "mfz_jump_fences", "mfz_astar", "mfz_minimap_walk",
    "#Combat", "mfz_pull_radius", "mfz_grind_questing",
    "mfz_death_blacklist_count", "mfz_flee",
    "#Looting and gathering", "mfz_loot", "mfz_mining", "mfz_herbing", "mfz_gather_range", "mfz_quest_item_range",
    "mfz_quest_target_range", "mfz_esp",
    "#Run control", "mfz_rotation_only", "mfz_auto_load",
})
menu:set_layout("settings", {
    "#Automation", "mfz_optional_near", "mfz_train", "mfz_auto_talents", "mfz_auto_equip", "mfz_equip_weapons", "mfz_cozy_bag", "mfz_auto_reply",
    "#Interface", "mfz_show_gui",
    "#Logging", "mfz_debug_logging",
})

local aliases = {
    enable = "mfz_enable",
    eat_drink = "mfz_eat_drink",
    potions = "mfz_potions",
    debug_logging = "mfz_debug_logging",        -- 0.1.48: the one logging switch
    rest_debug = "mfz_debug_logging",
    session_detail = "mfz_debug_logging",
    buff_randoms = "mfz_buff_randoms",
    astar = "mfz_astar",                                   -- 1.30.0
    strafe_combat = "mfz_strafe_combat",
    strafe_combat_warrior = "mfz_strafe_combat_warrior",   -- 2.294.0
    skip_trivial = "mfz_skip_trivial",
    train = "mfz_train",
    -- 0.1.65: untapped / avoid_players are always on (targeting.claimed_by_other) - no boxes
    grind_questing = "mfz_grind_questing",   -- 0.1.57
    loot = "mfz_loot",
    sell = "mfz_vendor_sell",
    repair = "mfz_repair",
    sell_grey = "mfz_sell_grey",
    sell_white = "mfz_sell_white",
    sell_green = "mfz_sell_green",
    delete_junk = "mfz_delete_junk",
    protect_reagents = "mfz_protect_reagents",  -- follow-up E
    hunter_pet_aggro = "mfz_hunter_pet_aggro",  -- 2.284.0
    use_trinkets = "mfz_use_trinkets",          -- 1.7.12
    auto_talents = "mfz_auto_talents",          -- 1.2.177
    cozy_bag = "mfz_cozy_bag",                  -- 0.1.2
    always_fly = "mfz_always_fly",              -- quest/ps_travel.lua
    learn_fp = "mfz_learn_fp",
    mage_teleport = "mfz_mage_teleport",
    optional_near = "mfz_optional_near",        -- 0.1.44
    minimap_walk = "mfz_minimap_walk",          -- 1.7.13
    blink_away = "mfz_blink_away",              -- 1.7.15
    adaptive = "mfz_adaptive",                 -- 2.274.0
    move_debug = "mfz_debug_logging",
    jump_fences = "mfz_jump_fences",           -- 0.1.61 (R3)
    rotation_only = "mfz_rotation_only",
    auto_load = "mfz_auto_load",               -- 1.9.1
    show_gui = "mfz_show_gui",
    mining = "mfz_mining",
    herbing = "mfz_herbing",
    buy_supplies = "mfz_buy_supplies",
    vendor_debug = "mfz_debug_logging",
    auto_equip = "mfz_auto_equip",
    equip_weapons = "mfz_equip_weapons",
    equip_debug = "mfz_debug_logging",
}

local slider_aliases = {
    gather_range = "mfz_gather_range",
    quest_item_range = "mfz_quest_item_range",        -- 1.2.179
    quest_target_range = "mfz_quest_target_range",
    death_blacklist_count = "mfz_death_blacklist_count",
    eat_hp = "mfz_eat_hp",
    drink_mana = "mfz_drink_mana",
    hp_pot = "mfz_hp_pot",
    mp_pot = "mfz_mp_pot",
    pull_radius = "mfz_pull_radius",
    bag_free = "mfz_bag_free",
    max_shards = "mfz_max_shards",
    repair_pct = "mfz_repair_pct",
    conjure_water = "mfz_conjure_water",
    conjure_food = "mfz_conjure_food",
    food_target = "mfz_food_target",
    drink_target = "mfz_drink_target",
}

-- Combobox ids read via gui.combo(). Kept separate from checkbox and slider
-- aliases because gui.slider() only accepts numbers and gui.is_on() only
-- booleans, so a dropdown routed through either silently returns the fallback.
local combo_aliases = {
    class = "mfz_class",
    shaman_imbue = "mfz_shaman_imbue",
}

local function checkbox_element(key)
    local id = aliases[key] or key
    return menu:element(id)
end

-- ============================================================================
-- THE SPELLS TAB IS THE ROTATION
-- ============================================================================
-- A checkbox registered with a `spell` names a rotation ability. The Spells
-- tab lists those same abilities by name, so a tick there has to win over the
-- class checkbox - otherwise the tab is a display that lies about what the
-- bot will cast.
--
-- picks answers three ways, and the third is what makes this safe: nil means
-- the user has not touched that spell, and the class checkbox keeps deciding.
-- Adding the tab therefore re-armed and disarmed nothing.
--
-- The name is resolved through the spellbook family, because the registry
-- holds a spell OBJECT while picks is keyed by name. A key whose spell is not
-- in the book yet simply has no override.
--- Tell settings.lua something changed, without making gui depend on it.
local function mark_settings_dirty()
    local ok, settings = pcall(require, "settings")
    if ok and settings and type(settings.mark_dirty) == "function" then
        settings.mark_dirty()
    end
end

local pick_name_cache = {}

local function pick_name_for(id)
    local cached = pick_name_cache[id]
    if cached ~= nil then
        return cached ~= false and cached or nil
    end

    -- Everything here is guarded: is_on is the hottest function in the
    -- project, called many times per frame from every rotation, and a menu
    -- whose `elements` is not a plain table must cost a nil rather than an
    -- error thrown up through the whole combat tick.
    local rec = nil
    pcall(function()
        local els = menu and menu.elements
        if type(els) == "table" then
            rec = els[id]
        end
    end)
    local sp = (type(rec) == "table") and rec.spell or nil
    if type(sp) == "table" and sp[1] ~= nil then
        sp = sp[1]           -- "Ice / Frost Armor" registers a list
    end
    if not sp then
        pick_name_cache[id] = false
        return nil
    end

    local sid = nil
    pcall(function() sid = sp:id() end)
    if type(sid) ~= "number" or sid <= 0 then
        pick_name_cache[id] = false
        return nil
    end

    local name = nil
    if type(spellbook.name_of_id) == "function" then
        pcall(function() name = spellbook.name_of_id(sid) end)
    end
    if type(name) ~= "string" or name == "" then
        pick_name_cache[id] = false
        return nil
    end
    pick_name_cache[id] = name
    return name
end

--- Forget the resolved names. The scan replaces the book, so a name that did
--- not resolve before the scan must be retried after it.
function gui.reset_pick_names()
    pick_name_cache = {}
end

-- picks is required lazily because it loads after this file. The require stays
-- lazy; only the LOOKUP is remembered.
--
-- is_on is the hottest function in the project - see the note above
-- pick_name_for - and it was paying a pcall and a package.loaded lookup on
-- every single call, of which there are roughly twenty per frame from the
-- rotations alone. Resolved once, on the first call that succeeds.
--
-- Cached on success only. A call that lands before picks is loadable must
-- leave the slot empty and retry, not remember the failure for the session.
local picks_mod = nil

local function get_picks()
    if picks_mod then return picks_mod end
    local ok, mod = pcall(require, "picks")
    if ok and type(mod) == "table" then picks_mod = mod end
    return picks_mod
end

-- 1.2.196 -> 1.2.197: a Pause holds Rotation Only; its box stays ticked.
local rotation_held = false

local function is_on(key)
    if rotation_held and (key == "rotation_only" or key == "mfz_rotation_only") then return false end
    -- GUIDE QUESTING (1.0.0): questing is the only mode of this product
    if key == "use_quest" then return true end
    local id = aliases[key] or key

    -- A Spells tab choice outranks the class checkbox, but only when one was
    -- actually made.
    local picks = get_picks()
    if picks and type(picks.state) == "function" then
        local name = pick_name_for(id)
        if name then
            local st = picks.state(name)
            if type(st) == "boolean" then
                return st
            end
        end
    end

    local via_menu = menu:get(id)
    if type(via_menu) == "boolean" then
        return via_menu
    end
    local element = checkbox_element(key)
    if element then
        local ok, st = pcall(function()
            return element:get_state()
        end)
        if ok and type(st) == "boolean" then
            return st
        end
        ok, st = pcall(function()
            return element:get()
        end)
        if ok and type(st) == "boolean" then
            return st
        end
    end
    return false
end

local function set_on(key, value)
    local on = value == true
    local element = checkbox_element(key)
    if element then
        pcall(function()
            element:set(on)
        end)
    end
end

gui.is_on = is_on
gui.set_on = set_on

--- "Protect class reagents" (Vendor tab). On unless the box reads unticked: a box that cannot be read keeps the reagents.
function gui.reagents_protected()
    return menu:get("mfz_protect_reagents") ~= false
end

function gui.slider(key, fallback)
    local cid = menu:player_class()
    local map = cid and class_slider_ids[cid]
    local id = (map and map[key]) or slider_aliases[key] or key
    local value = menu:get(id)
    if type(value) == "number" then
        return value
    end
    return fallback
end

--- Read a combobox as a 1-based index. Returns `fallback` when the element is
--- missing or has not been resolved yet, so a caller never has to guard nil.
function gui.combo(key, fallback)
    local id = combo_aliases[key] or key
    local value = menu:get(id)
    if type(value) == "number" then
        return value
    end
    return fallback
end

function gui.shaman_imbue()
    local index = gui.combo("shaman_imbue", 1)
    if index == 2 then return false end
    if index > 2 then return SHAMAN_IMBUES[index] end
end

function gui.get_menu()
    return menu
end

gui.modes = modes

function gui.mode()
    return modes.QUEST           -- questing only (guide)
end

--- 3.0.0: carry out the menu clicks queued during the render pass (main.lua
--- calls this first on every update).
function gui.run_deferred()
    menu:run_deferred()
end

function gui.class_id()
    local idx = menu:get("mfz_class")
    if type(idx) ~= "number" then
        idx = 7
    end
    return CLASS_IDS[idx] or enums.class_id.MAGE
end

-- ONLY WHEN IT CHANGES (2.193.0). This ran twice a frame (on_update and
-- on_render) and pushed class, race and the class combo into the menu every
-- time - the largest steady cost in the 2026-10-01 PERF lines (0.069 ms a
-- frame). Class and race are read once a second and pushed only when they
-- differ; the combo is put back only if something moved it.
local SYNC_GAP = 1.0
local sync = { t = -1e9, class = nil, race = nil, idx = nil }

function gui.sync_player(player)
    if not player then
        return
    end
    local now = izi.now()
    if type(now) ~= "number" or (now - sync.t) >= SYNC_GAP or now < sync.t then
        sync.t = type(now) == "number" and now or sync.t
        local class_id = nil
        pcall(function()
            class_id = player:get_class()
        end)
        -- The race drives which racial toggles appear on the Class tab.
        local race_id = nil
        pcall(function()
            race_id = player:get_race_id()
        end)
        if type(race_id) == "number" and race_id ~= sync.race then
            sync.race = race_id
            menu:set_player_race(race_id)
        end
        if class_id and class_id ~= sync.class then
            sync.class = class_id
            sync.idx = nil
            menu:set_player_class(class_id)
            for i = 1, #CLASS_IDS do
                if CLASS_IDS[i] == class_id then
                    sync.idx = i
                    break
                end
            end
        end
    end
    if sync.idx and menu:get("mfz_class") ~= sync.idx then
        menu:set("mfz_class", sync.idx)
    end
end

--- Questing has no profile of its own: the guide is the profile, so
--- questing is ready whenever the addon is loaded.
function gui.has_quest_profile()
    local ok, guide = pcall(require, "quest/guide")
    return ok and type(guide) == "table" and guide.is_loaded() == true
end

-- ============================================================================
-- RENDER CACHE (3.0.0)
-- ============================================================================
-- The windows are drawn on the render pass, where no game call may run (a
-- game call while drawing can take WoW Forever down). Everything they show
-- from the game is read here, on the update tick (main.lua -> refresh_view),
-- and the draw code reads only this table.
local view = {
    class_id = nil, level = nil, target_line = "Searching...",
    herb = nil, mine = nil, has_herb = false, has_mine = false, prof_cap = 0, map = nil,
    spell_rows = nil, t = -1e9, slow_t = -1e9,
}
local VIEW_EVERY, VIEW_SLOW = 0.25, 1.0

--- Update tick only: read what the windows show.
function gui.refresh_view(player)
    local now = izi.now()
    if type(now) ~= "number" or (now - view.t) < VIEW_EVERY then return end
    view.t = now
    if not player then return end
    local okc, cid = pcall(player.get_class, player)
    if okc and type(cid) == "number" then view.class_id = cid end
    local okl, lvl = pcall(player.get_level, player)
    if okl and type(lvl) == "number" then view.level = lvl end
    require("run_stats").update(now, is_on("enable") or is_on("rotation_only"), player)
    -- the HUD target line: Rotation Only fights the player's own target
    local line = "Searching..."
    pcall(function()
        local u = (is_on("rotation_only") and player:get_target()) or (state.target and state.target.unit)
        if u and u:is_valid() and not u:is_dead_or_ghost() then
            local d = player:distance_to(u)
            line = string.format("%s  %s", tostring(u:get_name()),
                type(d) == "number" and string.format("%.0f yd", d) or "?")
        end
    end)
    view.target_line = line
    do  -- 0.2.77 (audit A7, as Polestar Questing 0.1.33 audit API-08): the Do Not Sell list's bag / item reads run here, not in
        -- the window callback; dns.tick reports its own refresh errors once (dns.lua report)
        local dns_mod = package.loaded["dns"]
        if type(dns_mod) == "table" and type(dns_mod.tick) == "function" then pcall(dns_mod.tick, player, now) end
    end
    if (now - view.slow_t) >= VIEW_SLOW then
        view.slow_t = now
        pcall(function() view.map = core.game_ui.get_current_map_id() end)
        -- 1.2.195: the Navigation tab's buttons for this faction and game
        local dest = package.loaded["movement/destinations"]
        if dest and type(dest.available) == "function" then
            local okd, list = pcall(function() return dest.available((factions.of_player(player))) end)
            if okd then view.destinations = list end
        end
        -- 1.2.197: the totem slots and the held goals, never read while drawing
        local totems = {}
        for s = 1, 4 do
            local okt, info = pcall(function() return core.spell_book.get_totem_info(s) end)
            totems[s] = okt and type(info) == "table" and info.have_totem == true and info or nil
        end
        view.totems = totems
        local qg = package.loaded["quest/guide"]
        if type(qg) == "table" and type(qg.held_count) == "function" then
            local okh, n = pcall(qg.held_count)
            view.held = okh and tonumber(n) or 0
        end
        local oks, smart = pcall(require, "smart")
        if oks and type(smart) == "table" and type(smart.rows) == "function" then
            local okw, rows = pcall(smart.rows, player)
            view.spell_rows = okw and rows or nil
        end
        -- 1.9.2: the spell sequence recorder follows its box (update tick)
        local okp, prio = pcall(require, "priority")
        if okp and type(prio) == "table" and type(prio.tick) == "function" then
            pcall(prio.tick, is_on("mfz_debug_logging") == true)
        end
    end
end

--- 0.1.35 (audit PERF-03): is the main window on screen (shown and not minimized)?
function gui.window_open()
    return menu.visible ~= false and not menu.minimized
end

function gui.is_started()
    if not is_on("enable") or not gui.has_quest_profile() then
        return false
    end
    local ok, rotation = pcall(require, "rotation")
    if not ok or type(rotation) ~= "table" then
        return false
    end
    -- 3.0.0: the class from the render cache (this runs on the render pass)
    local class_id = view.class_id or gui.class_id()
    -- Polestar Party: Mage only (party/classes.lua)
    local okc, classes = pcall(require, "party/classes")
    if not okc or type(classes) ~= "table" or (classes.gate_class_id(class_id)) ~= true then
        return false
    end
    return rotation.supported(class_id) == true
end

-- show_main: the main window was opened from the pop-up's GUI button (1.2.191)
local mini = { win = nil, on = false, was_running = false, shown = false }

menu.on_close = function()
    -- 1.2.191: opened from the pop-up while the bot runs, closing it only hides it
    -- again - the run goes on
    if mini.on and mini.show_main and is_on("enable") then
        mini.show_main, mini.hid_main = false, false
        return
    end
    -- 1.69.0: closing the window stops the bot first (AXIOM, attack, keys).
    -- Unload is queued after that; a deferred nav stop would never pulse.
    if type(gui.stop) == "function" then pcall(gui.stop, "GUI closed") end
    if type(MASTER_FARMER) == "table" and type(MASTER_FARMER.close) == "function" then
        pcall(MASTER_FARMER.close)
        return
    end
    set_on("show_gui", false)
end

local NS = require("product_session")
NS._sessions = NS._sessions or {}
local MY_SESSION = NS._sessions[identity.folder]

local last_toggle_at = { enable = -1, show_gui = -1 }
local activity_ready = false

local function can_start()
    local ok, rotation = pcall(require, "rotation")
    if not ok or type(rotation) ~= "table" then
        return false
    end
    local me = nil
    pcall(function()
        me = izi.me()
    end)
    -- audit 1.19.0: native call guarded (start_bot runs from the keybind / deferred click)
    local class_id = nil
    if me then
        local okc, cid = pcall(function() return me:get_class() end)
        class_id = okc and cid or nil
    end
    if not class_id then
        return false
    end
    return rotation.supported(class_id) == true
end

-- 1.2.194 (user): a Stop or Pause the user made holds Auto Load until the next
-- Start, or until its box is ticked again. A stop the bot made does not.
local auto_load_held = false

local function start_bot()
    auto_load_held = false
    rotation_held = false
    local destinations = package.loaded["movement/destinations"]
    if destinations then destinations.cancel() end
    if NS._sessions[identity.folder] ~= MY_SESSION then
        return
    end
    -- audit M2 (2026-11-28): Start is the user asking for movement again after AXIOM answered "banned"
    do
        local ax = package.loaded["movement/axiom"]
        if type(ax) == "table" and type(ax.clear_ban) == "function" then pcall(ax.clear_ban) end
    end
    gui.sync_activity()
    -- Polestar Party: Mage only. A refused Start leaves "enable" off, so the update tick never runs.
    do
        local okc, classes = pcall(require, "party/classes")
        local okm, me = pcall(izi.me)
        local allowed, note = false, "Polestar Party class gate failed to load"
        if okc and type(classes) == "table" then
            allowed, note = classes.gate(okm and me or nil)
        end
        if allowed ~= true then
            -- 0.2.44 (B5, logs 2026-12-10: 1305 lines, one per Auto Load retry every 15 s): the class does not change in a
            -- session, so a class refusal holds Auto Load (ticking its box again re-arms it) and is said once per hold
            if not auto_load_held then
                require("actlog").console("[Master Farmer - Polestar Party] Start blocked: " .. tostring(note))
            end
            auto_load_held = true
            state.set_note("Start", note)
            return
        end
    end
    if not can_start() then
        require("actlog").console("[Master Farmer - Polestar Questing] Start blocked: no rotation for this class.")
        return
    end
    loader.ensure_quest()
    if not gui.has_quest_profile() then
        require("actlog").console("[Master Farmer - Polestar Questing] Start blocked: Polestar is not loaded.")
        state.set_note("Start", "Load the Polestar addon")
        return
    end
    set_on("enable", true)
    mini.on = true
    -- Update stats immediately so the popup can render on the first frame.
    local now = izi.now()
    local ok, player = pcall(izi.me)
    if ok and player then
        local loaded, bag = pcall(require, "quest/bagstart")
        if loaded then pcall(bag.observe_bags, player) end
    end
    require("run_stats").update(now, true, ok and player or nil)
    mini.was_running = true
    -- 1.7.4: the input-driver claim (a no-op since the 1.10.0 AXIOM port)
    local ok_mv, mv = pcall(require, "movement")
    if ok_mv and type(mv) == "table" and type(mv.want_input_driver) == "function" then pcall(mv.want_input_driver, true) end
    local what = "questing"
    state.set_note("Start", "Quest")
    -- 1.4.3: Start gives held goals (a stall recovery that gave up) a fresh try
    local ok_qg, qg = pcall(require, "quest/guide")
    if ok_qg and type(qg) == "table" and type(qg.forget_local_done) == "function" then pcall(qg.forget_local_done) end
    local ok_e, errorlog = pcall(require, "errorlog")
    if ok_e and type(errorlog) == "table" then
        errorlog.info("Start: %s", what)
    end
    local okl, al = pcall(require, "actlog")
    if okl and type(al) == "table" then
        pcall(al.event, "gui", "start", "Start: " .. tostring(what), { mode = what })
    end
end

function gui.try_start()
    start_bot()
end

-- AUTO LOAD (1.9.1). Runs from the update tick (gui.process_keybinds, called
-- by main.lua on_update) - never from the render pass. The run flag is only
-- ever set by gui.try_start; a blocked start waits another LOAD_AFTER.
local LOAD_AFTER = 15
local auto_load_at = nil

local function time_now()
    local ok, t = pcall(core.time)
    return ok and tonumber(t) or nil
end

--- `now` is optional (izi.now()). Returns the deadline, or nil when idle.
function gui.auto_load_tick(now)
    now = tonumber(now) or time_now()
    if not now then
        return auto_load_at
    end
    if not is_on("auto_load") then
        auto_load_held = false
        auto_load_at = nil
        return nil
    end
    if auto_load_held or gui.is_started() then
        auto_load_at = nil
        return nil
    end
    if auto_load_at == nil then
        auto_load_at = now + LOAD_AFTER
        return auto_load_at
    end
    if now >= auto_load_at then
        auto_load_at = now + LOAD_AFTER
        pcall(gui.try_start)
    end
    return auto_load_at
end

--- Status text: whole seconds to the next Auto Load start ("12s"), or "-".
function gui.auto_load_status(now)
    if not is_on("auto_load") or gui.is_started() then
        return "-"
    end
    if auto_load_held then
        return "held"
    end
    now = tonumber(now) or time_now()
    if not now then
        return "-"
    end
    local left = auto_load_at and (auto_load_at - now) or LOAD_AFTER
    return string.format("%ds", math.max(0, math.ceil(left)))
end

--- Status text: the launcher's reload countdown ("m:ss"), or "-".
function gui.reload_status()
    local mf = rawget(_G, "MF_CORE")
    local left = nil
    if type(mf) == "table" then local f = mf.reload_left if type(f) == "function" then local ok, v = pcall(f) if ok and type(v) == "number" then left = v end end end
    if left == nil then
        return "-"
    end
    local s = math.max(0, math.floor(left))
    return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

function gui.clear_quest_skips()
    state.quest.skipped = {}
    -- 1.2.197: and the goals Skip Goal (or the bot itself) holds
    local ok, guide = pcall(require, "quest/guide")
    if ok and type(guide) == "table" and type(guide.forget_local_done) == "function" then
        pcall(guide.forget_local_done)
    end
    state.set_note("Quest", "Cleared skipped quests and goals")
end

--- 1.46.0: the Questing tab's Skip Goal button. guide has no skip-step call
--- (quest/guide.lua: skip_current answers false by design), so this is the
--- same hold the engine uses when it gives up on a goal itself -
--- guide.mark_goal_done - which takes the goal out of play locally and lets
--- guide move its own step on. The guide is never told the goal is complete.
function gui.skip_quest_goal()
    local ok, quest = pcall(require, "quest")
    if not ok or type(quest) ~= "table" or type(quest.skip_current_goal) ~= "function" then
        state.set_note("Quest", "Skip Goal: quest engine not loaded")
        return
    end
    local ok_s, skipped = pcall(quest.skip_current_goal)
    state.set_note("Quest", not ok_s and "Skip Goal failed"
        or (skipped == false and "Skip Goal: no current goal") or "Skipped the current goal")
end

local function off_log(why)
    if is_on("enable") then
        local ok_e, el = pcall(require, "errorlog")
        if ok_e and type(el) == "table" and type(el.info) == "function" then pcall(el.info, "Stop: %s", why) end
        pcall(require("actlog").console, "[Master Farmer - Polestar Questing] Stopped: " .. tostring(why))
        pcall(function() require("actlog").event("gui", "stop", "Stopped: " .. tostring(why), { why = tostring(why) }) end)
    end
end

local function release_driver_wish()
    local ok_mv, mv = pcall(require, "movement")
    if ok_mv and type(mv) == "table" and type(mv.want_input_driver) == "function" then pcall(mv.want_input_driver, false) end
end

local function pause_bot()
    off_log("Pause")
    require("run_stats").pause(izi.now())
    set_on("enable", false)
    release_driver_wish()                                -- 1.7.4
end

local function stop_bot(why)
    local destinations = package.loaded["movement/destinations"]
    if destinations then destinations.cancel() end
    off_log(type(why) == "string" and why or "Stop")
    require("run_stats").stop(izi.now())
    set_on("enable", false)
    set_on("rotation_only", false)
    release_driver_wish()                                -- 1.7.4
    local ok, movement = pcall(require, "movement")
    if ok and movement then
        -- 1.69.0: halt (force AXIOM stop). nav_stop skips an NPC approach
        -- and defers a fresh walk, so Stop left the player moving.
        if type(movement.halt) == "function" then
            movement.halt()
        elseif type(movement.nav_stop) == "function" then
            movement.nav_stop()
        end
    end
    local ok_st, strafe = pcall(require, "strafe")
    if ok_st and strafe and type(strafe.stop) == "function" then pcall(strafe.stop) end
    local ok_path, path_runner = pcall(require, "path_runner")
    if ok_path and path_runner and type(path_runner.stop) == "function" then
        path_runner.stop()
    end
    local ok_vendor, vendor = pcall(require, "vendor")
    if ok_vendor and vendor and type(vendor.reset) == "function" then
        vendor.reset()
    end
end

-- The user's own Stop / Pause (button, key, pop-up, Navigation tab).
local function user_stop(why)
    auto_load_held = true
    rotation_held = false           -- Stop unticks the box itself
    stop_bot(why)
end

local function user_pause()
    auto_load_held = true
    pause_bot()
    if menu:get("mfz_rotation_only") == true then rotation_held = true end
end

--- Stop the bot, as the Stop button does. Used by the NPC-stuck watchdog.
function gui.stop(why)
    stop_bot(type(why) == "string" and why or "stopped by the bot (watchdog)")
end

local function toggle_gui()
    local now = izi.now()
    if type(now) ~= "number" then
        now = 0
    end
    if now - (last_toggle_at.show_gui or -1) < 0.20 then
        return
    end
    last_toggle_at.show_gui = now
    if menu.minimized == true then
        menu:set_minimized(false)
        return
    end
    set_on("show_gui", not is_on("show_gui"))
end

local KEY_CODES = {
    -- 2.315.0: the extra codes the IZI watchers listened for are polled here too
    enable = { 0x60, 996, 1006 },
    pause = { 0x61, 997 },
    stop = { 0x62, 998 },
    -- 1.2.194: 0x25 removed - it is the Left Arrow key, WoW's turn left
    show_gui = { 0x64, 1000 },
}
local key_was_down = { enable = false, pause = false, stop = false, show_gui = false }

local function key_is_down(codes)
    for i = 1, #codes do
        local ok, pressed = pcall(function()
            return core.input.is_key_pressed(codes[i])
        end)
        if ok and pressed == true then
            return true
        end
    end
    return false
end

--- First call of a load: nothing runs yet (a saved run flag is cleared) and
--- the quest pack is loaded.
function gui.sync_activity()
    if activity_ready then return end
    activity_ready = true
    off_log("load")
    set_on("enable", false)
    loader.ensure_quest()
    state.set_note("Mode", "Quest - load a Polestar guide, then Start")
end

function gui.process_keybinds()
    -- unticking Rotation Only ends the hold, so ticking it again runs it
    if rotation_held and menu:get("mfz_rotation_only") ~= true then rotation_held = false end
    gui.sync_activity()
    gui.sync_party_logic()                   -- 0.2.77: the Party tab's one logic box <-> settings.party_mode
    -- audit 1.19.0: each key set polled once per frame (was twice: 18 native reads a frame)
    local d_enable, d_pause = key_is_down(KEY_CODES.enable), key_is_down(KEY_CODES.pause)
    local d_stop, d_gui = key_is_down(KEY_CODES.stop), key_is_down(KEY_CODES.show_gui)
    if d_enable and not key_was_down.enable then
        start_bot()
    end
    if d_pause and not key_was_down.pause then
        user_pause()
    end
    if d_stop and not key_was_down.stop then
        user_stop()
    end
    if d_gui and not key_was_down.show_gui then
        toggle_gui()
    end
    key_was_down.enable = d_enable
    key_was_down.pause = d_pause
    key_was_down.stop = d_stop
    key_was_down.show_gui = d_gui
    gui.auto_load_tick()
end

local function class_status()
    local ok, rotation = pcall(require, "rotation")
    local idx = menu:get("mfz_class") or 7
    local name = CLASS_LABELS[idx] or "?"
    if ok and rotation and rotation.supported(CLASS_IDS[idx]) then
        return name .. " - ready"
    end
    return name .. " - no rotation yet"
end

menu:set_status({
    {
        label = "State",
        value = function()
            if gui.is_started() then return "Running" end
            if is_on("rotation_only") then return "Rotation Only" end
            return rotation_held and "Paused" or "Idle"
        end,
        color = function()
            if gui.is_started() or is_on("rotation_only") then
                return C(90, 210, 110, 255)
            end
            return C(210, 78, 78, 255)
        end,
    },
    { label = "Class", value = class_status },
    { label = "Auto Load", value = function() return gui.auto_load_status() end,
        shown = function() return gui.auto_load_status() ~= "-" end },
    { label = "Reload", value = function() return gui.reload_status() end,
        shown = function() return gui.reload_status() ~= "-" end },
    {
        label = "Note",
        value = function()
            return state.note ~= "" and state.note or "-"
        end,
    },
    {
        -- Movement state machine at a glance: which state, who owns the player,
        -- and why it is not moving when it is not moving.
        label = "Movement",
        value = function()
            local ok, movement = pcall(require, "movement")
            if not ok or not movement then
                return "-"
            end
            local okd, snap = pcall(movement.debug_snapshot)
            if not okd or type(snap) ~= "table" then
                return "-"
            end
            local text = tostring(snap.state) .. " / " .. tostring(snap.owner)
            if snap.restriction then
                text = text .. " (" .. tostring(snap.restriction) .. ")"
            elseif snap.retreating then
                text = text .. " (kiting)"
            elseif snap.paused then
                text = text .. " (paused)"
            elseif snap.nav_active then
                text = text .. " (nav)"
            elseif snap.quiet then
                text = text .. " (settling)"
            end
            if snap.target_dist then
                text = text .. string.format("  %.0fyd", snap.target_dist)
            end
            return text
        end,
    },
    {
        -- Is out-of-combat travel going through Axiom Navigation (1.10.0)?
        -- 1.7.2 (menu callback policy): no navigation call on the
        -- draw path - the state comes from movement's update-tick snapshot.
        label = "Navigation",
        value = function()
            local okm, mv = pcall(require, "movement")
            local snap = okm and type(mv) == "table" and mv.debug_snapshot and mv.debug_snapshot() or {}
            -- 1.10.0: Axiom Navigation through movement/axiom.lua
            -- 1.16.0: + the live status (progress, distance, zones, failed paths)
            if snap.nav == "ready" then return snap.nav_status and ("Axiom: " .. snap.nav_status) or "Axiom ready" end
            if snap.nav == "down" then return "Axiom server not answering - retrying" end
            return tostring(snap.nav_why or "Axiom Navigation not loaded")
        end,
        color = function()
            local okm, mv = pcall(require, "movement")
            local snap = okm and type(mv) == "table" and mv.debug_snapshot and mv.debug_snapshot() or {}
            if snap.nav == "ready" then return C(90, 210, 110, 255) end
            return C(210, 78, 78, 255)
        end,
    },
    {
        label = "Last Action",
        value = function()
            local ok, rotation = pcall(require, "rotation")
            if ok and rotation and type(rotation.last_action) == "function" then
                return rotation.last_action()
            end
            return state.last_action or "-"
        end,
    },
})

menu:set_actions({
    {
        id = "toggle_enable",
        label = "Start",
        style = "start",
        -- 1.2.198: while running the button only says so (a click restarted the run)
        on_click = function() if not gui.is_started() then start_bot() end end,
    },
    {
        id = "toggle_pause",
        label = "Pause",
        style = "pause",
        on_click = user_pause,
    },
    {
        id = "toggle_stop",
        label = "Stop",
        style = "stop",
        on_click = user_stop,
    },
})

-- ============================================================================
-- QUESTING TAB
-- ============================================================================
-- The guide detection panel is a diagnostic: shown only while the guide has
-- no active step (1.2.198).

-- 1.75.0 (user: "the Vendor button isn't shown"). ui.lua draws a tab's controls first and its custom
-- block after them, so these buttons sat below every Questing checkbox - past the bottom of the panel.
-- They are now the tab HEAD (Menu:on_tab_head): drawn first, at a fixed place, whatever the controls do.
menu:on_tab_head("questing", function(win, x, y, w, h)
    local LEFT = x + 12
    local cy = y + 4
    -- Quest actions stay here; all vendor controls live in the Vendor main tab.
    local gap = 10
    local btn_h = 26
    local full_w = math.max(60, w - 24 - 14)              -- 14 px kept free for the scroll bar
    local btn_w = math.floor((full_w - gap) / 2)
    local skipped = 0
    if type(state.quest) == "table" and type(state.quest.skipped) == "table" then
        for _ in pairs(state.quest.skipped) do
            skipped = skipped + 1
        end
    end
    skipped = skipped + (view.held or 0)
    if menu:draw_launcher(win, LEFT, cy, btn_w, btn_h, "Skip Current Goal") then
        menu:defer(function()
            gui.skip_quest_goal()
        end)
    end
    if menu:draw_launcher(win, LEFT + btn_w + gap, cy, btn_w, btn_h,
        string.format("Restore Skipped (%d)", skipped)) then
        menu:defer(function()
            gui.clear_quest_skips()
        end)
    end
    cy = cy + btn_h + 10
    -- Mark moment: a line in the action log that Claude should look at ("it got stuck here"), with
    -- the position / step / goal snapshot, so the person at the keyboard does not have to describe it.
    if menu:draw_launcher(win, LEFT, cy, full_w, btn_h, "Mark This Moment") then
        menu:defer(function()
            local okl, al = pcall(require, "actlog")
            if okl and type(al) == "table" then pcall(al.mark, "marked from the Questing tab") end
        end)
    end
    cy = cy + btn_h + 10
    return (cy - y)
end)

menu:on_tab("questing", function(win, x, y, w, h)
    local gold = C(232, 222, 196, 255)
    local mute = C(180, 170, 150, 255)
    local hi = C(248, 226, 132, 255)
    local ok_col = C(90, 210, 110, 255)
    local warn = C(220, 176, 56, 255)

    -- 1.46.0 (user: the Questing tab shows no Vendor or skip button): the
    -- buttons are the FIRST thing drawn, at the top of the custom block, and
    -- this draw now RETURNS the height it used so ui.lua's scroll area fits
    -- them (tab_content_height reads _tab_custom_h).
    --
    -- They used to be drawn at a fixed y + 330 + 8 and 30 tall - 368px into a
    -- block ui.lua only reserves (row + gap) * 8 + 24 = 360px for when a tab
    -- draw reports no height. The left panel is 484 mockup px, which is 305px
    -- on a 1080p screen, so the bottom of the scroll range stopped ~120px
    -- above the buttons: they could not be reached at any scroll position.
    -- Three things above them could also take them out, because ui.lua runs
    -- this whole draw inside a pcall: the two early returns, and
    -- quest.snapshot() unguarded (an error there drew nothing at all).
    local LEFT = x + 12
    local LINE = 18
    local cy = y + 4

    -- The status text flows from under the buttons with no cap: the panel
    -- scrolls, and used() tells ui.lua how far it ran.
    local function text(col, str, indent)
        win:render_text(FONT_SMALL, vec2.new(LEFT + (indent or 0), cy), col, str)
        cy = cy + LINE
    end
    local function used()
        return (cy - y) + 8
    end
    -- 0.1.10: Polestar's lines can be long. Measured with the window's own text size (the same call the
    -- row is drawn with), cut on whole UTF-8 characters, never sized by character count.
    local MAX_W = math.max(60, (w or 300) - 24)
    local function width_of(str)
        local okz, wx = pcall(function() return win:get_text_size(str).x end)
        return okz and tonumber(wx) or nil
    end
    local function utf8_chars(str)
        local out = {}
        for ch in str:gmatch("[%z\1-\127\194-\244][\128-\191]*") do out[#out + 1] = ch end
        return out
    end
    local function fit(str)
        str = tostring(str or "")
        local wd = width_of(str)
        if not wd or wd <= MAX_W then return str end
        local chars = utf8_chars(str)
        local lo, hi = 0, #chars
        while lo < hi do                                     -- the longest prefix that fits with "..."
            local mid = math.floor((lo + hi + 1) / 2)
            local wm = width_of(table.concat(chars, "", 1, mid) .. "...")
            if wm and wm <= MAX_W then lo = mid else hi = mid - 1 end
        end
        return table.concat(chars, "", 1, lo) .. "..."
    end
    local function wrap(str, max_lines)
        local out, cur, cut = {}, "", false
        for word in (tostring(str or ""):gsub("[\r\n]+", " ")):gmatch("%S+") do
            local try = cur == "" and word or (cur .. " " .. word)
            local wd = width_of(try)
            if cur ~= "" and wd and wd > MAX_W - 12 then
                if #out + 1 >= max_lines then cut = true break end
                out[#out + 1] = cur
                cur = word
            else
                cur = try
            end
        end
        if cur ~= "" then out[#out + 1] = fit(cut and (cur .. " ...") or cur) end
        return out
    end

    local ok, quest = pcall(require, "quest")
    if not ok or type(quest) ~= "table" or type(quest.snapshot) ~= "function" then
        text(warn, "Quest engine not loaded: " .. tostring(quest))
        return used()
    end
    local ok_s, info = pcall(quest.snapshot)
    if not ok_s or type(info) ~= "table" then
        text(warn, "Quest snapshot failed: " .. tostring(info))
        return used()
    end
    local ok_g, guide = pcall(require, "quest/guide")

    -- What the bot actually reads from the old guide namespace, raw. Shown on
    -- request, and always when the addon is not being read, because that is
    -- exactly when the answer is needed.
    if not info.ready and ok_g and type(guide.diagnose) == "function" then
        local d = guide.diagnose()
        text(hi, "Polestar detection")
        text(mute, string.format("core.addons: %s   polestar: %s", d.addons, d.namespace), 12)
        if #d.missing > 0 then
            text(warn, "missing: " .. table.concat(d.missing, ", "), 12)
        end
        text(mute, "is_loaded() = " .. d.is_loaded, 12)
        text(mute, "has_current_step() = " .. d.has_step, 12)
        text(mute, string.format("get_current_step(): %s  step %d  %d goal%s",
            d.step_type, d.step_num, d.goal_count, d.goal_count == 1 and "" or "s"), 12)
        text(mute, "waypoint: " .. d.waypoint, 12)
        text(mute, string.format("step waypoints: %d   objectives: %d", d.step_waypoints, d.objectives or 0), 12)
        text(mute, "Quest data: " .. tostring(d.questdata or "-"), 12)
        cy = cy + 6
    end

    -- 1. is the addon there, and does it have something to say
    if not info.loaded then
        text(warn, "Polestar is not loaded.")
        text(mute, "Install and enable the Polestar addon. It supplies every")
        text(mute, "quest, NPC location, waypoint and mob to kill.")
        return used()
    end
    if not info.ready then
        text(warn, "Polestar is loaded but has no active step.")
        text(mute, "Open the Polestar window and pick a guide for this character.")
        return used()
    end

    -- 0.1.10: Polestar's own guide line (title, live step, "window shows step N"), then the step title and tip
    if type(info.guide_line) == "string" and info.guide_line ~= "" then
        text(info.guide_line:find("window shows", 1, true) and warn or ok_col, fit(info.guide_line))
    end
    text(ok_col, fit(string.format("Polestar step %d%s   -   %d along step%s", info.step or 0,
        info.step_title and ("  " .. info.step_title) or "", info.stickies or 0, (info.stickies or 0) == 1 and "" or "s")))
    if type(info.step_note) == "string" and info.step_note ~= "" then
        local lines = wrap(info.step_note, 4)
        for i = 1, #lines do text(mute, lines[i], 12) end
    end
    cy = cy + 4

    -- 2. the step's goals, the one being worked on highlighted
    local current = info.goal and info.goal.index or nil
    local goals = info.goals or {}
    for i = 1, #goals do
        local g = goals[i]
        -- 0.1.10: Polestar's own line and count; Polestar's marked goal when the engine has none
        local here = g.index == current or (current == nil and g.polestar_current == true)
        local mark = g.is_complete and "[x]" or (here and "[>]" or "[ ]")
        local col = g.is_complete and mute or (here and hi or gold)
        local line = string.format("%s %s", mark, tostring(g.line or g.text or g.action or "?"))
        if (tonumber(g.progress_max) or 0) > 0 then
            line = line .. string.format("  %d/%d", tonumber(g.progress) or 0, tonumber(g.progress_max))
        end
        if g.quest_id then
            line = line .. string.format("  (%d)", g.quest_id)
        end
        text(col, fit(line))
    end
    cy = cy + 4

    -- 3. what the bot makes of the current goal
    if info.goal then
        text(gold, "Doing: " .. tostring(info.kind or "?") .. "   (" .. tostring(info.goal.action) .. ")")
        if info.kind == "unknown" then
            -- never guessed: the bot is paused on this goal until it is defined
            text(warn, "PAUSED - Polestar goal type '" .. tostring(info.goal.verb or info.goal.action) .. "' is not handled yet.", 12)
            text(warn, string.format("quest %s  npc %s %s  target %s %s", tostring(info.goal.quest_id),
                tostring(info.goal.npc_id), tostring(info.goal.npc), tostring(info.goal.target_id or info.goal.item_id),
                tostring(info.goal.target)), 12)
            text(mute, "Send this line to Master Farmer support so the action can be added.", 12)
        end
        local objs = info.objectives or {}
        for i = 1, #objs do
            local o = objs[i]
            text(o.finished and mute or gold, string.format("%s %s  %d/%d  [%s]",
                o.finished and "[x]" or "[ ]", tostring(o.text or "?"),
                o.num_fulfilled or 0, o.num_required or 0, tostring(o.type or "?")), 12)
        end
    else
        text(mute, "Step complete - waiting for Polestar to advance.")
    end

    -- 4. where it is going
    if info.wrong_continent then
        text(warn, "Waypoint is on another continent - travel there yourself.")
    elseif info.waypoint then
        local wp = info.waypoint
        text(gold, string.format("Waypoint: %s   %s   map %d",
            tostring(wp.title or "-"),
            wp.dist and string.format("%.0fy", wp.dist) or "-", wp.map_id or 0))
    else
        text(mute, "No waypoint for this step.")
    end
    text(mute, "Bot: " .. tostring(info.note or ""))
    return used()
end)

-- ============================================================================
-- SPELLS TAB (2.64.0)
-- ============================================================================
-- Every spell of the character's class that it knows - DPS, healing and
-- tanking only, from data/class_spells.lua - and the race's castable
-- racials, grouped by what they do. A tick means smart.lua uses it; the
-- rotation for Rotation Only, grinding and questing is built from exactly
-- these. Groups that cannot stack (aura, seal, armor, stance, pet...) use the
-- first ticked spell and show the rest as "standby".
local SPELL_ROW = 22
local TOTEM_SLOT = { "Fire", "Earth", "Water", "Air" }     -- core.spell_book.get_totem_info slot order
local SPELL_HEAD = 24
local ORDER_BTN = 16          -- 1.9.2: the - / + order buttons (priority.lua)

menu:on_tab("class", function(win, x, y, w, h)
    local gold = C(232, 222, 196, 255)
    local mute = C(150, 142, 128, 255)
    local ok_col = C(90, 210, 110, 255)
    local warn = C(220, 176, 56, 255)
    local head = C(96, 150, 235, 255)
    local yy = y + 6

    local class_id = menu:player_class()
    if type(class_id) ~= "number" then
        win:render_text(FONT_SMALL, vec2.new(x + 10, yy), mute, "Waiting for player class...")
        return 30
    end
    if not spellbook.ready() then
        win:render_text(FONT_SMALL, vec2.new(x + 10, yy), warn,
            string.format("Scanning the spellbook... %.1fs", spellbook.wait_left()))
        win:render_text(FONT_SMALL, vec2.new(x + 10, yy + 18), mute,
            "Your castable spells appear here once the scan is done.")
        return 48
    end

    local ok_s, smart = pcall(require, "smart")
    local rows = view.spell_rows     -- 3.0.0: built on the update tick
    local idx = menu:get("mfz_class") or 7
    local name = CLASS_LABELS[idx] or "Unknown"
    if type(rows) ~= "table" or #rows == 0 then
        win:render_text(FONT_SMALL, vec2.new(x + 10, yy), warn,
            name .. ": no castable class spells known yet.")
        return 30
    end

    local ticked = 0
    for i = 1, #rows do
        if smart.row_state(rows[i]) then
            ticked = ticked + 1
        end
    end
    win:render_text(FONT_SMALL, vec2.new(x + 10, yy), ok_col,
        string.format("%s rotation - %d of %d known spells ticked", name, ticked, #rows))
    win:render_text(FONT_SMALL, vec2.new(x + 10, yy + 18), mute,
        "Click a spell to tick or untick it. Used by Rotation Only, Grinding and Questing.")
    yy = yy + 44
    -- 1.9.2: with Use My Rotation Order on, - / + beside a ticked spell set its
    -- order number 1-10 (priority.lua; 1 = tried first)
    local ok_p, prio = pcall(require, "priority")
    if not ok_p or type(prio) ~= "table" or not is_on("mfz_rotation_order") then prio = nil end
    if prio then
        win:render_text(FONT_SMALL, vec2.new(x + 10, yy - 4), mute, "Your rotation order: - / + set a ticked spell's number (1 = cast first).")
        yy = yy + 18
    end

    local ok_c, cats = pcall(require, "data/class_spells")
    local sections = (ok_c and cats and cats.sections) or {}
    for si = 1, #sections do
        local sec = sections[si]
        local count = 0
        for i = 1, #rows do
            if rows[i].section == sec.key then
                count = count + 1
            end
        end
        if count > 0 then
            win:render_text(FONT_SMALL, vec2.new(x + 10, yy + 2), head,
                string.format("%s  (%d)", sec.label, count))
            yy = yy + SPELL_HEAD
            -- 2026-12-10 (user): Defensive Spell Cast % - each spell's own Health (HP) or Mana (MP) %
            local cp = nil
            if sec.key == "defensive" then
                local okcp, m = pcall(require, "castpct")
                cp = okcp and type(m) == "table" and m or nil
                if cp then
                    win:render_text(FONT_SMALL, vec2.new(x + 16, yy - 2), mute,
                        "- / + set the Health (HP) or Mana (MP) % each spell is cast at or below.")
                    yy = yy + 18
                end
            end
            -- 1.2.24: what each element slot holds right now (slot 1 Fire .. 4 Air; read in refresh_view)
            local live = {}
            if sec.key == "totem" then
                local parts = {}
                for s = 1, 4 do
                    live[s] = view.totems and view.totems[s] or nil
                    local label = live[s] and tostring(live[s].totem_name or "?") or "none"
                    if live[s] and tonumber(live[s].remaining) then
                        label = string.format("%s %ds", label, math.floor(tonumber(live[s].remaining)))
                    end
                    parts[#parts + 1] = TOTEM_SLOT[s] .. ": " .. label
                end
                win:render_text(FONT_SMALL, vec2.new(x + 16, yy - 2), mute, table.concat(parts, "   "))
                yy = yy + 18
            end
            for i = 1, #rows do
                local row = rows[i]
                if row.section == sec.key then
                    local on, active = smart.row_state(row)
                    local bmin = vec2.new(x + 16, yy + 2)
                    local bmax = vec2.new(x + 28, yy + 14)
                    local rmin, rmax = vec2.new(x + 10, yy), vec2.new(x + w - 10, yy + SPELL_ROW - 2)
                    local hover = false
                    pcall(function() hover = menu:rect_hovered(win, rmin, rmax) == true end)
                    if hover then
                        pcall(function() win:render_rect_filled(rmin, rmax, C(52, 58, 72, 120), 3.0) end)
                    end
                    pcall(function()
                        win:render_rect_filled(bmin, bmax, on and C(90, 210, 110, 220) or C(38, 40, 48, 220), 2.0)
                    end)
                    pcall(function() win:render_rect(bmin, bmax, C(120, 130, 150, 220), 2.0, 1.0) end)
                    win:render_text(FONT_SMALL, vec2.new(x + 36, yy + 1),
                        (on and active) and gold or mute, tostring(row.name))

                    local consumed = false
                    if prio and on then
                        local n = prio.number(row, i)
                        local ox = x + w - 280
                        local minus_min, minus_max = vec2.new(ox, yy + 1), vec2.new(ox + ORDER_BTN, yy + 1 + ORDER_BTN)
                        local plus_min, plus_max = vec2.new(ox + 60, yy + 1), vec2.new(ox + 60 + ORDER_BTN, yy + 1 + ORDER_BTN)
                        for _, b in ipairs({ { minus_min, minus_max, "-" }, { plus_min, plus_max, "+" } }) do
                            pcall(function() win:render_rect_filled(b[1], b[2], C(60, 66, 82, 230), 2.0) end)
                            win:render_text(FONT_SMALL, vec2.new(b[1].x + 4, yy + 1), gold, b[3])
                        end
                        win:render_text(FONT_SMALL, vec2.new(ox + 22, yy + 1), prio.is_custom(row.name) and ok_col or mute,
                            string.format("%2d", n))
                        local hit_m, hit_p = false, false
                        pcall(function() hit_m = menu:rect_clicked(win, minus_min, minus_max) == true end)
                        pcall(function() hit_p = menu:rect_clicked(win, plus_min, plus_max) == true end)
                        if hit_m or hit_p then
                            consumed = true
                            local r, cur = row, n
                            menu:defer(function() prio.set(r.name, cur + (hit_p and 1 or -1)) end)
                        end
                    end

                    -- 2026-12-10: the spell's cast % (castpct.lua): - / + step it inside its class range
                    if cp then
                        local ox = prio and (x + w - 400) or (x + w - 280)
                        local m_min, m_max = vec2.new(ox, yy + 1), vec2.new(ox + ORDER_BTN, yy + 1 + ORDER_BTN)
                        local p_min, p_max = vec2.new(ox + 86, yy + 1), vec2.new(ox + 86 + ORDER_BTN, yy + 1 + ORDER_BTN)
                        for _, b in ipairs({ { m_min, m_max, "-" }, { p_min, p_max, "+" } }) do
                            pcall(function() win:render_rect_filled(b[1], b[2], C(60, 66, 82, 230), 2.0) end)
                            win:render_text(FONT_SMALL, vec2.new(b[1].x + 4, yy + 1), gold, b[3])
                        end
                        win:render_text(FONT_SMALL, vec2.new(ox + 22, yy + 1), cp.is_custom(row.name) and ok_col or mute,
                            cp.label(row.name))
                        local hit_m, hit_p = false, false
                        pcall(function() hit_m = menu:rect_clicked(win, m_min, m_max) == true end)
                        pcall(function() hit_p = menu:rect_clicked(win, p_min, p_max) == true end)
                        if hit_m or hit_p then
                            consumed = true
                            local nm, dir = row.name, hit_p and 1 or -1
                            menu:defer(function() cp.step(nm, dir) end)
                        end
                    end

                    local tag
                    if not on then
                        tag = "off"
                    elseif row.group and not active then
                        tag = "standby"
                    elseif row.group then
                        tag = "in use"
                    else
                        tag = "on"
                    end
                    local info_text = (row.ranks or 1) > 1 and string.format("rank %d", row.ranks) or ""
                    if row.slot and TOTEM_SLOT[row.slot] then
                        info_text = TOTEM_SLOT[row.slot] .. " - " .. tostring(row.purpose or "")
                        local cur = live[row.slot]
                        if on and cur and type(cur.totem_name) == "string" and cur.totem_name:sub(1, #row.name) == row.name then
                            tag = "out"
                        end
                    end
                    if cp then info_text = "" end      -- 2026-12-10: the cast % control uses this column
                    win:render_text(FONT_SMALL, vec2.new(x + w - 210, yy + 1), mute, info_text)
                    win:render_text(FONT_SMALL, vec2.new(x + w - 100, yy + 1),
                        (on and active) and ok_col or mute, tag)

                    if hover and row.tip then
                        pcall(function() win:render_tooltip_text_only(row.tip, gold) end)
                    end
                    local hit = false
                    if not consumed then
                        pcall(function() hit = menu:rect_clicked(win, rmin, rmax) == true end)
                    end
                    if hit then
                        local r = row
                        menu:defer(function() smart.toggle(r) end)   -- 3.0.0: update tick
                    end
                    yy = yy + SPELL_ROW
                end
            end
            yy = yy + 6
        end
    end
    return (yy - y) + 10
end)

local ok_dns, dns_gui = pcall(require, "dns")
if not ok_dns or type(dns_gui) ~= "table" then
    require("actlog").console_error("[Master Farmer] Do Not Sell list module failed: " .. tostring(dns_gui))
    dns_gui = nil
end
local dns_hooks = {
    button = function(win, bx, by, bw, bh, label) return menu:draw_launcher(win, bx, by, bw, bh, label) end,
    dropdown = function(win, id, dx, dy, dw, label, items, index) return menu:draw_dropdown(win, id, dx, dy, dw, label, items, index) end,
    defer = function(fn) menu:defer(fn) end,
    input = function() return menu:element("mfz_dns_input") end,
    protected = function() return gui.reagents_protected() end,
    player = function() return izi.me() end,
    now = function() return izi.now() end,
}
menu:on_tab("vendor", function(win, x, y, w, h)
    local line = "Idle"
    if state.vendor and state.vendor.active then
        line = "At vendor - " .. tostring(state.note or "")
    elseif state.note_head == "Vendor" then
        line = tostring(state.note or "")
    end
    win:render_text(FONT_SMALL, vec2.new(x + 10, y + 16), C(248, 226, 132, 255), line)
    win:render_text(FONT_SMALL, vec2.new(x + 10, y + 40), C(232, 222, 196, 255), "Sells and repairs at the nearest vendor, then returns to the guide.")
    -- follow-up E: the Do Not Sell list (dns.lua; clicks run on the update tick)
    local used = 0
    if dns_gui then
        local ok, h = pcall(dns_gui.draw, win, x, y + 64, w, dns_hooks)
        if ok and type(h) == "number" then used = h end
    end
    return 64 + used
end)

local destinations = require("movement/destinations")
menu:on_tab("navigation", function(win, x, y, w, h)
    local width = math.floor((w - 34) / 2)
    -- before the first update tick only the class trainer is offered
    local choices = view.destinations or { destinations.choices[1] }
    for i, choice in ipairs(choices) do
        local bx = x + 12 + ((i - 1) % 2) * (width + 10)
        local by = y + 10 + math.floor((i - 1) / 2) * 36
        if menu:draw_launcher(win, bx, by, width, 28, choice.label) then
            menu:defer(function()
                user_stop("Manual navigation")
                set_on("rotation_only", false)
                destinations.start(choice)
            end)
        end
    end
    local below = y + 12 + math.ceil(#choices / 2) * 36
    win:render_text(FONT_SMALL, vec2.new(x + 12, below), C(232, 222, 196, 255), destinations.status)
    return below - y + 24
end)

-- Polestar Party tab. party/gui_party draws only inside this window's callback.
-- Phase 3 (D7, user 2026-12-12): who leads (Role, Leader name) and the leader's command buttons. The leader name is free text,
-- so it lives in this character's settings file (party/opts), set with the button below the box.
-- 0.2.77 (user 2026-12-13): ONE checkbox (popts.LOGIC_ID) replaces the twelve party-logic boxes and the Party mode button; it
-- mirrors this character's settings.party_mode (gui.sync_party_logic, update tick). Commands and status go by whisper to the
-- party members read from the party (party/pchat).
do
    local okO, popts = pcall(require, "party/opts")
    if okO and type(popts) == "table" then
        menu:checkbox(popts.LOGIC_ID, false, { label = popts.LOGIC_LABEL, tab = "party", tooltip = popts.LOGIC_TIP })
        menu:combobox(popts.ROLE_ID, 1, popts.ROLES, {
            label = "Role",
            tab = "party",
            tooltip = "Auto: the game group's leader leads (a 2-person party: the other member; a leader's whispered status "
                .. "names it; else the Leader name below). Leader / Follower force this client's role.",
        })
        menu:text_input(popts.LEADER_INPUT_ID, false, {
            label = "Leader name",
            tab = "party",
            tooltip = "Only needed when the leader cannot be read from the party (a Follower in a group of three or more whose "
                .. "leader runs neither this product nor MFParty). Type it, then click Set Leader Name.",
        })
        menu:button("mfpp_party_leader_set", {
            label = "Set Leader Name",
            tab = "party",
            tooltip = "Save the name typed above for this character (empty clears it).",
            on_click = function()
                local box = menu:element(popts.LEADER_INPUT_ID)
                local text = ""
                if box ~= nil then
                    local okt, t = pcall(box.get_text, box)
                    if okt and type(t) == "string" then text = t end
                end
                local ok, why = popts.set_leader_name(text)
                require("actlog").console(ok and ("[Master Farmer - Polestar Party] Leader name: " .. (popts.leader_name() ~= "" and popts.leader_name() or "(none)"))
                    or ("[Master Farmer - Polestar Party] Leader name not set: " .. tostring(why)))
            end,
        })
        local layout = { "#Party Logic", popts.LOGIC_ID, "#Role", popts.ROLE_ID, popts.LEADER_INPUT_ID, "mfpp_party_leader_set" }
        layout[#layout + 1] = "#Leader Commands (whisper)"
        for _, c in ipairs({ { "come", "Come", "Every follower walks to the leader now." },
            { "wait", "Wait", "Every follower stops and defends where it stands (2 minutes, or until Go)." },
            { "go", "Go", "Ends a Wait or Stop." }, { "rest", "Rest", "Every follower eats and drinks to full." },
            { "sync", "Sync", "Every client posts its full status and quest log again." },
            { "stop", "Stop", "Every follower holds where it stands until Go." } }) do
            local id = "mfpp_party_cmd_" .. c[1]
            menu:button(id, {
                label = c[2],
                tab = "party",
                tooltip = c[3] .. " Whispered to every party member; only a follower whose leader is this client acts on it.",
                on_click = function()
                    local okc, pc = pcall(require, "party/pchat")
                    if okc and type(pc) == "table" then pc.command(c[1]) end
                end,
            })
            layout[#layout + 1] = id
        end
        menu:set_layout("party", layout)
    else
        require("actlog").console_error("[Master Farmer - Polestar Party] Party tab options failed: " .. tostring(popts))
    end
end

-- 0.2.77: the Enable Party Logic box <-> settings.party_mode (per character). A new settings load (a character's file read)
-- copies the saved mode into the box; a mode changed elsewhere is copied too; otherwise a change of the box is saved as the mode.
-- Runs in the update tick (gui.process_keybinds), never in a draw callback.
local party_logic = { load = nil, mode = nil }
function gui.sync_party_logic()
    local okO, popts = pcall(require, "party/opts")
    local s = package.loaded["settings"]
    if not okO or type(popts) ~= "table" or type(s) ~= "table" or type(s.is_loaded) ~= "function" or s.is_loaded() ~= true then
        return
    end
    local mode_on = s.party_mode() == 1
    local lid = type(s.load_id) == "function" and s.load_id() or nil
    local box = menu:get(popts.LOGIC_ID)
    if lid ~= party_logic.load or mode_on ~= party_logic.mode then
        party_logic.load, party_logic.mode = lid, mode_on
        if box ~= mode_on then menu:set(popts.LOGIC_ID, mode_on) end
        return
    end
    if type(box) == "boolean" and box ~= mode_on then
        if s.set_party_mode(box and 1 or 0) then party_logic.mode = box end
    end
end

local party_hooks = {
    button = function(win, bx, by, bw, bh, label) return menu:draw_launcher(win, bx, by, bw, bh, label) end,
    defer = function(fn) menu:defer(fn) end,
}
local ok_party_gui, party_gui = pcall(require, "party/gui_party")
if not ok_party_gui then
    require("actlog").console_error("[Master Farmer - Polestar Party] Party tab module failed: " .. tostring(party_gui))
    party_gui = nil
end
menu:on_tab_head("party", function(win, x, y, w, h)
    if not party_gui then return 0 end
    return party_gui.draw_head(win, x, y, w, party_hooks)
end)
menu:on_tab("party", function(win, x, y, w, h)
    if not party_gui then return 0 end
    return party_gui.draw(win, x, y, w, party_hooks)
end)

local draw_probe = nil
local function dprobe(tag)
    if draw_probe == nil then
        local ok, mod = pcall(require, "errorlog")
        draw_probe = (ok and type(mod) == "table" and type(mod.probe) == "function") and mod.probe or false
    end
    if draw_probe then
        draw_probe(tag)
    end
end

local function draw_menu()
    menu:draw()
end

-- ============================================================================
-- MINI STATUS WINDOW
-- Stop and Close return to the main GUI. Runs stopped elsewhere retain their summary.
-- Stats are collected on update and game events, then read here for drawing.
local MINI_W, MINI_H = 218, 124

local function fmt_elapsed(sec)
    sec = math.max(0, math.floor(sec))
    return string.format("%02d:%02d:%02d", math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60)
end

local function restore_main()
    mini.on, mini.hid_main, mini.show_main = false, false, false
    if menu.minimized == true then menu:set_minimized(false) end
    set_on("show_gui", true)
    menu:set_visible(true)
    if mini.win and mini.shown then
        pcall(function() mini.win:set_visibility(false) end)
        mini.shown = false
    end
end

local function mini_stop()
    user_stop()
    set_on("rotation_only", false)
    restore_main()
end

--- 1.2.191 the pop-up's GUI button: the main window beside the pop-up, or away again.
--- Nothing is stopped or paused; settings are read live by the running bot.
local function toggle_main()
    if menu.minimized == true then
        menu:set_minimized(false)
        mini.show_main = true
    else
        mini.show_main = not mini.show_main
    end
    mini.hid_main = false
    if mini.show_main then set_on("show_gui", true) end
end

local function draw_mini()
    local WE = enums.window_enums
    if not mini.win then
        mini.win = core.menu.window("mfz_mini_status_v2")
        pcall(function() mini.win:set_initial_size(vec2.new(MINI_W, MINI_H)) end)
        pcall(function() mini.win:set_initial_position(vec2.new(80, 40)) end)    -- clear of the main window
    end
    local win = mini.win
    if not mini.shown then
        pcall(function() win:set_visibility(true) end)
        mini.shown = true
    end
    pcall(function() win:force_window_size(vec2.new(MINI_W, MINI_H)) end)
    pcall(function() win:set_next_window_padding(vec2.new(0, 0)) end)

    local stats = require("run_stats")
    local elapsed = fmt_elapsed(stats.elapsed)
    -- 3.0.0: level and target line from the render cache (refresh_view)
    local level = view.level and tostring(view.level) or "?"
    local mode = menu:get("mfz_rotation_only") == true and "Rotation Only" or "Questing"

    local gold = C(232, 222, 196, 255)
    local mute = C(180, 170, 150, 255)
    local ok_col = C(90, 210, 110, 255)
    local restore, stop, open_gui, drawn = false, false, false, false
    win:begin(WE.window_resizing_flags.NO_RESIZE, false,
            C(22, 24, 30, 240), C(96, 150, 235, 200), WE.window_cross_visuals.NO_CROSS,
            function()
                local left = MINI_W - 53
                local close_min, close_max = vec2.new(left, 7), vec2.new(MINI_W - 8, 31)
                local close_hover = win:is_mouse_hovering_rect(close_min, close_max)
                win:render_rect_filled(close_min, close_max,
                    close_hover and C(37, 98, 127, 255) or C(19, 53, 70, 255), 3.0)
                win:render_rect(close_min, close_max, C(96, 150, 235, 200), 3.0, 1.0)
                win:render_text(FONT_SMALL, vec2.new(left + 18, 12), gold, "X")
                restore = win:is_rect_clicked(close_min, close_max) == true
                win:render_text(FONT_SMALL, vec2.new(10, 5), mute, mode)
                win:render_text(FONT_SMALL, vec2.new(102, 5), stats.running and ok_col or C(230, 120, 120, 255),
                    stats.running and "Running" or "Stopped")
                win:render_text(FONT_SMALL, vec2.new(10, 24), gold, "Time " .. elapsed .. "    Lv " .. level)
                win:render_text(FONT_SMALL, vec2.new(10, 43), mute, "Looted")
                local copper = math.floor(stats.copper)
                local x = 57
                local amounts = {
                    { math.floor(copper / 10000) .. "g", C(255, 207, 79, 255) },
                    { math.floor(copper / 100) % 100 .. "s", C(205, 211, 224, 255) },
                    { copper % 100 .. "c", C(221, 146, 95, 255) },
                }
                for i, amount in ipairs(amounts) do
                    win:render_text(FONT_SMALL, vec2.new(x, 43), amount[2], amount[1])
                    if i < #amounts then
                        local ok, size = pcall(win.get_text_size, win, amount[1])
                        x = x + (ok and size and size.x or #amount[1] * 7) + 4
                    end
                end
                win:render_text(FONT_SMALL, vec2.new(10, 62), gold,
                    string.format("Kills %d    Quests %d    Deaths %d", stats.kills, stats.quests, stats.deaths))

                local bmin, bmax = vec2.new(10, 83), vec2.new(MINI_W / 2 - 4, MINI_H - 10)
                local hover = false
                pcall(function() hover = win:is_mouse_hovering_rect(bmin, bmax) == true end)
                pcall(function()
                    win:render_rect_filled(bmin, bmax, hover and C(200, 70, 70, 240) or C(160, 50, 50, 230), 4.0)
                    win:render_rect(bmin, bmax, C(230, 120, 120, 255), 4.0, 1.0)
                end)
                win:render_text(FONT_SMALL, vec2.new(MINI_W / 4 - 11, 93), gold, "Stop")
                pcall(function()
                    if win:is_rect_clicked(bmin, bmax) then
                        stop = true
                    end
                end)
                local gmin, gmax = vec2.new(MINI_W / 2 + 4, 83), vec2.new(MINI_W - 10, MINI_H - 10)
                local ghover = false
                pcall(function() ghover = win:is_mouse_hovering_rect(gmin, gmax) == true end)
                pcall(function()
                    win:render_rect_filled(gmin, gmax, ghover and C(37, 98, 127, 255) or C(19, 53, 70, 255), 4.0)
                    win:render_rect(gmin, gmax, C(96, 150, 235, 200), 4.0, 1.0)
                end)
                win:render_text(FONT_SMALL, vec2.new(MINI_W * 3 / 4 - 10, 93), gold, "GUI")
                pcall(function()
                    if win:is_rect_clicked(gmin, gmax) then open_gui = true end
                end)
                drawn = true
            end)
    if stop then
        menu:defer(mini_stop)
    elseif restore then
        menu:defer(restore_main)
    elseif open_gui then
        menu:defer(toggle_main)
    end
    return drawn
end

--- Run the mini window; true when it has the screen (main window hidden).
--- False with the pop-up still drawn when its GUI button opened the main window.
local function mini_tick()
    local running = require("run_stats").running
    if running and not mini.was_running then mini.on = true end
    if mini.on and menu.minimized == true then mini.show_main = true end
    mini.was_running = running
    if not mini.on then
        if mini.win and mini.shown then
            pcall(function() mini.win:set_visibility(false) end)
            mini.shown = false
        end
        return false
    end
    local ok, drawn = pcall(draw_mini)
    if ok and drawn then
        mini.error = nil
        if mini.show_main then
            if is_on("show_gui") then return false end   -- gui.draw goes on to the main window
            mini.show_main, mini.hid_main = false, false -- hidden with the show / hide key
        end
        if not mini.hid_main then
            menu:set_visible(false)
            mini.hid_main = true
        end
        return true
    end
    if mini.win then pcall(mini.win.set_visibility, mini.win, false) end
    mini.shown, mini.hid_main = false, false
    if not is_on("show_gui") then menu:defer(function() set_on("show_gui", true) end) end
    if not ok and mini.error ~= drawn then
        mini.error = drawn
        require("actlog").console_error("[Master Farmer - Polestar Questing] Stats popup: " .. tostring(drawn))
    end
    return false
end

local travel_window
local function draw_travel_popup()
    local popup = destinations.popup
    if not popup.visible then
        if travel_window then travel_window:set_visibility(false) end
        return
    end
    local we = enums.window_enums
    if not travel_window then
        travel_window = core.menu.window("mfz_navigation_progress")
        travel_window:set_initial_size(vec2.new(294, 130))
        travel_window:set_initial_position(vec2.new(320, 40))
    end
    local win = travel_window
    win:set_visibility(true)
    win:begin(we.window_resizing_flags.NO_RESIZE, false, C(12,11,19,242), C(187,158,246,220),
        we.window_cross_visuals.NO_CROSS, function()
            win:render_text(FONT_SMALL, vec2.new(12, 9), C(221,202,255,255), popup.title)
            local remaining = popup.distance and string.format("%.0f yd", popup.distance) or "--"
            win:render_text(FONT_SMALL, vec2.new(12, 33), C(250,248,255,255),
                (popup.distance_label or "Distance left") .. ": " .. remaining)
            local eta = popup.eta and fmt_elapsed(math.ceil(popup.eta)) or "--"
            win:render_text(FONT_SMALL, vec2.new(12, 54), C(250,248,255,255), "Est. arrival: " .. eta)
            win:render_text(FONT_SMALL, vec2.new(12, 75), C(199,194,213,255), destinations.status)
            if menu:draw_launcher(win, 12, 96, 270, 25, popup.active and "Stop travel" or "Close") then
                menu:defer(function()
                    if popup.active then destinations.cancel() end
                    popup.visible = false
                end)
            end
        end)
end

function gui.draw()
    draw_travel_popup()
    -- gui.sync_player runs from on_update (main.lua) - not again here (2.193.0).
    if mini_tick() then
        return
    end
    if not is_on("show_gui") then
        menu:set_visible(false)
        return
    end
    menu:set_visible(true)
    menu.width = 960
    menu.height = 695
    -- Once per frame, not three times: is_started walks the quest guide, the
    -- rotation registry and the player object.
    local started = gui.is_started()
    local start_btn = menu.actions[1]
    local pause_btn = menu.actions[2]
    if start_btn then
        start_btn.label = started and "Running" or "Start"
        start_btn.style = started and "neutral" or "start"
    end
    if pause_btn then
        pause_btn.label = "Pause"
    end
    dprobe("gui:menu.draw")
    local ok, err = pcall(draw_menu)
    dprobe("gui:done")
    if not ok then
        if menu.minimized == true then menu:set_minimized(false) end
        require("actlog").console_error("[Master Farmer - Polestar Party] GUI draw failed: " .. tostring(err))
    end
end

set_on("show_gui", true)

return gui
