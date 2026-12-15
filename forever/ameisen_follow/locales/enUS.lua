-- ============================================================================
-- Auto BG - English catalog (locale.lua). Every key here must exist in koKR.lua
-- (tests/test_auto_bg_locale.lua). %s / %d arguments are listed beside a key.
-- ============================================================================
return {
    -- tabs (window.lua TABS, in order)
    ["tab.general"] = "General", ["tab.bg"] = "Battleground", ["tab.spells"] = "Spells",
    ["tab.combat"] = "Combat", ["tab.settings"] = "Settings", ["tab.nav"] = "Navigation",

    -- window frame (ui.lua config)
    ["win.header"] = "Auto BG - WoW Forever battlegrounds",
    ["win.hint_mmb"] = "Middle mouse", ["win.hint_stop"] = "Stop",
    ["win.hint_bm"] = "Battlemaster", ["win.hint_bg_tab"] = "Battleground tab",
    ["win.close_tip"] = "Stops Auto BG and closes the product.",
    ["win.minimize"] = "Minimize ",
    ["win.status"] = "Status",

    -- adopted widgets: label / tooltip
    ["w.auto_start"] = "Auto Load / Auto Start",
    ["w.auto_start_tip"] = "After Master Farmer loads Auto BG: wait at least 30 seconds and 10 seconds of stable player, spellbook and AXIOM readiness. Stop cancels this load. Enable the product card Auto Load in Master Farmer as well.",
    ["w.battleground"] = "Battleground",
    ["w.battleground_tip"] = "The battleground Join Battle queues for",
    ["w.accept"] = "Accept Delay (s)",
    ["w.accept_tip"] = "Seconds the Enter Battle pop-up waits before it is accepted. 0 = at once",
    ["w.anti_afk"] = "Anti-AFK",
    ["w.anti_afk_tip"] = "Clears the AFK status every 30 s (core.input.clear_afk) while Auto BG runs. No key is pressed",
    ["w.trinkets"] = "Use Trinkets",
    ["w.trinkets_tip"] = "On-use trinkets in combat; the PvP trinket breaks crowd control",
    ["w.astar"] = "Approach A* (Off-Mesh Enemies)",
    ["w.astar_tip"] = "When AXIOM cannot reach an enemy player within 15 yards (off its navmesh), search a short local path with game raycasts and close in through AXIOM",
    ["w.mount_over"] = "Mount Over (yd)",
    ["w.mount_over_tip"] = "Mount before walking farther than this",
    ["w.nav_bg"] = "Battleground",
    ["w.nav_bg_tip"] = "Whose battlemaster to travel to. Same as queue: the Battleground tab's choice",
    ["w.nav_faction"] = "Faction",
    ["w.nav_faction_tip"] = "Alliance: Stormwind, Ironforge, Darnassus. Horde: Orgrimmar, Undercity, Thunder Bluff. Auto reads the character's race",
    ["w.nav_set_bm"] = "Set as Battlemaster on arrival",
    ["w.nav_set_bm_tip"] = "On arrival the battlemaster becomes Auto BG's, so Start queues there without targeting it",
    ["w.show_window"] = "Show Window",
    ["w.show_window_tip"] = "The Auto BG window. Hidden, it comes back from the Core menu entry Auto BG (WoW Forever)",
    ["w.language"] = "Language",
    ["w.language_tip"] = "Language of the Auto BG window, pop-ups and raid message. Settings, spells and battlemasters are kept",

    -- battleground names (queue / navigation boxes, info table)
    ["bg.wsg"] = "Warsong Gulch", ["bg.ab"] = "Arathi Basin", ["bg.av"] = "Alterac Valley",
    ["bg.eots"] = "Eye of the Storm", ["bg.di"] = "Darkspear Islands", ["bg.same"] = "Same as queue",
    ["bg.short.wsg"] = "WSG", ["bg.short.ab"] = "AB", ["bg.short.av"] = "AV", ["bg.short.di"] = "DI",
    ["faction.auto"] = "Auto (from race)", ["faction.alliance"] = "Alliance", ["faction.horde"] = "Horde",

    -- battleground info table (data/bg_info.lua)
    ["info.title"] = "Battlegrounds",
    ["info.col_bg"] = "Battleground", ["info.col_level"] = "Level", ["info.col_format"] = "Format",
    ["info.col_win"] = "Win Condition", ["info.col_marks"] = "Marks W / L", ["info.col_rank"] = "Rank W / L",
    ["info.yes"] = "Yes (%d / %d)",                       -- rank points on a win, on a loss
    ["info.no"] = "No",
    ["info.grey"] = "Grey: above your level (%d).",       -- the character's level
    ["info.win.wsg"] = "Capture 3 enemy flags",
    ["info.win.ab"] = "Reach 2,000 resources",
    ["info.win.di"] = "Reach resource target (reported 1,500-2,000)",
    ["info.win.av"] = "Defeat enemy commander / push objectives",

    -- Battleground tab
    ["bgtab.set_bm"] = "Set Battlemaster from Target",
    ["bgtab.help1"] = "Target the battlemaster NPC and press the button, or travel to one from the Navigation tab.",
    ["bgtab.help2"] = "Start: walk to it, queue, accept, fight, leave when the match ends, then queue again.",
    ["bgtab.team_none"] = "Team: -",
    ["bgtab.clock"] = "Match time: %s",                   -- the match clock
    ["bgtab.clock_none"] = "Match time: -",
    ["bgtab.last"] = "Last: %s",                          -- the last match's outcome
    ["bgtab.prev"] = "Previous Battlemasters",
    ["bgtab.prev_none"] = "None yet - every battlemaster you set is listed here.",
    ["bgtab.current"] = "  (current)",
    ["bgtab.use"] = "Use", ["bgtab.forget"] = "Forget",
    ["bgtab.cities"] = "City Battlemasters",
    ["bgtab.side_unknown"] = "side unknown - choose the Faction on the Navigation tab",
    ["bgtab.city_hint"] = "Click a battlemaster to travel there; it becomes Auto BG's battlemaster on arrival (Auto BG stopped).",
    ["city.Stormwind"] = "Stormwind", ["city.Ironforge"] = "Ironforge", ["city.Darnassus"] = "Darnassus",
    ["city.Orgrimmar"] = "Orgrimmar", ["city.Undercity"] = "Undercity", ["city.Thunder Bluff"] = "Thunder Bluff",

    -- Spells tab
    ["spells.count"] = " - %d of %d spells ticked",       -- ticked, listed
    ["spells.rescan"] = "Rescan Spellbook",
    ["spells.help"] = "Click a spell to tick or untick it. The rotation still picks timing, range and targets.",
    ["spells.none"] = "No rotation spells yet - waiting for the player and spellbook.",
    ["spells.on"] = "on", ["spells.off"] = "off",
    ["group.Totems"] = "Totems", ["group.DPS Spells"] = "DPS Spells", ["group.Healing Spells"] = "Healing Spells",
    ["group.Interrupt Spells"] = "Interrupt Spells", ["group.Utility Spells"] = "Utility Spells",
    ["group.Racials"] = "Racials",

    -- Navigation tab
    ["nav.travel"] = "Travel to Battlemaster", ["nav.stop"] = "Stop Travel",
    ["nav.dest"] = "Destination: %s",                     -- battlemaster and city
    ["nav.help1"] = "AXIOM measures the walk to each battlemaster on this continent and takes the",
    ["nav.help2"] = "shortest; ships, zeppelins, the tram and lifts are used where quicker (travel_to).",
    ["nav.help3"] = "Only while Auto BG is stopped. Start or Stop ends the trip.",
    ["nav.mounts"] = "Mounts  (%d)",                      -- mounts listed
    ["nav.rescan_mounts"] = "Rescan Mounts",
    ["nav.mount_help"] = "Tick one mount: every class rides it, Shaman and Druid included. None ticked = the usual mount.",
    ["nav.no_mount"] = "No usable mount found in the game's mount list.",
    ["nav.in_use"] = "in use", ["nav.not_usable"] = "not usable now",

    -- General tab
    ["gen.autostart_off"] = "Auto Start disabled",
    ["gen.state"] = "State", ["gen.bm"] = "Battlemaster", ["gen.bg"] = "Battleground",
    ["gen.rotation"] = "Rotation", ["gen.nav"] = "Navigation", ["gen.battles"] = "Battles",
    ["gen.help1"] = "Start queues at the battlemaster, fights, follows the objectives and the raid,",
    ["gen.help2"] = "leaves when the match ends and queues again. Middle mouse stops.",

    -- Combat / Settings tabs
    ["combat.help1"] = "Combat range is automatic: melee reach or the current spell's range.",
    ["combat.help2"] = "Casters approach 5 yd inside spell range. Raid spacing is automatic.",
    ["settings.help1"] = "Auto BG walks with AXIOM Navigation (WoW Forever). Spell permissions are on the Spells tab.",
    ["settings.help2"] = "Settings are saved by the game client under their own ids.",

    -- Status panel and actions
    ["act.start"] = "Start", ["act.pause"] = "Pause", ["act.stop"] = "Stop",
    ["act.running"] = "Running", ["act.resume"] = "Resume",

    -- stats pop-up
    ["pop.run_time"] = "Run Time", ["pop.player"] = "Player", ["pop.won_lost"] = "Won/Lost",
    ["pop.stop"] = "Stop", ["pop.gui"] = "GUI", ["pop.hide_gui"] = "Hide GUI",

    -- native menu (menu.lua)
    ["menu.title"] = "Auto BG (WoW Forever)",
    ["menu.show"] = "Show window", ["menu.show_tip"] = "The Auto BG control window",
    ["menu.reopen_tip"] = "Bring the Auto BG control window back",
    ["menu.bg_tree"] = "Battleground",
    ["menu.auto_start_tip"] = "Start automatically after the product has safely initialized",
    ["menu.accept"] = "Accept delay (s)", ["menu.trinkets"] = "Use trinkets",
    ["menu.astar"] = "Approach A* (off-mesh enemies)",
    ["menu.astar_tip"] = "When AXIOM cannot reach an enemy player within 15 yards (off its navmesh), search a short local path with game raycasts and close in through AXIOM. On by default.",
    ["menu.anti_afk_tip"] = "Clears the AFK status every 30 s (core.input.clear_afk) while Auto BG runs",
    ["menu.mount_over"] = "Mount over (yd)",
    ["menu.spell_tree"] = "Spells (rotation permissions)",
    ["menu.spell_tip"] = "Allow the rotation to use this spell when its conditions are met; enabling does not force a cast",

    -- raid announcement (chat.lua): rogues seen, enemy players seen
    ["chat.rogues"] = "Enemy rogues seen so far: %d (of %d enemy players seen). Watch for stealth.",

    -- talent pop-up (talent_popup.lua)
    ["talent.ele"] = "Recommended Elemental Shaman Talents",
    ["talent.enh"] = "Recommended Enhancement Shaman Talents",
    ["talent.failed"] = "Talent image failed to load.",
    ["talent.loading"] = "Loading talent build...",

    -- client words matched in game text (never displayed; matched in every language)
    WORDS = {
        err_mount = { "can't mount", "cannot mount", "mount here", "outdoors", "outside", "indoors", "while swimming" },
        err_item = { "can't use that here", "cannot use that here" },
        err_moving = { "while moving" },
        err_los = { "line of sight" },
        gossip = { "battle", "join" },
        pvp_trinket_item = { "insignia of the", "medallion of the" },
    },
}
