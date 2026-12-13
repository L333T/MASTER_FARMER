local rotation = {}
local engine, book, resting, load_error
local allow_racials, attackers = false, 0
local racial_engine
local managed_totems = false
local aoe_ok = true
local spells_ok = true         -- 0.10.9: false while the enemy is immune to spells
local nukes_ok = true          -- 0.10.7: Enhancement casts nukes at fleeing enemies only
local adaptive_on = true       -- 0.63.0: the Spells tab's Adaptive Rotation box
-- 0.65.0 (user: "player should cast arcane blast when enemy targets >=2 targets"): Arcane Blast (off in
-- the shared catalog) is on for Auto Dungeon and is cast while BLAST_PACK or more enemies fight - first
-- among the damage spells (after the area spells and kill-now, which the engine tries before damage).
-- Unticked on the Spells tab it is never cast. pack_size / in_tick: the pack of the running tick.
rotation.BLAST, rotation.BLAST_PACK = "Arcane Blast", 2
local pack_size, in_tick = 0, false
-- 0.79.0 (user 2026-12-13, Polestar Party Mage rotation): mage_rotation.engine_holds - the engine skips its copies of the
-- spells mage_rotation.lua casts itself (Ice Lance, Arcane Missiles, Cold Snap, wards) and Polestar's Fire Blast /
-- Fireball waits, in a combat tick only
local mage_hold = nil
function rotation.set_mage_hold(fn)
    mage_hold = type(fn) == "function" and fn or nil
end
-- 0.71.0: spell names the engine leaves to Auto Dungeon's own area dispatcher (rotation.set_owned_area)
local owned_area = {}
-- 0.67.0 (audit R1): the engine's damage order is one list for every Mage (Ice Lance, Fire Blast, Frostbolt,
-- Fireball...) and the adaptive order sorts it by damage per second. The Mage's talent tree now sets tiers; the
-- adaptive order (and Arcane Blast's lead) only decide inside a tier. Unlisted spells come last.
-- 1 Arcane, 2 Fire, 3 Frost (the talent tab with the most points).
local mage_tree = nil
rotation.MAGE_TIERS = {
    [1] = { ["Arcane Blast"] = 1, ["Arcane Missiles"] = 2, ["Fire Blast"] = 3, ["Frostbolt"] = 4, ["Fireball"] = 4 },
    [2] = { ["Fire Blast"] = 1, ["Fireball"] = 2, ["Scorch"] = 3, ["Pyroblast"] = 3, ["Frostbolt"] = 5 },
    [3] = { ["Ice Lance"] = 1, ["Frostbolt"] = 2, ["Fire Blast"] = 3, ["Fireball"] = 5, ["Arcane Missiles"] = 5 },
}
function rotation.set_mage_tree(tree)
    mage_tree = (tree == 1 or tree == 2 or tree == 3) and tree or nil
end
--- `list` stably sorted by the tier of each entry's name (a new table; `list` is not changed).
function rotation.tiered(list, tiers)
    if type(list) ~= "table" or type(tiers) ~= "table" then return list end
    local rows = {}
    for i = 1, #list do
        local e = list[i]
        rows[i] = { e = e, i = i, t = type(e) == "table" and tiers[e.name] or 9 }
    end
    table.sort(rows, function(a, b)
        if a.t ~= b.t then return a.t < b.t end
        return a.i < b.i
    end)
    local out = {}
    for i = 1, #rows do out[i] = rows[i].e end
    return out
end
-- 0.12.0 (user: "Enable Interrupts" box; Earth Shock's shared cooldown kept for a pending
-- interrupt): Auto Dungeon owns the Shaman interrupt (Rank 1 Earth Shock, encounter.utility),
-- so the engine's own interrupt entries never run for a Shaman; with the box off, no class's
-- interrupt-only spell runs (by name: the engine's "interrupt" entries, data/class_spells.lua).
-- shocks_held: an interrupt is pending - no Earth / Flame / Frost Shock for damage.
local interrupts_ok, shocks_held = true, false
rotation.INTERRUPT_NAMES = { ["Pummel"] = true, ["Shield Bash"] = true, ["Hammer of Justice"] = true,
    ["Intimidation"] = true, ["Kick"] = true, ["Silence"] = true, ["Wind Shear"] = true,
    ["Counterspell"] = true, ["Spell Lock"] = true, ["Bash"] = true }
-- 0.67.0 (audit R5): the interrupts Auto Dungeon casts itself (profiles.utility, encounter.utility, with its
-- crowd-control, immunity and timing filters). The engine's own copies never run inside a combat tick, for any
-- class - a Mage's engine Counterspell spent the cooldown on casts Auto Dungeon had chosen not to kick.
rotation.OWNED_INTERRUPTS = { ["Pummel"] = true, ["Shield Bash"] = true, ["Hammer of Justice"] = true,
    ["Kick"] = true, ["Silence"] = true, ["Counterspell"] = true, ["Bash"] = true }
rotation.SHOCKS = { ["Earth Shock"] = true, ["Flame Shock"] = true, ["Frost Shock"] = true }
-- The Resting tab's lines, read by resting.lua through gui.slider.
local rest_lines = { eat_hp = 70, drink_mana = 70 }
-- resting.lua walks away from a hostile before it sits down (movement.nav_to);
-- Auto Dungeon supplies that walk so it is checked against the dungeon's
-- danger map. While it runs, recovery must not stop it again.
local mover, mover_walking = nil, false

local function log(message)
    core.log((string.gsub(message, "%[Master Farmer %- Zygor Forever%] ?", "[Auto Dungeon] ")))
end

local function load_engine()
    local loaded = package.loaded
    local navigation = require("navigation")
    -- The packaged engine calls spellcheck for rotations, racials and meals.
    -- Replace its input backend inside this product's private module table.
    require("spell_cast").bind_engine(require("spellcheck"), navigation, require("common/izi_sdk"))
    loaded.gui = {
        is_on = function(key)
            if key == "rotation_only" then return true end
            if key == "adaptive" then return adaptive_on end     -- 0.63.0: Spells tab box
        end,
        shaman_imbue = function() return "Windfury Weapon" end,
        -- Only the two rest lines are answered; every other key keeps the
        -- caller's own fallback.
        slider = function(key, fallback)
            local value = rest_lines[key]
            if value == nil then return fallback end
            return value
        end,
    }
    -- Auto Dungeon owns movement, party support and encounter logging.
    loaded.movement = {
        nav_stop = function()
            mover_walking = false
            return navigation.release()
        end,
        is_moving = navigation.owns_movement,
        nav_to = function(spot)
            if type(mover) ~= "function" then return false end
            local started = mover(spot) == true
            if started then mover_walking = true end
            return started
        end,
    }
    loaded.actlog = { console = log, console_warn = log, event = function() end }
    -- 0.9.8 (user: eat / drink sooner): no hostile list for the rest engine, so it does not
    -- spend up to 12 s walking away before sitting - in a dungeon we rest beside the party
    loaded.targeting = { attackers = function() return attackers end, visible_objects = function() return {} end }
    local racials = require("racials")
    racial_engine = racials
    local racial_tick = racials.tick
    racials.tick = function(...)
        if allow_racials then return racial_tick(...) end
        return false
    end
    local shaman = require("rotations/shaman")
    local allow = shaman.allow
    shaman.allow = function(entry, ...)
        if managed_totems and entry.role == "totem" then return false end
        -- Auto Dungeon keeps Lightning Shield up (user, 0.9.8): Water Shield would replace it
        if entry.name == "Water Shield" then return false end
        -- 0.12.0: the interrupt is Auto Dungeon's own; a pending one keeps the shock cooldown
        if entry.role == "interrupt" then return false end
        if shocks_held and rotation.SHOCKS[entry.name] then return false end
        -- 0.9.8: no area spells while they would pull (set_aoe)
        if not spells_ok and entry.name ~= "Stormstrike" then return false end
        if not nukes_ok and (entry.name == "Lightning Bolt" or entry.name == "Chain Lightning") then
            return false
        end
        if not aoe_ok and (entry.role == "aoe" or entry.name == "Chain Lightning" or entry.name == "Fire Nova") then
            return false
        end
        return allow(entry, ...)
    end
    local smart = require("smart")
    -- 0.12.0: "Enable Interrupts" off - the engine's interrupt-only spells are not used
    local picks = require("picks")
    local is_enabled = smart.is_enabled
    if type(is_enabled) == "function" then
        smart.is_enabled = function(name, ...)
            if not interrupts_ok and rotation.INTERRUPT_NAMES[name] then return false end
            -- 0.67.0: in a combat tick only (the Spells tab still shows the stored tick)
            if in_tick and rotation.OWNED_INTERRUPTS[name] then return false end
            if in_tick and not aoe_ok and rotation.area_spell(name) then return false end
            -- 0.71.0: area spells Auto Dungeon casts itself (aoe_dispatch, Rank 1 to save mana) are held in the engine
            if in_tick and owned_area[name] then return false end
            if in_tick and mage_hold and mage_hold(name) == true then return false end      -- 0.79.0
            if name == rotation.BLAST then return rotation.blast_on(picks.state(name)) end
            return is_enabled(name, ...)
        end
    end
    -- 0.65.0: Arcane Blast leads the damage spells the adaptive order ranked (a copy: the engine's list is kept)
    local adapt = require("adapt")
    local order = adapt.order
    if type(order) == "function" then
        adapt.order = function(bucket, role, ...)
            local out = order(bucket, role, ...)
            if role ~= "damage" then return out end
            if mage_tree then out = rotation.tiered(out, rotation.MAGE_TIERS[mage_tree]) end    -- 0.67.0
            out = rotation.ranked(out)                                                          -- 0.75.0
            if not rotation.blast_on(picks.state(rotation.BLAST)) then return out end
            return rotation.lead_with(out, rotation.BLAST)
        end
    end
    return smart, require("spellbook"), require("resting")
end

local function ready()
    if load_error then return false, load_error end
    if not engine then
        local ok, smart, spellbook, rest = pcall(load_engine)
        if not ok then
            load_error = tostring(smart)
            return false, load_error
        end
        engine, book, resting = smart, spellbook, rest
    end
    return true
end

--- Eat / drink lines in percent (resting.lua never starts below its own 50).
function rotation.set_rest_lines(eat, drink)
    if type(eat) == "number" then rest_lines.eat_hp = eat end
    if type(drink) == "number" then rest_lines.drink_mana = drink end
end

-- 0.67.0 (audit S1): set_aoe(false) held only the Shaman's area spells (shaman.allow); the names of every
-- class's area spells (catalog role "aoe" or a ground spell), read once from the engine's class catalog
local area_names
function rotation.area_spell(name)
    if not area_names then
        area_names = {}
        local ok, catalog = pcall(require, "data/class_spells")
        if ok and type(catalog) == "table" and type(catalog.for_class) == "function" then
            for class_id = 1, 13 do
                local read, rows = pcall(catalog.for_class, class_id)
                for _, row in ipairs(read and type(rows) == "table" and rows or {}) do
                    if type(row) == "table" and type(row[1]) == "string" and (row[2] == "aoe" or row.ground == true) then
                        area_names[row[1]] = true
                    end
                end
            end
        end
    end
    return area_names[name] == true
end

--- fn(spot) -> true when a walk toward spot was started.
--- 0.9.8: false while an area spell would hit something not yet fighting.
function rotation.set_aoe(ok)
    aoe_ok = ok ~= false
end

--- 0.71.0: names (set) of area spells cast by Auto Dungeon's aoe_dispatch (mage_aoe ranks); the engine skips them.
-- 0.75.0 (mage_ranks.lua): the engine builds each damage spell at its top rank (e.id); with a rank picker set, the
-- ordered damage list carries copies whose id is the rank to cast now (e.ids: the learned ranks, lowest first).
-- Copies are kept per entry and rank, so the engine's per-key timers (e.key) are unchanged.
local rank_pick, rank_copies = nil, setmetatable({}, { __mode = "k" })
function rotation.set_rank_pick(fn)
    rank_pick = type(fn) == "function" and fn or nil
end
function rotation.ranked(list)
    if not rank_pick or type(list) ~= "table" then return list end
    local out
    for i, e in ipairs(list) do
        local pick = type(e) == "table" and type(e.ids) == "table" and #e.ids > 1 and rank_pick(e.ids, e.name)
        if pick and pick ~= e.id then
            local by = rank_copies[e] or {}
            rank_copies[e] = by
            local copy = by[pick]
            if not copy then
                copy = {}
                for k, v in pairs(e) do copy[k] = v end
                copy.id, copy.top_id = pick, e.id
                by[pick] = copy
            end
            out = out or { unpack(list, 1, i - 1) }
            out[i] = copy
        elseif out then
            out[i] = e
        end
    end
    return out or list
end

function rotation.set_owned_area(names)
    owned_area = type(names) == "table" and names or {}
end

--- 0.10.7: false while Lightning Bolt / Chain Lightning are not to be used.
function rotation.set_nukes(ok)
    nukes_ok = ok ~= false
end

--- 0.10.9: false while the enemy is immune to spells (weapon attacks go on).
function rotation.set_spells(ok)
    spells_ok = ok ~= false
end

--- 0.12.0: false while "Enable Interrupts" is off.
function rotation.set_interrupts(ok)
    interrupts_ok = ok ~= false
end

--- 0.12.0: true while an interrupt is pending (no damage shocks).
function rotation.set_shocks_held(held)
    shocks_held = held == true
end

function rotation.set_mover(fn)
    mover = fn
end

function rotation.recover(player, combat)
    if combat then
        mover_walking = false
        if resting then resting.clear() end
        return false
    end
    local ok, err = ready()
    if not ok then return false, err end
    book.tick()
    local eat, drink = rest_lines.eat_hp / 100, rest_lines.drink_mana / 100
    local read, needs_rest = pcall(function()
        if not player or not player:is_valid() then return false end
        local maximum, health = player:get_max_health(), player:get_health()
        local mana_max, mana = player:get_max_power(0), player:get_power(0)
        return resting.is_resting() or (maximum > 0 and health/maximum <= eat)
            or (mana_max > 0 and mana/mana_max <= drink)
    end)
    if not read then return false, tostring(needs_rest) end
    local navigation = require("navigation")
    if mover_walking and not navigation.owns_movement() then mover_walking = false end
    -- The walk away from a hostile is resting's own move: let it finish.
    if needs_rest and not mover_walking and not navigation.release() then return true end
    local holding = resting.tick(player, { eat_pct = rest_lines.eat_hp, drink_pct = rest_lines.drink_mana }) == true
    if not holding then mover_walking = false end
    return holding
end

function rotation.tick(player, target, enemies, enable_racials, attacking_player, external_totems)
    local ok, err = ready()
    if not ok then return false, err end
    allow_racials, attackers = enable_racials, attacking_player
    managed_totems = external_totems == true
    book.tick()
    if not book.ready() then return false end
    if require("navigation").movement_pending() then return false end
    pack_size = type(enemies) == "table" and #enemies or 0
    in_tick = true
    local done, acted = pcall(engine.combat, player, target, { enemies = enemies })
    in_tick = false
    if not done then error(acted, 0) end
    return acted == true
end

--- 0.65.0: is Arcane Blast on? `ticked` is the Spells tab's stored pick (nil = untouched).
--- Outside a combat tick (the Spells tab) it shows on unless unticked; in one, it needs BLAST_PACK enemies.
function rotation.blast_on(ticked)
    if ticked == false then return false end
    if not in_tick then return true end
    return pack_size >= rotation.BLAST_PACK
end

--- 0.65.0: `list` with the entry named `name` moved to the front (a new table; `list` is not changed).
function rotation.lead_with(list, name)
    if type(list) ~= "table" then return list end
    local at
    for i = 1, #list do
        if type(list[i]) == "table" and list[i].name == name then at = i break end
    end
    if not at or at == 1 then return list end
    local out = { list[at] }
    for i = 1, #list do
        if i ~= at then out[#out + 1] = list[i] end
    end
    return out
end

function rotation.racials(player, target, enemies, enabled, attacking_player)
    if not enabled then return false end
    local ok, err = ready()
    if not ok then return false, err end
    allow_racials, attackers = true, attacking_player
    book.tick()
    if not book.ready() then return false end
    if require("navigation").movement_pending() then return false end
    return racial_engine.tick(player,target,{enemies=enemies}) == true
end

--- 0.65.0 (user: "Ensure racial spells are used when needed"): the Gnome's Escape Artist against a root, snare
--- or stun, checked every tick in and out of combat (the engine's own escape_tick, as Zygor's main loop runs it).
function rotation.escape(player, enabled)
    if not enabled then return false end
    local ok, err = ready()
    if not ok then return false, err end
    if type(racial_engine.escape_tick) ~= "function" then return false end
    return racial_engine.escape_tick(player) == true
end

--- 0.68.0 (user: "Eureka! spellid: 1259817 should be cast when off cooldown and player is in combat"). The engine's
--- racials.lua casts it once per fight ("fight_start"); here it goes on the player each time it is off cooldown while
--- the player is in combat. Its ids and label come from the engine's data/racials (key "eureka"); the Spells tab
--- tick (picks.wants) and the spell book (spellbook.spell_known) still decide, and a refused cast waits
--- EUREKA_RETRY_S. True when the cast was queued (izi spell:cast_safe through the engine's spellcheck).
rotation.EUREKA_RETRY_S = 1.0
local eureka = { def = nil, spell = nil, retry_at = 0 }
function rotation.eureka(player, enabled)
    if not enabled or not player then return false end
    local ok = ready()
    if not ok then return false end
    book.tick()
    if not book.ready() then return false end
    local read_combat, fighting = pcall(player.is_in_combat, player)
    if not read_combat or fighting ~= true then return false end
    if not eureka.def then
        local okd, data = pcall(require, "data/racials")
        for _, def in ipairs(okd and type(data) == "table" and type(data.list) == "table" and data.list or {}) do
            if def.key == "eureka" then eureka.def = def break end
        end
        if not eureka.def then return false end
    end
    local def = eureka.def
    local okp, picks = pcall(require, "picks")
    if okp and type(picks) == "table" and type(picks.wants) == "function"
        and picks.wants(def.label, def.default ~= false) ~= true then return false end
    if not eureka.spell then
        local izi = require("common/izi_sdk")
        local made, spell = pcall(izi.spell, def.ids)
        if not made or not spell then return false end
        if type(book.watch) == "function" then spell = book.watch(spell) or spell end
        eureka.spell = spell
    end
    local spell = eureka.spell
    if book.spell_known(spell) ~= true then return false end
    local read, up = pcall(spell.cooldown_up, spell)
    if not read or up ~= true then return false end
    local now = core.time()
    if now < eureka.retry_at then return false end
    local sent, queued = pcall(require("spellcheck").cast_safe, spell, player, def.label)
    if sent and queued == true then return true end
    eureka.retry_at = now + rotation.EUREKA_RETRY_S
    return false
end

function rotation.totems(player, target, enemies, attacking_player)
    local ok, err = ready()
    if not ok then return false, err end
    attackers = attacking_player
    managed_totems = false
    book.tick()
    return engine.combat_totems(player, target, { enemies = enemies })
end

-- 0.63.0 (user: "Spells tab with enable/disable checkboxes ... as Zygor Questing"): the Spells tab
-- reads the shared engine's own rows (smart.rows), ticks them through it (smart.toggle -> picks)
-- and asks it which are on (smart.row_state). Update tick only: the rows come from the spell book.
--- The known class spells and racials, as the Zygor Spells tab lists them; nil until the book is read.
function rotation.spell_rows(player)
    local ok = ready()
    if not ok or type(engine.rows) ~= "function" then return nil end
    book.tick()
    if not book.ready() then return nil end
    local read, rows = pcall(engine.rows, player)
    return read and type(rows) == "table" and rows or nil
end

-- 0.76.0 (user 2026-12-12: "Ensure player is in range to cast spells when a spell is attempting to be cast"): the
-- ticked spells the engine casts AT an enemy (damage, DoT / debuff, wand / filler), re-read every 2 s. main.lua
-- measures the target against their ranges when a tick cast nothing (opt.range_short).
rotation.ATTACK_ROLES = { damage = true, dot = true, debuff = true, filler = true, finisher = true, execute = true }
local attack_cache = { at = -1e9, ids = {} }
function rotation.attack_ids(player, now)
    if now - attack_cache.at < 2 then return attack_cache.ids end
    attack_cache.at = now
    local rows, ids = rotation.spell_rows(player), {}
    for _, row in ipairs(rows or {}) do
        if rotation.ATTACK_ROLES[row.role] and type(row.id) == "number" and rotation.row_state(row) == true then
            ids[#ids + 1] = row.id
        end
    end
    attack_cache.ids = ids
    return ids
end

--- on, active for a row (active = the member of its group in use).
function rotation.row_state(row)
    if not engine or type(engine.row_state) ~= "function" then return false, false end
    return engine.row_state(row)
end

--- Ticks or unticks a row (the engine forgets its failed-cast back-offs and rebuilds).
function rotation.toggle(row)
    local ok = ready()
    if not ok or type(engine.toggle) ~= "function" then return false end
    engine.toggle(row)
    return true
end

--- The engine's tick store (picks.lua): serialise / deserialise for the product's own file.
function rotation.picks()
    local ok, picks = pcall(require, "picks")
    return ok and type(picks) == "table" and picks or nil
end

--- 0.63.0: the Spells tab's Adaptive Rotation box (adapt.lua reads gui.is_on("adaptive")).
function rotation.set_adaptive(on)
    adaptive_on = on ~= false
end

--- True while food or drink is being consumed (aura up, or used a moment ago).
function rotation.consuming(player)
    local ok = ready()
    if not ok or type(resting.is_consuming) ~= "function" then return false end
    local read, eating = pcall(resting.is_consuming, player)
    return read and eating == true
end

function rotation.reset()
    managed_totems = false
    mover_walking = false
    if engine then engine.reset() end
    if resting then resting.clear() end
end

return rotation
