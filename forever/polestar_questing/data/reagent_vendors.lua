-- ============================================================================
-- Master Farmer - Polestar
-- data/reagent_vendors.lua - reagent vendors (Rune of Teleportation) the generated NPC data misses or may lose
-- ============================================================================
-- 0.1.75 / Party 0.2.54 (user 2026-12-11, "Add these Mage reagent vendors and locations into the data logic").
-- Row format: <npc> <A|H|B> <ui_map> <x 0-1> <y 0-1> <cat,cat> <Name_With_Underscores>.
-- npcdb.lua merges each row: an NPC already in the Polestar Codex rows on that map gets the categories it lacks (its own
-- position is kept); an NPC not there is added. Hand-kept (0.1.79: the Codex replaced the generated data/zygor_npcs).
--
-- EVIDENCE (no id, map or position typed from memory)
--   ids, maps, positions: data/zygor_npcs.lua's own rows (Zygor Guides Forever / QuestieDB) - the user's list matched
--   each within 0.4 map %; "Reagent Vendor": LibForeverData 2026.11.2 Data/Npcs.lua (272437 "Marla Bell;Reagent Vendor").
--   Marla Bell is in data/zygor_npcs as "vendor" only - the one row this file changes; the others pin what is there.
-- ============================================================================
return [[
272437 A 2548 0.6220 0.8580 vendor,reagent Marla_Bell
1275 A 1453 0.6310 0.7493 vendor,reagent Kyra_Boucher
1257 A 1453 0.6279 0.7503 vendor,reagent Keldric_Boucher
1308 A 1453 0.4742 0.8245 vendor,reagent Owen_Vaughn
15175 B 1451 0.4866 0.3700 vendor,reagent,poison Khur_Hornstriker
5139 A 1459 0.4279 0.1655 vendor,reagent,poison Kurdrum_Barleybeard
12096 A 1459 0.4312 0.1762 vendor,food,reagent,poison Stormpike_Quartermaster
]]
