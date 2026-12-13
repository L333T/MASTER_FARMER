local mf = MASTER_FARMER
local forever = type(mf) == "table" and mf.version_id == "forever"
local available, izi = pcall(require, "common/izi_sdk")
return {
    name = "Auto Dungeon",
    version = "0.43.0",
    init_priority = 3,
    author = "BLIZZ",
    load = forever and available and type(izi) == "table" and type(izi.spell) == "function"
        and type(izi.party) == "function",
}
