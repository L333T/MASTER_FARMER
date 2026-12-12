-- wow_chat_data.lua
-- Offline/manual reply suggestion data for World of Warcraft chat.
-- This module classifies incoming text and suggests informal replies.
-- It intentionally does not send messages to the game client.

return {
    categories = {
        greeting = {
            keywords = {"hi","hello","hey","yo","sup","hiya","heya","morning","evening","good morning","whats up","what's up"},
            questions = {"hey","hi there","howdy","yo whats up","hey u"},
            replies = {"yo! sup","hey hey","hiya","yo, hows it goin","heya 👋"},
            followups = {"all good here, u?","just chillin, wbu","what u up to"}
        },
        party = {
            keywords = {"party","invite","inv","group","join","lfg","lfm","need dps","need healer","need tank","come with","can i join","got room"},
            questions = {"can i join","inv me","got room in group","need one more","wanna group","party up","can u invite me","are u lfg","you looking for group","can i get an invite"},
            replies = {"Auto Reply can't coordinate that","please check the game's social tools","Auto Reply doesn't coordinate in-game activities","check the game's current listings","Auto Reply can't coordinate activities"},
            followups = {"which zone is this about","check the game's social tools for listings","use the map to locate the entrance","Auto Reply can't coordinate activities"}
        },
        quest = {
            keywords = {"quest","questing","objective","turn in","turn-in","pickup","accept quest","complete quest","quest chain","quest item","kill quest","escort"},
            questions = {"what quest u doing","need help with quest","where do i get this quest","quest done yet","can u help me quest","where's the quest npc","wheres the quest giver"},
            replies = {"which quest name or id","check the objective in your quest log","the quest marker is on the map","check the quest log for the next objective","the quest log should show the next step"},
            followups = {"what zone is it in","what's the quest name","how many mobs are left","does your quest log show the objective"}
        },
        dungeon = {
            keywords = {"dungeon","instance","heroic","raid","boss","run","tank","healer","dps","wipe","lockout","summon"},
            questions = {"need a dungeon group","anyone running dungeon","can i get a summon","what boss next","need tank or healer","ready for boss"},
            replies = {"Auto Reply can't coordinate dungeon runs","check the game's social tools for current listings","the dungeon entrance is marked on the map","please check the dungeon guide for details","Auto Reply can't coordinate dungeon runs"},
            followups = {"which dungeon are you asking about","check the guide for role details","the entrance is marked on the map","Auto Reply can't coordinate activities"}
        },
        trade = {
            keywords = {"trade","sell","buy","wts","wtb","wtt","auction","ah","gold","price","stack","craft","profession"},
            questions = {"how much for that","you selling this","got any spare","can u craft this","whats the price","where's the ah"},
            replies = {"what price u thinking","yeah, how many u need","lemme check bags","can craft it if mats are covered","try the ah, prices vary"},
            followups = {"how many stacks","do you have the materials","which item are you asking about"}
        },
        gameplay = {
            keywords = {"talent","spec","build","rotation","gear","bis","stat","hit cap","haste","crit","enchants","gem","glyph","totem","pet","mount","pvp","arena","bg","battleground"},
            questions = {"what spec are u","whats your build","is this gear good","what's bis","how do i do this boss","what rotation u use","which talent should i take"},
            replies = {"depends on your spec and gear tbh","what level and expansion is this about","lemme check, dont wanna guess","for that fight, mechanics first","depends if ur doin pve or pvp"},
            followups = {"what level are u","which expansion / patch","link the item or talent","what content are u doing"}
        },
        help = {
            keywords = {"help","stuck","lost","where","coords","coordinate","map","route","direction","how do i","cant find","can't find"},
            questions = {"where do i go","can u help me find this","im lost","how do i get there","what are the coords","where is this npc"},
            replies = {"what zone are u in rn","open map and check the quest marker","send the npc or quest name","i can try to point u in the right direction"},
            followups = {"what map are u on","whats the quest name","are u at the flight path"}
        },
        botting_cheating = {
            keywords = {"bot","botting","cheat","cheating","hack","hacking","exploit","exploiting","script","scripting","automation","automated","farm bot","fly hack","speed hack","teleport hack","wallhack","packet edit","memory edit","injector","injection","ban evasion","banwave","anti cheat","anticheat","warden","pixel bot","rotation bot","afk farm","unattended"},
            questions = {"are u botting","is this a bot","do u use hacks","is botting bannable","can u hack wow","are scripts allowed","u using a rotation bot","how do i report a bot","is this cheating"},
            replies = {"nah, keep it legit","not gettin into cheats or exploits","if u suspect a bot, report it in-game","best keep gameplay within the game rules","cant help with hacks, but can help with legit setup"},
            followups = {"what did u see happen","which player / area are u reporting","use the in-game report option"}
        },
        compliment = {
            keywords = {"nice","good job","gj","wp","well played","gg","thanks","ty","thx","grats","congrats","gz"},
            questions = {"nice run","good job guys","ty for help","how'd u do that"},
            replies = {"ty!","gg all","np","cheers, nice run","ty, u too"},
            followups = {"anything else you need clarified","need anything else","good luck out there"}
        },
        goodbye = {
            keywords = {"bye","goodbye","cya","see ya","later","gtg","gotta go","logging off","brb"},
            questions = {"u leaving","are u logging","see u later"},
            replies = {"cya later","aight, take care","later!","gg, catch ya next time"},
            followups = {"see ya around","good luck with the quests"}
        },
        ambiguous = {
            keywords = {"??","what","huh","wut","idk","dunno","maybe","sure","ok","okay","k","lol","lmao","rofl"},
            questions = {"what do u mean","huh","wut","why tho"},
            replies = {"lol what part","hmm, say more","yeah maybe","gotcha","lol"},
            followups = {"what were u asking about","can u clarify"}
        }
    },

    -- Exact normalized phrases. Map phrase -> category.
    exact = {
        ["hey"] = "greeting", ["hi"] = "greeting", ["hello"] = "greeting",
        ["inv me"] = "party", ["can i join"] = "party", ["got room"] = "party",
        ["need help with quest"] = "quest", ["quest done"] = "quest",
        ["are u botting"] = "botting_cheating", ["do u use hacks"] = "botting_cheating",
        ["gg"] = "compliment", ["ty"] = "compliment", ["cya"] = "goodbye"
    },

    -- Pattern rules use Lua patterns against normalized input.
    patterns = {
        {pattern = "^wts%s+", category = "trade"},
        {pattern = "^wtb%s+", category = "trade"},
        {pattern = "^wtt%s+", category = "trade"},
        {pattern = "^lf[gm]%s+", category = "party"},
        {pattern = "need%s+.*%s+for%s+.*", category = "party"},
        {pattern = "where%s+.*%s+quest", category = "quest"},
        {pattern = "are%s+you%s+.*bot", category = "botting_cheating"},
        {pattern = "using%s+.*hack", category = "botting_cheating"},
        {pattern = "report%s+.*bot", category = "botting_cheating"},
        {pattern = "help%s+with%s+.*", category = "help"},
        {pattern = "invite%s+.*", category = "party"},
        {pattern = "looking%s+for%s+.*group", category = "party"}
    },

    -- Additional phrase dictionary. Keep all keys lowercase.
    phrase_keywords = {
        ["need group"] = "party", ["looking for group"] = "party",
        ["looking for more"] = "party", ["lf healer"] = "party",
        ["lf tank"] = "party", ["lf dps"] = "party",
        ["quest share"] = "quest", ["share quest"] = "quest",
        ["need quest credit"] = "quest", ["elite quest"] = "quest",
        ["rare spawn"] = "gameplay", ["world boss"] = "dungeon",
        ["guild invite"] = "party", ["join guild"] = "party",
        ["guild recruitment"] = "party", ["need guild"] = "party",
        ["farm spot"] = "gameplay", ["grind spot"] = "gameplay",
        ["leveling"] = "gameplay", ["power leveling"] = "gameplay",
        ["dungeon finder"] = "dungeon", ["raid finder"] = "dungeon",
        ["loot rules"] = "dungeon", ["need roll"] = "dungeon",
        ["greed roll"] = "dungeon", ["master loot"] = "dungeon",
        ["disconnect"] = "help", ["lagging"] = "help", ["server lag"] = "help",
        ["stuck on loading"] = "help", ["crash"] = "help",
        ["account hacked"] = "botting_cheating", ["gold seller"] = "botting_cheating",
        ["spam bot"] = "botting_cheating", ["selling gold"] = "botting_cheating",
        ["third party"] = "botting_cheating", ["unfair advantage"] = "botting_cheating",
        ["ban appeal"] = "botting_cheating", ["got banned"] = "botting_cheating"
    },

    -- Extended phrase coverage: semicolon-separated normalized chat variants.
    extended_phrases = {
        greeting = {
            "sup bro", "hey dude", "yo dude", "hiya mate", "anyone here", "hello there", "whats good", "how u doing", "how are ya", "u good", "good evening", "good afternoon", "hey all", "yo all", "sup everyone"
        },
        party = {
            "inv pls", "invite please", "send invite", "send an invite", "party invite", "group invite", "need invite", "invite me pls", "can u inv", "can you invite", "need group for quest", "need group questing", "lf party", "lf group", "lf1m", "lf2m", "lf3m", "lf tank", "lf healer", "lf dps", "need one", "need 2", "need 3", "forming group", "group forming", "join my group", "join us", "come group", "any groups", "anyone grouping", "looking for party", "looking for dungeon group", "need a group", "group for elite", "elite mob group", "share group", "party quest", "need help killing elite"
        },
        quest = {
            "quest help", "questing together", "questing group", "quest objective", "quest location", "quest item drop", "quest item not dropping", "quest mob", "quest mobs", "quest chain start", "quest chain next", "quest turn in", "quest turn-in", "quest giver location", "quest npc location", "quest reward", "quest bugged", "quest stuck", "quest progress", "quest credit", "kill credit", "escort quest", "protect quest", "collect quest", "find quest item", "where quest start", "where quest starts", "where quest turn in", "where to turn in", "need quest share", "can share quest", "share the quest", "quest available", "quest unavailable", "abandon quest", "redo quest"
        },
        dungeon = {
            "dungeon run", "instance run", "heroic run", "raid group", "raid invite", "raid spot", "boss strategy", "boss mechanics", "boss pull", "ready check", "ready to pull", "wipe recovery", "need res", "need resurrection", "summon stone", "warlock summon", "need summon", "portal please", "loot spec", "loot distribution", "need roll", "roll need", "roll greed", "raid lockout", "dungeon lockout", "weekly raid", "world boss group", "looking for raid", "lf raid", "need off tank", "main tank", "off tank", "healer needed", "dps needed"
        },
        trade = {
            "selling mats", "buying mats", "selling herbs", "buying herbs", "selling ore", "buying ore", "selling cloth", "buying cloth", "selling gear", "buying gear", "trade chat", "trade offer", "auction house price", "ah price", "cheap mats", "bulk mats", "stack price", "full stack", "half stack", "need crafting", "crafting service", "profession skill", "enchant service", "need enchant", "need gems", "looking for crafter", "wts mats", "wtb mats", "wts gear", "wtb gear", "price check", "pc item", "gold trade", "gold price", "vendor price"
        },
        gameplay = {
            "leveling advice", "leveling route", "best leveling spec", "talent build", "talent tree", "respec", "respec cost", "rotation help", "spell rotation", "damage rotation", "healing rotation", "tank rotation", "best in slot", "bis list", "gear check", "stat priority", "spell hit", "hit rating", "weapon skill", "weapon upgrade", "weapon enchant", "armor enchant", "profession guide", "first aid", "fishing skill", "cooking skill", "alchemy", "blacksmithing", "tailoring", "engineering", "herbalism", "mining", "skinning", "enchanting", "mana regen", "mana pots", "health pots", "cooldown usage", "cooldown ready", "world pvp", "duel", "arena team", "bg queue", "queue battleground", "honor farm", "reputation farm", "rep grind", "mount farm", "rare mob", "rare elite", "world event", "holiday event", "flight path", "flight master", "hearthstone", "bind location", "repair gear", "repair vendor", "durability low"
        },
        help = {
            "need directions", "which flight path", "nearest flight path", "where is vendor", "where is trainer", "where is mailbox", "where is bank", "where is inn", "where to repair", "where to train", "map location", "map coords", "coordinates please", "show coords", "waypoint", "set waypoint", "route help", "navigation help", "path stuck", "route stuck", "cant move", "can't move", "falling through map", "wrong zone", "wrong continent", "need taxi", "flight route", "how to get to zone", "how to reach dungeon", "how to reach city", "where is entrance", "which entrance", "where is portal", "portal location", "need directions to npc"
        },
        botting_cheating = {
            "is that a bot", "looks like bot", "looks botty", "bot behavior", "bot train", "bot train farming", "multibox bot", "automated farming", "auto farming", "auto clicker", "autoclicker", "macro abuse", "cheat engine", "speed exploit", "movement exploit", "clipping exploit", "noclip", "no clip", "flying bot", "under map", "out of bounds", "teleporting", "instant cast hack", "cooldown hack", "damage hack", "dupe exploit", "item duplication", "gold exploit", "quest exploit", "resource bot", "gathering bot", "herbalism bot", "mining bot", "fishing bot", "grinding bot", "farm account", "account sharing", "third party software", "modified client", "memory injection", "lua unlocker", "unlocker", "private hack", "cheat menu", "exploit report", "report cheating", "report hacker", "report exploiter", "bot report", "ban risk", "banned for botting", "anti cheat detection", "automated gameplay", "unattended gameplay", "pixel detection", "screen automation", "rotation software", "rotation addon", "combat bot", "flying cheat", "speed cheating", "wall clipping", "botting discussion", "cheat discussion", "hacking discussion"
        },
        compliment = {
            "nice play", "nice pull", "clean run", "great heals", "big damage", "huge crit", "good tanking", "good healing", "good dps", "thanks a lot", "thank you", "much appreciated", "appreciate it", "you rock", "that was fun", "good group", "great group", "gg wp", "wp guys", "well done", "nice one", "gz on level", "congrats on drop", "nice loot", "good luck", "have fun"
        },
        goodbye = {
            "im out", "im off", "gotta log", "need to log", "logging out", "loggin off", "heading out", "going afk", "afk a bit", "back soon", "take care", "have a good one", "good night", "night all", "see ya soon", "catch ya later", "peace out", "leaving group", "thanks for group", "ty for run", "gg and cya"
        },
        ambiguous = {
            "kek", "haha", "hehe", "hmm", "hmmm", "uh", "uhh", "oh", "ohh", "right", "true", "fair", "fair enough", "maybe later", "not sure", "no idea", "my bad", "sorry", "soz", "np", "no prob", "all good", "ok then", "works", "works for me", "got it", "understood", "what now", "and then", "wait what", "seriously", "for real", "fr", "ngl", "tbh", "imo", "afaik", "idk", "ikr", "omw", "oom", "oomm", "brb", "afk"
        },
    },
}
